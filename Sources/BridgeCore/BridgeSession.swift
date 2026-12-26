import Foundation
import MCP
import Synchronization

/// HTTPセッション1つ分。HTTP側 `Server` と上流 `Client` を結び、ツールを中継する。
public actor BridgeSession {
    public let server: Server
    public let transport: StatefulHTTPServerTransport
    private let upstream: UpstreamConnection
    private let mapper: PathMapper
    private let toolFilter: ToolFilter
    private let audit: AuditLog
    /// tools/list 同期全体の上限時間。初回は初期化全体の残り時間で短縮される。
    private let toolSyncTimeout: Duration
    private var registrations: [String: Server.ToolRegistration] = [:]
    private var registeredTools: [String: Tool] = [:]
    private var syncing = false
    private var syncPending = false
    private var syncWaiters: [CheckedContinuation<Void, any Error>] = []
    private var closed = false
    /// 進捗通知の引き当て。上流用トークン → 下流の HandlerContext。
    private var progressContexts: [ProgressToken: Server.HandlerContext] = [:]
    /// 実行中ツール数。ルーターの回収判定を await なしで行うためMutexで守る。
    private let runningToolCounter = RunningToolCounter()
    /// 監査ログ用のセッションID（initialize 後にルーターが設定する）。
    private let sessionIDBox = SessionIDBox()
    /// ツール完了時に lastUsed を更新するためのコールバック（ルーターが設定）。
    private var onToolFinished: (@Sendable () async -> Void)?

    /// 実行中のツールがあるか。切断後も上流で動き続けるビルドを
    /// アイドル回収で殺さないため、ルーターが同期的に参照する。
    public nonisolated var hasRunningToolCalls: Bool { runningToolCounter.count > 0 }

    public nonisolated func setSessionID(_ id: String) { sessionIDBox.set(id) }

    public func setOnToolFinished(_ callback: @escaping @Sendable () async -> Void) {
        onToolFinished = callback
    }

    /// 上流の生存状態。`upstream` は不変で内部はMutexで守られるため、
    /// actorを経由せず同期的に読める（ルーターの削除判定をawaitなしで行うため）。
    public nonisolated var isUpstreamRunning: Bool { upstream.isRunning }

    private init(server: Server, transport: StatefulHTTPServerTransport, upstream: UpstreamConnection, mapper: PathMapper, toolFilter: ToolFilter, audit: AuditLog, toolSyncTimeout: Duration) {
        self.server = server
        self.transport = transport
        self.upstream = upstream
        self.mapper = mapper
        self.toolFilter = toolFilter
        self.audit = audit
        self.toolSyncTimeout = toolSyncTimeout
    }

    /// 上流へ接続し、ツール一覧を取得してHTTP側サーバーへ登録してから開始する。
    ///
    /// 接続から初回ツール同期までを `initializationTimeout` 以内に収める。
    /// tools/list が応答しない上流でセッション枠（starting）が
    /// 解放されないままになるのを防ぐ。tools/call には適用しない
    /// （ビルド等が長時間かかるため）。
    public static func start(config: BridgeConfig, audit: AuditLog, initializationTimeout: Duration = .seconds(60)) async throws -> BridgeSession {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: initializationTimeout)
        func remaining() -> Duration { clock.now.duration(to: deadline) }
        let upstream = try await UpstreamConnection.connect(config: config, audit: audit, timeout: max(remaining(), .zero))
        let mapper = PathMapper(
            mappings: config.pathMappings,
            disableResultTextPathMappingTools: config.disableResultTextPathMappingTools)
        // 上流の instructions を下流へ中継する。capabilities はツール0件でも
        // tools を宣言できるよう明示する（後から list_changed で増えても使える）。
        let server = Server(
            name: "xcode-mcp-http-bridge", version: "0.1.0",
            instructions: upstream.instructions,
            capabilities: Server.Capabilities(tools: .init(listChanged: true)))
        let transport = StatefulHTTPServerTransport(
            validators: [
                BridgeOriginValidator(port: config.port, extraAllowedHosts: [config.listenHost]),
                AcceptHeaderValidator(mode: .requiresEventStream),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
                SessionValidator(),
            ]
        )
        let session = BridgeSession(server: server, transport: transport, upstream: upstream, mapper: mapper, toolFilter: config.toolFilter, audit: audit, toolSyncTimeout: initializationTimeout)
        do {
            // ツール0件のまま開始しても tools/list が「メソッドなし」にならないよう、
            // ダミーを登録して既定ハンドラーを入れさせ、すぐ外す。
            let dummy = await server.addTool(
                Tool(
                    name: "__bridge_placeholder__", description: "placeholder",
                    inputSchema: ["type": "object", "properties": [:]])
            ) { _, _ in .text("") }
            await dummy.remove()
            // 変更通知・進捗通知を取りこぼさないよう、ハンドラー登録を初回同期より先に行う。
            // 通知側が先に同期を始めた場合、syncTools() はその完了まで待つ。
            await session.observeToolListChanges()
            await session.observeProgress()
            try await session.syncTools(timeout: max(remaining(), .zero))
            guard remaining() > .zero else { throw ToolSyncError.timeout }
            try await server.start(transport: transport)
        } catch {
            if case ToolSyncError.timeout = error {
                await audit.log(event: "session_initialization_timeout", fields: ["timeoutSeconds": String(initializationTimeout.components.seconds)])
            }
            await upstream.close()
            throw error
        }
        return session
    }

    /// 上流の tools/list を全ページ取得し、HTTP側の登録を同期する。
    /// 追加・置換はSDKが list_changed 通知を送る。消えたツールは登録解除する。
    func syncTools(timeout: Duration? = nil) async throws {
        let timeout = timeout ?? toolSyncTimeout
        // list_changed が連続しても同期を重ねない。実行中なら、完了後にもう一度
        // 回すよう予約し、その同期（再実行分を含む）の完了まで待つ。
        // 失敗は待機者にも伝える（初回同期が失敗したのにツール空の
        // セッションが始まるのを防ぐ）。
        if syncing {
            syncPending = true
            try await withCheckedThrowingContinuation { syncWaiters.append($0) }
            return
        }
        syncing = true
        var failure: (any Error)?
        repeat {
            syncPending = false
            do {
                try await syncToolsOnce(timeout: timeout)
                failure = nil
            } catch {
                failure = error
                // 予約があれば、失敗後でも1回は再実行する。
                if !syncPending { break }
            }
        } while syncPending
        syncing = false
        let waiters = syncWaiters
        syncWaiters = []
        for waiter in waiters {
            if let failure {
                waiter.resume(throwing: failure)
            } else {
                waiter.resume()
            }
        }
        if let failure { throw failure }
    }

    /// tools/list の最大ページ数。cursor が進まない上流で無限に回るのを防ぐ。
    static let maxToolListPages = 100

    private func syncToolsOnce(timeout: Duration) async throws {
        var tools: [Tool] = []
        var cursor: String? = nil
        var seenCursors: Set<String> = []
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        for _ in 0..<Self.maxToolListPages {
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { throw ToolSyncError.timeout }
            // ページごとに残り時間を上限として渡す。SDKがタイムアウト時に
            // 待機中リクエストをキャンセルする（tools/call には付けない）。
            let page: ListTools.Result
            do {
                page = try await upstream.client.send(ListTools.request(.init(cursor: cursor))).value(timeout: remaining)
            } catch is RequestTimeoutError {
                throw ToolSyncError.timeout
            }
            tools.append(contentsOf: page.tools)
            guard let nextCursor = page.nextCursor else {
                cursor = nil
                break
            }
            guard seenCursors.insert(nextCursor).inserted else {
                throw ToolSyncError.repeatedCursor(nextCursor)
            }
            cursor = nextCursor
        }
        if cursor != nil {
            throw ToolSyncError.tooManyPages(limit: Self.maxToolListPages)
        }

        // 許可されていないツールは登録しない（tools/list に出さない）。
        // list_changed での再同期でも同じ判定を適用する。
        let upstreamCount = tools.count
        tools = tools.filter { toolFilter.isAllowed($0.name) }
        let currentNames = Set(tools.map(\.name))
        for (name, registration) in registrations where !currentNames.contains(name) {
            await registration.remove()
            registrations.removeValue(forKey: name)
            registeredTools.removeValue(forKey: name)
        }

        for tool in tools where registeredTools[tool.name] != tool {
            let upstream = self.upstream
            let mapper = self.mapper
            let audit = self.audit
            let toolName = tool.name
            registeredTools[toolName] = tool
            let counter = runningToolCounter
            let sessionIDBox = sessionIDBox
            registrations[toolName] = await server.addTool(tool) { [weak self] arguments, context in
                let mappedArguments = arguments.mapValues { mapper.mapValueToHost($0) }
                let started = Date()
                let callID = UUID().uuidString
                var auditFields: [String: String] = ["tool": toolName, "call": callID, "requestID": String(describing: context.requestID)]
                if let sessionID = sessionIDBox.get() { auditFields["session"] = sessionID }
                await audit.log(event: "tool_call", fields: auditFields.merging(["arguments": Self.jsonString(mappedArguments)]) { $1 })
                // 進捗通知の中継。下流のトークンをそのまま使わず、呼び出しごとに
                // 上流用トークンを発行して引き当てる（衝突回避）。
                var upstreamToken: ProgressToken?
                if context.meta?.progressToken != nil {
                    let token = ProgressToken.string("bridge-\(callID)")
                    upstreamToken = token
                    await self?.registerProgressContext(token, context: context)
                }
                counter.increment()
                do {
                    let result = try await upstream.client.callTool(
                        name: toolName, arguments: mappedArguments,
                        meta: upstreamToken.map { Metadata(progressToken: $0) })
                    counter.decrement()
                    if let upstreamToken { await self?.unregisterProgressContext(upstreamToken) }
                    await self?.toolFinished()
                    await audit.log(
                        event: "tool_result",
                        fields: auditFields.merging(["isError": String(result.isError), "durationMs": String(Int(Date().timeIntervalSince(started) * 1000))]) { $1 }
                    )
                    return mapper.mapResultToContainer(result, toolName: toolName)
                } catch is CancellationError {
                    counter.decrement()
                    if let upstreamToken { await self?.unregisterProgressContext(upstreamToken) }
                    await self?.toolFinished()
                    await audit.log(event: "tool_cancelled", fields: auditFields.merging(["durationMs": String(Int(Date().timeIntervalSince(started) * 1000))]) { $1 })
                    throw CancellationError()
                } catch {
                    counter.decrement()
                    if let upstreamToken { await self?.unregisterProgressContext(upstreamToken) }
                    await self?.toolFinished()
                    await audit.log(
                        event: "tool_error",
                        fields: auditFields.merging(["error": String(describing: error), "durationMs": String(Int(Date().timeIntervalSince(started) * 1000))]) { $1 }
                    )
                    throw mapper.mapErrorToContainer(error)
                }
            }
        }
        await audit.log(event: "tools_synced", fields: ["count": String(tools.count), "filteredOut": String(upstreamCount - tools.count)])
    }

    private func registerProgressContext(_ token: ProgressToken, context: Server.HandlerContext) {
        progressContexts[token] = context
    }

    private func unregisterProgressContext(_ token: ProgressToken) {
        progressContexts.removeValue(forKey: token)
    }

    private func toolFinished() async {
        await onToolFinished?()
    }

    /// 上流の進捗通知を、発行したトークンで引き当てて下流へ送る。
    private func observeProgress() async {
        await upstream.client.addNotificationHandler(for: ProgressNotification.self) {
            [weak self] message in
            guard let self else { return }
            await self.forwardProgress(message.params)
        }
    }

    private func forwardProgress(_ params: ProgressNotification.Parameters) async {
        guard let context = progressContexts[params.progressToken] else { return }
        let message = params.message.map { mapper.mapTextToContainer($0) }
        try? await context.reportProgress(params.progress, total: params.total, message: message)
    }

    private func observeToolListChanges() async {
        await upstream.client.addNotificationHandler(for: ToolListChangedNotification.self) {
            [weak self] _ in
            guard let self else { return }
            do {
                try await self.syncTools()
            } catch {
                await self.audit.log(
                    event: "tools_sync_failed", fields: ["error": String(describing: error)])
            }
        }
    }

    public func handle(_ request: MCP.HTTPRequest) async -> MCP.HTTPResponse {
        // 許可されていないツールへの call は、登録されていないためSDK側でも
        // エラーになるが、監査ログに残すためここで明示的に弾く。
        if request.method == "POST", let denied = Self.deniedToolCall(request.body, filter: toolFilter) {
            var fields = ["tool": denied.name, "call": UUID().uuidString]
            if let sessionID = sessionIDBox.get() { fields["session"] = sessionID }
            if let id = denied.id { fields["requestID"] = String(describing: id) }
            await audit.log(event: "tool_denied", fields: fields)
            return .error(statusCode: 200, .invalidParams("Tool not allowed: \(denied.name)"), id: denied.id)
        }
        return await transport.handleRequest(request)
    }

    /// tools/call で許可されていないツール名とリクエストIDを取り出す。
    private static func deniedToolCall(_ body: Data?, filter: ToolFilter) -> (name: String, id: MCP.ID?)? {
        guard let body,
            let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            message["method"] as? String == "tools/call",
            let params = message["params"] as? [String: Any],
            let name = params["name"] as? String,
            !filter.isAllowed(name)
        else { return nil }
        let id: MCP.ID?
        switch message["id"] {
        case let string as String:
            id = .string(string)
        case let number as NSNumber:
            id = .number(number.intValue)
        default:
            id = nil
        }
        return (name, id)
    }

    public func close(sessionID: String? = nil) async {
        guard !closed else { return }
        closed = true
        await server.stop()
        await upstream.close()
        await audit.log(
            event: "session_closed",
            fields: sessionID.map { ["session": $0] } ?? [:])
    }

    private static func jsonString(_ arguments: [String: Value]) -> String {
        guard let data = try? JSONEncoder().encode(arguments),
            let string = String(data: data, encoding: .utf8)
        else { return "{}" }
        return string
    }
}

/// 実行中ツール数のカウンタ。ルーターが同期的に読むためMutexで守る。
final class RunningToolCounter: Sendable {
    private let value = Mutex(0)

    var count: Int { value.withLock { $0 } }
    func increment() { value.withLock { $0 += 1 } }
    func decrement() { value.withLock { $0 = max(0, $0 - 1) } }
}

/// ツール同期の失敗。初期化時はセッション開始失敗として扱う。
enum ToolSyncError: Error, CustomStringConvertible {
    case timeout
    case repeatedCursor(String)
    case tooManyPages(limit: Int)

    var description: String {
        switch self {
        case .timeout:
            return "tools/list がタイムアウトしました"
        case .repeatedCursor(let cursor):
            return "tools/list の cursor が繰り返されました: \(cursor)"
        case .tooManyPages(let limit):
            return "tools/list のページ数が上限（\(limit)）を超えました"
        }
    }
}

/// セッションIDの受け渡し用ホルダ（監査ログ用）。
final class SessionIDBox: Sendable {
    private let value = Mutex<String?>(nil)

    func set(_ id: String) { value.withLock { $0 = id } }
    func get() -> String? { value.withLock { $0 } }
}
