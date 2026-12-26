import MCP
import XCTest

@testable import BridgeCore

final class PathMapperTests: XCTestCase {
  private let mapper = PathMapper(mappings: [
    PathMapping(from: "/workspaces/foo", to: "/Users/me/foo"),
    PathMapping(from: "/workspaces", to: "/Users/me"),
  ])

  func testMapToHost() {
    XCTAssertEqual(mapper.mapToHost("/workspaces/foo"), "/Users/me/foo")
    XCTAssertEqual(mapper.mapToHost("/workspaces/foo/App.xcodeproj"), "/Users/me/foo/App.xcodeproj")
    XCTAssertEqual(mapper.mapToHost("/workspaces/other"), "/Users/me/other")
    XCTAssertEqual(mapper.mapToHost("/workspacesfoo"), "/workspacesfoo")
    XCTAssertEqual(mapper.mapToHost("relative/path"), "relative/path")
  }

  func testMapToContainer() {
    XCTAssertEqual(
      mapper.mapToContainer("/Users/me/foo/App.xcodeproj"), "/workspaces/foo/App.xcodeproj")
    XCTAssertEqual(mapper.mapToContainer("/Users/me/other"), "/workspaces/other")
  }

  func testMapValue() {
    let value: Value = .object([
      "path": .string("/workspaces/foo/a.swift"),
      "list": .array([.string("/workspaces/foo/b.swift"), .int(3)]),
    ])
    let mapped = mapper.mapValueToHost(value)
    XCTAssertEqual(
      mapped,
      .object([
        "path": .string("/Users/me/foo/a.swift"),
        "list": .array([.string("/Users/me/foo/b.swift"), .int(3)]),
      ])
    )
  }

  func testMapResult() {
    let result = CallTool.Result(
      content: [.text("built /Users/me/foo/App.xcodeproj")],
      structuredContent: .object(["path": .string("/Users/me/foo/App.xcodeproj")])
    )
    let mapped = mapper.mapResultToContainer(result)
    XCTAssertEqual(mapped.content.first?.textValue, "built /workspaces/foo/App.xcodeproj")
    XCTAssertEqual(
      mapped.structuredContent,
      .object(["path": .string("/workspaces/foo/App.xcodeproj")])
    )
  }

  func testTrailingSlashNormalized() {
    let mapping = PathMapping(from: "/workspaces/foo/", to: "/Users/me/foo/")
    XCTAssertEqual(mapping.from, "/workspaces/foo")
    XCTAssertEqual(mapping.to, "/Users/me/foo")
  }
}

final class ConfigTests: XCTestCase {
  func testDefaultsAndPartialJSON() throws {
    let json = Data(#"{"port": 9000, "pathMappings": [{"from": "/w", "to": "/Users/me/w"}]}"#.utf8)
    let config = try JSONDecoder().decode(BridgeConfig.self, from: json)
    XCTAssertEqual(config.port, 9000)
    XCTAssertEqual(config.listenHost, "127.0.0.1")
    XCTAssertEqual(config.upstreamCommand, ["/usr/bin/xcrun", "mcpbridge"])
    XCTAssertEqual(config.pathMappings.count, 1)
    try config.validate()
  }

  func testNonLoopbackAllowed() throws {
    var config = BridgeConfig()
    config.listenHost = "0.0.0.0"
    try config.validate()
    XCTAssertFalse(config.isLoopbackListenHost)
  }

  func testListenHostFromJSON() throws {
    let json = Data(#"{"listenHost": "0.0.0.0"}"#.utf8)
    let config = try JSONDecoder().decode(BridgeConfig.self, from: json)
    XCTAssertEqual(config.listenHost, "0.0.0.0")
  }

  func testLegacyHostKeyStillDecodes() throws {
    let json = Data(#"{"host": "0.0.0.0"}"#.utf8)
    let config = try JSONDecoder().decode(BridgeConfig.self, from: json)
    XCTAssertEqual(config.listenHost, "0.0.0.0")
  }

  func testEmptyListenHostRejected() {
    var config = BridgeConfig()
    config.listenHost = ""
    XCTAssertThrowsError(try config.validate())
  }

  func testLoopbackListenHosts() {
    for host in ["127.0.0.1", "localhost", "::1"] {
      var config = BridgeConfig()
      config.listenHost = host
      XCTAssertTrue(config.isLoopbackListenHost, host)
    }
  }
}

final class PathMapperBoundaryTests: XCTestCase {
  func testTextPartialPrefixNotReplaced() {
    let mapper = PathMapper(mappings: [
      PathMapping(from: "/workspaces/foo", to: "/Users/me/foo")
    ])
    let result = mapper.mapResultToContainer(
      CallTool.Result(content: [.text("built /Users/me/foobar and /Users/me/foo/App.xcodeproj")])
    )
    XCTAssertEqual(
      result.content.first?.textValue,
      "built /Users/me/foobar and /workspaces/foo/App.xcodeproj"
    )
  }

  func testRootMapping() {
    let mapper = PathMapper(mappings: [PathMapping(from: "/", to: "/Users/me")])
    XCTAssertEqual(mapper.mapToHost("/foo/bar"), "/Users/me/foo/bar")
    XCTAssertEqual(mapper.mapToHost("/"), "/Users/me")
    let reverse = PathMapper(mappings: [PathMapping(from: "/workspaces", to: "/")])
    XCTAssertEqual(reverse.mapToHost("/workspaces/foo"), "/foo")
    XCTAssertEqual(reverse.mapToContainer("/foo"), "/workspaces/foo")
  }

  func testLongestPrefixWinsRegardlessOfOrder() {
    let mapper = PathMapper(mappings: [
      PathMapping(from: "/workspaces", to: "/Users/me"),
      PathMapping(from: "/workspaces/foo", to: "/Volumes/foo"),
    ])
    XCTAssertEqual(mapper.mapToHost("/workspaces/foo/a"), "/Volumes/foo/a")
    XCTAssertEqual(mapper.mapToContainer("/Volumes/foo/a"), "/workspaces/foo/a")
  }

  func testTrailingSlashInInput() {
    let mapper = PathMapper(mappings: [
      PathMapping(from: "/workspaces/foo/", to: "/Users/me/foo/")
    ])
    XCTAssertEqual(mapper.mapToHost("/workspaces/foo/"), "/Users/me/foo/")
  }

  func testTextMappingDoesNotChain() {
    // /workspace -> /Users/me/project と /container -> /workspace のように
    // 変換結果が別のマッピング対象になっても連鎖変換しない。
    let mapper = PathMapper(mappings: [
      PathMapping(from: "/workspace", to: "/Users/me/project"),
      PathMapping(from: "/container", to: "/workspace"),
    ])
    let result = mapper.mapResultToContainer(
      CallTool.Result(
        content: [.text("built /Users/me/project/App.swift")],
        structuredContent: .object(["path": .string("/Users/me/project/App.swift")])
      )
    )
    XCTAssertEqual(result.content.first?.textValue, "built /workspace/App.swift")
    // テキストと structuredContent で結果が一致する。
    XCTAssertEqual(
      result.structuredContent,
      .object(["path": .string("/workspace/App.swift")])
    )
  }

  func testTextMappingMultipleOccurrences() {
    let mapper = PathMapper(mappings: [
      PathMapping(from: "/workspaces/foo", to: "/Users/me/foo"),
      PathMapping(from: "/workspaces", to: "/Users/me"),
    ])
    let result = mapper.mapResultToContainer(
      CallTool.Result(
        content: [.text("/Users/me/foo/a.swift and /Users/me/other/b.swift")])
    )
    XCTAssertEqual(
      result.content.first?.textValue,
      "/workspaces/foo/a.swift and /workspaces/other/b.swift")
  }
}

final class ConfigValidationTests: XCTestCase {
  func testRelativeUpstreamRejected() {
    var config = BridgeConfig()
    config.upstreamCommand = ["xcrun", "mcpbridge"]
    XCTAssertThrowsError(try config.validate())
  }

  func testInvalidIdleTimeoutRejected() {
    var config = BridgeConfig()
    config.idleTimeoutSeconds = 0
    XCTAssertThrowsError(try config.validate())
  }

  func testRelativePathMappingRejected() {
    var config = BridgeConfig()
    config.pathMappings = [PathMapping(from: "workspaces/foo", to: "/Users/me/foo")]
    XCTAssertThrowsError(try config.validate())
  }

  func testDuplicatePathMappingRejected() {
    var config = BridgeConfig()
    config.pathMappings = [
      PathMapping(from: "/workspaces/foo", to: "/Users/me/foo"),
      PathMapping(from: "/workspaces/foo/", to: "/Users/me/bar"),
    ]
    XCTAssertThrowsError(try config.validate())
  }

  func testMaxSessionsDefaultAndValidation() throws {
    XCTAssertEqual(BridgeConfig().maxSessions, 4)
    var config = BridgeConfig()
    config.maxSessions = 0
    XCTAssertThrowsError(try config.validate())
    config.maxSessions = -1
    XCTAssertThrowsError(try config.validate())
    config.maxSessions = 2
    XCTAssertNoThrow(try config.validate())
    let decoded = try JSONDecoder().decode(
      BridgeConfig.self, from: Data(#"{"maxSessions": 7}"#.utf8))
    XCTAssertEqual(decoded.maxSessions, 7)
    let defaulted = try JSONDecoder().decode(BridgeConfig.self, from: Data("{}".utf8))
    XCTAssertEqual(defaulted.maxSessions, 4)
  }

  func testInvalidPortRejected() {
    var config = BridgeConfig()
    config.port = 0
    XCTAssertThrowsError(try config.validate())
    config.port = 70000
    XCTAssertThrowsError(try config.validate())
  }
}
