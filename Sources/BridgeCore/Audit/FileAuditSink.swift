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
/// 通知して件数を数える。ファイルを安全に開けない間は標準エラーへ
/// 代替出力し、一定間隔で開き直す（起動時の失敗も同じ扱いにする）。
/// `AuditWriter` のスレッドからのみ呼ばれる前提で、自前の排他は持たない。
struct FileAuditSink: AuditSink {
    /// ローテーションするサイズ（バイト）。
    static let defaultMaxFileSize = 10 << 20
    /// ローテーション失敗後、再試行までに追記を許すバイト数。
    /// 失敗のたびに毎回試行して標準エラーを埋めるのを防ぐ。
    static let rotationRetryInterval = 1 << 20
    /// ファイルを開けず標準エラーへ切り替えた後、開き直しを試す間隔。
    static let reopenRetryInterval: Duration = .seconds(30)

    /// 本人だけが読み書きできるファイルにできなかったときのエラー。
    struct InsecureFileError: Error, CustomStringConvertible {
        let owner: uid_t
        let mode: mode_t
        var description: String {
            "所有者または権限が安全ではありません（uid \(owner)、権限 \(String(mode, radix: 8))）"
        }
    }

    /// ファイル操作。テストで失敗を注入できるよう分離する。
    struct FileOperations: Sendable {
        /// 現行ファイルを前世代へ移す。`FileManager.moveItem` は退避先が
        /// 存在すると失敗するため、先に退避先を削除すると移動失敗で
        /// 前世代が失われる。`rename(2)` は既存の退避先をアトミックに
        /// 置き換え、失敗時は現行・前世代ともそのまま残る。
        /// 両パスは同一ディレクトリ内なので rename で足りる。
        var moveItem: @Sendable (String, String) throws -> Void = { source, destination in
            if rename(source, destination) != 0 { throw FileAuditSink.lastError() }
        }
        /// 追記用に開く。なければ0600で作る。
        var openFile: @Sendable (String) throws -> FileHandle = { path in
            let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw FileAuditSink.lastError() }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        /// 開いたファイルを本人専用（0600）にし、そうなったことを確かめる。
        /// パスではなく fd に対して行い、確認後の差し替えを防ぐ。
        var secureFile: @Sendable (FileHandle) throws -> Void = { handle in
            let fd = handle.fileDescriptor
            var status = stat()
            guard fstat(fd, &status) == 0 else { throw FileAuditSink.lastError() }
            // /dev/null などのデバイスには内容が残らず、権限も変えられない。
            if status.st_mode & S_IFMT == S_IFCHR { return }
            // 他人が所有するファイルは、権限を絞っても所有者が読める。
            guard status.st_uid == geteuid() else {
                throw InsecureFileError(owner: status.st_uid, mode: status.st_mode & 0o7777)
            }
            guard fchmod(fd, 0o600) == 0, fstat(fd, &status) == 0 else { throw FileAuditSink.lastError() }
            guard status.st_mode & 0o7777 == 0o600 else {
                throw InsecureFileError(owner: status.st_uid, mode: status.st_mode & 0o7777)
            }
        }
        /// 末尾へ移り、現在のサイズを返す。
        var seekToEnd: @Sendable (FileHandle) throws -> UInt64 = { try $0.seekToEnd() }
        var write: @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
        /// 開き直しの間隔判定に使う単調時計。
        var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    }

    private let path: String
    private let maxFileSize: Int
    private let operations: FileOperations
    private var fileHandle: FileHandle?
    private var bytesWritten = 0
    /// 次にローテーションを試行する bytesWritten の閾値。
    private var nextRotationAttempt: Int
    /// `fileHandle` が nil のとき、次に開き直しを試す時刻。
    private var nextReopenAttempt: ContinuousClock.Instant?
    /// 書き込み失敗で行の途中までしか書けていない場合、開き直した後の
    /// 最初の行がつながらないよう、先に改行を書く。
    private var needsLineBreak = false

    private(set) var writeFailureCount = 0
    private(set) var rotationFailureCount = 0
    var currentBytesWritten: Int { bytesWritten }

    /// ファイルを開く。開けない場合も、標準エラーへ代替出力しながら
    /// 一定間隔で開き直す。
    init(path: String, maxFileSize: Int, operations: FileOperations) {
        self.path = path
        self.maxFileSize = maxFileSize
        self.operations = operations
        nextRotationAttempt = maxFileSize
        do {
            try openCurrentFile()
        } catch {
            // 黙って標準エラーへ切り替えると監査が欠けたことに気付けない。
            Self.warn("警告: 監査ログファイルを開けません: \(path): \(error)。標準エラーへ出力します。")
            scheduleReopen()
        }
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
        let output = needsLineBreak ? Data("\n".utf8) + data : data
        do {
            try operations.write(handle, output)
            // 実際に書けた分だけ数える。失敗時に増やすと実サイズとずれる。
            bytesWritten += output.count
            needsLineBreak = false
        } catch {
            writeFailureCount += 1
            Self.warn("警告: 監査ログ書き込み失敗（\(writeFailureCount)件目）: \(error)。標準エラーへ出力します。")
            FileHandle.standardError.write(data)
            // 同じハンドルでは回復しない障害もあるため、閉じて後で開き直す。
            closeCurrentFile()
            scheduleReopen()
        }
    }

    /// 標準エラーへ切り替えた後、一定間隔でファイルを開き直す。
    /// 一時的な fd 不足や容量不足の後も、以後の監査がファイルに残るようにする。
    private mutating func reopenIfDue() {
        if let nextReopenAttempt, operations.now() < nextReopenAttempt { return }
        let previousSize = bytesWritten
        let afterWriteFailure = writeFailureCount > 0
        do {
            try openCurrentFile()
        } catch {
            Self.warn("警告: 監査ログファイルを開き直せません: \(path): \(error)")
            scheduleReopen()
            return
        }
        // 失敗した書き込みが途中まで残っていれば、サイズが増えている。
        if afterWriteFailure, bytesWritten > previousSize {
            needsLineBreak = true
        }
        Self.warn("監査ログのファイル出力を再開しました: \(path)")
    }

    private mutating func scheduleReopen() {
        nextReopenAttempt = operations.now().advanced(by: Self.reopenRetryInterval)
    }

    /// 現行ファイルを開いて追記位置へ移る。本人専用にできない、または
    /// 末尾へ移れない場合は、書かずに閉じてエラーを投げる。
    private mutating func openCurrentFile() throws {
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true
        )
        // 以降で投げた場合、ハンドルは解放時に閉じられる。
        let handle = try operations.openFile(path)
        try operations.secureFile(handle)
        bytesWritten = Int(try operations.seekToEnd(handle))
        fileHandle = handle
        nextRotationAttempt = maxFileSize
        nextReopenAttempt = nil
    }

    private mutating func closeCurrentFile() {
        do {
            try fileHandle?.close()
        } catch {
            // 閉じ損ねても以降の処理は続けられるが、失敗は記録する。
            Self.warn("警告: 監査ログファイルを閉じられません: \(path): \(error)")
        }
        fileHandle = nil
    }

    /// 現在のファイルを `<path>.1` へ移し、新しいファイルを作る（1世代のみ）。
    ///
    /// 退避はアトミック置換なので、前世代があっても置き換わり、
    /// 失敗した場合は現行・前世代とも失われず、追記を継続する。
    /// 新規ファイルを安全に開けない場合は標準エラーへ切り替え、
    /// 一定間隔で開き直す（退避済みの前世代はそのまま残る）。
    private mutating func rotate() {
        closeCurrentFile()
        var moved = true
        do {
            try operations.moveItem(path, path + ".1")
        } catch {
            moved = false
            rotationFailureCount += 1
            Self.warn("警告: 監査ログのローテーション失敗（\(rotationFailureCount)件目）: \(error)。既存ファイルへ追記を継続します。")
        }
        do {
            try openCurrentFile()
        } catch {
            if moved {
                rotationFailureCount += 1
                bytesWritten = 0
            }
            Self.warn("警告: ローテーション後の監査ログファイルを開けません: \(path): \(error)。標準エラーへ出力します。")
            scheduleReopen()
            return
        }
        if !moved {
            nextRotationAttempt = bytesWritten + Self.rotationRetryInterval
        }
    }

    private static func warn(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    private static func lastError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
