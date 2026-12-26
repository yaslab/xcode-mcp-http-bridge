import Foundation

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

/// 監査ログのファイル出力。権限0600で追記し、サイズが上限を
/// 超えたら `<path>.1` へ1世代だけローテーションする。
///
/// ローテーションや書き込みに失敗しても既存ログを失わないよう、
/// 各ファイル操作の成功を確認してから次へ進み、失敗は標準エラーへ
/// 通知して件数を数える。`AuditLog` actor からのみ呼ばれる前提で、
/// 自前の排他は持たない。
struct FileAuditSink: AuditSink {
    /// ローテーションするサイズ（バイト）。
    static let defaultMaxFileSize = 10 << 20
    /// ローテーション失敗後、再試行までに追記を許すバイト数。
    /// 失敗のたびに毎回試行して標準エラーを埋めるのを防ぐ。
    static let rotationRetryInterval = 1 << 20
    /// ファイルを開けず標準エラーへ切り替えた後、開き直しを試す間隔。
    static let reopenRetryInterval: Duration = .seconds(30)

    /// ローテーションで使うファイル操作。テストで失敗を注入できるよう分離する。
    struct FileOperations: Sendable {
        /// 現行ファイルを前世代へ移す。`FileManager.moveItem` は退避先が
        /// 存在すると失敗するため、先に退避先を削除すると移動失敗で
        /// 前世代が失われる。`rename(2)` は既存の退避先をアトミックに
        /// 置き換え、失敗時は現行・前世代ともそのまま残る。
        /// 両パスは同一ディレクトリ内なので rename で足りる。
        var moveItem: @Sendable (String, String) throws -> Void = { source, destination in
            if rename(source, destination) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        var createFile: @Sendable (String) -> Bool = {
            FileManager.default.createFile(atPath: $0, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        /// 開き直しの間隔判定に使う単調時計。
        var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    }

    private let path: String
    private let maxFileSize: Int
    private let operations: FileOperations
    private var fileHandle: FileHandle?
    private var bytesWritten: Int
    /// 次にローテーションを試行する bytesWritten の閾値。
    private var nextRotationAttempt: Int
    /// `fileHandle` が nil のとき、次に開き直しを試す時刻。
    private var nextReopenAttempt: ContinuousClock.Instant?

    private(set) var writeFailureCount = 0
    private(set) var rotationFailureCount = 0
    var currentBytesWritten: Int { bytesWritten }

    /// ファイルを作成（既存なら権限を絞って追記位置へ）して開く。
    /// 開けなければ nil を返し、代替出力先の判断は呼び出し側に委ねる。
    init?(path: String, maxFileSize: Int, operations: FileOperations) {
        self.path = path
        self.maxFileSize = maxFileSize
        self.operations = operations
        var size = 0
        let url = URL(fileURLWithPath: path)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            // 後段の作成・オープンも失敗して nil になるが、原因を残す。
            FileHandle.standardError.write(
                Data("警告: 監査ログのディレクトリを作成できません: \(url.deletingLastPathComponent().path): \(error)\n".utf8))
        }
        if !FileManager.default.fileExists(atPath: path) {
            _ = operations.createFile(path)
        } else {
            // 既存ファイルも権限を絞る（引数＝ソースコードが残るため）。
            do {
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: path)
            } catch {
                FileHandle.standardError.write(
                    Data("警告: 監査ログファイルの権限を0600にできません: \(path): \(error)\n".utf8))
            }
            do {
                size = try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int ?? 0
            } catch {
                // サイズ不明のまま0として始めるとローテーション判定がずれるため記録する。
                FileHandle.standardError.write(
                    Data("警告: 監査ログファイルのサイズを取得できません: \(path): \(error)\n".utf8))
            }
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: url)
            // 追記位置へ移れないまま書くと既存ログを上書きするため、失敗したら開けない扱いにする。
            try handle.seekToEnd()
        } catch {
            return nil
        }
        fileHandle = handle
        bytesWritten = size
        nextRotationAttempt = maxFileSize
    }

    mutating func write(_ data: Data) {
        if fileHandle == nil {
            reopenIfDue()
        }
        if fileHandle != nil, bytesWritten + data.count > nextRotationAttempt {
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

    /// 標準エラーへ切り替えた後、一定間隔でファイルを開き直す。
    /// 一時的な fd 不足や容量不足の後も、以後の監査がファイルに残るようにする。
    private mutating func reopenIfDue() {
        let now = operations.now()
        if let nextReopenAttempt, now < nextReopenAttempt { return }
        nextReopenAttempt = now.advanced(by: Self.reopenRetryInterval)
        if !FileManager.default.fileExists(atPath: path), !operations.createFile(path) {
            return
        }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        } catch {
            FileHandle.standardError.write(
                Data("警告: 監査ログファイルの権限を0600にできません: \(path): \(error)\n".utf8))
        }
        do {
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            bytesWritten = Int(try handle.seekToEnd())
            fileHandle = handle
        } catch {
            FileHandle.standardError.write(
                Data("警告: 監査ログファイルを開き直せません: \(path): \(error)\n".utf8))
            return
        }
        nextRotationAttempt = maxFileSize
        nextReopenAttempt = nil
        FileHandle.standardError.write(
            Data("監査ログのファイル出力を再開しました: \(path)\n".utf8))
    }

    /// 現在のファイルを `<path>.1` へ移し、新しいファイルを作る（1世代のみ）。
    ///
    /// 退避はアトミック置換なので、前世代があっても置き換わり、
    /// 失敗した場合は現行・前世代とも失われず、追記を継続する。
    /// 新規ファイルの作成・オープンに失敗した場合は標準エラーへ切り替え、
    /// 一定間隔で開き直す（退避済みの前世代はそのまま残る）。
    private mutating func rotate() {
        defer {
            if fileHandle == nil {
                nextReopenAttempt = operations.now().advanced(by: Self.reopenRetryInterval)
            }
        }
        do {
            try fileHandle?.close()
        } catch {
            // 閉じ損ねても退避と追記継続は試みるが、失敗は記録する。
            FileHandle.standardError.write(
                Data("警告: 監査ログファイルを閉じられません: \(path): \(error)\n".utf8))
        }
        fileHandle = nil
        let rotated = path + ".1"
        do {
            try operations.moveItem(path, rotated)
        } catch {
            rotationFailureCount += 1
            FileHandle.standardError.write(
                Data("警告: 監査ログのローテーション失敗（\(rotationFailureCount)件目）: \(error)。既存ファイルへ追記を継続します。\n".utf8))
            // 元のファイルはそのまま残っているはずなので、追記用に開き直す。
            // 追記位置へ移れないまま書くと既存ログを上書きするため、その場合は開けない扱いにする。
            do {
                let reopened = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
                try reopened.seekToEnd()
                fileHandle = reopened
            } catch {
                fileHandle = nil
            }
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
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        } catch {
            FileHandle.standardError.write(
                Data("警告: 監査ログファイルの権限を0600にできません: \(path): \(error)\n".utf8))
        }
        do {
            fileHandle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        } catch {
            fileHandle = nil
        }
        if fileHandle == nil {
            rotationFailureCount += 1
            FileHandle.standardError.write(
                Data("警告: 監査ログのローテーション後にファイルを開けません: \(path)。標準エラーへ出力します。\n".utf8))
        }
        bytesWritten = 0
        nextRotationAttempt = maxFileSize
    }
}
