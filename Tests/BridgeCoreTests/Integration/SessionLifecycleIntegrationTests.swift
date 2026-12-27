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
    /// セッションのライフサイクル（上限・アイドル回収・上流死）。
    @Suite
    struct SessionLifecycle: IntegrationTestSupport {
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
                    // 上流死で応答がエラーになるのは想定内。待つことが目的で結果は使わないため無視してよい。
                    group.addTask { (try? await Self.collectMessages(dieResponse)) ?? [] }
                    group.addTask {
                        // 先に終わった側で打ち切るためのタイマー。キャンセルで起こされるのは想定内のため無視してよい。
                        try? await Task.sleep(for: .seconds(3))
                        return []
                    }
                    let first = await group.next() ?? []
                    group.cancelAll()
                    return first
                }
                // 上流死の検知が遅れる場合があるため、回収自体を繰り返しながら待つ。
                try await waitUntil(timeoutSeconds: 10) {
                    await router.dropDeadSessionsIfNeeded()
                    return await router.activeSessionCount == 0
                }

                // 次の initialize が 503 にならず、新しいセッションを作れること。
                let secondInit = await post(router, body: initBody)
                #expect(secondInit.statusCode == 200)
                let secondID = try #require(secondInit.headers[HTTPHeaderName.sessionID])
                #expect(secondID != sessionID)
                _ = try await Self.collectMessages(secondInit)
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
        @Test func concurrentInitializeRespectsLimit() async throws {
            let router = try makeRouter(maxSessions: 2)
            await withStartedRouter(router) {
                // 4件同時に initialize しても成功は上限の2件まで。
                let responses = await withTaskGroup(of: MCP.HTTPResponse.self) { group in
                    for _ in 0..<4 {
                        group.addTask { await self.post(router, body: Self.initializeBody) }
                    }
                    var collected: [MCP.HTTPResponse] = []
                    for await response in group {
                        collected.append(response)
                    }
                    return collected
                }
                #expect(responses.map(\.statusCode).sorted() == [200, 200, 503, 503])
                let sessionIDs = responses.compactMap { $0.headers[HTTPHeaderName.sessionID] }
                #expect(sessionIDs.count == 2)
                #expect(Set(sessionIDs).count == 2)
                let count = await router.activeSessionCount
                #expect(count == 2)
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
                    // 上流死で応答がエラーになるのは想定内。待つことが目的で結果は使わないため無視してよい。
                    group.addTask { (try? await Self.collectMessages(dieResponse)) ?? [] }
                    group.addTask {
                        // 先に終わった側で打ち切るためのタイマー。キャンセルで起こされるのは想定内のため無視してよい。
                        try? await Task.sleep(for: .seconds(3))
                        return []
                    }
                    let first = await group.next() ?? []
                    group.cancelAll()
                    return first
                }
                // 上流死の検知が遅れる場合があるため、回収自体を繰り返しながら待つ。
                try await waitUntil(timeoutSeconds: 10) {
                    await router.dropDeadSessionsIfNeeded()
                    return await router.activeSessionCount == 1
                }

                // もう片方は通常どおり呼べる
                let body = try await callEcho(router, sessionID: survivor)
                #expect(body.contains("/workspaces/foo/App.xcodeproj"), "\(body)")

                // 死んだセッションの枠は解放され、新規 initialize できる
                let reopened = try await openSession(router)
                #expect(reopened != dying)
                #expect(reopened != survivor)
            }
        }
        @Test func upstreamDisconnectWithLiveProcessFreesSession() async throws {
            // 上限を超えるメッセージでSDKが接続を閉じても、上流プロセスは
            // 生きている。使えないセッションを残さず解放し、404で再初期化を促す。
            let pidFile = NSTemporaryDirectory() + "bridge-pid-\(UUID().uuidString)"
            defer { removeTemporaryFile(pidFile) }
            // 自動回収は動かさず、回収前の状態を確認できるようにする。
            let router = try makeRouter(maxSessions: 1, upstreamEnvironment: ["MOCK_PID_FILE": pidFile], reaperInterval: .seconds(3600))
            try await withStartedRouter(router) {
                let sessionID = try await openSession(router)
                let pidText = try String(contentsOfFile: pidFile, encoding: .utf8)
                let pid = try #require(Int32(pidText.trimmingCharacters(in: .whitespaces)))
                let bytes = UpstreamConnection.maximumMessageLength + 1
                let response = await post(
                    router, body: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"large_output","arguments":{"bytes":\#(bytes)}}}"#, sessionID: sessionID
                )
                let messages = try await Self.collectMessages(response).joined(separator: "\n")
                #expect(messages.contains("\"error\""), "\(messages.prefix(500))")
                // プロセス終了の検知ではなく、接続切れの検知で解放されることを確かめる。
                try await Task.sleep(for: .milliseconds(300))
                #expect(kill(pid, 0) == 0)
                #expect(await router.activeSessionCount == 1)

                try await waitUntil(timeoutSeconds: 10) {
                    await router.dropDeadSessionsIfNeeded()
                    return await router.activeSessionCount == 0
                }
                let stale = await post(router, body: #"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}"#, sessionID: sessionID)
                #expect(stale.statusCode == 404)
                let reopened = try await openSession(router)
                #expect(reopened != sessionID)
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
                    // 上流死で応答がエラーになるのは想定内。待つことが目的で結果は使わないため無視してよい。
                    group.addTask { (try? await Self.collectMessages(dieResponse)) ?? [] }
                    group.addTask {
                        // 先に終わった側で打ち切るためのタイマー。キャンセルで起こされるのは想定内のため無視してよい。
                        try? await Task.sleep(for: .seconds(3))
                        return []
                    }
                    let first = await group.next() ?? []
                    group.cancelAll()
                    return first
                }
                try await waitUntil(timeoutSeconds: 10) {
                    await router.dropDeadSessionsIfNeeded()
                    return await router.activeSessionCount == 0
                }

                // SSE接続が残っていても枠が解放され、新規 initialize できる。
                let reopened = try await openSession(router)
                #expect(reopened != sessionID)
                _ = stream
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
                        path: "/mcp"
                    )
                )
                #expect(stream.statusCode == 200)
                await router.reapIdle()
                let body = try await callEcho(router, sessionID: sessionID)
                #expect(body.contains("/workspaces/foo/App.xcodeproj"), "\(body)")
                _ = stream
            }
        }
    }
}
