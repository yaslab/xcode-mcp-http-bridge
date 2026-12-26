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
    /// 初期化（initialize・上流接続・ツール一覧取得）。
    @Suite
    struct Initialization: IntegrationTestSupport {
        @Test func initializeListAndCall() async throws {
            let router = try makeRouter()
            try await withStartedRouter(router) {

                // initialize
                let initResponse = await post(
                    router,
                    body:
                        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
                )
                #expect(initResponse.statusCode == 200)
                let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])
                let initMessages = try await Self.collectMessages(initResponse)
                #expect(initMessages.contains { $0.contains("xcode-mcp-http-bridge") }, "\(initMessages)")

                // notifications/initialized
                let initialized = await post(router, body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, sessionID: sessionID)
                #expect(initialized.statusCode == 202)

                // tools/list
                let listResponse = await post(router, body: #"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}"#, sessionID: sessionID)
                #expect(listResponse.statusCode == 200)
                let listMessages = try await Self.collectMessages(listResponse)
                #expect(listMessages.contains { $0.contains("echo_path") }, "\(listMessages)")

                // tools/call（パスが Mac側へ書き換わり、結果はコンテナ側へ戻る）
                let callResponse = await post(
                    router,
                    body:
                        #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"echo_path","arguments":{"path":"/workspaces/foo/App.xcodeproj"}}}"#,
                    sessionID: sessionID
                )
                #expect(callResponse.statusCode == 200)
                let callMessages = try await Self.collectMessages(callResponse)
                let callBody = callMessages.joined(separator: "\n")
                #expect(callBody.contains("/workspaces/foo/App.xcodeproj"), "\(callBody)")
                #expect(!callBody.contains("/Users/me/foo"), "\(callBody)")

                // DELETE でセッションを閉じる
                let deleteResponse = await router.handle(MCP.HTTPRequest(method: "DELETE", headers: ["Host": "127.0.0.1:18765", "Mcp-Session-Id": sessionID], path: "/mcp"))
                #expect(deleteResponse.statusCode == 200)
            }
        }
        @Test func instructionsRelayed() async throws {
            let router = try makeRouter()
            try await withStartedRouter(router) {
                let response = await post(router, body: Self.initializeBody)
                let messages = try await Self.collectMessages(response).joined(separator: "\n")
                #expect(messages.contains("Mock instructions"), "\(messages)")
                #expect(messages.contains("\"tools\""), "\(messages)")
            }
        }
        @Test func originRejected() async throws {
            let router = try makeRouter()
            try await withStartedRouter(router) {

                let response = await post(
                    router,
                    body:
                        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"evil","version":"1"}}}"#,
                    origin: "https://evil.example.com"
                )
                #expect(response.statusCode != 200)
            }
        }
        @Test func invalidInitializeDoesNotStartUpstream() async throws {
            let router = try makeRouter(upstreamCommand: ["/nonexistent/mcpbridge"])
            try await withStartedRouter(router) {
                let response = await router.handle(
                    MCP.HTTPRequest(
                        method: "POST",
                        headers: ["Content-Type": "text/plain", "Accept": "application/json, text/event-stream", "Host": "127.0.0.1:18765"],
                        body: Data(Self.initializeBody.utf8), path: "/mcp"))
                #expect((400..<500).contains(response.statusCode), "\(response.statusCode)")
            }
        }
        @Test func listToolsFailureFailsInitialize() async throws {
            let router = try makeRouter(upstreamEnvironment: ["MOCK_FAIL_LIST_TOOLS": "1"])
            try await withStartedRouter(router) {
                let response = await post(router, body: Self.initializeBody)
                #expect(response.statusCode == 502)
            }
        }
        @Test func hangingListToolsTimesOutAndFreesSlot() async throws {
            let marker = NSTemporaryDirectory() + "bridge-hang-\(UUID().uuidString)"
            let pidFile = NSTemporaryDirectory() + "bridge-pid-\(UUID().uuidString)"
            defer {
                try? FileManager.default.removeItem(atPath: marker)
                try? FileManager.default.removeItem(atPath: pidFile)
            }
            let router = try makeRouter(
                maxSessions: 1,
                upstreamEnvironment: ["MOCK_HANG_LIST_TOOLS_ONCE_FILE": marker, "MOCK_PID_FILE": pidFile],
                initializationTimeout: .seconds(2))
            try await withStartedRouter(router) {

                // initialize は成功するが tools/list が応答しない上流。
                // 初期化全体のタイムアウトで 502 になり、枠が解放される。
                let started = Date()
                let response = await post(router, body: Self.initializeBody)
                #expect(response.statusCode == 502)
                #expect(Date().timeIntervalSince(started) < 10)
                let count = await router.activeSessionCount
                #expect(count == 0)

                // タイムアウトした上流プロセスが残っていない。
                let pidText = try String(contentsOfFile: pidFile, encoding: .utf8)
                let pid = try #require(Int32(pidText.trimmingCharacters(in: .whitespaces)))
                try await waitUntil { kill(pid, 0) != 0 }

                // 枠が解放されているので、新しいセッションを作成できる
                // （モックは2回目以降通常応答する）。
                let sessionID = try await openSession(router)
                let body = try await callEcho(router, sessionID: sessionID)
                #expect(body.contains("/workspaces/foo/App.xcodeproj"), "\(body)")
            }
        }
        @Test func repeatedCursorFailsInitialize() async throws {
            let router = try makeRouter(
                upstreamEnvironment: ["MOCK_REPEAT_CURSOR": "1"],
                initializationTimeout: .seconds(10))
            try await withStartedRouter(router) {
                let started = Date()
                let response = await post(router, body: Self.initializeBody)
                #expect(response.statusCode == 502)
                #expect(Date().timeIntervalSince(started) < 10)
                let count = await router.activeSessionCount
                #expect(count == 0)
            }
        }
    }
}
