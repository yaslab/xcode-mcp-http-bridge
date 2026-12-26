import Foundation
import MCP

/// セッション振り分けルーター。同時セッション数は設定 `maxSessions` まで。
///
/// - `initialize` POST でセッション（上流接続＋HTTP側サーバー）を作る
/// - 以降は `Mcp-Session-Id` で振り分ける
/// - `DELETE` とアイドルタイムアウトでセッションを閉じる
/// - セッションごとに上流を1つ起動するので、1セッションの上流が
///   死んでも他セッションには影響しない
public actor BridgeRouter {
    private struct ActiveSession {
        let id: String
        let session: BridgeSession
        var lastUsed: Date
        /// 処理中のリクエスト数（GETの通知待ちSSE接続は含めない）。
        var activeRequests: Int
        /// GETによる通知待ちSSE接続数。セッションの延命には使わない。
        var notificationStreams: Int
    }

    /// SSE転送バッファの上限（チャンク数）。超過したらメッセージを
    /// 黙って落とさず、ストリームをエラーで明示的に終了する。
    static let streamBufferLimit = 1024

    private let config: BridgeConfig
    private let audit: AuditLog
    /// セッション初期化（上流接続＋初回ツール同期）全体の上限時間。
    private let initializationTimeout: Duration
    /// 現在時刻の取得。アイドル判定のテストで時間を進められるよう注入可能にする。
    private let now: @Sendable () -> Date
    private let originValidator: BridgeOriginValidator
    private var sessions: [String: ActiveSession] = [:]
    /// initialize 処理中（上流起動中）の数。上限判定に含める。
    private var starting = 0
    /// initialize 処理中のタスク。shutdown 時にキャンセルして完了を待つ。
    private var startingTasks: [UUID: Task<MCP.HTTPResponse, Never>] = [:]
    private var reaperTask: Task<Void, Never>?
    /// shutdown 開始後は新規 initialize を受け付けない。
    private var shuttingDown = false

    public init(config: BridgeConfig, audit: AuditLog, initializationTimeout: Duration = .seconds(60), now: @escaping @Sendable () -> Date = { Date() }) {
        self.config = config
        self.audit = audit
        self.initializationTimeout = initializationTimeout
        self.now = now
        self.originValidator = BridgeOriginValidator(
            port: config.port, extraAllowedHosts: [config.listenHost])
    }

    /// テスト用: 現在のセッション数。
    var activeSessionCount: Int { sessions.count }

    public func start() {
        reaperTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                await self?.reapIdle()
            }
        }
    }

    public func shutdown() async {
        shuttingDown = true
        reaperTask?.cancel()
        // 初期化中の initialize をキャンセルし、完了まで待つ。
        // 待たないと shutdown 完了後にセッションが登録されて残る。
        // 初期化自体にもタイムアウトがあるため、待ちは有界。
        for task in startingTasks.values {
            task.cancel()
        }
        while starting > 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let closing = Array(sessions.values)
        sessions = [:]
        // 上流が SIGTERM に応じないと1セッション約5秒かかるため並列に閉じる。
        await withTaskGroup(of: Void.self) { group in
            for active in closing {
                group.addTask { await active.session.close(sessionID: active.id) }
            }
        }
    }

    public func handle(_ request: MCP.HTTPRequest) async -> MCP.HTTPResponse {
        // セッション生成（上流起動）より前に Origin / Host を検証する。
        if let rejection = originValidator.validate(request, context: HTTPValidationContext(method: request.method)) { return rejection }
        await dropDeadSessionsIfNeeded()
        if let sessionID = request.headers.first(where: { $0.key.lowercased() == "mcp-session-id" })?
            .value
        {
            guard var current = sessions[sessionID] else {
                return .error(statusCode: 404, .invalidRequest("Session not found"))
            }
            // GETは通知待ちSSE接続。処理中リクエストとは別に数え、
            // lastUsed も更新しない（通知接続だけではセッションを延命しない）。
            let isNotificationStream = request.method == "GET"
            if isNotificationStream {
                current.notificationStreams += 1
                // Last-Event-ID 付き再接続は結果を受け取りに来ているので延命する。
                if request.headers.keys.contains(where: { $0.lowercased() == "last-event-id" }) {
                    current.lastUsed = now()
                }
            } else {
                current.lastUsed = now()
                current.activeRequests += 1
            }
            sessions[sessionID] = current
            let response = await current.session.handle(request)
            if request.method == "DELETE", response.statusCode == 200 {
                sessions.removeValue(forKey: sessionID)
                await current.session.close(sessionID: sessionID)
                return response
            }
            return tracked(
                response, sessionID: sessionID, isNotificationStream: isNotificationStream)
        }

        guard request.method == "POST", Self.isInitialize(request.body) else {
            return .error(
                statusCode: 400, .invalidRequest("Missing Mcp-Session-Id; send initialize first"))
        }
        guard !shuttingDown else {
            return .error(statusCode: 503, .internalError("Bridge is shutting down"))
        }
        // 不正な initialize で上流プロセスを起動しないよう、Accept / Content-Type は
        // 起動前に検証する（セッション側トランスポートでも再検証される）。
        let context = HTTPValidationContext(method: request.method)
        if let rejection = AcceptHeaderValidator(mode: .requiresEventStream)
            .validate(request, context: context)
        {
            return rejection
        }
        if let rejection = ContentTypeValidator().validate(request, context: context) {
            return rejection
        }
        guard sessions.count + starting < config.maxSessions else {
            return .error(
                statusCode: 503,
                .internalError("Session limit reached (maxSessions: \(config.maxSessions))"))
        }

        starting += 1
        let taskID = UUID()
        let task = Task { await self.initializeSession(request) }
        startingTasks[taskID] = task
        let response = await task.value
        startingTasks.removeValue(forKey: taskID)
        starting -= 1
        return response
    }

    /// initialize 1件分の処理。shutdown からキャンセルされるため、
    /// 登録の直前など await の後では必ず shuttingDown を再確認する。
    private func initializeSession(_ request: MCP.HTTPRequest) async -> MCP.HTTPResponse {
        let session: BridgeSession
        do {
            session = try await BridgeSession.start(config: config, audit: audit, initializationTimeout: initializationTimeout)
        } catch {
            if shuttingDown || error is CancellationError {
                return .error(statusCode: 503, .internalError("Bridge is shutting down"))
            }
            await audit.log(event: "session_start_failed", fields: ["error": String(describing: error)])
            return .error(statusCode: 502, .internalError("Upstream connection failed: \(error)"))
        }

        if shuttingDown || Task.isCancelled {
            await session.close()
            return .error(statusCode: 503, .internalError("Bridge is shutting down"))
        }
        let response = await session.handle(request)
        guard let id = response.headers[HTTPHeaderName.sessionID], case .stream = response.body else {
            await session.close()
            return response
        }
        await session.setOnToolFinished { [weak self] in
            await self?.touch(sessionID: id)
        }
        // await の間に shutdown が始まっていたら登録しない。
        // ここから登録までは await がないため、shutdown と競合しない。
        if shuttingDown || Task.isCancelled {
            await session.close()
            return .error(statusCode: 503, .internalError("Bridge is shutting down"))
        }
        sessions[id] = ActiveSession(
            id: id, session: session, lastUsed: now(), activeRequests: 1,
            notificationStreams: 0)
        session.setSessionID(id)
        await audit.log(
            event: "session_started",
            fields: ["session": id, "activeSessions": String(sessions.count)])
        if shuttingDown {
            sessions.removeValue(forKey: id)
            await session.close(sessionID: id)
            return .error(statusCode: 503, .internalError("Bridge is shutting down"))
        }
        return tracked(response, sessionID: id, isNotificationStream: false)
    }

    private static func isInitialize(_ body: Data?) -> Bool {
        guard let body,
            let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return false }
        return message["method"] as? String == "initialize"
    }

    /// SSEストリーム終了時に処理中カウントを減らす。
    private nonisolated func tracked(_ response: MCP.HTTPResponse, sessionID: String, isNotificationStream: Bool) -> MCP.HTTPResponse {
        guard case .stream(let events) = response.body else {
            Task {
                await self.finished(sessionID: sessionID, isNotificationStream: isNotificationStream)
            }
            return response
        }
        let forwarded = Self.forward(events, limit: Self.streamBufferLimit) {
            await self.finished(sessionID: sessionID, isNotificationStream: isNotificationStream)
        }
        var copy = response
        copy.body = .stream(forwarded)
        return copy
    }

    /// SSEチャンクを上限付きバッファで転送する。
    ///
    /// SDKの `HTTPResponse.Body.stream` は `AsyncThrowingStream` 固定で、
    /// 下流の読み取りに合わせた真のバックプレッシャーは組めない。
    /// 代わりにバッファに上限を設け、超過したらメッセージを黙って
    /// 落とさずエラーで明示的に終了する（クライアントは切断を検知できる）。
    static func forward(_ events: AsyncThrowingStream<Data, Swift.Error>, limit: Int, onFinish: @escaping @Sendable () async -> Void) -> AsyncThrowingStream<Data, Swift.Error> {
        let (forwarded, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream(
            bufferingPolicy: .bufferingOldest(limit))
        let forwarding = Task {
            do {
                for try await chunk in events {
                    if case .dropped = continuation.yield(chunk) {
                        continuation.finish(throwing: BridgeStreamError.bufferOverflow(limit: limit))
                        break
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            await onFinish()
        }
        continuation.onTermination = { _ in forwarding.cancel() }
        return forwarded
    }

    /// ツール完了時に lastUsed を更新する。
    private func touch(sessionID: String) {
        guard var current = sessions[sessionID] else { return }
        current.lastUsed = now()
        sessions[sessionID] = current
    }

    private func finished(sessionID: String, isNotificationStream: Bool) {
        guard var current = sessions[sessionID] else { return }
        if isNotificationStream {
            current.notificationStreams = max(0, current.notificationStreams - 1)
        } else {
            current.activeRequests = max(0, current.activeRequests - 1)
            current.lastUsed = now()
        }
        sessions[sessionID] = current
    }

    /// 上流プロセスが終了していたらそのセッションだけ解放し、
    /// 次の initialize を受け付ける。処理中のリクエストがある間は
    /// その完了を待つが、通知待ちSSE接続は解放を妨げない。
    func dropDeadSessionsIfNeeded() async {
        // 削除対象の確定と辞書からの削除は await のない区間で行い、
        // actor再入で状態が変わる余地をなくす。
        var closing: [ActiveSession] = []
        for (id, current) in sessions
        where current.activeRequests == 0 && !current.session.hasRunningToolCalls
            && !current.session.isUpstreamRunning
        {
            closing.append(current)
            sessions.removeValue(forKey: id)
        }
        for active in closing {
            await audit.log(event: "session_upstream_dead", fields: ["session": active.id])
            await active.session.close(sessionID: active.id)
        }
    }

    func reapIdle() async {
        await dropDeadSessionsIfNeeded()
        let currentTime = now()
        // 通知待ちSSE接続だけでは延命しない。判定と削除は await なしで行う。
        var closing: [ActiveSession] = []
        for (id, current) in sessions
        where current.activeRequests == 0
            && !current.session.hasRunningToolCalls
            && currentTime.timeIntervalSince(current.lastUsed) > TimeInterval(config.idleTimeoutSeconds)
        {
            closing.append(current)
            sessions.removeValue(forKey: id)
        }
        for active in closing {
            await audit.log(event: "session_idle_timeout", fields: ["session": active.id])
            await active.session.close(sessionID: active.id)
        }
    }
}

/// SSE転送バッファが上限を超えた。ストリームはエラーで終了する。
enum BridgeStreamError: Error, CustomStringConvertible {
    case bufferOverflow(limit: Int)

    var description: String {
        switch self {
        case .bufferOverflow(let limit):
            return "SSE転送バッファが上限（\(limit)チャンク）を超えたためストリームを終了しました"
        }
    }
}
