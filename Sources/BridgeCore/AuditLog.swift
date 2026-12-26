import Foundation

/// ツール呼び出しの監査ログ。1行1JSONで、ファイルか標準エラーへ書く。
public actor AuditLog {
    private let fileHandle: FileHandle?
    private let encoder: JSONEncoder
    private let formatter: ISO8601DateFormatter

    public init(path: String?) {
        if let path {
            let url = URL(fileURLWithPath: path)
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: path) {
                _ = FileManager.default.createFile(atPath: path, contents: nil)
            }
            fileHandle = try? FileHandle(forWritingTo: url)
            _ = try? fileHandle?.seekToEnd()
        } else {
            fileHandle = nil
        }
        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        formatter = ISO8601DateFormatter()
    }

    public func log(event: String, fields: [String: String] = [:]) {
        var record = fields
        record["ts"] = formatter.string(from: Date())
        record["event"] = event
        guard let data = try? encoder.encode(record) else { return }
        write(data + Data("\n".utf8))
    }

    private func write(_ data: Data) {
        if let fileHandle {
            try? fileHandle.write(contentsOf: data)
        } else {
            FileHandle.standardError.write(data)
        }
    }
}
