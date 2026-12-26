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

final class PathMapperReviewTests: XCTestCase {
    private func text(_ mapper: PathMapper, _ string: String) -> String {
        mapper.mapResultToContainer(CallTool.Result(content: [.text(string)]))
            .content.first?.textValue ?? ""
    }

    func testLeftBoundaryNotReplaced() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/app", to: "/tmp/app")])
        XCTAssertEqual(text(mapper, "/private/tmp/app/A.swift"), "/private/tmp/app/A.swift")
        XCTAssertEqual(text(mapper, "built /tmp/app/A.swift"), "built /workspaces/app/A.swift")
    }

    func testSentencePeriod() {
        let mapper = PathMapper(mappings: [
            PathMapping(from: "/workspaces/app", to: "/Users/me/foo")
        ])
        XCTAssertEqual(text(mapper, "Opened /Users/me/foo."), "Opened /workspaces/app.")
        XCTAssertEqual(text(mapper, "/Users/me/foo.swift"), "/Users/me/foo.swift")
    }

    func testRootToMappingTextAndStructuredAgree() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/app", to: "/")])
        XCTAssertEqual(text(mapper, "/foo/bar"), "/workspaces/app/foo/bar")
        XCTAssertEqual(text(mapper, "a / b"), "a / b")
        let result = mapper.mapResultToContainer(
            CallTool.Result(
                content: [.text("/foo/bar")],
                structuredContent: .object(["error": .string("error at /foo/bar:10")])))
        XCTAssertEqual(result.content.first?.textValue, "/workspaces/app/foo/bar")
        XCTAssertEqual(
            result.structuredContent,
            .object(["error": .string("error at /workspaces/app/foo/bar:10")]))
    }

    func testStructuredEmbeddedPath() {
        let mapper = PathMapper(mappings: [
            PathMapping(from: "/workspaces/foo", to: "/Users/me/foo")
        ])
        let result = mapper.mapResultToContainer(
            CallTool.Result(
                content: [.text("error at /Users/me/foo/A.swift:10")],
                structuredContent: .object(["error": .string("error at /Users/me/foo/A.swift:10")])))
        XCTAssertEqual(
            result.structuredContent,
            .object(["error": .string("error at /workspaces/foo/A.swift:10")]))
    }

    func testFileURIArgumentsAndResourceLink() {
        let mapper = PathMapper(mappings: [
            PathMapping(from: "/workspaces/foo", to: "/Users/me/foo")
        ])
        XCTAssertEqual(
            mapper.mapToHost("file:///workspaces/foo/A.swift"), "file:///Users/me/foo/A.swift")
        let result = mapper.mapResultToContainer(
            CallTool.Result(content: [
                .resourceLink(Resource(name: "a", uri: "file:///Users/me/foo/A.swift"))
            ]))
        if case .resourceLink(let resource) = result.content.first {
            XCTAssertEqual(resource.uri, "file:///workspaces/foo/A.swift")
        } else {
            XCTFail("resourceLink ではない")
        }
    }

    func testErrorMessageMapped() {
        let mapper = PathMapper(mappings: [
            PathMapping(from: "/workspaces/foo", to: "/Users/me/foo")
        ])
        let mapped = mapper.mapErrorToContainer(
            MCPError.internalError("failed at /Users/me/foo/A.swift"))
        XCTAssertTrue(String(describing: mapped).contains("/workspaces/foo/A.swift"))
    }

    func testDisableResultTextMapping() {
        let mapper = PathMapper(
            mappings: [PathMapping(from: "/workspaces/foo", to: "/Users/me/foo")],
            disableResultTextPathMappingTools: ["read_*"])
        let disabled = mapper.mapResultToContainer(
            CallTool.Result(content: [.text("let p = \"/Users/me/foo\"")]), toolName: "read_file")
        XCTAssertEqual(disabled.content.first?.textValue, "let p = \"/Users/me/foo\"")
        let enabled = mapper.mapResultToContainer(
            CallTool.Result(content: [.text("built /Users/me/foo")]), toolName: "build")
        XCTAssertEqual(enabled.content.first?.textValue, "built /workspaces/foo")
    }

    func testUnknownConfigKeyRejected() {
        let json = Data(#"{"allowTools": ["echo_*"]}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(BridgeConfig.self, from: json))
    }

    func testRootToRejected() {
        var config = BridgeConfig()
        config.pathMappings = [PathMapping(from: "/workspaces/app", to: "/")]
        XCTAssertThrowsError(try config.validate())
    }

    func testLoopbackDomainNotLoopback() {
        var config = BridgeConfig()
        config.listenHost = "127.0.0.1.evil.example"
        XCTAssertFalse(config.isLoopbackListenHost)
        config.listenHost = "127.0.0.2"
        XCTAssertTrue(config.isLoopbackListenHost)
    }

    func testAuditTruncateAndPermissions() async throws {
        XCTAssertEqual(AuditLog.truncate("abc"), "abc")
        let long = String(repeating: "x", count: AuditLog.maxFieldLength + 10)
        XCTAssertTrue(AuditLog.truncate(long).contains("truncated"))
        let path = NSTemporaryDirectory() + "bridge-audit-test-\(UUID().uuidString).log"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let audit = AuditLog(path: path)
        await audit.log(event: "test", fields: ["value": long])
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        let contents = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(contents.contains("truncated"))
    }
}
