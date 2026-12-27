import Foundation
import Testing

@testable import BridgeCore

struct ToolFilterTests {
    @Test func omittedAllowsAll() {
        let filter = ToolFilter()
        #expect(filter.isAllowed("BuildProject"))
        #expect(filter.isAllowed("anything"))
    }

    @Test func exactMatch() {
        let filter = ToolFilter(allowedTools: ["BuildProject", "XcodeListWindows"])
        #expect(filter.isAllowed("BuildProject"))
        #expect(filter.isAllowed("XcodeListWindows"))
        #expect(!filter.isAllowed("BuildProjectExtra"))
        #expect(!filter.isAllowed("RunAllTests"))
    }

    @Test func prefixMatch() {
        let filter = ToolFilter(allowedTools: ["Xcode*"])
        #expect(filter.isAllowed("XcodeListWindows"))
        #expect(filter.isAllowed("Xcode"))
        #expect(!filter.isAllowed("BuildProject"))
    }

    @Test func starMatchesAll() {
        let filter = ToolFilter(allowedTools: ["*"])
        #expect(filter.isAllowed("BuildProject"))
    }

    @Test func emptyAllowedDeniesAll() {
        let filter = ToolFilter(allowedTools: [])
        #expect(!filter.isAllowed("BuildProject"))
    }

    @Test func deniedTakesPrecedence() {
        let filter = ToolFilter(allowedTools: ["Xcode*", "BuildProject"], deniedTools: ["XcodeListWindows", "Build*"])
        #expect(filter.isAllowed("XcodeOpenWorkspace"))
        #expect(!filter.isAllowed("XcodeListWindows"))
        #expect(!filter.isAllowed("BuildProject"))
    }

    @Test func deniedOnly() {
        let filter = ToolFilter(deniedTools: ["die"])
        #expect(filter.isAllowed("echo_path"))
        #expect(!filter.isAllowed("die"))
    }

    @Test func mutatingPatternsRebuildsMatching() {
        var filter = ToolFilter()
        #expect(filter.allowedTools == nil)
        #expect(filter.isAllowed("BuildProject"))
        // 空配列は全拒否、nil に戻すと全許可（意味の区別を維持する）。
        filter.allowedTools = []
        #expect(!filter.isAllowed("BuildProject"))
        filter.allowedTools = ["Build*"]
        #expect(filter.isAllowed("BuildProject"))
        filter.deniedTools = ["BuildProject"]
        #expect(!filter.isAllowed("BuildProject"))
        filter.allowedTools = nil
        #expect(filter.isAllowed("RunAllTests"))
        #expect(!filter.isAllowed("BuildProject"))
    }

    @Test func configDecodingAndValidation() throws {
        let json = #"{"allowedTools":["Xcode*"],"deniedTools":["XcodeListWindows"]}"#
        let config = try JSONDecoder().decode(BridgeConfig.self, from: Data(json.utf8))
        #expect(config.allowedTools == ["Xcode*"])
        #expect(config.deniedTools == ["XcodeListWindows"])
        #expect(config.toolFilter.isAllowed("XcodeOpenWorkspace"))
        #expect(!config.toolFilter.isAllowed("XcodeListWindows"))
        try config.validate()

        // 省略時は全許可
        let defaultConfig = try JSONDecoder().decode(BridgeConfig.self, from: Data("{}".utf8))
        #expect(defaultConfig.allowedTools == nil)
        #expect(defaultConfig.deniedTools == [])
        #expect(defaultConfig.toolFilter.isAllowed("anything"))

        // 空文字パターンはエラー
        #expect(throws: (any Error).self) { try BridgeConfig(allowedTools: [""]).validate() }
        #expect(throws: (any Error).self) { try BridgeConfig(deniedTools: [" "]).validate() }
    }

    @Test func unsupportedPatternsRejected() throws {
        // 何にも一致しないパターンを黙って受け入れると、拒否したつもりのツールが許可される。
        for pattern in ["*Write*", "Xcode*Write", "*Write", "Xcode**", " XcodeWrite", "XcodeWrite ", "Xcode*\n", "Xcode *", " *"] {
            #expect(throws: ConfigError.self, "\(pattern)") { try BridgeConfig(deniedTools: [pattern]).validate() }
            #expect(throws: ConfigError.self, "\(pattern)") { try BridgeConfig(allowedTools: [pattern]).validate() }
            #expect(throws: ConfigError.self, "\(pattern)") {
                try BridgeConfig(disableResultTextPathMappingTools: [pattern]).validate()
            }
        }
        try BridgeConfig(allowedTools: ["*", "Xcode*"], deniedTools: ["BuildProject"]).validate()
    }
}
