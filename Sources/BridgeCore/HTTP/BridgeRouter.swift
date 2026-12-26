import Foundation
import MCP

/// セッション振り分けルーター。同時セッション数は設定 `maxSessions` まで。
///
/// - `initialize` POST でセッション（上流接続＋HTTP側サーバー）を作る
/// - 以降は `Mcp-Session-Id` で振り分ける
/// - `DELETE` とアイドルタイムアウトでセッションを閉じる
/// - セッションごとに上流を1つ起動するので、1セッションの上流が
///   死んでも他セッションには影響しない
///
/// セッション状態の遷移は `SessionRegistry` に集約し、ここでは
/// 非同期処理（初期化、close、監査ログ）だけを行う。
public actor BridgeRouter {
    private let config: BridgeConfig
    private let audit: AuditLog
    /// セッション初期化（上流接続＋初回ツール同期）全体の上限時間。
    private let initializationTimeout: Duration
    /// アイドル判定用の単調時計。壁時計の変更でセッションが
    /// 早期回収されたり延命されたりしないよう ContinuousClock を使う。
    private let clock = ContinuousClock()
    /// 現在時刻の取得。アイドル判定のテストで時間を進められるよう注入可能にする。
    private let now: @Sendable () -> ContinuousClock.Instant
    private let originValidator: BridgeOriginValidator
    private var registry = SessionRegistry<BridgeSession>()
    private var reaperTask: Task<Void, Never>?
    /// 初期化中タスクのハンドル。shutdown 時のキャンセルと完了待ちに使う。
    /// セッション枠の消費数（registry 側）とは別に保持する。
    private var startingTasks: [UUID: Task<MCP.HTTPResponse, Never>] = [:]
    private var shutdownTask: Task<Void, Never>?

    public init(config: BridgeConfig, audit: AuditLog, initializationTimeout: Duration = .seconds(60), now: (@Sendable () -> ContinuousClock.Instant)? = nil) {
        self.config = config
        self.audit = audit
        self.initializationTimeout = initializationTimeout
        let clock = self.clock
        self.now = now ?? { clock.now }
        self.originValidator = BridgeOriginValidator(
            port: config.port, extraAllowedHosts: [config.listenHost])
    }

    /// テスト用: 現在のセッション数。
    var activeSessionCount: Int { registry.count }

    public func start() {
        reaperTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    // キャンセルで起こされた場合は回収せずに終了する。
                    // sleep が投げるのは CancellationError のみ。
                    break
                }
                await self?.reapIdle()
            }
        }
    }

    public func shutdown() async {
        // 複数回呼ばれても同じ shutdown の完了を待つ。
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        let task = Task { await self.performShutdown() }
        shutdownTask = task
        await task.value
    }

    private func performShutdown() async {
        // 初期化中の initialize をキャンセルし、タスクハンドルで完了まで待つ。
        // 待たないと shutdown 完了後にセッションが登録されて残る。
        // 初期化自体にもタイムアウトがあるため、待ちは有界。
        // 予約からタスク登録までは await がないため、ここで取りこぼさない。
        registry.beginShutdown()
        let starting = Array(startingTasks.values)
        reaperTask?.cancel()
        for task in starting {
            task.cancel()
        }
        for task in starting {
            _ = await task.value
        }
        let closing = registry.drainSessions()
        // 上流が SIGTERM に応じないと1セッション約5秒かかるため並列に閉じる。
        await withTaskGroup(of: Void.self) { group in
            for entry in closing {
                group.addTask { await entry.session.close(sessionID: entry.id) }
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
            // GETは通知待ちSSE接続。処理中リクエストとは別に数え、
            // lastUsed も更新しない（通知接続だけではセッションを延命しない）。
            // Last-Event-ID 付き再接続は結果を受け取りに来ているので延命する。
            let isNotificationStream = request.method == "GET"
            let kind: SessionRegistry<BridgeSession>.RequestKind =
                isNotificationStream
                ? .notificationStream(
                    extendIdle: request.headers.keys.contains(where: { $0.lowercased() == "last-event-id" }))
                : .active
            guard let session = registry.beginRequest(id: sessionID, kind: kind, now: now()) else {
                return .error(statusCode: 404, .invalidRequest("Session not found"))
            }
            let response = await session.handle(request)
            if request.method == "DELETE", response.statusCode == 200 {
                registry.remove(id: sessionID)
                await session.close(sessionID: sessionID)
                return response
            }
            return tracked(
                response, sessionID: sessionID, isNotificationStream: isNotificationStream)
        }

        guard request.method == "POST", Self.isInitialize(request.body) else {
            return .error(
                statusCode: 400, .invalidRequest("Missing Mcp-Session-Id; send initialize first"))
        }
        guard !registry.isShuttingDown else {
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
        let taskID = UUID()
        switch registry.reserve(id: taskID, maxSessions: config.maxSessions) {
        case .shuttingDown:
            return .error(statusCode: 503, .internalError("Bridge is shutting down"))
        case .limitReached:
            return .error(
                statusCode: 503,
                .internalError("Session limit reached (maxSessions: \(config.maxSessions))"))
        case .reserved:
            break
        }

        // 予約からタスクハンドルの登録までは await がないため、
        // shutdown が初期化タスクを取りこぼすことはない。
        let task = Task { await self.initializeSession(request, taskID: taskID) }
        startingTasks[taskID] = task
        let response = await task.value
        startingTasks.removeValue(forKey: taskID)
        registry.finishStarting(id: taskID)
        return response
    }

    /// initialize 1件分の処理。shutdown からキャンセルされるため、
    /// 登録の直前など await の後では必ず shuttingDown を再確認する。
    private func initializeSession(_ request: MCP.HTTPRequest, taskID: UUID) async -> MCP.HTTPResponse {
        let session: BridgeSession
        do {
            session = try await BridgeSession.start(config: config, audit: audit, initializationTimeout: initializationTimeout)
        } catch {
            if registry.isShuttingDown || error is CancellationError {
                return .error(statusCode: 503, .internalError("Bridge is shutting down"))
            }
            await audit.log(event: "session_start_failed", fields: ["error": String(describing: error)])
            return .error(statusCode: 502, .internalError("Upstream connection failed: \(error)"))
        }

        if registry.isShuttingDown || Task.isCancelled {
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
        // await の間に shutdown が始まっていたら登録しない（register が判定する）。
        // ここから登録までは await がないため、shutdown と競合しない。
        guard !Task.isCancelled, registry.register(id: id, session: session, now: now(), startingID: taskID) else {
            await session.close()
            return .error(statusCode: 503, .internalError("Bridge is shutting down"))
        }
        session.setSessionID(id)
        await audit.log(
            event: "session_started",
            fields: ["session": id, "activeSessions": String(registry.count)])
        if registry.isShuttingDown {
            registry.remove(id: id)
            await session.close(sessionID: id)
            return .error(statusCode: 503, .internalError("Bridge is shutting down"))
        }
        return tracked(response, sessionID: id, isNotificationStream: false)
    }

    private static func isInitialize(_ body: Data?) -> Bool {
        // JSON として読めない本文は initialize ではない。エラー応答自体は
        // 後段のトランスポートが返すため、ここでは判定だけ行う。
        guard let body else { return false }
        let message: [String: Any]
        do {
            guard let parsed = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
            message = parsed
        } catch {
            return false
        }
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
        let forwarded = SSEForwarder.forward(events, limit: SSEForwarder.bufferLimit) {
            await self.finished(sessionID: sessionID, isNotificationStream: isNotificationStream)
        }
        var copy = response
        copy.body = .stream(forwarded)
        return copy
    }

    /// ツール完了時に lastUsed を更新する。
    private func touch(sessionID: String) {
        registry.touch(id: sessionID, now: now())
    }

    private func finished(sessionID: String, isNotificationStream: Bool) {
        registry.finishRequest(id: sessionID, isNotificationStream: isNotificationStream, now: now())
    }

    /// 上流プロセスが終了していたらそのセッションだけ解放し、
    /// 次の initialize を受け付ける。処理中のリクエストがある間は
    /// その完了を待つが、通知待ちSSE接続は解放を妨げない。
    func dropDeadSessionsIfNeeded() async {
        // 削除対象の確定と辞書からの削除は await のない区間で行い、
        // actor再入で状態が変わる余地をなくす。
        let closing = registry.extractDeadSessions(
            hasRunningToolCalls: { $0.hasRunningToolCalls },
            isUpstreamRunning: { $0.isUpstreamRunning })
        for entry in closing {
            await audit.log(event: "session_upstream_dead", fields: ["session": entry.id])
            await entry.session.close(sessionID: entry.id)
        }
    }

    func reapIdle() async {
        await dropDeadSessionsIfNeeded()
        // 通知待ちSSE接続だけでは延命しない。判定と削除は await なしで行う。
        let closing = registry.extractIdleSessions(
            now: now(), idleTimeout: .seconds(config.idleTimeoutSeconds),
            hasRunningToolCalls: { $0.hasRunningToolCalls })
        for entry in closing {
            await audit.log(event: "session_idle_timeout", fields: ["session": entry.id])
            await entry.session.close(sessionID: entry.id)
        }
    }
}
