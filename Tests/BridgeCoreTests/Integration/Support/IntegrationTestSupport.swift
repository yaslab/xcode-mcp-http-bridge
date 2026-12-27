import Foundation
import MCP
import Synchronization
import Testing

@testable import BridgeCore

/// 統合テスト共通の足場。モックstdioサーバーを上流にして
/// ルーターを組み立て、HTTP側のリクエストを送る。
/// 各責務別スイートが準拠して使う。
protocol IntegrationTestSupport {}

extension IntegrationTestSupport {
    func mockServerPath() throws -> String {
        if let path = ProcessInfo.processInfo.environment["MOCK_MCP_SERVER_PATH"] {
            return path
        }
        // Tests/BridgeCoreTests/Integration/Support/ からパッケージルートへ上がり、.build を探す。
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

    func makeRouter(
        allowedTools: [String]? = nil, deniedTools: [String] = [], maxSessions: Int = 4,
        idleTimeoutSeconds: Int = 600, upstreamEnvironment: [String: String] = [:],
        upstreamCommand: [String]? = nil, initializationTimeout: Duration = .seconds(60),
        auditLogPath: String? = nil, audit: AuditLog? = nil, now: (@Sendable () -> ContinuousClock.Instant)? = nil,
        reaperInterval: Duration = .seconds(30)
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
        return BridgeRouter(config: config, audit: audit ?? AuditLog(path: auditLogPath), initializationTimeout: initializationTimeout, now: now, reaperInterval: reaperInterval)
    }

    /// ルーターを開始し、本体の成否にかかわらず shutdown の完了まで待つ。
    /// 後始末を投げっぱなしの Task にすると次のテストと競合し、
    /// 上流プロセスが残ったままになるため、必ず完了を待つ。
    func withStartedRouter(_ router: BridgeRouter, _ body: () async throws -> Void) async rethrows {
        await router.start()
        do {
            try await body()
        } catch {
            await router.shutdown()
            throw error
        }
        await router.shutdown()
    }

    func post(_ router: BridgeRouter, body: String, sessionID: String? = nil, origin: String? = nil) async -> MCP.HTTPResponse {
        var headers = ["Content-Type": "application/json", "Accept": "application/json, text/event-stream", "Host": "127.0.0.1:18765"]
        if let sessionID { headers["Mcp-Session-Id"] = sessionID }
        if let origin { headers["Origin"] = origin }
        return await router.handle(MCP.HTTPRequest(method: "POST", headers: headers, body: Data(body.utf8), path: "/mcp"))
    }

    /// SSEストリーム応答から JSON-RPC メッセージ本文を取り出す。
    static func collectMessages(_ response: MCP.HTTPResponse) async throws -> [String] {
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

    static var initializeBody: String {
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
    }

    /// initialize してセッションIDを返す。initialized 通知まで送る。
    func openSession(_ router: BridgeRouter) async throws -> String {
        let response = await post(router, body: Self.initializeBody)
        #expect(response.statusCode == 200)
        let sessionID = try #require(response.headers[HTTPHeaderName.sessionID])
        _ = try await Self.collectMessages(response)
        _ = await post(router, body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, sessionID: sessionID)
        return sessionID
    }

    func callEcho(_ router: BridgeRouter, sessionID: String) async throws -> String {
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
    func openNotificationStream(_ router: BridgeRouter, sessionID: String) async -> MCP.HTTPResponse {
        await router.handle(MCP.HTTPRequest(method: "GET", headers: ["Accept": "text/event-stream", "Host": "127.0.0.1:18765", "Mcp-Session-Id": sessionID], path: "/mcp"))
    }

    /// 条件が満たされるまで待つ（固定sleepの置き換え）。
    func waitUntil(timeoutSeconds: Double = 5, _ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("条件が満たされませんでした")
    }
}

/// テスト用の手動時計（単調時計の Instant を手で進める）。
final class ManualClock: Sendable {
    private let current = Mutex(ContinuousClock.now)

    func now() -> ContinuousClock.Instant { current.withLock { $0 } }
    func advance(seconds: Int) { current.withLock { $0 = $0.advanced(by: .seconds(seconds)) } }
}
