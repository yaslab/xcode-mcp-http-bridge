import Foundation
import XCTest

@testable import BridgeCore

final class ToolFilterTests: XCTestCase {
    func testOmittedAllowsAll() {
        let filter = ToolFilter()
        XCTAssertTrue(filter.isAllowed("BuildProject"))
        XCTAssertTrue(filter.isAllowed("anything"))
    }

    func testExactMatch() {
        let filter = ToolFilter(allowedTools: ["BuildProject", "XcodeListWindows"])
        XCTAssertTrue(filter.isAllowed("BuildProject"))
        XCTAssertTrue(filter.isAllowed("XcodeListWindows"))
        XCTAssertFalse(filter.isAllowed("BuildProjectExtra"))
        XCTAssertFalse(filter.isAllowed("RunAllTests"))
    }

    func testPrefixMatch() {
        let filter = ToolFilter(allowedTools: ["Xcode*"])
        XCTAssertTrue(filter.isAllowed("XcodeListWindows"))
        XCTAssertTrue(filter.isAllowed("Xcode"))
        XCTAssertFalse(filter.isAllowed("BuildProject"))
    }

    func testStarMatchesAll() {
        let filter = ToolFilter(allowedTools: ["*"])
        XCTAssertTrue(filter.isAllowed("BuildProject"))
    }

    func testEmptyAllowedDeniesAll() {
        let filter = ToolFilter(allowedTools: [])
        XCTAssertFalse(filter.isAllowed("BuildProject"))
    }

    func testDeniedTakesPrecedence() {
        let filter = ToolFilter(
            allowedTools: ["Xcode*", "BuildProject"],
            deniedTools: ["XcodeListWindows", "Build*"]
        )
        XCTAssertTrue(filter.isAllowed("XcodeOpenWorkspace"))
        XCTAssertFalse(filter.isAllowed("XcodeListWindows"))
        XCTAssertFalse(filter.isAllowed("BuildProject"))
    }

    func testDeniedOnly() {
        let filter = ToolFilter(deniedTools: ["die"])
        XCTAssertTrue(filter.isAllowed("echo_path"))
        XCTAssertFalse(filter.isAllowed("die"))
    }

    func testConfigDecodingAndValidation() throws {
        let json = #"{"allowedTools":["Xcode*"],"deniedTools":["XcodeListWindows"]}"#
        let config = try JSONDecoder().decode(BridgeConfig.self, from: Data(json.utf8))
        XCTAssertEqual(config.allowedTools, ["Xcode*"])
        XCTAssertEqual(config.deniedTools, ["XcodeListWindows"])
        XCTAssertTrue(config.toolFilter.isAllowed("XcodeOpenWorkspace"))
        XCTAssertFalse(config.toolFilter.isAllowed("XcodeListWindows"))
        try config.validate()

        // 省略時は全許可
        let defaultConfig = try JSONDecoder().decode(BridgeConfig.self, from: Data("{}".utf8))
        XCTAssertNil(defaultConfig.allowedTools)
        XCTAssertEqual(defaultConfig.deniedTools, [])
        XCTAssertTrue(defaultConfig.toolFilter.isAllowed("anything"))

        // 空文字パターンはエラー
        XCTAssertThrowsError(try BridgeConfig(allowedTools: [""]).validate())
        XCTAssertThrowsError(try BridgeConfig(deniedTools: [" "]).validate())
    }
}
