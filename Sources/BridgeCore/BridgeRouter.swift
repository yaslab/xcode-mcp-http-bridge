import Foundation
import MCP

/// セッション振り分けルーター。同時セッションは1つまで。
///
/// - `initialize` POST でセッション（上流接続＋HTTP側サーバー）を作る
/// - 以降は `Mcp-Session-Id` で振り分ける
/// - `DELETE` とアイドルタイムアウトでセッションを閉じる
public actor BridgeRouter {
    private struct ActiveSession {
        let id: String
        let session: BridgeSession
        var lastUsed: Date
        var inFlight: Int
    }

    private let config: BridgeConfig
    private let audit: AuditLog
    private var active: ActiveSession?
    private var starting = false
    private var reaperTask: Task<Void, Never>?

    public init(config: BridgeConfig, audit: AuditLog) {
        self.config = config
        self.audit = audit
    }

    public func start() {
        reaperTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                await self?.reapIdle()
            }
        }
    }

    public func shutdown() async {
        reaperTask?.cancel()
        if let active {
            self.active = nil
            await active.session.close()
        }
    }

    public func handle(_ request: MCP.HTTPRequest) async -> MCP.HTTPResponse {
        await dropDeadSessionIfNeeded()
        if let sessionID = request.headers.first(where: { $0.key.lowercased() == "mcp-session-id" })?.value {
            guard var current = active, current.id == sessionID else {
                return .error(statusCode: 404, .invalidRequest("Session not found"))
            }
            current.lastUsed = Date()
            current.inFlight += 1
            active = current
            let response = await current.session.handle(request)
            if request.method == "DELETE", response.statusCode == 200 {
                active = nil
                await current.session.close()
                return response
            }
            return tracked(response, sessionID: sessionID)
        }

        guard request.method == "POST", Self.isInitialize(request.body) else {
            return .error(statusCode: 400, .invalidRequest("Missing Mcp-Session-Id; send initialize first"))
        }
        guard active == nil, !starting else {
            return .error(statusCode: 503, .internalError("A session is already active"))
        }

        starting = true
        defer { starting = false }
        let session: BridgeSession
        do {
            session = try await BridgeSession.start(config: config, audit: audit)
        } catch {
            await audit.log(event: "session_start_failed", fields: ["error": String(describing: error)])
            return .error(statusCode: 502, .internalError("Upstream connection failed: \(error)"))
        }

        let response = await session.handle(request)
        guard let id = response.headers[HTTPHeaderName.sessionID], case .stream = response.body else {
            await session.close()
            return response
        }
        active = ActiveSession(id: id, session: session, lastUsed: Date(), inFlight: 1)
        return tracked(response, sessionID: id)
    }

    private static func isInitialize(_ body: Data?) -> Bool {
        guard let body,
            let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return false }
        return message["method"] as? String == "initialize"
    }

    /// SSEストリーム終了時に inFlight を減らす。
    private nonisolated func tracked(
        _ response: MCP.HTTPResponse, sessionID: String
    ) -> MCP.HTTPResponse {
        guard case .stream(let events) = response.body else {
            Task { await self.finished(sessionID: sessionID) }
            return response
        }
        let (forwarded, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        let forwarding = Task {
            do {
                for try await chunk in events { continuation.yield(chunk) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            await self.finished(sessionID: sessionID)
        }
        continuation.onTermination = { _ in forwarding.cancel() }
        var copy = response
        copy.body = .stream(forwarded)
        return copy
    }

    private func finished(sessionID: String) {
        guard var current = active, current.id == sessionID else { return }
        current.inFlight = max(0, current.inFlight - 1)
        current.lastUsed = Date()
        active = current
    }

    /// 上流プロセスが終了していたらセッションを解放し、次の initialize を受け付ける。
    /// 実行中のリクエストがある間は、その完了（エラー応答）を待つ。
    private func dropDeadSessionIfNeeded() async {
        guard let current = active, current.inFlight == 0,
            await !current.session.isUpstreamRunning
        else { return }
        active = nil
        await audit.log(event: "session_upstream_dead", fields: ["session": current.id])
        await current.session.close()
    }

    private func reapIdle() async {
        await dropDeadSessionIfNeeded()
        guard let current = active, current.inFlight == 0,
            Date().timeIntervalSince(current.lastUsed) > TimeInterval(config.idleTimeoutSeconds)
        else { return }
        active = nil
        await audit.log(event: "session_idle_timeout", fields: ["session": current.id])
        await current.session.close()
    }
}
