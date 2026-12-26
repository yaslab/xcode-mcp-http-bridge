import Foundation
import Synchronization
import Testing

@testable import BridgeCore

/// イベント生成（切り詰め・JSON形式・出力順序）のテスト。
/// ファイル出力とローテーションは FileAuditSinkTests で確認する。
struct AuditLogTests {
    @Test func eventGenerationFormatAndOrder() async throws {
        let box = RecordedLines()
        let audit = AuditLog(sink: RecordingSink(box: box))
        for index in 0..<3 {
            await audit.log(event: "entry", fields: ["index": String(index)])
        }
        let lines = box.lines
        #expect(lines.count == 3)
        for (index, line) in lines.enumerated() {
            #expect(line.hasSuffix("\n"))
            // sortedKeys のため event < index < ts の順に並ぶ（形式不変の確認）。
            let eventRange = try #require(line.range(of: "\"event\":\"entry\""))
            let indexRange = try #require(line.range(of: "\"index\":\"\(index)\""))
            let tsRange = try #require(line.range(of: "\"ts\":\""))
            #expect(eventRange.lowerBound < indexRange.lowerBound)
            #expect(indexRange.lowerBound < tsRange.lowerBound)
            let object = try #require(
                JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String])
            #expect(object["event"] == "entry")
            #expect(object["index"] == String(index))
            #expect(ISO8601DateFormatter().date(from: try #require(object["ts"])) != nil)
        }
    }

    @Test func auditTruncateAndPermissions() async throws {
        #expect(AuditLog.truncate("abc") == "abc")
        let long = String(repeating: "x", count: AuditLog.maxFieldLength + 10)
        #expect(AuditLog.truncate(long).contains("truncated"))
        let path = NSTemporaryDirectory() + "bridge-audit-test-\(UUID().uuidString).log"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let audit = AuditLog(path: path)
        await audit.log(event: "test", fields: ["value": long])
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let contents = try String(contentsOfFile: path, encoding: .utf8)
        #expect(contents.contains("truncated"))
    }
}

/// 記録用 sink の共有箱。sink は値型のため、記録先だけ参照型で持つ。
private final class RecordedLines: Sendable {
    private let storage = Mutex<[String]>([])

    var lines: [String] { storage.withLock { $0 } }

    func append(_ line: String) {
        storage.withLock { $0.append(line) }
    }
}

private struct RecordingSink: AuditSink {
    let box: RecordedLines

    mutating func write(_ data: Data) {
        box.append(String(decoding: data, as: UTF8.self))
    }
}
