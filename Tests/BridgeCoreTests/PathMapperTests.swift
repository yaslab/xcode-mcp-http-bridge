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
        XCTAssertEqual(mapper.mapToContainer("/Users/me/foo/App.xcodeproj"), "/workspaces/foo/App.xcodeproj")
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
        XCTAssertEqual(config.host, "127.0.0.1")
        XCTAssertEqual(config.upstreamCommand, ["/usr/bin/xcrun", "mcpbridge"])
        XCTAssertEqual(config.pathMappings.count, 1)
        try config.validate()
    }

    func testNonLoopbackRejected() {
        var config = BridgeConfig()
        config.host = "0.0.0.0"
        XCTAssertThrowsError(try config.validate())
    }
}
