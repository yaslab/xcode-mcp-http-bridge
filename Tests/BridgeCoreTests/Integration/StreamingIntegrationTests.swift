import Foundation
import MCP
import Testing

@testable import BridgeCore

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

extension BridgeIntegrationTests {
    /// Progress通知とSSEストリーム転送。
    @Suite
    struct Streaming: IntegrationTestSupport {
        @Test func progressNotificationsRelayed() async throws {
            let router = try makeRouter()
            try await withStartedRouter(router) {
                let sessionID = try await openSession(router)
                let response = await post(
                    router,
                    body:
                        #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"progress_tool","arguments":{},"_meta":{"progressToken":"client-token"}}}"#,
                    sessionID: sessionID
                )
                #expect(response.statusCode == 200)
                var messages: [String] = []
                if case .stream(let events) = response.body {
                    var buffer = ""
                    for try await chunk in events {
                        buffer += String(decoding: chunk, as: UTF8.self)
                        for line in buffer.split(separator: "\n") where line.hasPrefix("data:") {
                            let message = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                            if !messages.contains(message) { messages.append(message) }
                        }
                        if messages.contains(where: { $0.contains("progress done") }) { break }
                    }
                }
                let joined = messages.joined(separator: "\n")
                #expect(joined.contains("notifications/progress"), "\(joined)")
                #expect(joined.contains("client-token"), "\(joined)")
                #expect(!joined.contains("bridge-"), "\(joined)")
                #expect(joined.contains("halfway"), "\(joined)")
            }
        }
        @Test func streamForwardBufferOverflowTerminatesWithError() async throws {
            let (source, sourceContinuation) =
                AsyncThrowingStream<Data, Swift.Error>.makeStream()
            for _ in 0..<10 {
                sourceContinuation.yield(Data("chunk".utf8))
            }
            sourceContinuation.finish()
            let forwarded = SSEForwarder.forward(source, limit: 2) {}
            // 下流が読まない間に転送が進み、上限超過でエラー終了する。
            try await Task.sleep(for: .milliseconds(500))
            var received = 0
            do {
                for try await _ in forwarded {
                    received += 1
                }
                Issue.record("上限超過でエラーになるはず")
            } catch is BridgeStreamError {
                #expect(received <= 2)
            }
        }
    }
}
