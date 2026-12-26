import Foundation

/// ツール呼び出しの監査ログ。1行1JSONで、ファイルか標準エラーへ書く。
///
/// 引数を記録するため、ファイルは権限0600で作り、長い値は切り詰める。
/// サイズが上限を超えたら `<path>.1` へ1世代だけローテーションする。
public actor AuditLog {
    /// 1フィールドの最大文字数。超えた分は切り詰めて印を付ける。
    static let maxFieldLength = 4096
    /// ローテーションするサイズ（バイト）。
    static let maxFileSize = 10 << 20

    private let path: String?
    private var fileHandle: FileHandle?
    private var bytesWritten: Int
    private let encoder: JSONEncoder
    private let formatter: ISO8601DateFormatter

    public init(path: String?) {
        self.path = path
        var handle: FileHandle?
        var size = 0
        if let path {
            let url = URL(fileURLWithPath: path)
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: path) {
                _ = FileManager.default.createFile(
                    atPath: path, contents: nil,
                    attributes: [.posixPermissions: 0o600])
            } else {
                // 既存ファイルも権限を絞る（引数＝ソースコードが残るため）。
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: path)
                size =
                    (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
            }
            handle = try? FileHandle(forWritingTo: url)
            if handle == nil {
                // 黙って標準エラーへ切り替えると監査が欠けたことに気付けない。
                FileHandle.standardError.write(
                    Data("警告: 監査ログファイルを開けません: \(path)。標準エラーへ出力します。\n".utf8))
            }
            _ = try? handle?.seekToEnd()
        }
        fileHandle = handle
        bytesWritten = size
        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        formatter = ISO8601DateFormatter()
    }

    public func log(event: String, fields: [String: String] = [:]) {
        var record = fields.mapValues(Self.truncate)
        record["ts"] = formatter.string(from: Date())
        record["event"] = event
        guard let data = try? encoder.encode(record) else { return }
        write(data + Data("\n".utf8))
    }

    static func truncate(_ value: String) -> String {
        guard value.count > maxFieldLength else { return value }
        return String(value.prefix(maxFieldLength)) + "…(truncated \(value.count) chars)"
    }

    private func write(_ data: Data) {
        guard fileHandle != nil else {
            FileHandle.standardError.write(data)
            return
        }
        if bytesWritten + data.count > Self.maxFileSize {
            rotate()
        }
        guard let handle = self.fileHandle else {
            FileHandle.standardError.write(data)
            return
        }
        try? handle.write(contentsOf: data)
        bytesWritten += data.count
    }

    /// 現在のファイルを `<path>.1` へ移し、新しいファイルを作る（1世代のみ）。
    private func rotate() {
        guard let path else { return }
        try? fileHandle?.close()
        fileHandle = nil
        let rotated = path + ".1"
        try? FileManager.default.removeItem(atPath: rotated)
        try? FileManager.default.moveItem(atPath: path, toPath: rotated)
        _ = FileManager.default.createFile(
            atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        fileHandle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path))
        if fileHandle == nil {
            FileHandle.standardError.write(
                Data("警告: 監査ログのローテーション後にファイルを開けません: \(path)\n".utf8))
        }
        bytesWritten = 0
    }
}
