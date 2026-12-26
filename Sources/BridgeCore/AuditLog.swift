import Foundation

/// ツール呼び出しの監査ログ。1行1JSONで、ファイルか標準エラーへ書く。
///
/// 引数を記録するため、ファイルは権限0600で作り、長い値は切り詰める。
/// サイズが上限を超えたら `<path>.1` へ1世代だけローテーションする。
/// ローテーションや書き込みに失敗しても既存ログを失わないよう、
/// 各ファイル操作の成功を確認してから次へ進み、失敗は標準エラーへ
/// 通知して件数を数える。
public actor AuditLog {
    /// 1フィールドの最大文字数。超えた分は切り詰めて印を付ける。
    static let maxFieldLength = 4096
    /// ローテーションするサイズ（バイト）。
    static let maxFileSize = 10 << 20
    /// ローテーション失敗後、再試行までに追記を許すバイト数。
    /// 失敗のたびに毎回試行して標準エラーを埋めるのを防ぐ。
    static let rotationRetryInterval = 1 << 20

    /// ローテーションで使うファイル操作。テストで失敗を注入できるよう分離する。
    struct FileOperations: Sendable {
        var removeItem: @Sendable (String) throws -> Void = { try FileManager.default.removeItem(atPath: $0) }
        var moveItem: @Sendable (String, String) throws -> Void = { try FileManager.default.moveItem(atPath: $0, toPath: $1) }
        var createFile: @Sendable (String) -> Bool = {
            FileManager.default.createFile(atPath: $0, contents: nil, attributes: [.posixPermissions: 0o600])
        }
    }

    private let path: String?
    private let maxFileSize: Int
    private let operations: FileOperations
    private var fileHandle: FileHandle?
    private var bytesWritten: Int
    /// 次にローテーションを試行する bytesWritten の閾値。
    private var nextRotationAttempt: Int
    private let encoder: JSONEncoder
    private let formatter: ISO8601DateFormatter

    /// 書き込みに失敗した件数（標準エラーへ代替出力した分）。
    private(set) var writeFailureCount = 0
    /// ローテーションに失敗した件数。
    private(set) var rotationFailureCount = 0
    /// 現在のファイルへ書いたと把握しているバイト数（テスト用）。
    var currentBytesWritten: Int { bytesWritten }

    public init(path: String?) {
        self.init(path: path, maxFileSize: Self.maxFileSize, operations: FileOperations())
    }

    init(path: String?, maxFileSize: Int, operations: FileOperations) {
        self.path = path
        self.maxFileSize = maxFileSize
        self.operations = operations
        var handle: FileHandle?
        var size = 0
        if let path {
            let url = URL(fileURLWithPath: path)
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: path) {
                _ = operations.createFile(path)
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
        nextRotationAttempt = maxFileSize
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
        if bytesWritten + data.count > nextRotationAttempt {
            rotate()
        }
        guard let handle = fileHandle else {
            FileHandle.standardError.write(data)
            return
        }
        do {
            try handle.write(contentsOf: data)
            // 実際に書けた分だけ数える。失敗時に増やすと実サイズとずれる。
            bytesWritten += data.count
        } catch {
            writeFailureCount += 1
            FileHandle.standardError.write(
                Data("警告: 監査ログ書き込み失敗（\(writeFailureCount)件目）: \(error)\n".utf8))
            FileHandle.standardError.write(data)
        }
    }

    /// 現在のファイルを `<path>.1` へ移し、新しいファイルを作る（1世代のみ）。
    ///
    /// 退避に失敗した場合は元のファイルを上書きせず、追記を継続する。
    /// 新規ファイルの作成・オープンに失敗した場合は標準エラーへ切り替える
    /// （退避済みの前世代はそのまま残る）。
    private func rotate() {
        guard let path else { return }
        try? fileHandle?.close()
        fileHandle = nil
        let rotated = path + ".1"
        do {
            if FileManager.default.fileExists(atPath: rotated) {
                try operations.removeItem(rotated)
            }
            try operations.moveItem(path, rotated)
        } catch {
            rotationFailureCount += 1
            FileHandle.standardError.write(
                Data("警告: 監査ログのローテーション失敗（\(rotationFailureCount)件目）: \(error)。既存ファイルへ追記を継続します。\n".utf8))
            // 元のファイルはそのまま残っているはずなので、追記用に開き直す。
            fileHandle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path))
            _ = try? fileHandle?.seekToEnd()
            if fileHandle == nil {
                FileHandle.standardError.write(
                    Data("警告: 監査ログファイルを開き直せません: \(path)。標準エラーへ出力します。\n".utf8))
            }
            nextRotationAttempt = bytesWritten + Self.rotationRetryInterval
            return
        }
        guard operations.createFile(path) else {
            rotationFailureCount += 1
            FileHandle.standardError.write(
                Data("警告: ローテーション後の監査ログファイルを作成できません: \(path)。標準エラーへ出力します。\n".utf8))
            bytesWritten = 0
            nextRotationAttempt = maxFileSize
            return
        }
        // createFile の属性指定が効かない環境でも権限を絞る。
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        fileHandle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path))
        if fileHandle == nil {
            rotationFailureCount += 1
            FileHandle.standardError.write(
                Data("警告: 監査ログのローテーション後にファイルを開けません: \(path)。標準エラーへ出力します。\n".utf8))
        }
        bytesWritten = 0
        nextRotationAttempt = maxFileSize
    }
}
