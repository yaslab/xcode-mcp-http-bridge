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
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".1")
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
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".1")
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

    @Test func rotationRemoveFailureKeepsExistingLog() throws {
        let path = temporaryPath()
        defer {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".1")
        }
        // 前世代が既にある状態で、その削除に失敗させる。
        try Data("previous\n".utf8).write(to: URL(fileURLWithPath: path + ".1"))
        struct RemoveError: Error {}
        let moveCounter = Counter()
        var operations = FileAuditSink.FileOperations()
        operations.removeItem = { _ in throw RemoveError() }
        operations.moveItem = { _, _ in _ = moveCounter.increment() }
        var sink = try #require(FileAuditSink(path: path, maxFileSize: 100, operations: operations))
        for index in 0..<10 {
            sink.write(line(index))
        }
        // 削除に失敗したら退避へ進まず、現行も前世代もそのまま残る。
        #expect(moveCounter.count == 0)
        let all = try contents(path)
        for index in 0..<10 {
            #expect(all.contains("\"index\":\"\(index)\""), "index \(index) が失われている")
        }
        #expect(try contents(path + ".1") == "previous\n")
        #expect(sink.rotationFailureCount == 1)
    }

    @Test func rotationCreateFailureFallsBackToStderr() throws {
        let path = temporaryPath()
        defer {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".1")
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

    @Test func appendsToExistingFileAndTightensPermissions() throws {
        let path = temporaryPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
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
