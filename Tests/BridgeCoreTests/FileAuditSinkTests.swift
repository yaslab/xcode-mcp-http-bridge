import Foundation
import Synchronization
import Testing

@testable import BridgeCore

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

/// ファイル出力とローテーションの単体テスト。
/// イベント生成を介さず、sink へ直接行を書いて確認する。
struct FileAuditSinkTests {
    private func temporaryPath() -> String {
        NSTemporaryDirectory() + "bridge-audit-\(UUID().uuidString).log"
    }

    private func contents(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    private func line(_ index: Int) -> Data {
        Data("{\"index\":\"\(index)\"}\n".utf8)
    }

    @Test func rotationMovesToPreviousGeneration() throws {
        let path = temporaryPath()
        defer {
            removeTemporaryFile(path)
            removeTemporaryFile(path + ".1")
        }
        var sink = FileAuditSink(path: path, maxFileSize: 100, operations: .init())
        for index in 0..<10 {
            sink.write(line(index))
        }
        // ローテーションで前世代が残り、現行ファイルは0600。
        #expect(FileManager.default.fileExists(atPath: path + ".1"))
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let rotatedAttributes = try FileManager.default.attributesOfItem(atPath: path + ".1")
        #expect(rotatedAttributes[.posixPermissions] as? Int == 0o600)
        // 出力順序どおり、古い分が前世代、新しい分が現行に残る。
        #expect(try contents(path + ".1").contains("\"index\":\"0\""))
        #expect(try contents(path).contains("\"index\":\"9\""))
        #expect(try !contents(path).contains("\"index\":\"0\""))
        #expect(sink.rotationFailureCount == 0)
    }

    @Test func rotationMoveFailureKeepsExistingLog() throws {
        let path = temporaryPath()
        defer {
            removeTemporaryFile(path)
            removeTemporaryFile(path + ".1")
        }
        struct MoveError: Error {}
        var operations = FileAuditSink.FileOperations()
        operations.moveItem = { _, _ in throw MoveError() }
        var sink = FileAuditSink(path: path, maxFileSize: 100, operations: operations)
        for index in 0..<10 {
            sink.write(line(index))
        }
        // 退避に失敗しても既存ログは上書きされず、全件が元のファイルに残る。
        let all = try contents(path)
        for index in 0..<10 {
            #expect(all.contains("\"index\":\"\(index)\""), "index \(index) が失われている")
        }
        #expect(!FileManager.default.fileExists(atPath: path + ".1"))
        // 再試行間隔（1MB）内では失敗のたびに試行し直さない。
        #expect(sink.rotationFailureCount == 1)
    }

    @Test func rotationMoveFailureKeepsPreviousGeneration() throws {
        let path = temporaryPath()
        defer {
            removeTemporaryFile(path)
            removeTemporaryFile(path + ".1")
        }
        // 前世代が既にある状態で、退避（アトミック置換）に失敗させる。
        try Data("previous\n".utf8).write(to: URL(fileURLWithPath: path + ".1"))
        struct MoveError: Error {}
        var operations = FileAuditSink.FileOperations()
        operations.moveItem = { _, _ in throw MoveError() }
        var sink = FileAuditSink(path: path, maxFileSize: 100, operations: operations)
        for index in 0..<10 {
            sink.write(line(index))
        }
        // 退避に失敗しても前世代は消えず、現行へ全件追記が継続する。
        let all = try contents(path)
        for index in 0..<10 {
            #expect(all.contains("\"index\":\"\(index)\""), "index \(index) が失われている")
        }
        #expect(try contents(path + ".1") == "previous\n")
        #expect(sink.rotationFailureCount == 1)
    }

    @Test func rotationReplacesExistingPreviousGeneration() throws {
        let path = temporaryPath()
        defer {
            removeTemporaryFile(path)
            removeTemporaryFile(path + ".1")
        }
        // 前世代が既にある状態で正常にローテーションさせる。
        try Data("stale\n".utf8).write(to: URL(fileURLWithPath: path + ".1"))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path + ".1")
        var sink = FileAuditSink(path: path, maxFileSize: 100, operations: .init())
        for index in 0..<10 {
            sink.write(line(index))
        }
        // 前世代は今回の現行分で置き換わり、古い前世代は残らない。
        let rotated = try contents(path + ".1")
        #expect(rotated.contains("\"index\":\"0\""))
        #expect(!rotated.contains("stale"))
        #expect(try contents(path).contains("\"index\":\"9\""))
        let rotatedAttributes = try FileManager.default.attributesOfItem(atPath: path + ".1")
        #expect(rotatedAttributes[.posixPermissions] as? Int == 0o600)
        #expect(sink.rotationFailureCount == 0)
    }

    @Test func rotationRetryAfterFailureSucceeds() throws {
        let path = temporaryPath()
        defer {
            removeTemporaryFile(path)
            removeTemporaryFile(path + ".1")
        }
        try Data("previous\n".utf8).write(to: URL(fileURLWithPath: path + ".1"))
        struct MoveError: Error {}
        let moveCounter = Counter()
        let realMoveItem = FileAuditSink.FileOperations().moveItem
        var operations = FileAuditSink.FileOperations()
        operations.moveItem = { source, destination in
            // 最初のローテーションだけ失敗させ、再試行では実物の置換を使う。
            if moveCounter.increment() == 1 {
                throw MoveError()
            }
            try realMoveItem(source, destination)
        }
        var sink = FileAuditSink(path: path, maxFileSize: 100, operations: operations)
        for index in 0..<10 {
            sink.write(line(index))
        }
        // 失敗時点では前世代が保持され、現行へ追記が継続している。
        #expect(try contents(path + ".1") == "previous\n")
        #expect(sink.rotationFailureCount == 1)
        // 再試行間隔（1MB）を超える追記でローテーションを再試行させる。
        let filler = Data(repeating: UInt8(ascii: "x"), count: (1 << 20) + 1)
        sink.write(filler)
        // 再試行が成功し、前世代は失敗前までの現行分で置き換わる。
        #expect(moveCounter.count == 2)
        let rotated = try contents(path + ".1")
        #expect(rotated.contains("\"index\":\"0\""))
        #expect(rotated.contains("\"index\":\"9\""))
        #expect(!rotated.contains("previous"))
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect(attributes[.size] as? Int == filler.count)
        #expect(sink.rotationFailureCount == 1)
    }

    @Test func rotationCreateFailureFallsBackToStderr() throws {
        let path = temporaryPath()
        defer {
            removeTemporaryFile(path)
            removeTemporaryFile(path + ".1")
        }
        var operations = FileAuditSink.FileOperations()
        let realOpenFile = operations.openFile
        // 初回は成功させ、ローテーション後に開く処理だけ失敗させる。
        let counter = Counter()
        operations.openFile = { path in
            guard counter.increment() == 1 else { throw InjectedError() }
            return try realOpenFile(path)
        }
        var sink = FileAuditSink(path: path, maxFileSize: 100, operations: operations)
        for index in 0..<10 {
            sink.write(line(index))
        }
        // 退避済みの前世代は残り、現行ファイルは作られていない。
        #expect(FileManager.default.fileExists(atPath: path + ".1"))
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(sink.rotationFailureCount == 1)
    }

    @Test func reopensFileAfterRotationFailure() throws {
        let path = temporaryPath()
        defer {
            removeTemporaryFile(path)
            removeTemporaryFile(path + ".1")
        }
        let clock = ManualClock()
        let counter = Counter()
        let realOpenFile = FileAuditSink.FileOperations().openFile
        var operations = FileAuditSink.FileOperations()
        operations.now = { clock.now() }
        // 2回目（ローテーション直後）と3回目（最初の開き直し）だけ失敗させる。
        operations.openFile = { path in
            let count = counter.increment()
            if count == 2 || count == 3 { throw InjectedError() }
            return try realOpenFile(path)
        }
        var sink = FileAuditSink(path: path, maxFileSize: 100, operations: operations)
        for index in 0..<10 {
            sink.write(line(index))
        }
        #expect(!FileManager.default.fileExists(atPath: path))
        // 間隔が過ぎるまでは、書き込みのたびに試さない。
        #expect(counter.count == 2)

        clock.advance(seconds: 31)
        sink.write(line(10))
        sink.write(line(11))
        #expect(counter.count == 3)
        #expect(!FileManager.default.fileExists(atPath: path))

        clock.advance(seconds: 31)
        sink.write(line(12))
        sink.write(line(13))
        #expect(try contents(path) == String(decoding: line(12) + line(13), as: UTF8.self))
        #expect(sink.currentBytesWritten == line(12).count + line(13).count)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(try contents(path + ".1").contains("\"index\":\"0\""))
    }

    @Test func appendsToExistingFileAndTightensPermissions() throws {
        let path = temporaryPath()
        defer { removeTemporaryFile(path) }
        try Data("existing\n".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        var sink = FileAuditSink(path: path, maxFileSize: 1 << 20, operations: .init())
        sink.write(line(0))
        // 既存内容を消さず追記し、権限は0600へ絞る。
        #expect(try contents(path) == "existing\n{\"index\":\"0\"}\n")
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(sink.currentBytesWritten == "existing\n".utf8.count + line(0).count)
    }

    @Test func recoversFromStartupOpenFailure() throws {
        let path = temporaryPath()
        defer { removeTemporaryFile(path) }
        let clock = ManualClock()
        let counter = Counter()
        var operations = FileAuditSink.FileOperations()
        let realOpenFile = operations.openFile
        operations.now = { clock.now() }
        operations.openFile = { path in
            if counter.increment() == 1 { throw InjectedError() }
            return try realOpenFile(path)
        }
        var sink = FileAuditSink(path: path, maxFileSize: 1 << 20, operations: operations)
        sink.write(line(0))
        #expect(!FileManager.default.fileExists(atPath: path))
        clock.advance(seconds: 31)
        sink.write(line(1))
        #expect(try contents(path) == String(decoding: line(1), as: UTF8.self))
    }

    @Test func reopenAppendsToExistingFile() throws {
        let path = temporaryPath()
        defer { removeTemporaryFile(path) }
        let clock = ManualClock()
        let counter = Counter()
        var operations = FileAuditSink.FileOperations()
        let realOpenFile = operations.openFile
        operations.now = { clock.now() }
        operations.openFile = { path in
            if counter.increment() == 1 { throw InjectedError() }
            return try realOpenFile(path)
        }
        var sink = FileAuditSink(path: path, maxFileSize: 1 << 20, operations: operations)
        // 開き直すまでの間に、内容のある緩い権限のファイルができていた場合。
        try Data("existing\n".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: path)
        clock.advance(seconds: 31)
        sink.write(line(0))
        #expect(try contents(path) == "existing\n" + String(decoding: line(0), as: UTF8.self))
        #expect(sink.currentBytesWritten == "existing\n".utf8.count + line(0).count)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
    }

    enum UnsafeOpen: CaseIterable {
        case permission, seek
    }

    /// 権限を確保できない、または末尾へ移れないファイルには、起動時・
    /// ローテーション時・開き直し時のいずれでも書かない。
    @Test(arguments: UnsafeOpen.allCases)
    func neverWritesToUnsafeFile(failure: UnsafeOpen) throws {
        let path = temporaryPath()
        defer {
            removeTemporaryFile(path)
            removeTemporaryFile(path + ".1")
        }
        let clock = ManualClock()
        let failing = Mutex(true)
        var operations = FileAuditSink.FileOperations()
        operations.now = { clock.now() }
        let (realSecureFile, realSeekToEnd) = (operations.secureFile, operations.seekToEnd)
        operations.secureFile = { handle in
            if failure == .permission, failing.withLock({ $0 }) { throw InjectedError() }
            try realSecureFile(handle)
        }
        operations.seekToEnd = { handle in
            if failure == .seek, failing.withLock({ $0 }) { throw InjectedError() }
            return try realSeekToEnd(handle)
        }
        try Data("existing\n".utf8).write(to: URL(fileURLWithPath: path))

        // 起動時と、間隔を空けた開き直し。
        var sink = FileAuditSink(path: path, maxFileSize: 100, operations: operations)
        sink.write(line(0))
        clock.advance(seconds: 31)
        sink.write(line(1))
        #expect(try contents(path) == "existing\n")

        // 確保できるようになれば再開する。
        failing.withLock { $0 = false }
        clock.advance(seconds: 31)
        sink.write(line(2))
        #expect(try contents(path) == "existing\n" + String(decoding: line(2), as: UTF8.self))

        // ローテーションで作った新しいファイル。
        failing.withLock { $0 = true }
        for index in 3..<12 {
            sink.write(line(index))
        }
        #expect(sink.rotationFailureCount == 1)
        #expect(FileManager.default.fileExists(atPath: path + ".1"))
        #expect(try contents(path).isEmpty)
    }

    @Test func rejectsFileOwnedByAnotherUser() throws {
        // root なら所有者の確認を通るため、一般ユーザーのときだけ確認できる。
        guard geteuid() != 0 else { try Test.cancel("root では確認できません") }
        // root が所有し、誰でも読めるファイル。書き込みはしない。
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/etc/hosts"))
        #expect(throws: FileAuditSink.InsecureFileError.self) {
            try FileAuditSink.FileOperations().secureFile(handle)
        }
    }

    @Test func reopensAfterWriteFailure() throws {
        let path = temporaryPath()
        defer { removeTemporaryFile(path) }
        let clock = ManualClock()
        let counter = Counter()
        var operations = FileAuditSink.FileOperations()
        operations.now = { clock.now() }
        let realWrite = operations.write
        operations.write = { handle, data in
            // 2回目は、途中まで書いたところで失敗する。
            if counter.increment() == 2 {
                try realWrite(handle, data.prefix(3))
                throw InjectedError()
            }
            try realWrite(handle, data)
        }
        var sink = FileAuditSink(path: path, maxFileSize: 1 << 20, operations: operations)
        sink.write(line(0))
        sink.write(line(1))
        #expect(sink.writeFailureCount == 1)
        // 書けたと確認できていない分は数えない。
        #expect(sink.currentBytesWritten == line(0).count)
        // 間隔が過ぎるまではファイルに触れない。
        sink.write(line(2))
        #expect(counter.count == 2)

        clock.advance(seconds: 31)
        sink.write(line(3))
        sink.write(line(4))
        // 途中で切れた行と、再開後の行がつながらない。
        let expected = line(0) + line(1).prefix(3) + Data("\n".utf8) + line(3) + line(4)
        #expect(try contents(path) == String(decoding: expected, as: UTF8.self))
        #expect(sink.currentBytesWritten == expected.count)
    }
}

private struct InjectedError: Error {}

/// テスト用の単純なカウンタ。
private final class Counter: Sendable {
    private let value = Mutex(0)

    var count: Int { value.withLock { $0 } }

    func increment() -> Int {
        value.withLock {
            $0 += 1
            return $0
        }
    }
}
