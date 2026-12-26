import Foundation
import Synchronization
import Testing

@testable import BridgeCore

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
        var sink = try #require(FileAuditSink(path: path, maxFileSize: 100, operations: .init()))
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
        var sink = try #require(FileAuditSink(path: path, maxFileSize: 100, operations: operations))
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
        var sink = try #require(FileAuditSink(path: path, maxFileSize: 100, operations: operations))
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
        var sink = try #require(FileAuditSink(path: path, maxFileSize: 100, operations: .init()))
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
        var sink = try #require(FileAuditSink(path: path, maxFileSize: 100, operations: operations))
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
        // 初回作成は成功させ、ローテーション後の作成だけ失敗させる。
        let counter = Counter()
        operations.createFile = { path in
            if counter.increment() == 1 {
                return FileManager.default.createFile(
                    atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            return false
        }
        var sink = try #require(FileAuditSink(path: path, maxFileSize: 100, operations: operations))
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
        let realCreateFile = FileAuditSink.FileOperations().createFile
        var operations = FileAuditSink.FileOperations()
        operations.now = { clock.now() }
        // 2回目（ローテーション直後）と3回目（最初の開き直し）の作成だけ失敗させる。
        operations.createFile = { path in
            let count = counter.increment()
            return count == 2 || count == 3 ? false : realCreateFile(path)
        }
        var sink = try #require(FileAuditSink(path: path, maxFileSize: 100, operations: operations))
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
        var sink = try #require(FileAuditSink(path: path, maxFileSize: 1 << 20, operations: .init()))
        sink.write(line(0))
        // 既存内容を消さず追記し、権限は0600へ絞る。
        #expect(try contents(path) == "existing\n{\"index\":\"0\"}\n")
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(sink.currentBytesWritten == "existing\n".utf8.count + line(0).count)
    }

    @Test func writeFailureDoesNotAdvanceBytesWritten() throws {
        // /dev/full は書き込みが必ず ENOSPC で失敗する。
        guard FileManager.default.fileExists(atPath: "/dev/full") else {
            try Test.cancel("/dev/full がありません")
        }
        var sink = try #require(FileAuditSink(path: "/dev/full", maxFileSize: 1 << 20, operations: .init()))
        sink.write(line(0))
        #expect(sink.writeFailureCount == 1)
        #expect(sink.currentBytesWritten == 0)
    }
}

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
