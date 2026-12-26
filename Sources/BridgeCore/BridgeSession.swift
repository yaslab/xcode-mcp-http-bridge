import Foundation
import MCP

/// HTTPセッション1つ分。HTTP側 `Server` と上流 `Client` を結び、ツールを中継する。
public actor BridgeSession {
  public let server: Server
  public let transport: StatefulHTTPServerTransport
  private let upstream: UpstreamConnection
  private let mapper: PathMapper
  private let toolFilter: ToolFilter
  private let audit: AuditLog
  private var registrations: [String: Server.ToolRegistration] = [:]
  private var registeredTools: [String: Tool] = [:]
  private var syncing = false
  private var syncPending = false
  private var syncWaiters: [CheckedContinuation<Void, Never>] = []
  private var closed = false

  /// 上流の生存状態。`upstream` は不変で内部はロックで守られるため、
  /// actorを経由せず同期的に読める（ルーターの削除判定をawaitなしで行うため）。
  public nonisolated var isUpstreamRunning: Bool { upstream.isRunning }

  private init(
    server: Server,
    transport: StatefulHTTPServerTransport,
    upstream: UpstreamConnection,
    mapper: PathMapper,
    toolFilter: ToolFilter,
    audit: AuditLog
  ) {
    self.server = server
    self.transport = transport
    self.upstream = upstream
    self.mapper = mapper
    self.toolFilter = toolFilter
    self.audit = audit
  }

  /// 上流へ接続し、ツール一覧を取得してHTTP側サーバーへ登録してから開始する。
  public static func start(config: BridgeConfig, audit: AuditLog) async throws -> BridgeSession {
    let upstream = try await UpstreamConnection.connect(config: config, audit: audit)
    let mapper = PathMapper(mappings: config.pathMappings)
    let server = Server(name: "xcode-mcp-http-bridge", version: "0.1.0")
    let transport = StatefulHTTPServerTransport(
      validators: [
        BridgeOriginValidator(port: config.port, extraAllowedHosts: [config.listenHost]),
        AcceptHeaderValidator(mode: .requiresEventStream),
        ContentTypeValidator(),
        ProtocolVersionValidator(),
        SessionValidator(),
      ]
    )
    let session = BridgeSession(
      server: server, transport: transport, upstream: upstream, mapper: mapper,
      toolFilter: config.toolFilter, audit: audit
    )
    do {
      // 変更通知を取りこぼさないよう、ハンドラー登録を初回同期より先に行う。
      // 通知側が先に同期を始めた場合、syncTools() はその完了まで待つ。
      await session.observeToolListChanges()
      try await session.syncTools()
      try await server.start(transport: transport)
    } catch {
      await upstream.close()
      throw error
    }
    return session
  }

  /// 上流の tools/list を全ページ取得し、HTTP側の登録を同期する。
  /// 追加・置換はSDKが list_changed 通知を送る。消えたツールは登録解除する。
  func syncTools() async throws {
    // list_changed が連続しても同期を重ねない。実行中なら、完了後にもう一度
    // 回すよう予約し、その同期（再実行分を含む）の完了まで待つ。
    // 初回同期が通知側の同期と競合しても、完了を待ってから進める。
    if syncing {
      syncPending = true
      await withCheckedContinuation { syncWaiters.append($0) }
      return
    }
    syncing = true
    defer {
      syncing = false
      let waiters = syncWaiters
      syncWaiters = []
      for waiter in waiters { waiter.resume() }
    }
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
          let result = try await upstream.client.callTool(
            name: toolName, arguments: mappedArguments)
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
    await audit.log(
      event: "tools_synced",
      fields: [
        "count": String(tools.count),
        "filteredOut": String(upstreamCount - tools.count),
      ]
    )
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
    if request.method == "POST", let denied = Self.deniedToolCall(request.body, filter: toolFilter)
    {
      await audit.log(event: "tool_denied", fields: ["tool": denied.name])
      return .error(
        statusCode: 200,
        .invalidParams("Tool not allowed: \(denied.name)"),
        id: denied.id
      )
    }
    return await transport.handleRequest(request)
  }

  /// tools/call で許可されていないツール名とリクエストIDを取り出す。
  private static func deniedToolCall(
    _ body: Data?, filter: ToolFilter
  ) -> (name: String, id: MCP.ID?)? {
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
