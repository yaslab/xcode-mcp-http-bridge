import Foundation
import Synchronization

#if canImport(System)
    import System
#else
    import SystemPackage
#endif

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

/// 上流 stderr を専用スレッドで読み捨て、行ごとに監査ログへ流す。
///
/// FileHandle.bytes はLinuxに無く、readabilityHandler は大量出力時に
/// 読み続けられない場合があるため、ブロッキング読み取りする。
/// 読み取り自体は止めない（止めると上流がパイプ書き込みでブロックするため）。
/// fd の所有権はこのスレッドに移る。close() 側で閉じると読み取り中の
/// read が EBADF になるため、poll で定期的に起き、子プロセスが終了したら
/// 残りを読み切ってから自分で fd を閉じて終わる。終了前に閉じると、
/// 後始末中の子が SIGPIPE で落ち、終了時のログも失われる。
enum StderrDrainer {
    /// 子プロセスの終了後に残りを読む上限時間。孫プロセスが stderr を
    /// 持ち続けても終われるようにする。
    static let finalDrainLimit: Duration = .seconds(1)

    /// 読み取りを開始する。戻り値は、読み取りと監査ログへの転送が
    /// すべて終わると完了するタスク。`now` は上限時間の判定に使う時計で、
    /// 子プロセスの終了後、読み取りのたびに1回呼ぶ（テストで差し替える）。
    static func start(
        fd: FileDescriptor, audit: AuditLog, now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        isProcessFinished: @escaping @Sendable () -> Bool
    ) -> Task<Void, Never> {
        let buffer = StderrBuffer()
        let forwarder = StderrLogForwarder(audit: audit)
        let thread = Thread {
            var bytes = [UInt8](repeating: 0, count: 64 << 10)
            var drainDeadline: ContinuousClock.Instant?
            loop: while true {
                let finished = isProcessFinished()
                if finished {
                    let current = now()
                    let deadline = drainDeadline ?? current.advanced(by: finalDrainLimit)
                    drainDeadline = deadline
                    guard current < deadline else { break }
                }
                var pollFD = pollfd(fd: fd.rawValue, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pollFD, 1, finished ? 0 : 500)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if ready == 0 {
                    // 終了を確認した後に読むものがなければ、読み切っている。
                    if finished { break }
                    continue
                }
                if pollFD.revents & Int16(POLLIN | POLLHUP) != 0 {
                    let count = bytes.withUnsafeMutableBytes { read(fd.rawValue, $0.baseAddress, $0.count) }
                    if count <= 0 { break }
                    let result = buffer.append(Data(bytes.prefix(count)))
                    if result.droppedBytes > 0 {
                        forwarder.addDroppedBytes(result.droppedBytes)
                    }
                    for line in result.lines {
                        forwarder.yield(line)
                    }
                } else if pollFD.revents & Int16(POLLERR | POLLNVAL) != 0 {
                    break loop
                }
            }
            // stderr の EOF は書き込み側が閉じただけであり、プロセス終了を
            // 意味しない。生存判定は Subprocess.run の完了で行うため、
            // ここでは残りのバッファを流して読み取りを終えるだけにする。
            if let line = buffer.flush() {
                forwarder.yield(line)
            }
            forwarder.finish()
            // 読み取り終了後の fd close 失敗は結果に影響しないため無視してよい。
            try? fd.close()
        }
        thread.name = "\(BridgeInfo.name).stderr"
        thread.start()
        return forwarder.task
    }
}

/// stderr の行を上限付きキュー経由で監査ログへ流す。
///
/// 1つのタスクで順序どおり書く。キューが溢れたら古い行を破棄し、
/// 破棄した行数・バイト数を集計して監査ログへ記録する。
final class StderrLogForwarder: Sendable {
    /// 転送キューの上限（行数）。
    static let queueCapacity = 1024

    /// 破棄件数のカウンタ（Mutexはコピーできないためクラスで包む）。
    private final class DroppedCounter: Sendable {
        struct Counts {
            var lines = 0
            var bytes = 0
        }

        private let counts = Mutex(Counts())

        var pendingLines: Int { counts.withLock { $0.lines } }
        func addLine() { counts.withLock { $0.lines += 1 } }
        func addBytes(_ count: Int) { counts.withLock { $0.bytes += count } }
        func take() -> Counts {
            counts.withLock { value in
                defer { value = Counts() }
                return value
            }
        }
    }

    private let continuation: AsyncStream<String>.Continuation
    private let dropped = DroppedCounter()
    /// 転送タスク。`finish()` 後、溜まった行を書き終えると完了する。
    let task: Task<Void, Never>

    /// 破棄された行数（報告済み分を除く。テスト用）。
    var pendingDroppedLineCount: Int { dropped.pendingLines }

    init(audit: AuditLog, capacity: Int = StderrLogForwarder.queueCapacity) {
        let (lines, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(capacity))
        self.continuation = continuation
        task = Task { [dropped] in
            func reportDropped() async {
                let counts = dropped.take()
                let (lineCount, byteCount) = (counts.lines, counts.bytes)
                if lineCount > 0 || byteCount > 0 {
                    await audit.log(
                        event: "upstream_stderr_dropped",
                        fields: ["lines": String(lineCount), "bytes": String(byteCount)]
                    )
                }
            }
            for await line in lines {
                await audit.log(event: "upstream_stderr", fields: ["line": line], lowPriority: true)
                await reportDropped()
            }
            await reportDropped()
        }
    }

    func yield(_ line: String) {
        if case .dropped = continuation.yield(line) {
            dropped.addLine()
        }
    }

    func addDroppedBytes(_ count: Int) {
        dropped.addBytes(count)
    }

    func finish() {
        continuation.finish()
    }
}
