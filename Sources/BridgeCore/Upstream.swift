import Foundation
import MCP
import Subprocess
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

/// 上流の stdio MCPサーバー（`xcrun mcpbridge`）への接続。
///
/// swift-subprocess で子プロセスを起動し、パイプのファイルディスクリプタを
/// `StdioTransport` に渡してSDKの `Client` で接続する。
/// stderrはstdoutパイプに混ぜず、読み捨てつつ監査ログへ流す（詰まると子が止まるため）。
public final class UpstreamConnection: Sendable {
    public let client: Client
    private let runTask: Task<Void, Never>
    private let toUpstreamWrite: FileDescriptor
    private let fromUpstreamRead: FileDescriptor
    private let stderrRead: FileDescriptor
    private let state = Mutex(State())

    private struct State {
        var closed = false
        var running = true
        var instructions: String?
    }

    /// 上流が initialize で返した instructions（下流へ中継する）。
    public var instructions: String? {
        state.withLock { $0.instructions }
    }

    private func setInstructions(_ instructions: String?) {
        state.withLock { $0.instructions = instructions }
    }

    private init(client: Client, runTask: Task<Void, Never>, toUpstreamWrite: FileDescriptor, fromUpstreamRead: FileDescriptor, stderrRead: FileDescriptor) {
        self.client = client
        self.runTask = runTask
        self.toUpstreamWrite = toUpstreamWrite
        self.fromUpstreamRead = fromUpstreamRead
        self.stderrRead = stderrRead
    }

    /// 環境変数で素通しするキー（対象Xcodeの指定・安定セッションID）。
    static let passthroughEnvironmentKeys = ["MCP_XCODE_PID", "MCP_XCODE_SESSION_ID"]

    public static func connect(config: BridgeConfig, audit: AuditLog, timeout: Duration = .seconds(60)) async throws
        -> UpstreamConnection
    {
        let command = config.upstreamCommand

        // 子プロセスの stdin/stdout/stderr と親側を結ぶパイプ。
        // 子側の端は swift-subprocess に渡し、起動後に閉じさせる。
        // 親側の端は StdioTransport と stderr 読み捨てに使う。
        let toUpstream = try FileDescriptor.pipe()
        let fromUpstream = try FileDescriptor.pipe()
        let stderrPipe = try FileDescriptor.pipe()

        var platformOptions = PlatformOptions()
        // キャンセル時に SIGTERM → 5秒猶予 → SIGKILL の順で終わらせる。
        platformOptions.teardownSequence = [.gracefulShutDown(allowedDurationToNextStep: .seconds(5))]
        // 親プロセスの環境変数を引き継ぐため、passthroughEnvironmentKeys は
        // そのまま上流へ渡る。設定側の upstreamEnvironment が優先される。
        let overrides = Dictionary(uniqueKeysWithValues: config.upstreamEnvironment.map { (Environment.Key(stringLiteral: $0.key), Optional($0.value)) })
        let configuration = Configuration(
            executable: .path(FilePath(command[0])),
            arguments: Arguments(Array(command.dropFirst())),
            environment: Environment.inherit.updating(overrides),
            platformOptions: platformOptions
        )

        // mcpbridge相手に server/discover プローブを送らないよう handshake 固定にする。
        let client = Client(name: "xcode-mcp-http-bridge", version: BridgeVersion.current, configuration: Client.Configuration(protocolMode: .handshake))
        let transport = StdioTransport(input: fromUpstream.readEnd, output: toUpstream.writeEnd)

        // run は子プロセスが終わるまで戻らない。body はキャンセルされるまで待ち、
        // キャンセルが teardownSequence（SIGTERM→猶予→SIGKILL）を起動する。
        let state = RunState()
        let runTask = Task {
            do {
                _ = try await Subprocess.run(
                    configuration,
                    input: .fileDescriptor(toUpstream.readEnd, closeAfterSpawningProcess: true),
                    output: .fileDescriptor(fromUpstream.writeEnd, closeAfterSpawningProcess: true),
                    error: .fileDescriptor(stderrPipe.writeEnd, closeAfterSpawningProcess: true)
                ) { _ in
                    // body が戻っても run は子プロセスの終了まで待つ。
                    // キャンセル時は teardownSequence が子を終わらせる。
                }
            } catch {
                if !Task.isCancelled {
                    await audit.log(event: "upstream_spawn_failed", fields: ["error": String(describing: error)])
                }
            }
            state.markFinished()
        }

        let connection = UpstreamConnection(
            client: client,
            runTask: runTask,
            toUpstreamWrite: toUpstream.writeEnd,
            fromUpstreamRead: fromUpstream.readEnd,
            stderrRead: stderrPipe.readEnd
        )
        state.attach(connection)
        connection.startDrainingStderr(audit: audit)

        do {
            // 上流が応答しないまま initialize が無期限に待つのを防ぐ。
            // 構造化並行性だとキャンセルに応じない処理の完了まで待ってしまうため、
            // タイムアウト側が先に返るレースにする（後始末は close() が行う）。
            let instructions = try await withTimeout(timeout, error: UpstreamError.connectTimeout(timeout)) {
                try await client.connect(transport: transport).instructions
            }
            connection.setInstructions(instructions)
        } catch {
            if case UpstreamError.connectTimeout = error {
                await audit.log(event: "upstream_connect_timeout", fields: ["timeoutSeconds": String(timeout.components.seconds)])
            }
            await connection.close()
            throw error
        }
        return connection
    }

    private func startDrainingStderr(audit: AuditLog) {
        // FileHandle.bytes はLinuxに無く、readabilityHandler は大量出力時に
        // 読み続けられない場合があるため、専用スレッドでブロッキング読み取りする。
        // 行は上限付きキューに集め、1つのタスクで順序どおり監査ログへ流す
        // （行ごとに Task を作ると順序が保証されない）。
        // 読み取り自体は止めない（止めると上流がパイプ書き込みでブロックするため）。
        let buffer = StderrBuffer()
        let forwarder = StderrLogForwarder(audit: audit)
        let fd = stderrRead
        // fd の所有権はこのスレッドに移す。close() 側で閉じると
        // 読み取り中の read が EBADF になる（FileHandle だと fatal error）。
        // poll で定期的に起き、接続が閉じられたら自分で fd を閉じて終わる。
        let thread = Thread { [weak self] in
            var bytes = [UInt8](repeating: 0, count: 64 << 10)
            loop: while true {
                guard let self, !self.state.withLock({ $0.closed }) else { break }
                var pollFD = pollfd(fd: fd.rawValue, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pollFD, 1, 500)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if ready == 0 { continue }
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
            try? fd.close()
        }
        thread.name = "xcode-mcp-http-bridge.stderr"
        thread.start()
    }

    public var isRunning: Bool {
        state.withLock { $0.running }
    }

    fileprivate func markFinished() {
        state.withLock { $0.running = false }
    }

    /// 冪等。disconnect → stdinを閉じる → キャンセルで teardown
    /// （SIGTERM → 5秒猶予 → SIGKILL）を起動し、子プロセスの終了を待つ。
    /// swift-subprocess が wait するためゾンビは残らない。
    public func close() async {
        let firstClose = state.withLock {
            if $0.closed { return false }
            $0.closed = true
            return true
        }
        guard firstClose else { return }

        await client.disconnect()
        try? toUpstreamWrite.close()
        runTask.cancel()
        await runTask.value
        try? fromUpstreamRead.close()
        // stderrRead は読み取りスレッドが所有し、終了時に閉じる。
    }
}

/// runTask 完了を接続へ伝えるための弱参照ホルダ。
/// run が接続オブジェクトの設定前に完了しても取りこぼさないよう、
/// 終了状態自体を保持し、接続時に伝える。
private final class RunState: Sendable {
    private struct State {
        weak var connection: UpstreamConnection?
        var finished = false
    }

    private let state = Mutex(State())

    func attach(_ connection: UpstreamConnection) {
        let alreadyFinished = state.withLock {
            $0.connection = connection
            return $0.finished
        }
        if alreadyFinished {
            connection.markFinished()
        }
    }

    func markFinished() {
        let connection = state.withLock {
            $0.finished = true
            return $0.connection
        }
        connection?.markFinished()
    }
}

public enum UpstreamError: Error, CustomStringConvertible {
    case connectTimeout(Duration)

    public var description: String {
        switch self {
        case .connectTimeout(let timeout):
            return "上流への接続がタイムアウトしました（\(timeout.components.seconds)秒）"
        }
    }
}

/// 処理とタイムアウトを競わせ、先に決着した方を返す。
///
/// タイムアウト時は処理側タスクをキャンセルするが、その完了は待たない
/// （キャンセルに応じない処理があっても呼び出し側は解放される）。
/// 呼び出し側タスクのキャンセルも両方へ伝える。
private final class TimeoutRace<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T, any Error>?
        var operationTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?
        var finished = false
    }

    private let state = Mutex(State())

    func setContinuation(_ continuation: CheckedContinuation<T, any Error>) {
        state.withLock { $0.continuation = continuation }
    }

    func setTasks(operation: Task<Void, Never>, timeout: Task<Void, Never>) {
        let finished = state.withLock {
            $0.operationTask = operation
            $0.timeoutTask = timeout
            return $0.finished
        }
        if finished {
            operation.cancel()
            timeout.cancel()
        }
    }

    func finish(_ result: Result<T, any Error>) {
        let (continuation, operation, timeout) = state.withLock { state -> (CheckedContinuation<T, any Error>?, Task<Void, Never>?, Task<Void, Never>?) in
            guard !state.finished else { return (nil, nil, nil) }
            state.finished = true
            defer {
                state.continuation = nil
                state.operationTask = nil
                state.timeoutTask = nil
            }
            return (state.continuation, state.operationTask, state.timeoutTask)
        }
        guard let continuation else { return }
        operation?.cancel()
        timeout?.cancel()
        continuation.resume(with: result)
    }
}

func withTimeout<T: Sendable>(_ timeout: Duration, error: any Error, operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let race = TimeoutRace<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.setContinuation(continuation)
            let operationTask = Task {
                do {
                    race.finish(.success(try await operation()))
                } catch {
                    race.finish(.failure(error))
                }
            }
            let timeoutTask = Task {
                do {
                    try await Task.sleep(for: timeout)
                    race.finish(.failure(error))
                } catch {
                    // キャンセルされた場合は何もしない（決着済み）。
                }
            }
            race.setTasks(operation: operationTask, timeout: timeoutTask)
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}

/// stderr の行バッファ。readabilityHandler は任意のキューから呼ばれるため Mutex で守る。
///
/// 1行の保持量に上限を設ける。改行のない出力が続いてもメモリが
/// 増え続けず、超過分は破棄してバイト数を数える（読み取りは継続する）。
final class StderrBuffer: Sendable {
    /// 1行として保持する最大バイト数。
    static let maxLineBytes = 64 << 10

    struct AppendResult {
        var lines: [String] = []
        /// 上限超過で破棄したバイト数。
        var droppedBytes = 0
    }

    private struct State {
        /// 現在の行として保持している先頭部分（上限まで）。
        var data = Data()
        /// 現在の行で破棄したバイト数（切り詰め印用）。
        var droppedInLine = 0
    }

    private let maxLineBytes: Int
    private let state = Mutex(State())

    init(maxLineBytes: Int = StderrBuffer.maxLineBytes) {
        self.maxLineBytes = maxLineBytes
    }

    func append(_ chunk: Data) -> AppendResult {
        state.withLock { state in
            var result = AppendResult()
            var rest = chunk[...]
            while !rest.isEmpty {
                let segment: Data.SubSequence
                let hasNewline: Bool
                if let index = rest.firstIndex(of: 0x0A) {
                    segment = rest[..<index]
                    hasNewline = true
                    rest = rest[rest.index(after: index)...]
                } else {
                    segment = rest
                    hasNewline = false
                    rest = rest[rest.endIndex...]
                }
                let room = max(0, maxLineBytes - state.data.count)
                if segment.count <= room {
                    state.data.append(segment)
                } else {
                    state.data.append(segment.prefix(room))
                    let dropped = segment.count - room
                    state.droppedInLine += dropped
                    result.droppedBytes += dropped
                }
                if hasNewline {
                    if let line = Self.takeLine(&state) {
                        result.lines.append(line)
                    }
                }
            }
            return result
        }
    }

    func flush() -> String? {
        state.withLock { state in
            Self.takeLine(&state)
        }
    }

    private static func takeLine(_ state: inout State) -> String? {
        guard !state.data.isEmpty || state.droppedInLine > 0 else { return nil }
        defer {
            state.data.removeAll()
            state.droppedInLine = 0
        }
        var line = String(decoding: state.data, as: UTF8.self)
        if state.droppedInLine > 0 {
            line += "…(truncated \(state.droppedInLine) bytes)"
        }
        return line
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

    /// 破棄された行数（報告済み分を除く。テスト用）。
    var pendingDroppedLineCount: Int { dropped.pendingLines }

    init(audit: AuditLog, capacity: Int = StderrLogForwarder.queueCapacity) {
        let (lines, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(capacity))
        self.continuation = continuation
        Task { [dropped] in
            func reportDropped() async {
                let counts = dropped.take()
                let (lineCount, byteCount) = (counts.lines, counts.bytes)
                if lineCount > 0 || byteCount > 0 {
                    await audit.log(
                        event: "upstream_stderr_dropped",
                        fields: ["lines": String(lineCount), "bytes": String(byteCount)])
                }
            }
            for await line in lines {
                await audit.log(event: "upstream_stderr", fields: ["line": line])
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
