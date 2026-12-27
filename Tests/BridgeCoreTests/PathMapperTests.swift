import Foundation
import MCP
import Testing

@testable import BridgeCore

struct PathMapperTests {
    private let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/foo", to: "/Users/me/foo"), PathMapping(from: "/workspaces", to: "/Users/me")])

    @Test func mapToHost() {
        #expect(mapper.mapToHost("/workspaces/foo") == "/Users/me/foo")
        #expect(mapper.mapToHost("/workspaces/foo/App.xcodeproj") == "/Users/me/foo/App.xcodeproj")
        #expect(mapper.mapToHost("/workspaces/other") == "/Users/me/other")
        #expect(mapper.mapToHost("/workspacesfoo") == "/workspacesfoo")
        #expect(mapper.mapToHost("relative/path") == "relative/path")
    }

    @Test func mapToContainer() {
        #expect(mapper.mapToContainer("/Users/me/foo/App.xcodeproj") == "/workspaces/foo/App.xcodeproj")
        #expect(mapper.mapToContainer("/Users/me/other") == "/workspaces/other")
    }

    @Test func mapValue() {
        let value: Value = .object(["path": .string("/workspaces/foo/a.swift"), "list": .array([.string("/workspaces/foo/b.swift"), .int(3)])])
        let mapped = mapper.mapValueToHost(value)
        #expect(mapped == .object(["path": .string("/Users/me/foo/a.swift"), "list": .array([.string("/Users/me/foo/b.swift"), .int(3)])]))
    }

    @Test func mapResult() {
        let result = CallTool.Result(content: [.text("built /Users/me/foo/App.xcodeproj")], structuredContent: .object(["path": .string("/Users/me/foo/App.xcodeproj")]))
        let mapped = mapper.mapResultToContainer(result)
        #expect(mapped.content.first?.textValue == "built /workspaces/foo/App.xcodeproj")
        #expect(mapped.structuredContent == .object(["path": .string("/workspaces/foo/App.xcodeproj")]))
    }

    @Test func trailingSlashNormalized() {
        let mapping = PathMapping(from: "/workspaces/foo/", to: "/Users/me/foo/")
        #expect(mapping.from == "/workspaces/foo")
        #expect(mapping.to == "/Users/me/foo")
    }
}

struct ConfigTests {
    @Test func defaultsAndPartialJSON() throws {
        let json = Data(#"{"port": 9000, "pathMappings": [{"from": "/w", "to": "/Users/me/w"}]}"#.utf8)
        let config = try JSONDecoder().decode(BridgeConfig.self, from: json)
        #expect(config.port == 9000)
        #expect(config.listenHost == "127.0.0.1")
        #expect(config.upstreamCommand == ["/usr/bin/xcrun", "mcpbridge"])
        #expect(config.pathMappings.count == 1)
        try config.validate()
    }

    @Test func nonLoopbackAllowed() throws {
        var config = BridgeConfig()
        config.listenHost = "0.0.0.0"
        try config.validate()
        #expect(!config.isLoopbackListenHost)
    }

    @Test func listenHostFromJSON() throws {
        let json = Data(#"{"listenHost": "0.0.0.0"}"#.utf8)
        let config = try JSONDecoder().decode(BridgeConfig.self, from: json)
        #expect(config.listenHost == "0.0.0.0")
    }

    @Test func legacyHostKeyStillDecodes() throws {
        let json = Data(#"{"host": "0.0.0.0"}"#.utf8)
        let config = try JSONDecoder().decode(BridgeConfig.self, from: json)
        #expect(config.listenHost == "0.0.0.0")
    }

    @Test func emptyListenHostRejected() {
        var config = BridgeConfig()
        config.listenHost = ""
        #expect(throws: (any Error).self) { try config.validate() }
    }

    @Test func loopbackListenHosts() {
        for host in ["127.0.0.1", "localhost", "::1"] {
            var config = BridgeConfig()
            config.listenHost = host
            #expect(config.isLoopbackListenHost, "\(host)")
        }
    }
}

struct PathMapperBoundaryTests {
    @Test func textPartialPrefixNotReplaced() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/foo", to: "/Users/me/foo")])
        let result = mapper.mapResultToContainer(CallTool.Result(content: [.text("built /Users/me/foobar and /Users/me/foo/App.xcodeproj")]))
        #expect(result.content.first?.textValue == "built /Users/me/foobar and /workspaces/foo/App.xcodeproj")
    }

    @Test func rootMapping() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/", to: "/Users/me")])
        #expect(mapper.mapToHost("/foo/bar") == "/Users/me/foo/bar")
        #expect(mapper.mapToHost("/") == "/Users/me")
        let reverse = PathMapper(mappings: [PathMapping(from: "/workspaces", to: "/")])
        #expect(reverse.mapToHost("/workspaces/foo") == "/foo")
        #expect(reverse.mapToContainer("/foo") == "/workspaces/foo")
    }

    @Test func longestPrefixWinsRegardlessOfOrder() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces", to: "/Users/me"), PathMapping(from: "/workspaces/foo", to: "/Volumes/foo")])
        #expect(mapper.mapToHost("/workspaces/foo/a") == "/Volumes/foo/a")
        #expect(mapper.mapToContainer("/Volumes/foo/a") == "/workspaces/foo/a")
    }

    @Test func trailingSlashInInput() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/foo/", to: "/Users/me/foo/")])
        #expect(mapper.mapToHost("/workspaces/foo/") == "/Users/me/foo/")
    }

    @Test func textMappingDoesNotChain() {
        // /workspace -> /Users/me/project と /container -> /workspace のように
        // 変換結果が別のマッピング対象になっても連鎖変換しない。
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspace", to: "/Users/me/project"), PathMapping(from: "/container", to: "/workspace")])
        let result = mapper.mapResultToContainer(
            CallTool.Result(content: [.text("built /Users/me/project/App.swift")], structuredContent: .object(["path": .string("/Users/me/project/App.swift")]))
        )
        #expect(result.content.first?.textValue == "built /workspace/App.swift")
        // テキストと structuredContent で結果が一致する。
        #expect(result.structuredContent == .object(["path": .string("/workspace/App.swift")]))
    }

    @Test func textMappingMultipleOccurrences() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/foo", to: "/Users/me/foo"), PathMapping(from: "/workspaces", to: "/Users/me")])
        let result = mapper.mapResultToContainer(CallTool.Result(content: [.text("/Users/me/foo/a.swift and /Users/me/other/b.swift")]))
        #expect(result.content.first?.textValue == "/workspaces/foo/a.swift and /workspaces/other/b.swift")
    }
}

struct ConfigValidationTests {
    @Test func relativeUpstreamRejected() {
        var config = BridgeConfig()
        config.upstreamCommand = ["xcrun", "mcpbridge"]
        #expect(throws: (any Error).self) { try config.validate() }
    }

    @Test func invalidIdleTimeoutRejected() {
        var config = BridgeConfig()
        config.idleTimeoutSeconds = 0
        #expect(throws: (any Error).self) { try config.validate() }
    }

    @Test func relativePathMappingRejected() {
        var config = BridgeConfig()
        config.pathMappings = [PathMapping(from: "workspaces/foo", to: "/Users/me/foo")]
        #expect(throws: (any Error).self) { try config.validate() }
    }

    @Test func duplicatePathMappingRejected() {
        var config = BridgeConfig()
        config.pathMappings = [PathMapping(from: "/workspaces/foo", to: "/Users/me/foo"), PathMapping(from: "/workspaces/foo/", to: "/Users/me/bar")]
        #expect(throws: (any Error).self) { try config.validate() }
    }

    @Test func maxSessionsDefaultAndValidation() throws {
        #expect(BridgeConfig().maxSessions == 4)
        var config = BridgeConfig()
        config.maxSessions = 0
        #expect(throws: (any Error).self) { try config.validate() }
        config.maxSessions = -1
        #expect(throws: (any Error).self) { try config.validate() }
        config.maxSessions = 2
        #expect(throws: Never.self) { try config.validate() }
        let decoded = try JSONDecoder().decode(
            BridgeConfig.self, from: Data(#"{"maxSessions": 7}"#.utf8)
        )
        #expect(decoded.maxSessions == 7)
        let defaulted = try JSONDecoder().decode(BridgeConfig.self, from: Data("{}".utf8))
        #expect(defaulted.maxSessions == 4)
    }

    @Test func invalidPortRejected() {
        var config = BridgeConfig()
        config.port = 0
        #expect(throws: (any Error).self) { try config.validate() }
        config.port = 70000
        #expect(throws: (any Error).self) { try config.validate() }
    }
}

struct PathMapperReviewTests {
    private func text(_ mapper: PathMapper, _ string: String) -> String {
        mapper.mapResultToContainer(CallTool.Result(content: [.text(string)]))
            .content.first?.textValue ?? ""
    }

    @Test func leftBoundaryNotReplaced() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/app", to: "/tmp/app")])
        #expect(text(mapper, "/private/tmp/app/A.swift") == "/private/tmp/app/A.swift")
        #expect(text(mapper, "built /tmp/app/A.swift") == "built /workspaces/app/A.swift")
    }

    @Test func sentencePeriod() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/app", to: "/Users/me/foo")])
        #expect(text(mapper, "Opened /Users/me/foo.") == "Opened /workspaces/app.")
        #expect(text(mapper, "/Users/me/foo.swift") == "/Users/me/foo.swift")
    }

    @Test func rootToMappingTextAndStructuredAgree() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/app", to: "/")])
        #expect(text(mapper, "/foo/bar") == "/workspaces/app/foo/bar")
        #expect(text(mapper, "a / b") == "a / b")
        let result = mapper.mapResultToContainer(
            CallTool.Result(
                content: [.text("/foo/bar")],
                structuredContent: .object(["error": .string("error at /foo/bar:10")])
            )
        )
        #expect(result.content.first?.textValue == "/workspaces/app/foo/bar")
        #expect(result.structuredContent == .object(["error": .string("error at /workspaces/app/foo/bar:10")]))
    }

    @Test func rootFromMappingTextAndStructuredAgree() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/", to: "/Users/me/project")])
        let input = "/Users/me/project/Sources/App.swift"
        #expect(mapper.mapToContainer(input) == "/Sources/App.swift")
        #expect(mapper.mapTextToContainer(input) == "/Sources/App.swift")
        #expect(mapper.mapTextToContainer("built \(input) ok") == "built /Sources/App.swift ok")
        // file URI でも余分なスラッシュが付かない。
        #expect(mapper.mapToContainer("file:///Users/me/project/Sources/App.swift") == "file:///Sources/App.swift")
        #expect(mapper.mapTextToContainer("file:///Users/me/project/Sources/App.swift") == "file:///Sources/App.swift")
        // ルート自体は "/" のまま。
        #expect(mapper.mapToContainer("/Users/me/project") == "/")
        #expect(mapper.mapTextToContainer("/Users/me/project") == "/")
        let result = mapper.mapResultToContainer(
            CallTool.Result(
                content: [.text(input)],
                structuredContent: .object(["path": .string(input)])
            )
        )
        #expect(result.content.first?.textValue == "/Sources/App.swift")
        #expect(result.structuredContent == .object(["path": .string("/Sources/App.swift")]))
    }

    @Test func structuredEmbeddedPath() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/foo", to: "/Users/me/foo")])
        let result = mapper.mapResultToContainer(
            CallTool.Result(
                content: [.text("error at /Users/me/foo/A.swift:10")],
                structuredContent: .object(["error": .string("error at /Users/me/foo/A.swift:10")])
            )
        )
        #expect(result.structuredContent == .object(["error": .string("error at /workspaces/foo/A.swift:10")]))
    }

    @Test func siblingDirectoryNotReplaced() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/app", to: "/Users/me/app")])
        func structured(_ string: String) -> Value? {
            mapper.mapResultToContainer(
                CallTool.Result(content: [], structuredContent: .object(["value": .string(string)]))
            ).structuredContent?.objectValue?["value"]
        }
        // 名前の続きになる記号では、文章中でも途中まで変換しない。
        for path in ["/Users/me/app+old/A.swift", "/Users/me/app@2x/A.swift", "file:///Users/me/app%20copy/A.swift"] {
            #expect(text(mapper, "built \(path) ok") == "built \(path) ok")
            #expect(structured(path) == .string(path))
        }
        // 値全体が1つのパスなら、文章では区切りになる記号でも厳密に照合する。
        #expect(structured("/Users/me/app(old)/A.swift") == .string("/Users/me/app(old)/A.swift"))
        #expect(structured("/Users/me/app/A(1).swift") == .string("/workspaces/app/A(1).swift"))
        #expect(structured("/Users/me/app") == .string("/workspaces/app"))
        // パスで始まる文章や列挙では、後ろのパスも変換する。
        #expect(structured("/Users/me/app:10") == .string("/workspaces/app:10"))
        #expect(structured("/Users/me/app/A.swift:1: see /Users/me/app/B.swift") == .string("/workspaces/app/A.swift:1: see /workspaces/app/B.swift"))
        #expect(structured("/Users/me/app/A,/Users/me/app/B") == .string("/workspaces/app/A,/workspaces/app/B"))
        // 記号を含む隣のディレクトリは、文章中では区切りと区別できない（READMEの制限）。
        #expect(text(mapper, "/Users/me/app(old)/A.swift") == "/workspaces/app(old)/A.swift")
        // 左側の @ や + は区切りのまま（レスポンスファイル等）。
        #expect(text(mapper, "swiftc @/Users/me/app/args.resp") == "swiftc @/workspaces/app/args.resp")
    }

    @Test(arguments: [
        ("file:///Users/me/app#L10", "file:///workspaces/app#L10"),
        ("file:///Users/me/app?line=1#L10", "file:///workspaces/app?line=1#L10"),
        ("file:///Users/me/app/A.swift#L10", "file:///workspaces/app/A.swift#L10"),
        ("file:///Users/me/app+old#L10", "file:///Users/me/app+old#L10"),
        ("/Users/me/app.", "/workspaces/app."),
        ("/Users/me/app/A.swift.", "/workspaces/app/A.swift."),
    ])
    func textAndStructuredAgree(input: String, expected: String) {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/app", to: "/Users/me/app")])
        let result = mapper.mapResultToContainer(
            CallTool.Result(content: [.text(input)], structuredContent: .object(["value": .string(input)]))
        )
        #expect(result.content.first?.textValue == expected)
        #expect(result.structuredContent == .object(["value": .string(expected)]))
    }

    @Test func fileURIWithFragmentRoundTrips() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/app", to: "/Users/me/app")])
        #expect(mapper.mapToHost("file:///workspaces/app#L10") == "file:///Users/me/app#L10")
    }

    @Test func fileURIArgumentsAndResourceLink() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/foo", to: "/Users/me/foo")])
        #expect(mapper.mapToHost("file:///workspaces/foo/A.swift") == "file:///Users/me/foo/A.swift")
        let result = mapper.mapResultToContainer(
            CallTool.Result(content: [
                .resourceLink(Resource(name: "a", uri: "file:///Users/me/foo/A.swift"))
            ]))
        if case .resourceLink(let resource) = result.content.first {
            #expect(resource.uri == "file:///workspaces/foo/A.swift")
        } else {
            Issue.record("resourceLink ではない")
        }
    }

    @Test func errorMessageMapped() {
        let mapper = PathMapper(mappings: [PathMapping(from: "/workspaces/foo", to: "/Users/me/foo")])
        let mapped = mapper.mapErrorToContainer(
            MCPError.internalError("failed at /Users/me/foo/A.swift")
        )
        #expect(String(describing: mapped).contains("/workspaces/foo/A.swift"))
    }

    @Test func disableResultTextMapping() {
        let mapper = PathMapper(
            mappings: [PathMapping(from: "/workspaces/foo", to: "/Users/me/foo")],
            disableResultTextPathMappingTools: ["read_*"]
        )
        let disabled = mapper.mapResultToContainer(
            CallTool.Result(content: [.text("let p = \"/Users/me/foo\"")]), toolName: "read_file"
        )
        #expect(disabled.content.first?.textValue == "let p = \"/Users/me/foo\"")
        let enabled = mapper.mapResultToContainer(
            CallTool.Result(content: [.text("built /Users/me/foo")]), toolName: "build"
        )
        #expect(enabled.content.first?.textValue == "built /workspaces/foo")
    }

    @Test func unknownConfigKeyRejected() {
        let json = Data(#"{"allowTools": ["echo_*"]}"#.utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(BridgeConfig.self, from: json) }
    }

    @Test func rootToRejected() {
        var config = BridgeConfig()
        config.pathMappings = [PathMapping(from: "/workspaces/app", to: "/")]
        #expect(throws: (any Error).self) { try config.validate() }
    }

    @Test func loopbackDomainNotLoopback() {
        var config = BridgeConfig()
        config.listenHost = "127.0.0.1.evil.example"
        #expect(!config.isLoopbackListenHost)
        config.listenHost = "127.0.0.2"
        #expect(config.isLoopbackListenHost)
    }

}
