import Foundation

/// ツール呼び出しの監査ログ。1行1JSONで、ファイルか標準エラーへ書く。
///
/// イベント生成（フィールド切り詰め、タイムスタンプ付与、JSON化）だけを
/// 担い、出力先への書き込みは `AuditSink` に委ねる。`log` は actor 上で
/// 同期的に sink へ渡すため、呼び出し順序どおりに出力される。
/// 引数を記録するため、ファイル出力は権限0600で作り、長い値は切り詰める。
public actor AuditLog {
    /// 1フィールドの最大文字数。超えた分は切り詰めて印を付ける。
    static let maxFieldLength = 4096

    private var sink: any AuditSink
    private let encoder: JSONEncoder
    private let formatter: ISO8601DateFormatter

    /// 書き込みに失敗した件数（標準エラーへ代替出力した分）。
    var writeFailureCount: Int { sink.writeFailureCount }
    /// ローテーションに失敗した件数。
    var rotationFailureCount: Int { sink.rotationFailureCount }
    /// 現在のファイルへ書いたと把握しているバイト数（テスト用）。
    var currentBytesWritten: Int { sink.currentBytesWritten }

    public init(path: String?) {
        self.init(path: path, maxFileSize: FileAuditSink.defaultMaxFileSize, operations: FileAuditSink.FileOperations())
    }

    init(path: String?, maxFileSize: Int, operations: FileAuditSink.FileOperations) {
        if let path {
            if let fileSink = FileAuditSink(path: path, maxFileSize: maxFileSize, operations: operations) {
                sink = fileSink
            } else {
                // 黙って標準エラーへ切り替えると監査が欠けたことに気付けない。
                FileHandle.standardError.write(
                    Data("警告: 監査ログファイルを開けません: \(path)。標準エラーへ出力します。\n".utf8)
                )
                sink = StderrAuditSink()
            }
        } else {
            sink = StderrAuditSink()
        }
        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        formatter = ISO8601DateFormatter()
    }

    /// 出力先を差し替える（テスト用）。
    init(sink: any AuditSink) {
        self.sink = sink
        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        formatter = ISO8601DateFormatter()
    }

    public func log(event: String, fields: [String: String] = [:]) {
        var record = fields.mapValues(Self.truncate)
        record["ts"] = formatter.string(from: Date())
        record["event"] = event
        // [String: String] の JSON 化は失敗しえない（非有限の数値などを含まない）ため、
        // 万一失敗してもこの1件を落とすだけで問題ない。
        guard let data = try? encoder.encode(record) else { return }
        sink.write(data + Data("\n".utf8))
    }

    static func truncate(_ value: String) -> String {
        guard value.count > maxFieldLength else { return value }
        return String(value.prefix(maxFieldLength)) + "…(truncated \(value.count) chars)"
    }
}
