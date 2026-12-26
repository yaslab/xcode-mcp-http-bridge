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
    /// ツール実行（フィルタ・動的追加・キャンセル）。
    @Suite
    struct ToolExecution: IntegrationTestSupport {
        @Test func toolFilterExcludesFromListAndDeniesCall() async throws {
            // echo_path だけ許可。die / add_dynamic_tool は出てこない。
            let router = try makeRouter(allowedTools: ["echo_*"], deniedTools: ["die"])
            try await withStartedRouter(router) {

                let initResponse = await post(
                    router,
                    body:
                        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
                )
                #expect(initResponse.statusCode == 200)
                let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])
                _ = try await Self.collectMessages(initResponse)
                _ = await post(router, body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, sessionID: sessionID)

                let listResponse = await post(router, body: #"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}"#, sessionID: sessionID)
                let listBody = try await Self.collectMessages(listResponse).joined(separator: "\n")
                #expect(listBody.contains("echo_path"), "\(listBody)")
                #expect(!listBody.contains("\"die\""), "\(listBody)")
                #expect(!listBody.contains("add_dynamic_tool"), "\(listBody)")

                // 許可されていないツールへの call はエラーで弾かれる
                let deniedResponse = await post(router, body: #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"die","arguments":{}}}"#, sessionID: sessionID)
                let deniedBody = try await Self.collectMessages(deniedResponse).joined(separator: "\n")
                #expect(deniedBody.contains("error"), "\(deniedBody)")
                #expect(deniedBody.contains("Tool not allowed: die"), "\(deniedBody)")

                // 許可されたツールは通常どおり呼べる
                let callResponse = await post(
                    router,
                    body:
                        #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"echo_path","arguments":{"path":"/workspaces/foo/App.xcodeproj"}}}"#,
                    sessionID: sessionID
                )
                let callBody = try await Self.collectMessages(callResponse).joined(separator: "\n")
                #expect(callBody.contains("/workspaces/foo/App.xcodeproj"), "\(callBody)")
            }
        }
        @Test func allowedToolsEmptyReturnsEmptyList() async throws {
            let router = try makeRouter(allowedTools: [])
            try await withStartedRouter(router) {
                let sessionID = try await openSession(router)
                let listResponse = await post(router, body: #"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}"#, sessionID: sessionID)
                #expect(listResponse.statusCode == 200)
                let listBody = try await Self.collectMessages(listResponse).joined(separator: "\n")
                #expect(listBody.contains("\"tools\":[]") || listBody.contains("\"tools\": []"), "\(listBody)")
                #expect(!listBody.contains("echo_path"), "\(listBody)")
            }
        }
        @Test func dynamicToolAppearsAfterListChanged() async throws {
            let router = try makeRouter()
            try await withStartedRouter(router) {

                let sessionID = try await openSession(router)
                let addResponse = await post(router, body: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"add_dynamic_tool","arguments":{}}}"#, sessionID: sessionID)
                #expect(addResponse.statusCode == 200)
                _ = try await Self.collectMessages(addResponse)
                var listBody = ""
                try await waitUntil {
                    let listResponse = await self.post(router, body: #"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}"#, sessionID: sessionID)
                    // 取得失敗時は空として再試行し、期限切れは後段の #expect で検出するため無視してよい。
                    listBody = (try? await Self.collectMessages(listResponse))?.joined(separator: "\n") ?? ""
                    return listBody.contains("dynamic_tool")
                }
                #expect(listBody.contains("dynamic_tool"), "\(listBody)")
            }
        }
        @Test func cancelledNotificationKeepsSessionUsable() async throws {
            let router = try makeRouter()
            try await withStartedRouter(router) {
                let sessionID = try await openSession(router)
                let response = await post(router, body: #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"slow_tool","arguments":{"seconds":5}}}"#, sessionID: sessionID)
                #expect(response.statusCode == 200)
                let reading = Task {
                    if case .stream(let events) = response.body {
                        for try await _ in events {}
                    }
                }
                try await Task.sleep(for: .milliseconds(300))
                _ = await post(router, body: #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":11,"reason":"test"}}"#, sessionID: sessionID)
                let body = try await callEcho(router, sessionID: sessionID)
                #expect(body.contains("/workspaces/foo/App.xcodeproj"), "\(body)")
                reading.cancel()
            }
        }
    }
}
