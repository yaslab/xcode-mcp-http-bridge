import Foundation
import Synchronization
import Testing

@testable import BridgeCore

#if canImport(System)
    import System
#else
    import SystemPackage
#endif

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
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

    @Test func finishesWithinLimitWhileWriterKeepsWriting() async throws {
        let pipe = try FileDescriptor.pipe()
        // 読み取り側の複製を持ち続け、書き込み側がSIGPIPEを受けないようにする。
        let keptReadEnd = try pipe.readEnd.duplicate()
        let writeFD = pipe.writeEnd.rawValue
        try #require(fcntl(writeFD, F_SETFL, O_NONBLOCK) == 0)
        let stopped = Atomic(false)
        let started = ContinuousClock.now
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                let chunk = [UInt8](repeating: UInt8(ascii: "x"), count: 4096)
                while !stopped.load(ordering: .relaxed) {
                    // パイプが一杯のときの失敗は、次の周回で書き直すので問題ない。
                    if write(writeFD, chunk, chunk.count) < 0 { await Task.yield() }
                }
            }
            await StderrDrainer.start(fd: pipe.readEnd, audit: AuditLog(sink: DiscardSink())) { true }.value
            stopped.store(true, ordering: .relaxed)
        }
        // 途切れずに書かれている間も、上限時間（1秒）で打ち切る。
        #expect(started.duration(to: .now) < .seconds(10))
        try pipe.writeEnd.close()
        try keptReadEnd.close()
    }
}
