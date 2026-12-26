import Foundation
import MCP
import XCTest

@testable import BridgeCore

/// モックstdioサーバーを上流にして、HTTP側の initialize → tools/list → tools/call を確認する。
final class BridgeIntegrationTests: XCTestCase {
  private func mockServerPath() throws -> String {
    if let path = ProcessInfo.processInfo.environment["MOCK_MCP_SERVER_PATH"] {
      return path
    }
    // Tests/BridgeCoreTests/ からパッケージルートへ上がり、.build を探す。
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
    throw XCTSkip("MockMCPServer が見つかりません。先に swift build してください")
  }

  private func makeRouter(
    allowedTools: [String]? = nil, deniedTools: [String] = [], maxSessions: Int = 4,
    idleTimeoutSeconds: Int = 600
  ) throws -> BridgeRouter {
    let config = BridgeConfig(
      port: 18765,
      upstreamCommand: [try mockServerPath()],
      pathMappings: [PathMapping(from: "/workspaces/foo", to: "/Users/me/foo")],
      idleTimeoutSeconds: idleTimeoutSeconds,
      maxSessions: maxSessions,
      allowedTools: allowedTools,
      deniedTools: deniedTools
    )
    return BridgeRouter(config: config, audit: AuditLog(path: nil))
  }

  private func post(
    _ router: BridgeRouter, body: String, sessionID: String? = nil, origin: String? = nil
  ) async -> MCP.HTTPResponse {
    var headers = [
      "Content-Type": "application/json",
      "Accept": "application/json, text/event-stream",
      "Host": "127.0.0.1:18765",
    ]
    if let sessionID { headers["Mcp-Session-Id"] = sessionID }
    if let origin { headers["Origin"] = origin }
    return await router.handle(
      MCP.HTTPRequest(method: "POST", headers: headers, body: Data(body.utf8), path: "/mcp")
    )
  }

  /// SSEストリーム応答から JSON-RPC メッセージ本文を取り出す。
  private static func collectMessages(_ response: MCP.HTTPResponse) async throws -> [String] {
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

  private static let initializeBody =
    #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#

  /// initialize してセッションIDを返す。initialized 通知まで送る。
  private func openSession(_ router: BridgeRouter) async throws -> String {
    let response = await post(router, body: Self.initializeBody)
    XCTAssertEqual(response.statusCode, 200)
    let sessionID = try XCTUnwrap(response.headers[HTTPHeaderName.sessionID])
    _ = try await Self.collectMessages(response)
    _ = await post(
      router,
      body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
      sessionID: sessionID
    )
    return sessionID
  }

  private func callEcho(_ router: BridgeRouter, sessionID: String) async throws -> String {
    let response = await post(
      router,
      body:
        #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"echo_path","arguments":{"path":"/workspaces/foo/App.xcodeproj"}}}"#,
      sessionID: sessionID
    )
    XCTAssertEqual(response.statusCode, 200)
    return try await Self.collectMessages(response).joined(separator: "\n")
  }

  /// GETで通知待ちSSE接続を開く。応答を保持している間ストリームは開いたまま。
  private func openNotificationStream(
    _ router: BridgeRouter, sessionID: String
  ) async -> MCP.HTTPResponse {
    await router.handle(
      MCP.HTTPRequest(
        method: "GET",
        headers: [
          "Accept": "text/event-stream",
          "Host": "127.0.0.1:18765",
          "Mcp-Session-Id": sessionID,
        ],
        path: "/mcp"
      )
    )
  }

  func testInitializeListAndCall() async throws {
    let router = try makeRouter()
    await router.start()
    defer { Task { await router.shutdown() } }

    // initialize
    let initResponse = await post(
      router,
      body:
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
    )
    XCTAssertEqual(initResponse.statusCode, 200)
    let sessionID = try XCTUnwrap(initResponse.headers[HTTPHeaderName.sessionID])
    let initMessages = try await Self.collectMessages(initResponse)
    XCTAssertTrue(initMessages.contains { $0.contains("xcode-mcp-http-bridge") }, "\(initMessages)")

    // notifications/initialized
    let initialized = await post(
      router,
      body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
      sessionID: sessionID
    )
    XCTAssertEqual(initialized.statusCode, 202)

    // tools/list
    let listResponse = await post(
      router,
      body: #"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}"#,
      sessionID: sessionID
    )
    XCTAssertEqual(listResponse.statusCode, 200)
    let listMessages = try await Self.collectMessages(listResponse)
    XCTAssertTrue(listMessages.contains { $0.contains("echo_path") }, "\(listMessages)")

    // tools/call（パスが Mac側へ書き換わり、結果はコンテナ側へ戻る）
    let callResponse = await post(
      router,
      body:
        #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"echo_path","arguments":{"path":"/workspaces/foo/App.xcodeproj"}}}"#,
      sessionID: sessionID
    )
    XCTAssertEqual(callResponse.statusCode, 200)
    let callMessages = try await Self.collectMessages(callResponse)
    let callBody = callMessages.joined(separator: "\n")
    XCTAssertTrue(callBody.contains("/workspaces/foo/App.xcodeproj"), callBody)
    XCTAssertFalse(callBody.contains("/Users/me/foo"), callBody)

    // DELETE でセッションを閉じる
    let deleteResponse = await router.handle(
      MCP.HTTPRequest(
        method: "DELETE",
        headers: ["Host": "127.0.0.1:18765", "Mcp-Session-Id": sessionID],
        path: "/mcp"
      )
    )
    XCTAssertEqual(deleteResponse.statusCode, 200)
  }

  func testUpstreamDeathFreesSession() async throws {
    let router = try makeRouter()
    await router.start()
    defer { Task { await router.shutdown() } }

    let initBody =
      #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
    let initResponse = await post(router, body: initBody)
    let sessionID = try XCTUnwrap(initResponse.headers[HTTPHeaderName.sessionID])
    _ = try await Self.collectMessages(initResponse)
    _ = await post(
      router,
      body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
      sessionID: sessionID
    )

    // 上流を落とす。応答がエラーでもストリームが閉じなくてもよいので、
    // 一定時間だけ待って打ち切る。
    let dieResponse = await post(
      router,
      body:
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"die","arguments":{}}}"#,
      sessionID: sessionID
    )
    _ = await withTaskGroup(of: [String].self) { group in
      group.addTask { (try? await Self.collectMessages(dieResponse)) ?? [] }
      group.addTask {
        try? await Task.sleep(for: .seconds(3))
        return []
      }
      let first = await group.next() ?? []
      group.cancelAll()
      return first
    }
    try await Task.sleep(for: .milliseconds(500))

    // 次の initialize が 503 にならず、新しいセッションを作れること。
    let secondInit = await post(router, body: initBody)
    XCTAssertEqual(secondInit.statusCode, 200)
    let secondID = try XCTUnwrap(secondInit.headers[HTTPHeaderName.sessionID])
    XCTAssertNotEqual(secondID, sessionID)
    _ = try await Self.collectMessages(secondInit)
  }

  func testToolFilterExcludesFromListAndDeniesCall() async throws {
    // echo_path だけ許可。die / add_dynamic_tool は出てこない。
    let router = try makeRouter(allowedTools: ["echo_*"], deniedTools: ["die"])
    await router.start()
    defer { Task { await router.shutdown() } }

    let initResponse = await post(
      router,
      body:
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
    )
    XCTAssertEqual(initResponse.statusCode, 200)
    let sessionID = try XCTUnwrap(initResponse.headers[HTTPHeaderName.sessionID])
    _ = try await Self.collectMessages(initResponse)
    _ = await post(
      router,
      body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
      sessionID: sessionID
    )

    let listResponse = await post(
      router,
      body: #"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}"#,
      sessionID: sessionID
    )
    let listBody = try await Self.collectMessages(listResponse).joined(separator: "\n")
    XCTAssertTrue(listBody.contains("echo_path"), listBody)
    XCTAssertFalse(listBody.contains("\"die\""), listBody)
    XCTAssertFalse(listBody.contains("add_dynamic_tool"), listBody)

    // 許可されていないツールへの call はエラーで弾かれる
    let deniedResponse = await post(
      router,
      body:
        #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"die","arguments":{}}}"#,
      sessionID: sessionID
    )
    let deniedBody = try await Self.collectMessages(deniedResponse).joined(separator: "\n")
    XCTAssertTrue(deniedBody.contains("error"), deniedBody)
    XCTAssertTrue(deniedBody.contains("Tool not allowed: die"), deniedBody)

    // 許可されたツールは通常どおり呼べる
    let callResponse = await post(
      router,
      body:
        #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"echo_path","arguments":{"path":"/workspaces/foo/App.xcodeproj"}}}"#,
      sessionID: sessionID
    )
    let callBody = try await Self.collectMessages(callResponse).joined(separator: "\n")
    XCTAssertTrue(callBody.contains("/workspaces/foo/App.xcodeproj"), callBody)
  }

  func testTwoSessionsConcurrentAndLimit() async throws {
    let router = try makeRouter(maxSessions: 2)
    await router.start()
    defer { Task { await router.shutdown() } }

    let first = try await openSession(router)
    let second = try await openSession(router)
    XCTAssertNotEqual(first, second)

    // 両セッションで tools/call できる
    let firstBody = try await callEcho(router, sessionID: first)
    XCTAssertTrue(firstBody.contains("/workspaces/foo/App.xcodeproj"), firstBody)
    let secondBody = try await callEcho(router, sessionID: second)
    XCTAssertTrue(secondBody.contains("/workspaces/foo/App.xcodeproj"), secondBody)

    // 上限到達時の新規 initialize は 503
    let third = await post(router, body: Self.initializeBody)
    XCTAssertEqual(third.statusCode, 503)

    // 片方を DELETE すれば枠が空き、新規 initialize できる
    let deleteResponse = await router.handle(
      MCP.HTTPRequest(
        method: "DELETE",
        headers: ["Host": "127.0.0.1:18765", "Mcp-Session-Id": first],
        path: "/mcp"
      )
    )
    XCTAssertEqual(deleteResponse.statusCode, 200)
    let reopened = try await openSession(router)
    XCTAssertNotEqual(reopened, first)
    XCTAssertNotEqual(reopened, second)
  }

  func testUpstreamDeathDoesNotAffectOtherSession() async throws {
    let router = try makeRouter(maxSessions: 2)
    await router.start()
    defer { Task { await router.shutdown() } }

    let dying = try await openSession(router)
    let survivor = try await openSession(router)

    // 片方の上流を落とす
    let dieResponse = await post(
      router,
      body:
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"die","arguments":{}}}"#,
      sessionID: dying
    )
    _ = await withTaskGroup(of: [String].self) { group in
      group.addTask { (try? await Self.collectMessages(dieResponse)) ?? [] }
      group.addTask {
        try? await Task.sleep(for: .seconds(3))
        return []
      }
      let first = await group.next() ?? []
      group.cancelAll()
      return first
    }
    try await Task.sleep(for: .milliseconds(500))

    // もう片方は通常どおり呼べる
    let body = try await callEcho(router, sessionID: survivor)
    XCTAssertTrue(body.contains("/workspaces/foo/App.xcodeproj"), body)

    // 死んだセッションの枠は解放され、新規 initialize できる
    let reopened = try await openSession(router)
    XCTAssertNotEqual(reopened, dying)
    XCTAssertNotEqual(reopened, survivor)
  }

  func testOriginRejected() async throws {
    let router = try makeRouter()
    await router.start()
    defer { Task { await router.shutdown() } }

    let response = await post(
      router,
      body:
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"evil","version":"1"}}}"#,
      origin: "https://evil.example.com"
    )
    XCTAssertNotEqual(response.statusCode, 200)
  }

  func testNotificationStreamDoesNotExtendIdleTimeout() async throws {
    let router = try makeRouter(maxSessions: 1, idleTimeoutSeconds: 1)
    await router.start()
    defer { Task { await router.shutdown() } }

    let sessionID = try await openSession(router)
    // 通知待ちSSE接続を維持したままアイドルタイムアウトを過ぎさせる。
    let stream = await openNotificationStream(router, sessionID: sessionID)
    XCTAssertEqual(stream.statusCode, 200)
    try await Task.sleep(for: .milliseconds(1200))
    await router.reapIdle()

    // 旧セッションは解放され、新規 initialize が上限に当たらない。
    let stale = await post(
      router,
      body: #"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}"#,
      sessionID: sessionID
    )
    XCTAssertEqual(stale.statusCode, 404)
    let reopened = try await openSession(router)
    XCTAssertNotEqual(reopened, sessionID)
    _ = stream
  }

  func testUpstreamDeathWithNotificationStreamFreesSession() async throws {
    let router = try makeRouter(maxSessions: 1)
    await router.start()
    defer { Task { await router.shutdown() } }

    let sessionID = try await openSession(router)
    let stream = await openNotificationStream(router, sessionID: sessionID)
    XCTAssertEqual(stream.statusCode, 200)

    let dieResponse = await post(
      router,
      body:
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"die","arguments":{}}}"#,
      sessionID: sessionID
    )
    _ = await withTaskGroup(of: [String].self) { group in
      group.addTask { (try? await Self.collectMessages(dieResponse)) ?? [] }
      group.addTask {
        try? await Task.sleep(for: .seconds(3))
        return []
      }
      let first = await group.next() ?? []
      group.cancelAll()
      return first
    }
    try await Task.sleep(for: .milliseconds(500))
    await router.dropDeadSessionsIfNeeded()

    // SSE接続が残っていても枠が解放され、新規 initialize できる。
    let reopened = try await openSession(router)
    XCTAssertNotEqual(reopened, sessionID)
    _ = stream
  }

  func testStreamForwardBufferOverflowTerminatesWithError() async throws {
    let (source, sourceContinuation) =
      AsyncThrowingStream<Data, Swift.Error>.makeStream()
    for _ in 0..<10 {
      sourceContinuation.yield(Data("chunk".utf8))
    }
    sourceContinuation.finish()
    let forwarded = BridgeRouter.forward(source, limit: 2) {}
    // 下流が読まない間に転送が進み、上限超過でエラー終了する。
    try await Task.sleep(for: .milliseconds(500))
    var received = 0
    do {
      for try await _ in forwarded {
        received += 1
      }
      XCTFail("上限超過でエラーになるはず")
    } catch is BridgeStreamError {
      XCTAssertLessThanOrEqual(received, 2)
    }
  }

  func testStderrEOFDoesNotKillSession() async throws {
    let router = try makeRouter(maxSessions: 1)
    await router.start()
    defer { Task { await router.shutdown() } }

    let sessionID = try await openSession(router)
    let closeResponse = await post(
      router,
      body:
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"close_stderr","arguments":{}}}"#,
      sessionID: sessionID
    )
    XCTAssertEqual(closeResponse.statusCode, 200)
    _ = try await Self.collectMessages(closeResponse)
    // stderr の EOF がブリッジ側に届くまで待つ。
    try await Task.sleep(for: .milliseconds(500))

    // プロセスは生きているので、同じセッションで通常どおり呼べる。
    let body = try await callEcho(router, sessionID: sessionID)
    XCTAssertTrue(body.contains("/workspaces/foo/App.xcodeproj"), body)
  }

  func testDynamicToolAppearsAfterListChanged() async throws {
    let router = try makeRouter()
    await router.start()
    defer { Task { await router.shutdown() } }

    let sessionID = try await openSession(router)
    let addResponse = await post(
      router,
      body:
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"add_dynamic_tool","arguments":{}}}"#,
      sessionID: sessionID
    )
    XCTAssertEqual(addResponse.statusCode, 200)
    _ = try await Self.collectMessages(addResponse)
    // list_changed 通知による再同期を待つ。
    try await Task.sleep(for: .milliseconds(500))

    let listResponse = await post(
      router,
      body: #"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}"#,
      sessionID: sessionID
    )
    let listBody = try await Self.collectMessages(listResponse).joined(separator: "\n")
    XCTAssertTrue(listBody.contains("dynamic_tool"), listBody)
  }
}
