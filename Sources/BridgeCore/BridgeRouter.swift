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
    var inFlight: Int
  }

  private let config: BridgeConfig
  private let audit: AuditLog
  private let originValidator: BridgeOriginValidator
  private var sessions: [String: ActiveSession] = [:]
  /// initialize 処理中（上流起動中）の数。上限判定に含める。
  private var starting = 0
  private var reaperTask: Task<Void, Never>?

  public init(config: BridgeConfig, audit: AuditLog) {
    self.config = config
    self.audit = audit
    self.originValidator = BridgeOriginValidator(
      port: config.port, extraAllowedHosts: [config.listenHost])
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
    let closing = sessions
    sessions = [:]
    for active in closing.values {
      await active.session.close(sessionID: active.id)
    }
  }

  public func handle(_ request: MCP.HTTPRequest) async -> MCP.HTTPResponse {
    // セッション生成（上流起動）より前に Origin / Host を検証する。
    if let rejection = originValidator.validate(
      request, context: HTTPValidationContext(method: request.method))
    {
      return rejection
    }
    await dropDeadSessionsIfNeeded()
    if let sessionID = request.headers.first(where: { $0.key.lowercased() == "mcp-session-id" })?
      .value
    {
      guard var current = sessions[sessionID] else {
        return .error(statusCode: 404, .invalidRequest("Session not found"))
      }
      current.lastUsed = Date()
      current.inFlight += 1
      sessions[sessionID] = current
      let response = await current.session.handle(request)
      if request.method == "DELETE", response.statusCode == 200 {
        sessions.removeValue(forKey: sessionID)
        await current.session.close(sessionID: sessionID)
        return response
      }
      return tracked(response, sessionID: sessionID)
    }

    guard request.method == "POST", Self.isInitialize(request.body) else {
      return .error(
        statusCode: 400, .invalidRequest("Missing Mcp-Session-Id; send initialize first"))
    }
    guard sessions.count + starting < config.maxSessions else {
      return .error(
        statusCode: 503,
        .internalError("Session limit reached (maxSessions: \(config.maxSessions))"))
    }

    starting += 1
    defer { starting -= 1 }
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
    sessions[id] = ActiveSession(id: id, session: session, lastUsed: Date(), inFlight: 1)
    await audit.log(
      event: "session_started",
      fields: ["session": id, "activeSessions": String(sessions.count)])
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
    guard var current = sessions[sessionID] else { return }
    current.inFlight = max(0, current.inFlight - 1)
    current.lastUsed = Date()
    sessions[sessionID] = current
  }

  /// 上流プロセスが終了していたらそのセッションだけ解放し、
  /// 次の initialize を受け付ける。実行中のリクエストがある間は、
  /// その完了（エラー応答）を待つ。
  private func dropDeadSessionsIfNeeded() async {
    for (id, current) in sessions where current.inFlight == 0 {
      guard await !current.session.isUpstreamRunning else { continue }
      // await の間に状態が変わっている可能性があるので再確認する。
      guard let latest = sessions[id], latest.inFlight == 0 else { continue }
      sessions.removeValue(forKey: id)
      await audit.log(event: "session_upstream_dead", fields: ["session": id])
      await latest.session.close(sessionID: id)
    }
  }

  private func reapIdle() async {
    await dropDeadSessionsIfNeeded()
    let now = Date()
    for (id, current) in sessions
    where current.inFlight == 0
      && now.timeIntervalSince(current.lastUsed) > TimeInterval(config.idleTimeoutSeconds)
    {
      guard let latest = sessions[id], latest.inFlight == 0 else { continue }
      sessions.removeValue(forKey: id)
      await audit.log(event: "session_idle_timeout", fields: ["session": id])
      await latest.session.close(sessionID: id)
    }
  }
}
