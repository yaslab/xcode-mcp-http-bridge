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
    /// 上流stderrの扱い。
    @Suite
    struct UpstreamStderr: IntegrationTestSupport {
        @Test func stderrEOFDoesNotKillSession() async throws {
            let router = try makeRouter(maxSessions: 1)
            try await withStartedRouter(router) {

                let sessionID = try await openSession(router)
                let closeResponse = await post(router, body: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"close_stderr","arguments":{}}}"#, sessionID: sessionID)
                #expect(closeResponse.statusCode == 200)
                _ = try await Self.collectMessages(closeResponse)
                // stderr の EOF がブリッジ側に届くまで待つ。
                try await Task.sleep(for: .milliseconds(500))

                // プロセスは生きているので、同じセッションで通常どおり呼べる。
                let body = try await callEcho(router, sessionID: sessionID)
                #expect(body.contains("/workspaces/foo/App.xcodeproj"), "\(body)")
            }
        }
        @Test func stderrDuringShutdownIsRecorded() async throws {
            // close 開始後、上流が終了処理中に出したログも監査ログに残る。
            let auditPath = NSTemporaryDirectory() + "bridge-stderr-\(UUID().uuidString).log"
            defer { removeTemporaryFile(auditPath) }
            let router = try makeRouter(upstreamEnvironment: ["MOCK_STDERR_ON_EXIT": "1"], auditLogPath: auditPath)
            try await withStartedRouter(router) {
                let sessionID = try await openSession(router)
                let response = await router.handle(
                    MCP.HTTPRequest(method: "DELETE", headers: ["Host": "127.0.0.1:18765", "Mcp-Session-Id": sessionID], path: "/mcp"))
                #expect(response.statusCode == 200)
                // DELETE は close の完了まで待つので、この時点で書き終わっている。
                let contents = try String(contentsOfFile: auditPath, encoding: .utf8)
                #expect(contents.contains("exit log 1"), "\(contents)")
                #expect(contents.contains("exit log 2"), "\(contents)")
            }
        }
        @Test func massiveStderrDoesNotBlockToolCalls() async throws {
            let auditPath = NSTemporaryDirectory() + "bridge-stderr-\(UUID().uuidString).log"
            defer { removeTemporaryFile(auditPath) }
            let router = try makeRouter(auditLogPath: auditPath)
            try await withStartedRouter(router) {
                let sessionID = try await openSession(router)

                // 改行なし1MBと短い行5000行をstderrへ流す。
                let noNewline = await post(router, body: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"spam_stderr_no_newline","arguments":{"bytes":1000000}}}"#, sessionID: sessionID)
                #expect(noNewline.statusCode == 200)
                _ = try await Self.collectMessages(noNewline)
                let spam = await post(router, body: #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"spam_stderr","arguments":{"lines":5000}}}"#, sessionID: sessionID)
                #expect(spam.statusCode == 200)
                _ = try await Self.collectMessages(spam)

                // 大量出力の後も通常どおり呼べる。
                let body = try await callEcho(router, sessionID: sessionID)
                #expect(body.contains("/workspaces/foo/App.xcodeproj"), "\(body)")

                // 破棄・切り詰めが監査ログに残る。
                try await waitUntil(timeoutSeconds: 10) {
                    // ファイルがまだ無い間は空として再試行し、期限切れは waitUntil が検出するため無視してよい。
                    let contents = (try? String(contentsOfFile: auditPath, encoding: .utf8)) ?? ""
                    return contents.contains("upstream_stderr_dropped") || contents.contains("truncated")
                }
            }
        }
    }
}
