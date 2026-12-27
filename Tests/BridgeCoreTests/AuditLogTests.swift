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
        #expect(await audit.flush(timeout: .seconds(10)))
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
                JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String]
            )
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
        defer { removeTemporaryFile(path) }
        let audit = AuditLog(path: path)
        await audit.log(event: "test", fields: ["value": long])
        #expect(await audit.flush(timeout: .seconds(10)))
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let contents = try String(contentsOfFile: path, encoding: .utf8)
        #expect(contents.contains("truncated"))
    }
}

/// 出力先が詰まった場合の動作。
struct AuditWriterTests {
    @Test func blockedSinkDoesNotBlockLogging() async throws {
        let sink = BlockingSink()
        defer { sink.release() }
        let audit = AuditLog(sink: sink, capacity: .init(lines: 10, bytes: 1 << 20))
        // 書き込みが止まっていても、すべての呼び出しが戻る。
        for index in 0..<50 {
            await audit.log(event: "entry", fields: ["index": String(index)])
        }
        #expect(await audit.flush(timeout: .milliseconds(100)) == false)

        sink.release()
        #expect(await audit.flush(timeout: .seconds(10)))
        await audit.log(event: "after")
        #expect(await audit.flush(timeout: .seconds(10)))
        // 溢れるまでの分が順に残り、破棄した位置に件数が残る。
        #expect(sink.lines.count == 12)
        for index in 0..<10 {
            #expect(sink.lines[index].contains("\"index\":\"\(index)\""))
        }
        #expect(sink.lines[10].contains("\"event\":\"audit_dropped\""))
        #expect(sink.lines[10].contains("\"lines\":\"40\""))
        #expect(sink.lines[11].contains("\"event\":\"after\""))
    }

    @Test func byteCapacityIsBounded() async throws {
        let sink = BlockingSink()
        defer { sink.release() }
        let audit = AuditLog(sink: sink, capacity: .init(lines: 1000, bytes: 10_000))
        for _ in 0..<20 {
            await audit.log(event: "entry", fields: ["value": String(repeating: "x", count: 1000)])
        }
        sink.release()
        #expect(await audit.flush(timeout: .seconds(10)))
        #expect(sink.lines.filter { $0.contains("\"entry\"") }.count == 9)
        #expect(sink.lines.contains { $0.contains("audit_dropped") && $0.contains("\"lines\":\"11\"") })
    }

    @Test func lowPriorityEventsLeaveRoomForOthers() async throws {
        let sink = BlockingSink()
        defer { sink.release() }
        let audit = AuditLog(sink: sink, capacity: .init(lines: 10, bytes: 1 << 20))
        for _ in 0..<50 {
            await audit.log(event: "noise", lowPriority: true)
        }
        await audit.log(event: "tool_call")
        sink.release()
        #expect(await audit.flush(timeout: .seconds(10)))
        #expect(sink.lines.filter { $0.contains("\"noise\"") }.count == 5)
        #expect(sink.lines.last?.contains("\"tool_call\"") == true)
    }

    @Test func pendingLinesAreWrittenAfterRelease() async throws {
        // AuditLog が解放されても、溜まった行は失われない。
        let sink = BlockingSink()
        defer { sink.release() }
        do {
            let audit = AuditLog(sink: sink)
            for _ in 0..<3 { await audit.log(event: "entry") }
        }
        sink.release()
        let deadline = Date().addingTimeInterval(10)
        while sink.lines.count < 3, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sink.lines.count == 3)
    }
}

/// 解放するまで書き込みが戻らない出力先。詰まった標準エラーの再現。
final class BlockingSink: AuditSink {
    private struct State {
        var released = false
        var lines: [String] = []
    }

    private let state = Mutex(State())

    var lines: [String] { state.withLock { $0.lines } }

    func release() {
        state.withLock { $0.released = true }
    }

    func write(_ data: Data) {
        while !state.withLock({ $0.released }) {
            Thread.sleep(forTimeInterval: 0.002)
        }
        state.withLock { $0.lines.append(String(decoding: data, as: UTF8.self)) }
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
