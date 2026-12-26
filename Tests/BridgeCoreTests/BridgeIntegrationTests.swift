import Foundation
import MCP
import Synchronization
import Testing

@testable import BridgeCore

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

/// モックstdioサーバーを上流にして、HTTP側の initialize → tools/list → tools/call を確認する。
@Suite(.serialized)
struct BridgeIntegrationTests {
    private func mockServerPath() throws -> String {
        if let path = ProcessInfo.processInfo.environment["MOCK_MCP_SERVER_PATH"] {
            return path
        }
        // Tests/BridgeCoreTests/ からパッケージルートへ上がり、.build を探す。
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<4 {
            dir = dir.deletingLastPathComponent()
            for config in ["debug", "release"] {
                let candidate = dir.appendingPathComponent(".build/\(config)/MockMCPServer").path
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        try Test.cancel("MockMCPServer が見つかりません。先に swift build してください")
    }

    private func makeRouter(
        allowedTools: [String]? = nil, deniedTools: [String] = [], maxSessions: Int = 4,
        idleTimeoutSeconds: Int = 600, upstreamEnvironment: [String: String] = [:],
        upstreamCommand: [String]? = nil, initializationTimeout: Duration = .seconds(60),
        auditLogPath: String? = nil, now: @escaping @Sendable () -> Date = { Date() }
    ) throws -> BridgeRouter {
        let config = BridgeConfig(
            port: 18765,
            upstreamCommand: try upstreamCommand ?? [mockServerPath()],
            upstreamEnvironment: upstreamEnvironment,
            pathMappings: [PathMapping(from: "/workspaces/foo", to: "/Users/me/foo")],
            idleTimeoutSeconds: idleTimeoutSeconds,
            maxSessions: maxSessions,
            allowedTools: allowedTools,
            deniedTools: deniedTools
        )
        return BridgeRouter(config: config, audit: AuditLog(path: auditLogPath), initializationTimeout: initializationTimeout, now: now)
    }

    /// ルーターを開始し、本体の成否にかかわらず shutdown の完了まで待つ。
    /// 後始末を投げっぱなしの Task にすると次のテストと競合し、
    /// 上流プロセスが残ったままになるため、必ず完了を待つ。
    private func withStartedRouter(_ router: BridgeRouter, _ body: () async throws -> Void) async rethrows {
        await router.start()
        do {
            try await body()
        } catch {
            await router.shutdown()
            throw error
        }
        await router.shutdown()
    }

    private func post(_ router: BridgeRouter, body: String, sessionID: String? = nil, origin: String? = nil) async -> MCP.HTTPResponse {
        var headers = ["Content-Type": "application/json", "Accept": "application/json, text/event-stream", "Host": "127.0.0.1:18765"]
        if let sessionID { headers["Mcp-Session-Id"] = sessionID }
        if let origin { headers["Origin"] = origin }
        return await router.handle(MCP.HTTPRequest(method: "POST", headers: headers, body: Data(body.utf8), path: "/mcp"))
    }

    /// SSEストリーム応答から JSON-RPC メッセージ本文を取り出す。
    private static func collectMessages(_ response: MCP.HTTPResponse) async throws -> [String] {
        switch response.body {
        case .empty:
            return []
        case .data(let data):
            return [String(decoding: data, as: UTF8.self)]
        case .stream(let events):
            var messages: [String] = []
            var buffer = ""
            for try await chunk in events {
                buffer += String(decoding: chunk, as: UTF8.self)
                // initialize 応答など、data: 行が1つ取れたら十分な場面では
                // ストリームが閉じないため、呼び出し側で打ち切る前提にしない。
                // ここでは data 行を集め、id を含むものが取れたら返す。
                for line in buffer.split(separator: "\n") where line.hasPrefix("data:") {
                    messages.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces))
                }
                if messages.contains(where: { $0.contains("\"id\"") }) {
                    return messages
                }
            }
            return messages
        }
    }

    private static let initializeBody =
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#

    /// initialize してセッションIDを返す。initialized 通知まで送る。
    private func openSession(_ router: BridgeRouter) async throws -> String {
        let response = await post(router, body: Self.initializeBody)
        #expect(response.statusCode == 200)
        let sessionID = try #require(response.headers[HTTPHeaderName.sessionID])
        _ = try await Self.collectMessages(response)
        _ = await post(router, body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, sessionID: sessionID)
        return sessionID
    }

    private func callEcho(_ router: BridgeRouter, sessionID: String) async throws -> String {
        let response = await post(
            router,
            body:
                #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"echo_path","arguments":{"path":"/workspaces/foo/App.xcodeproj"}}}"#,
            sessionID: sessionID
        )
        #expect(response.statusCode == 200)
        return try await Self.collectMessages(response).joined(separator: "\n")
    }

    /// GETで通知待ちSSE接続を開く。応答を保持している間ストリームは開いたまま。
    private func openNotificationStream(_ router: BridgeRouter, sessionID: String) async -> MCP.HTTPResponse {
        await router.handle(MCP.HTTPRequest(method: "GET", headers: ["Accept": "text/event-stream", "Host": "127.0.0.1:18765", "Mcp-Session-Id": sessionID], path: "/mcp"))
    }

    /// 条件が満たされるまで待つ（固定sleepの置き換え）。
    private func waitUntil(timeoutSeconds: Double = 5, _ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("条件が満たされませんでした")
    }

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

    @Test func upstreamDeathFreesSession() async throws {
        let router = try makeRouter()
        try await withStartedRouter(router) {

            let initBody =
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
            let initResponse = await post(router, body: initBody)
            let sessionID = try #require(initResponse.headers[HTTPHeaderName.sessionID])
            _ = try await Self.collectMessages(initResponse)
            _ = await post(router, body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, sessionID: sessionID)

            // 上流を落とす。応答がエラーでもストリームが閉じなくてもよいので、
            // 一定時間だけ待って打ち切る。
            let dieResponse = await post(router, body: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"die","arguments":{}}}"#, sessionID: sessionID)
            _ = await withTaskGroup(of: [String].self) { group in
                group.addTask { (try? await Self.collectMessages(dieResponse)) ?? [] }
                group.addTask {
                    try? await Task.sleep(for: .seconds(3))
                    return []
                }
                let first = await group.next() ?? []
                group.cancelAll()
                return first
            }
            await router.dropDeadSessionsIfNeeded()
            try await waitUntil { await router.activeSessionCount == 0 }

            // 次の initialize が 503 にならず、新しいセッションを作れること。
            let secondInit = await post(router, body: initBody)
            #expect(secondInit.statusCode == 200)
            let secondID = try #require(secondInit.headers[HTTPHeaderName.sessionID])
            #expect(secondID != sessionID)
            _ = try await Self.collectMessages(secondInit)
        }
    }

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

    @Test func twoSessionsConcurrentAndLimit() async throws {
        let router = try makeRouter(maxSessions: 2)
        try await withStartedRouter(router) {

            let first = try await openSession(router)
            let second = try await openSession(router)
            #expect(first != second)

            // 両セッションで tools/call できる
            let firstBody = try await callEcho(router, sessionID: first)
            #expect(firstBody.contains("/workspaces/foo/App.xcodeproj"), "\(firstBody)")
            let secondBody = try await callEcho(router, sessionID: second)
            #expect(secondBody.contains("/workspaces/foo/App.xcodeproj"), "\(secondBody)")

            // 上限到達時の新規 initialize は 503
            let third = await post(router, body: Self.initializeBody)
            #expect(third.statusCode == 503)

            // 片方を DELETE すれば枠が空き、新規 initialize できる
            let deleteResponse = await router.handle(MCP.HTTPRequest(method: "DELETE", headers: ["Host": "127.0.0.1:18765", "Mcp-Session-Id": first], path: "/mcp"))
            #expect(deleteResponse.statusCode == 200)
            let reopened = try await openSession(router)
            #expect(reopened != first)
            #expect(reopened != second)
        }
    }

    @Test func upstreamDeathDoesNotAffectOtherSession() async throws {
        let router = try makeRouter(maxSessions: 2)
        try await withStartedRouter(router) {

            let dying = try await openSession(router)
            let survivor = try await openSession(router)

            // 片方の上流を落とす
            let dieResponse = await post(router, body: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"die","arguments":{}}}"#, sessionID: dying)
            _ = await withTaskGroup(of: [String].self) { group in
                group.addTask { (try? await Self.collectMessages(dieResponse)) ?? [] }
                group.addTask {
                    try? await Task.sleep(for: .seconds(3))
                    return []
                }
                let first = await group.next() ?? []
                group.cancelAll()
                return first
            }
            await router.dropDeadSessionsIfNeeded()
            try await waitUntil { await router.activeSessionCount == 1 }

            // もう片方は通常どおり呼べる
            let body = try await callEcho(router, sessionID: survivor)
            #expect(body.contains("/workspaces/foo/App.xcodeproj"), "\(body)")

            // 死んだセッションの枠は解放され、新規 initialize できる
            let reopened = try await openSession(router)
            #expect(reopened != dying)
            #expect(reopened != survivor)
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

    @Test func notificationStreamDoesNotExtendIdleTimeout() async throws {
        let router = try makeRouter(maxSessions: 1, idleTimeoutSeconds: 1)
        try await withStartedRouter(router) {

            let sessionID = try await openSession(router)
            // 通知待ちSSE接続を維持したままアイドルタイムアウトを過ぎさせる。
            let stream = await openNotificationStream(router, sessionID: sessionID)
            #expect(stream.statusCode == 200)
            try await Task.sleep(for: .milliseconds(1200))
            await router.reapIdle()

            // 旧セッションは解放され、新規 initialize が上限に当たらない。
            let stale = await post(router, body: #"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}"#, sessionID: sessionID)
            #expect(stale.statusCode == 404)
            let reopened = try await openSession(router)
            #expect(reopened != sessionID)
            _ = stream
        }
    }

    @Test func idleTimeoutWithManualClock() async throws {
        // 実時間を待たず、注入した時計を進めてアイドル回収を確認する。
        let clock = ManualClock()
        let router = try makeRouter(maxSessions: 1, idleTimeoutSeconds: 600, now: { clock.now() })
        try await withStartedRouter(router) {
            let sessionID = try await openSession(router)
            // initialize 応答ストリーム終了時の lastUsed 更新が済むまで待つ。
            try await Task.sleep(for: .milliseconds(300))
            clock.advance(seconds: 599)
            await router.reapIdle()
            var count = await router.activeSessionCount
            #expect(count == 1)
            clock.advance(seconds: 2)
            await router.reapIdle()
            count = await router.activeSessionCount
            #expect(count == 0)
            let reopened = try await openSession(router)
            #expect(reopened != sessionID)
        }
    }

    @Test func upstreamDeathWithNotificationStreamFreesSession() async throws {
        let router = try makeRouter(maxSessions: 1)
        try await withStartedRouter(router) {

            let sessionID = try await openSession(router)
            let stream = await openNotificationStream(router, sessionID: sessionID)
            #expect(stream.statusCode == 200)

            let dieResponse = await post(router, body: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"die","arguments":{}}}"#, sessionID: sessionID)
            _ = await withTaskGroup(of: [String].self) { group in
                group.addTask { (try? await Self.collectMessages(dieResponse)) ?? [] }
                group.addTask {
                    try? await Task.sleep(for: .seconds(3))
                    return []
                }
                let first = await group.next() ?? []
                group.cancelAll()
                return first
            }
            try await waitUntil {
                await router.dropDeadSessionsIfNeeded()
                return await router.activeSessionCount == 0
            }

            // SSE接続が残っていても枠が解放され、新規 initialize できる。
            let reopened = try await openSession(router)
            #expect(reopened != sessionID)
            _ = stream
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

    @Test func massiveStderrDoesNotBlockToolCalls() async throws {
        let auditPath = NSTemporaryDirectory() + "bridge-stderr-\(UUID().uuidString).log"
        defer { try? FileManager.default.removeItem(atPath: auditPath) }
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
                let contents = (try? String(contentsOfFile: auditPath, encoding: .utf8)) ?? ""
                return contents.contains("upstream_stderr_dropped") || contents.contains("truncated")
            }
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
                listBody = (try? await Self.collectMessages(listResponse))?.joined(separator: "\n") ?? ""
                return listBody.contains("dynamic_tool")
            }
            #expect(listBody.contains("dynamic_tool"), "\(listBody)")
        }
    }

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

    @Test func instructionsRelayed() async throws {
        let router = try makeRouter()
        try await withStartedRouter(router) {
            let response = await post(router, body: Self.initializeBody)
            let messages = try await Self.collectMessages(response).joined(separator: "\n")
            #expect(messages.contains("Mock instructions"), "\(messages)")
            #expect(messages.contains("\"tools\""), "\(messages)")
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

    @Test func runningToolSurvivesIdleReapAfterDisconnect() async throws {
        let router = try makeRouter(maxSessions: 1, idleTimeoutSeconds: 1)
        try await withStartedRouter(router) {
            let sessionID = try await openSession(router)
            let response = await post(router, body: #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"slow_tool","arguments":{"seconds":3}}}"#, sessionID: sessionID)
            #expect(response.statusCode == 200)
            if case .stream(let events) = response.body {
                let reading = Task {
                    for try await _ in events {}
                }
                try await Task.sleep(for: .milliseconds(300))
                reading.cancel()
            }
            try await Task.sleep(for: .milliseconds(1200))
            await router.reapIdle()
            let countAfterReap = await router.activeSessionCount
            #expect(countAfterReap == 1)
            try await Task.sleep(for: .seconds(2))
            await router.reapIdle()
            let body = try await callEcho(router, sessionID: sessionID)
            #expect(body.contains("/workspaces/foo/App.xcodeproj"), "\(body)")
        }
    }

    @Test func lastEventIDReconnectExtendsSession() async throws {
        let router = try makeRouter(maxSessions: 1, idleTimeoutSeconds: 1)
        try await withStartedRouter(router) {
            let sessionID = try await openSession(router)
            try await Task.sleep(for: .milliseconds(1200))
            let stream = await router.handle(
                MCP.HTTPRequest(
                    method: "GET",
                    headers: ["Accept": "text/event-stream", "Host": "127.0.0.1:18765", "Mcp-Session-Id": sessionID, "Last-Event-ID": "n1_1"],
                    path: "/mcp"))
            #expect(stream.statusCode == 200)
            await router.reapIdle()
            let body = try await callEcho(router, sessionID: sessionID)
            #expect(body.contains("/workspaces/foo/App.xcodeproj"), "\(body)")
            _ = stream
        }
    }

    @Test func shutdownRejectsNewInitialize() async throws {
        let router = try makeRouter()
        await router.start()
        _ = try await openSession(router)
        await router.shutdown()
        let response = await post(router, body: Self.initializeBody)
        #expect(response.statusCode == 503)
    }

    @Test func shutdownDuringInitializeLeavesNoSession() async throws {
        let pidFile = NSTemporaryDirectory() + "bridge-pid-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: pidFile) }
        let router = try makeRouter(
            upstreamEnvironment: ["MOCK_DELAY_LIST_TOOLS_SECONDS": "30", "MOCK_PID_FILE": pidFile],
            initializationTimeout: .seconds(60))
        await router.start()

        // initialize 処理中（tools/list 待ち）に shutdown する。
        let initializeTask = Task { await post(router, body: Self.initializeBody) }
        try await waitUntil { FileManager.default.fileExists(atPath: pidFile) }
        try await Task.sleep(for: .milliseconds(500))
        let started = Date()
        await router.shutdown()
        // キャンセルで打ち切られるため、30秒待たずに完了する。
        #expect(Date().timeIntervalSince(started) < 10)
        let response = await initializeTask.value
        #expect(response.statusCode == 503)
        let count = await router.activeSessionCount
        #expect(count == 0)

        // 上流プロセスも残っていない。
        let pidText = try String(contentsOfFile: pidFile, encoding: .utf8)
        let pid = try #require(Int32(pidText.trimmingCharacters(in: .whitespaces)))
        try await waitUntil { kill(pid, 0) != 0 }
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

/// テスト用の手動時計。
private final class ManualClock: Sendable {
    private let current = Mutex(Date())

    func now() -> Date { current.withLock { $0 } }
    func advance(seconds: TimeInterval) { current.withLock { $0 = $0.addingTimeInterval(seconds) } }
}
