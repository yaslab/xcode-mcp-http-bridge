import Foundation
import Synchronization
import Testing

@testable import BridgeCore

struct AuditLogTests {
    private func temporaryPath() -> String {
        NSTemporaryDirectory() + "bridge-audit-\(UUID().uuidString).log"
    }

    private func contents(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    @Test func rotationMovesToPreviousGeneration() async throws {
        let path = temporaryPath()
        defer {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".1")
        }
        let audit = AuditLog(path: path, maxFileSize: 300, operations: .init())
        for index in 0..<10 {
            await audit.log(event: "entry", fields: ["index": String(index)])
        }
        // ローテーションで前世代が残り、現行ファイルは0600。
        #expect(FileManager.default.fileExists(atPath: path + ".1"))
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let rotatedAttributes = try FileManager.default.attributesOfItem(atPath: path + ".1")
        #expect(rotatedAttributes[.posixPermissions] as? Int == 0o600)
        let all = try contents(path) + contents(path + ".1")
        #expect(all.contains("\"index\":\"9\""))
        let failures = await audit.rotationFailureCount
        #expect(failures == 0)
    }

    @Test func rotationMoveFailureKeepsExistingLog() async throws {
        let path = temporaryPath()
        defer {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".1")
        }
        struct MoveError: Error {}
        var operations = AuditLog.FileOperations()
        operations.moveItem = { _, _ in throw MoveError() }
        let audit = AuditLog(path: path, maxFileSize: 300, operations: operations)
        for index in 0..<10 {
            await audit.log(event: "entry", fields: ["index": String(index)])
        }
        // 退避に失敗しても既存ログは上書きされず、全件が元のファイルに残る。
        let all = try contents(path)
        for index in 0..<10 {
            #expect(all.contains("\"index\":\"\(index)\""), "index \(index) が失われている")
        }
        #expect(!FileManager.default.fileExists(atPath: path + ".1"))
        let failures = await audit.rotationFailureCount
        #expect(failures >= 1)
    }

    @Test func rotationCreateFailureFallsBackToStderr() async throws {
        let path = temporaryPath()
        defer {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".1")
        }
        var operations = AuditLog.FileOperations()
        // 初回作成は成功させ、ローテーション後の作成だけ失敗させる。
        let counter = Counter()
        operations.createFile = { path in
            if counter.increment() == 1 {
                return FileManager.default.createFile(
                    atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            return false
        }
        let audit = AuditLog(path: path, maxFileSize: 300, operations: operations)
        for index in 0..<10 {
            await audit.log(event: "entry", fields: ["index": String(index)])
        }
        // 退避済みの前世代は残り、現行ファイルは作られていない。
        #expect(FileManager.default.fileExists(atPath: path + ".1"))
        #expect(!FileManager.default.fileExists(atPath: path))
        let failures = await audit.rotationFailureCount
        #expect(failures >= 1)
    }

    @Test func writeFailureDoesNotAdvanceBytesWritten() async throws {
        // /dev/full は書き込みが必ず ENOSPC で失敗する。
        guard FileManager.default.fileExists(atPath: "/dev/full") else {
            try Test.cancel("/dev/full がありません")
        }
        let audit = AuditLog(path: "/dev/full", maxFileSize: 1 << 20, operations: .init())
        await audit.log(event: "entry", fields: ["index": "0"])
        let failures = await audit.writeFailureCount
        #expect(failures == 1)
        let bytes = await audit.currentBytesWritten
        #expect(bytes == 0)
    }
}

/// テスト用の単純なカウンタ。
private final class Counter: Sendable {
    private let value = Mutex(0)

    func increment() -> Int {
        value.withLock {
            $0 += 1
            return $0
        }
    }
}
