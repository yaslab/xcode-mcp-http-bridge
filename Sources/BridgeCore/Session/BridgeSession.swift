import Foundation
import MCP

/// HTTPセッション1つ分。HTTP側 `Server` と上流 `Client` を結び、ツールを中継する。
public actor BridgeSession {
    public let server: Server
    public let transport: StatefulHTTPServerTransport
    private let upstream: UpstreamConnection
    private let invoker: ToolInvoker
    private let toolFilter: ToolFilter
    private let audit: AuditLog
    private let synchronizer: ToolSynchronizer
    /// 終了処理のタスク。並行して close が呼ばれても同じ終了完了まで待つ。
    private var closeTask: Task<Void, Never>?

    /// 実行中のツールがあるか。切断後も上流で動き続けるビルドを
    /// アイドル回収で殺さないため、ルーターが同期的に参照する。
    public nonisolated var hasRunningToolCalls: Bool { invoker.hasRunningToolCalls }

    public nonisolated func setSessionID(_ id: String) { invoker.setSessionID(id) }

    public func setOnToolFinished(_ callback: @escaping @Sendable () async -> Void) {
        invoker.setOnToolFinished(callback)
    }

    /// 上流の生存状態。`upstream` は不変で内部はMutexで守られるため、
    /// actorを経由せず同期的に読める（ルーターの削除判定をawaitなしで行うため）。
    public nonisolated var isUpstreamRunning: Bool { upstream.isRunning }

    private init(server: Server, transport: StatefulHTTPServerTransport, upstream: UpstreamConnection, invoker: ToolInvoker, toolFilter: ToolFilter, audit: AuditLog, synchronizer: ToolSynchronizer) {
        self.server = server
        self.transport = transport
        self.upstream = upstream
        self.invoker = invoker
        self.toolFilter = toolFilter
        self.audit = audit
        self.synchronizer = synchronizer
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
            disableResultTextPathMappingTools: config.disableResultTextPathMappingTools
        )
        // 上流の instructions を下流へ中継する。capabilities はツール0件でも
        // tools を宣言できるよう明示する（後から list_changed で増えても使える）。
        let server = Server(
            name: BridgeInfo.name, version: BridgeInfo.version,
            instructions: upstream.instructions,
            capabilities: Server.Capabilities(tools: .init(listChanged: true))
        )
        let transport = StatefulHTTPServerTransport(
            validators: [
                BridgeOriginValidator(port: config.port, extraAllowedHosts: [config.listenHost]),
                AcceptHeaderValidator(mode: .requiresEventStream),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
                SessionValidator(),
            ]
        )
        let invoker = ToolInvoker(upstream: upstream, mapper: mapper, audit: audit)
        let synchronizer = ToolSynchronizer(server: server, upstream: upstream, invoker: invoker, toolFilter: config.toolFilter, audit: audit, toolSyncTimeout: initializationTimeout)
        let session = BridgeSession(server: server, transport: transport, upstream: upstream, invoker: invoker, toolFilter: config.toolFilter, audit: audit, synchronizer: synchronizer)
        do {
            // ツール0件のまま開始しても tools/list が「メソッドなし」にならないよう、
            // ダミーを登録して既定ハンドラーを入れさせ、すぐ外す。
            let dummy = await server.addTool(
                Tool(
                    name: "__bridge_placeholder__", description: "placeholder",
                    inputSchema: ["type": "object", "properties": [:]]
                )
            ) { _, _ in .text("") }
            await dummy.remove()
            // 変更通知・進捗通知を取りこぼさないよう、ハンドラー登録を初回同期より先に行う。
            // 通知側が先に同期を始めた場合、sync() はその完了まで待つ。
            await synchronizer.observeToolListChanges()
            await invoker.observeProgress()
            try await synchronizer.sync(timeout: max(remaining(), .zero))
            guard remaining() > .zero else { throw ToolSyncError.timeout }
            try await server.start(transport: transport)
        } catch {
            if case ToolSyncError.timeout = error {
                await audit.log(event: "session_initialization_timeout", fields: ["timeoutSeconds": String(initializationTimeout.components.seconds)])
            }
            await synchronizer.shutdown()
            await upstream.close()
            throw error
        }
        return session
    }

    public func handle(_ request: MCP.HTTPRequest) async -> MCP.HTTPResponse {
        // 許可されていないツールへの call は、登録されていないためSDK側でも
        // エラーになるが、監査ログに残すためここで明示的に弾く。
        if request.method == "POST", let denied = Self.deniedToolCall(request.body, filter: toolFilter) {
            var fields = ["tool": denied.name, "call": UUID().uuidString]
            if let sessionID = invoker.sessionID { fields["session"] = sessionID }
            if let id = denied.id { fields["requestID"] = String(describing: id) }
            await audit.log(event: "tool_denied", fields: fields)
            return .error(statusCode: 200, .invalidParams("Tool not allowed: \(denied.name)"), id: denied.id)
        }
        return await transport.handleRequest(request)
    }

    /// tools/call で許可されていないツール名とリクエストIDを取り出す。
    private static func deniedToolCall(_ body: Data?, filter: ToolFilter) -> (name: String, id: MCP.ID?)? {
        // JSON として読めない本文は対象外。エラー応答自体は後段の
        // トランスポートが返すため、ここでは判定だけ行う。
        guard let body else { return nil }
        let message: [String: Any]
        do {
            guard let parsed = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
            message = parsed
        } catch {
            return nil
        }
        guard message["method"] as? String == "tools/call",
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

    /// セッションを閉じる。並行・複数回呼ばれても、最初の呼び出しの
    /// 終了処理が完了するまで全員が待つ（途中で戻って上流プロセスが
    /// 残ったまま shutdown が完了するのを防ぐ）。
    public func close(sessionID: String? = nil) async {
        if let closeTask {
            await closeTask.value
            return
        }
        // タスク登録までは await がないため、並行呼び出しが二重に
        // 終了処理を始めることはない。
        let task = Task { await self.performClose(sessionID: sessionID) }
        closeTask = task
        await task.value
    }

    private func performClose(sessionID: String?) async {
        // 同期の待機者を先に解放し、終了後に登録が書き換わらないようにする。
        await synchronizer.shutdown()
        await server.stop()
        await upstream.close()
        await audit.log(
            event: "session_closed",
            fields: sessionID.map { ["session": $0] } ?? [:]
        )
    }
}
