import Foundation

/// ツール呼び出しの監査ログ。1行1JSONで、ファイルか標準エラーへ書く。
///
/// イベント生成（フィールド切り詰め、タイムスタンプ付与、JSON化）だけを
/// 担い、書き込みは `AuditWriter` の専用スレッドに委ねる。`log` は actor 上で
/// 順にキューへ入れるため、呼び出し順序どおりに出力される。書き込みの
/// 完了は待たないので、出力先が詰まっても呼び出し側は止まらない。
/// 引数を記録するため、ファイル出力は権限0600で作り、長い値は切り詰める。
public actor AuditLog {
    /// 1フィールドの最大文字数。超えた分は切り詰めて印を付ける。
    static let maxFieldLength = 4096

    private let writer: AuditWriter
    private let encoder: JSONEncoder
    private let formatter: ISO8601DateFormatter

    public init(path: String?) {
        if let path {
            self.init(sink: FileAuditSink(path: path, maxFileSize: FileAuditSink.defaultMaxFileSize, operations: FileAuditSink.FileOperations()))
        } else {
            self.init(sink: StderrAuditSink())
        }
    }

    init(sink: any AuditSink, capacity: AuditWriter.Capacity = AuditWriter.Capacity()) {
        writer = AuditWriter(sink: sink, capacity: capacity) { count in
            Self.makeLine(event: "audit_dropped", fields: ["lines": String(count)], encoder: Self.makeEncoder(), formatter: ISO8601DateFormatter())
        }
        encoder = Self.makeEncoder()
        formatter = ISO8601DateFormatter()
    }

    deinit {
        writer.finish()
    }

    /// 1件を書き込み待ちにする。`lowPriority` は、量が多く、溢れたときに
    /// 他の記録より先に破棄してよいイベントに付ける。
    public func log(event: String, fields: [String: String] = [:], lowPriority: Bool = false) {
        guard let line = Self.makeLine(event: event, fields: fields, encoder: encoder, formatter: formatter) else { return }
        writer.enqueue(line, lowPriority: lowPriority)
    }

    /// 溜まった記録を書き終えるまで、上限時間付きで待つ。書き終えたら true。
    /// プロセスの終了前に呼ぶ。待機中のタスクがキャンセルされても待ち続ける。
    public nonisolated func flush(timeout: Duration) async -> Bool {
        let (seconds, attoseconds) = timeout.components
        let interval = TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [writer] in
                continuation.resume(returning: writer.waitUntilDrained(timeout: interval))
            }
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeLine(event: String, fields: [String: String], encoder: JSONEncoder, formatter: ISO8601DateFormatter) -> Data? {
        var record = fields.mapValues(truncate)
        record["ts"] = formatter.string(from: Date())
        record["event"] = event
        // [String: String] の JSON 化は失敗しえない（非有限の数値などを含まない）ため、
        // 万一失敗してもこの1件を落とすだけで問題ない。
        guard let data = try? encoder.encode(record) else { return nil }
        return data + Data("\n".utf8)
    }

    static func truncate(_ value: String) -> String {
        guard value.count > maxFieldLength else { return value }
        return String(value.prefix(maxFieldLength)) + "…(truncated \(value.count) chars)"
    }
}
