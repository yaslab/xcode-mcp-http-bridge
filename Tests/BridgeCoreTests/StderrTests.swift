import Foundation
import Synchronization
import Testing

@testable import BridgeCore

#if canImport(System)
    import System
#else
    import SystemPackage
#endif

struct StderrBufferTests {
    @Test func shortLinesAndFlush() {
        let buffer = StderrBuffer()
        let result = buffer.append(Data("a\nb\npartial".utf8))
        #expect(result.lines == ["a", "b"])
        #expect(result.droppedBytes == 0)
        #expect(buffer.flush() == "partial")
        #expect(buffer.flush() == nil)
    }

    @Test func noNewlineOutputIsBounded() {
        let buffer = StderrBuffer(maxLineBytes: 1024)
        // 改行なしで上限の10倍流しても、保持量は上限までで超過分は破棄される。
        let result = buffer.append(Data(repeating: 0x78, count: 10_240))
        #expect(result.lines.isEmpty)
        #expect(result.droppedBytes == 10_240 - 1024)
        let lineResult = buffer.append(Data("\n".utf8))
        #expect(lineResult.lines.count == 1)
        let line = lineResult.lines[0]
        #expect(line.hasPrefix(String(repeating: "x", count: 1024)))
        #expect(line.contains("truncated \(10_240 - 1024) bytes"))
        #expect(buffer.flush() == nil)
    }

    @Test func longLineInOneChunkIsTruncated() {
        let buffer = StderrBuffer(maxLineBytes: 100)
        var chunk = Data(repeating: 0x79, count: 500)
        chunk.append(Data("\nnext\n".utf8))
        let result = buffer.append(chunk)
        #expect(result.droppedBytes == 400)
        #expect(result.lines.count == 2)
        #expect(result.lines[0].contains("truncated 400 bytes"))
        #expect(result.lines[1] == "next")
    }

    @Test func manyShortLines() {
        let buffer = StderrBuffer()
        var text = ""
        for index in 0..<5000 {
            text += "line \(index)\n"
        }
        let result = buffer.append(Data(text.utf8))
        #expect(result.lines.count == 5000)
        #expect(result.droppedBytes == 0)
    }
}

struct StderrLogForwarderTests {
    @Test func queueOverflowDropsAndReports() async throws {
        let path = NSTemporaryDirectory() + "bridge-stderr-\(UUID().uuidString).log"
        defer { removeTemporaryFile(path) }
        let audit = AuditLog(path: path)
        let forwarder = StderrLogForwarder(audit: audit, capacity: 4)
        for index in 0..<200 {
            forwarder.yield("line \(index)")
        }
        forwarder.addDroppedBytes(1234)
        forwarder.finish()
        // 破棄件数が監査ログへ記録されるまで待つ。
        let deadline = Date().addingTimeInterval(5)
        var contents = ""
        while Date() < deadline {
            // ファイルがまだ無い間は空として再試行し、期限切れは後段の #expect で検出するため無視してよい。
            contents = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            if contents.contains("upstream_stderr_dropped") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(contents.contains("upstream_stderr_dropped"), "\(contents)")
        #expect(contents.contains("\"bytes\":\"1234\""), "\(contents)")
    }
}

/// 子プロセスの終了後も、孫プロセスなどがstderrを開いたままの場合。
struct StderrDrainerTests {
    private struct DiscardSink: AuditSink {
        func write(_ data: Data) {}
    }

    @Test func finishesWithoutEOFWhenWriterStaysOpen() async throws {
        let pipe = try FileDescriptor.pipe()
        try pipe.writeEnd.writeAll("last line\n".utf8)
        let sink = BlockingSink()
        sink.release()
        let audit = AuditLog(sink: sink)
        let started = ContinuousClock.now
        await StderrDrainer.start(fd: pipe.readEnd, audit: audit) { true }.value
        // 読むものがなくなれば、上限時間を待たずに終わる。
        #expect(started.duration(to: .now) < .seconds(5))
        #expect(await audit.flush(timeout: .seconds(10)))
        #expect(sink.lines.contains { $0.contains("last line") })
        try pipe.writeEnd.close()
    }

    @Test func finishesAtLimitWhileDataKeepsComing() async throws {
        let pipe = try FileDescriptor.pipe()
        let writeEnd = pipe.writeEnd
        let start = ContinuousClock.now
        let calls = Mutex(0)
        // 時計を読むたびに100ミリ秒進め、同時に1行書き足す。読み取りの直前に
        // 必ずデータがあるため、終わる理由は上限時間（1秒）だけになる。
        // 上限が効かない場合も止まるよう、書き足す回数は制限する。
        let task = StderrDrainer.start(
            fd: pipe.readEnd, audit: AuditLog(sink: DiscardSink()),
            now: {
                let count = calls.withLock { calls in
                    defer { calls += 1 }
                    return calls
                }
                if count < 100 {
                    do {
                        try writeEnd.writeAll("line\n".utf8)
                    } catch {
                        Issue.record("パイプへ書けません: \(error)")
                    }
                }
                return start.advanced(by: .milliseconds(100 * count))
            },
            isProcessFinished: { true }
        )
        await task.value
        // 0〜900ミリ秒の10回は読み、1秒に達した11回目で打ち切る。
        #expect(calls.withLock { $0 } == 11)
        try writeEnd.close()
    }
}
