import Foundation
import MCP

/// HTTPセッション1つ分。HTTP側 `Server` と上流 `Client` を結び、ツールを中継する。
public actor BridgeSession {
    public let server: Server
    public let transport: StatefulHTTPServerTransport
    private let upstream: UpstreamConnection
    private let mapper: PathMapper
    private let audit: AuditLog
    private var registrations: [String: Server.ToolRegistration] = [:]
    private var registeredTools: [String: Tool] = [:]
    private var syncing = false
    private var syncPending = false
    private var closed = false

    public var isUpstreamRunning: Bool { upstream.isRunning }

    private init(
        server: Server,
        transport: StatefulHTTPServerTransport,
        upstream: UpstreamConnection,
        mapper: PathMapper,
        audit: AuditLog
    ) {
        self.server = server
        self.transport = transport
        self.upstream = upstream
        self.mapper = mapper
        self.audit = audit
    }

    /// 上流へ接続し、ツール一覧を取得してHTTP側サーバーへ登録してから開始する。
    public static func start(config: BridgeConfig, audit: AuditLog) async throws -> BridgeSession {
        let upstream = try await UpstreamConnection.connect(config: config, audit: audit)
        let mapper = PathMapper(mappings: config.pathMappings)
        let server = Server(name: "xcode-mcp-http-bridge", version: "0.1.0")
        let transport = StatefulHTTPServerTransport(
            validators: [
                OriginValidator.localhost(port: config.port),
                AcceptHeaderValidator(mode: .requiresEventStream),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
                SessionValidator(),
            ]
        )
        let session = BridgeSession(
            server: server, transport: transport, upstream: upstream, mapper: mapper, audit: audit
        )
        do {
            try await session.syncTools()
            await session.observeToolListChanges()
            try await server.start(transport: transport)
        } catch {
            await upstream.close()
            throw error
        }
        await audit.log(event: "session_started")
        return session
    }

    /// 上流の tools/list を全ページ取得し、HTTP側の登録を同期する。
    /// 追加・置換はSDKが list_changed 通知を送る。消えたツールは登録解除する。
    func syncTools() async throws {
        // list_changed が連続しても同期を重ねない。実行中なら完了後にもう一度だけ回す。
        if syncing {
            syncPending = true
            return
        }
        syncing = true
        defer { syncing = false }
        repeat {
            syncPending = false
            try await syncToolsOnce()
        } while syncPending
    }

    private func syncToolsOnce() async throws {
        var tools: [Tool] = []
        var cursor: String? = nil
        repeat {
            let page = try await upstream.client.listTools(cursor: cursor)
            tools.append(contentsOf: page.tools)
            cursor = page.nextCursor
        } while cursor != nil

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
            registrations[toolName] = await server.addTool(tool) { arguments, _ in
                let mappedArguments = arguments.mapValues { mapper.mapValueToHost($0) }
                let started = Date()
                await audit.log(
                    event: "tool_call",
                    fields: [
                        "tool": toolName,
                        "arguments": Self.jsonString(mappedArguments),
                    ]
                )
                do {
                    let result = try await upstream.client.callTool(name: toolName, arguments: mappedArguments)
                    await audit.log(
                        event: "tool_result",
                        fields: [
                            "tool": toolName,
                            "isError": String(result.isError),
                            "durationMs": String(Int(Date().timeIntervalSince(started) * 1000)),
                        ]
                    )
                    return mapper.mapResultToContainer(result)
                } catch is CancellationError {
                    // HTTP側のキャンセルはSDKクライアントが notifications/cancelled
                    // として上流へ伝える。ここでは記録だけしてそのまま投げる。
                    await audit.log(
                        event: "tool_cancelled",
                        fields: [
                            "tool": toolName,
                            "durationMs": String(Int(Date().timeIntervalSince(started) * 1000)),
                        ]
                    )
                    throw CancellationError()
                } catch {
                    await audit.log(
                        event: "tool_error",
                        fields: [
                            "tool": toolName,
                            "error": String(describing: error),
                            "durationMs": String(Int(Date().timeIntervalSince(started) * 1000)),
                        ]
                    )
                    throw error
                }
            }
        }
        await audit.log(event: "tools_synced", fields: ["count": String(tools.count)])
    }

    private func observeToolListChanges() async {
        await upstream.client.addNotificationHandler(for: ToolListChangedNotification.self) { [weak self] _ in
            guard let self else { return }
            do {
                try await self.syncTools()
            } catch {
                await self.audit.log(event: "tools_sync_failed", fields: ["error": String(describing: error)])
            }
        }
    }

    public func handle(_ request: MCP.HTTPRequest) async -> MCP.HTTPResponse {
        await transport.handleRequest(request)
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        await server.stop()
        await upstream.close()
        await audit.log(event: "session_closed")
    }

    private static func jsonString(_ arguments: [String: Value]) -> String {
        guard let data = try? JSONEncoder().encode(arguments),
            let string = String(data: data, encoding: .utf8)
        else { return "{}" }
        return string
    }
}
