import Foundation

/// 監査ログの行を上限付きキューに溜め、専用スレッドで出力先へ書く。
///
/// 出力先への書き込みは同期的で、標準エラーの受け手が読み取りを止めると
/// 戻らないことがある。呼び出し側（ツール呼び出しやセッションの終了処理）を
/// 巻き込まないよう、`enqueue` は書き込みを待たない。キューが溢れた分は
/// 破棄し、破棄した位置に件数を `audit_dropped` として記録する。
///
/// 可変状態はすべて `condition` で保護する。
final class AuditWriter: @unchecked Sendable {
    struct Capacity {
        var lines = 4096
        var bytes = 8 << 20
    }

    private let capacity: Capacity
    private let makeDroppedLine: @Sendable (Int) -> Data?
    private let condition = NSCondition()
    private var queue: [Data] = []
    /// 書き込みが終わっていない行数とバイト数（書き込み中の分を含む）。
    private var pendingLines = 0
    private var pendingBytes = 0
    /// まだ記録していない破棄件数。
    private var droppedLines = 0
    private var finished = false

    init(sink: any AuditSink, capacity: Capacity = Capacity(), makeDroppedLine: @escaping @Sendable (Int) -> Data?) {
        self.capacity = capacity
        self.makeDroppedLine = makeDroppedLine
        let thread = Thread { [self] in run(sink: sink) }
        thread.name = "\(BridgeInfo.name).audit"
        thread.start()
    }

    /// 1行を書き込み待ちにする。書き込みの完了は待たない。
    /// `lowPriority` の行はキューの半分までしか使えない。大量に出うる
    /// 上流stderrが、ツール呼び出しの記録を押し出さないようにする。
    func enqueue(_ line: Data, lowPriority: Bool = false) {
        condition.lock()
        defer { condition.unlock() }
        guard !finished else { return }
        let divisor = lowPriority ? 2 : 1
        let fits =
            pendingLines == 0
            || (pendingLines < capacity.lines / divisor && pendingBytes + line.count <= capacity.bytes / divisor)
        guard fits else {
            droppedLines += 1
            return
        }
        appendDroppedLineIfNeeded()
        append(line)
        condition.broadcast()
    }

    /// 溜まった行をすべて書き終えるまで待つ。時間内に終われば true。
    /// スレッドを塞ぐため、非同期の処理からは `AuditLog.flush` を使う。
    func waitUntilDrained(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while pendingLines > 0 || droppedLines > 0 {
            guard condition.wait(until: deadline) else {
                return pendingLines == 0 && droppedLines == 0
            }
        }
        return true
    }

    /// 以後の行を受け付けず、溜まった行を書き終えたらスレッドを終える。
    func finish() {
        condition.lock()
        defer { condition.unlock() }
        finished = true
        condition.broadcast()
    }

    private func append(_ line: Data) {
        queue.append(line)
        pendingLines += 1
        pendingBytes += line.count
    }

    private func appendDroppedLineIfNeeded() {
        guard droppedLines > 0 else { return }
        if let line = makeDroppedLine(droppedLines) {
            append(line)
        }
        droppedLines = 0
    }

    private func run(sink: any AuditSink) {
        var sink = sink
        while let batch = nextBatch() {
            #if canImport(ObjectiveC)
                autoreleasepool { write(batch, to: &sink) }
            #else
                write(batch, to: &sink)
            #endif
        }
    }

    /// 次に書く行を取り出す。終了していて残りがなければ nil。
    private func nextBatch() -> [Data]? {
        condition.lock()
        defer { condition.unlock() }
        while queue.isEmpty {
            if droppedLines > 0 {
                appendDroppedLineIfNeeded()
            } else if finished {
                return nil
            } else {
                condition.wait()
            }
        }
        defer { queue = [] }
        return queue
    }

    private func write(_ batch: [Data], to sink: inout any AuditSink) {
        for line in batch {
            sink.write(line)
            condition.lock()
            pendingLines -= 1
            pendingBytes -= line.count
            if pendingLines == 0 { condition.broadcast() }
            condition.unlock()
        }
    }
}
