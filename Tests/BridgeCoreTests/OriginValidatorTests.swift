import MCP
import XCTest

@testable import BridgeCore

final class OriginValidatorTests: XCTestCase {
    private let validator = BridgeOriginValidator(port: 8765)
    private let context = HTTPValidationContext(method: "POST")

    private func status(host: String?, origin: String? = nil) -> Int? {
        var headers: [String: String] = [:]
        if let host { headers["Host"] = host }
        if let origin { headers["Origin"] = origin }
        let request = MCP.HTTPRequest(method: "POST", headers: headers, path: "/mcp")
        return validator.validate(request, context: context)?.statusCode
    }

    func testContainerHostsWithoutOriginAllowed() {
        XCTAssertNil(status(host: "host.containers.internal:8765"))
        XCTAssertNil(status(host: "host.docker.internal:8765"))
        XCTAssertNil(status(host: "192.168.1.10:8765"))
        XCTAssertNil(status(host: "[fd00::1]:8765"))
        XCTAssertNil(status(host: "127.0.0.1:8765"))
        XCTAssertNil(status(host: "localhost:8765"))
    }

    func testMaliciousOriginRejected() {
        XCTAssertEqual(
            status(host: "127.0.0.1:8765", origin: "https://evil.example.com"), 403)
        XCTAssertEqual(
            status(host: "host.containers.internal:8765", origin: "http://evil.example.com:8765"),
            403)
        XCTAssertEqual(status(host: "192.168.1.10:8765", origin: "null"), 403)
    }

    func testLoopbackOriginAllowed() {
        XCTAssertNil(status(host: "127.0.0.1:8765", origin: "http://127.0.0.1:8765"))
        XCTAssertNil(status(host: "localhost:8765", origin: "http://localhost:8765"))
    }

    func testUnknownDNSHostRejected() {
        // DNS リバインディング: 攻撃者ドメイン名の Host は弾く。
        XCTAssertEqual(status(host: "evil.example.com:8765"), 421)
    }

    func testWrongPortRejected() {
        XCTAssertEqual(status(host: "host.containers.internal:9999"), 421)
        XCTAssertEqual(status(host: "127.0.0.1"), 421)
    }

    func testExtraAllowedHost() {
        let validator = BridgeOriginValidator(port: 8765, extraAllowedHosts: ["my-mac.local"])
        let request = MCP.HTTPRequest(
            method: "POST", headers: ["Host": "my-mac.local:8765"], path: "/mcp")
        XCTAssertNil(validator.validate(request, context: context))
    }
}

extension OriginValidatorTests {
    func testLoopbackDomainOriginRejected() {
        let validator = BridgeOriginValidator(port: 8765)
        let request = MCP.HTTPRequest(
            method: "POST",
            headers: [
                "Origin": "http://127.0.0.1.evil.example:8765",
                "Host": "127.0.0.1:8765",
            ],
            path: "/mcp")
        let response = validator.validate(
            request, context: HTTPValidationContext(method: "POST"))
        XCTAssertEqual(response?.statusCode, 403)
    }
}
