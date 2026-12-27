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
    /// アイドル回収の実行間隔。テストで短縮できるよう注入可能にする。
    private let reaperInterval: Duration
    /// 初期化中タスクのハンドル。shutdown 時のキャンセルと完了待ちに使う。
    /// セッション枠の消費数（registry 側）とは別に保持する。
    private var startingTasks: [UUID: Task<MCP.HTTPResponse, Never>] = [:]
    /// registry から外したセッションの終了タスク（監査＋close）。
    /// 削除と同じ await のない区間で登録し、shutdown が完了まで待つ。
    /// DELETE・回収の途中で shutdown が始まっても、上流プロセスが
    /// 残ったまま shutdown が完了することはない。
    private var closingTasks: [UUID: Task<Void, Never>] = [:]
    private var shutdownTask: Task<Void, Never>?

    public init(config: BridgeConfig, audit: AuditLog, initializationTimeout: Duration = .seconds(60), now: (@Sendable () -> ContinuousClock.Instant)? = nil, reaperInterval: Duration = .seconds(30)) {
        self.config = config
        self.audit = audit
        self.initializationTimeout = initializationTimeout
        self.reaperInterval = reaperInterval
        let clock = self.clock
        self.now = now ?? { clock.now }
        self.originValidator = BridgeOriginValidator(
            port: config.port, extraAllowedHosts: [config.listenHost]
        )
    }

    /// テスト用: 現在のセッション数。
    var activeSessionCount: Int { registry.count }

    public func start() {
        // 二重開始と shutdown 後の開始は無視する（回収タスクを増やさない）。
        guard reaperTask == nil, shutdownTask == nil, !registry.isShuttingDown else { return }
        let interval = reaperInterval
        reaperTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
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
        reaperTask?.cancel()
        // 初期化タスク・回収タスク・終了タスクがすべて空になるまで繰り返す。
        // 待機中に DELETE や回収、登録直後の initialize が新たに終了タスクを
        // 登録しても、次周で拾って完了まで待つ。
        while true {
            // 登録済みセッションを取り除き、同じ await のない区間で
            // 終了タスクへ登録する（close は並列に進む）。
            let drained = registry.drainSessions()
            registerClosingSessions(drained.map { (id: $0.id, session: $0.session, auditEvent: nil) })
            let starting = startingTasks
            let reaper = reaperTask
            let closing = Array(closingTasks.values)
            if starting.isEmpty, reaper == nil, closing.isEmpty {
                return
            }
            for task in starting.values {
                task.cancel()
            }
            for (id, task) in starting {
                _ = await task.value
                // handle 側でも取り除くが、完了済みを次周で再び待たないよう
                // ここでも取り除く（取り除きは冪等）。
                startingTasks.removeValue(forKey: id)
            }
            if let reaper {
                await reaper.value
                if reaperTask != nil {
                    reaperTask = nil
                }
            }
            // 終了タスク同士は並列に進んでいるため、順に待っても全体は
            // 最も遅い1件の時間で終わる。
            for task in closing {
                await task.value
            }
        }
    }

    /// registry から外したセッションの監査＋closeを終了タスクとして登録し、
    /// そのタスク群を返す。呼び出し側は削除と同じ await のない区間で呼び、
    /// 全件登録してから待つこと（shutdown が取りこぼさないため）。
    @discardableResult
    private func registerClosingSessions(_ entries: [(id: String, session: BridgeSession, auditEvent: String?)]) -> [Task<Void, Never>] {
        var tasks: [Task<Void, Never>] = []
        for entry in entries {
            let closingID = UUID()
            let audit = self.audit
            let session = entry.session
            let sessionID = entry.id
            let auditEvent = entry.auditEvent
            let task = Task.detached { [weak self] in
                if let auditEvent {
                    await audit.log(event: auditEvent, fields: ["session": sessionID])
                }
                await session.close(sessionID: sessionID)
                await self?.finishClosing(id: closingID)
            }
            closingTasks[closingID] = task
            tasks.append(task)
        }
        return tasks
    }

    private func finishClosing(id: UUID) {
        closingTasks.removeValue(forKey: id)
    }

    /// 登録済みの終了タスク群の完了を待つ。タスク同士は並列に進む。
    private func awaitClosing(_ tasks: [Task<Void, Never>]) async {
        for task in tasks {
            await task.value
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
                    extendIdle: request.headers.keys.contains(where: { $0.lowercased() == "last-event-id" })
                )
                : .active
            guard let session = registry.beginRequest(id: sessionID, kind: kind, now: now()) else {
                return .error(statusCode: 404, .invalidRequest("Session not found"))
            }
            let response = await session.handle(request)
            if request.method == "DELETE", response.statusCode == 200 {
                // 削除と終了タスク登録は await のない区間で行い、途中で
                // shutdown が始まっても close の完了まで待たせる。
                // shutdown の drain が先に取り除いていた場合はそちらが待つ。
                if let entry = registry.remove(id: sessionID) {
                    let tasks = registerClosingSessions([(id: entry.id, session: entry.session, auditEvent: nil)])
                    await awaitClosing(tasks)
                }
                return response
            }
            return tracked(
                response, sessionID: sessionID, isNotificationStream: isNotificationStream
            )
        }

        guard request.method == "POST", Self.isInitialize(request.body) else {
            return .error(
                statusCode: 400, .invalidRequest("Missing Mcp-Session-Id; send initialize first")
            )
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
                .internalError("Session limit reached (maxSessions: \(config.maxSessions))")
            )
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
            fields: ["session": id, "activeSessions": String(registry.count)]
        )
        if registry.isShuttingDown {
            // 監査ログの await 中に shutdown が始まった場合。削除と
            // 終了タスク登録は await のない区間で行う。drain が先に
            // 取り除いていた場合は shutdown 側が close を待つ。
            if let entry = registry.remove(id: id) {
                let tasks = registerClosingSessions([(id: entry.id, session: entry.session, auditEvent: nil)])
                await awaitClosing(tasks)
            }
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
        // 削除対象の確定・辞書からの削除・終了タスク登録は await のない
        // 区間で行い、actor再入で状態が変わる余地をなくす。全件登録して
        // から並列に完了を待つ。
        let closing = registry.extractDeadSessions(
            hasRunningToolCalls: { $0.hasRunningToolCalls },
            isUpstreamRunning: { $0.isUpstreamRunning }
        )
        let tasks = registerClosingSessions(
            closing.map { (id: $0.id, session: $0.session, auditEvent: "session_upstream_dead") }
        )
        await awaitClosing(tasks)
    }

    func reapIdle() async {
        await dropDeadSessionsIfNeeded()
        // 通知待ちSSE接続だけでは延命しない。判定・削除・終了タスク登録は
        // await なしで行い、全件登録してから並列に完了を待つ。
        let closing = registry.extractIdleSessions(
            now: now(), idleTimeout: .seconds(config.idleTimeoutSeconds),
            hasRunningToolCalls: { $0.hasRunningToolCalls }
        )
        let tasks = registerClosingSessions(
            closing.map { (id: $0.id, session: $0.session, auditEvent: "session_idle_timeout") }
        )
        await awaitClosing(tasks)
    }
}
