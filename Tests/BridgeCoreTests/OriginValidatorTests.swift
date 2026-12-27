import MCP
import Testing

@testable import BridgeCore

struct OriginValidatorTests {
    private let validator = BridgeOriginValidator(port: 8765)
    private let context = HTTPValidationContext(method: "POST")

    private func status(host: String?, origin: String? = nil) -> Int? {
        var headers: [String: String] = [:]
        if let host { headers["Host"] = host }
        if let origin { headers["Origin"] = origin }
        let request = MCP.HTTPRequest(method: "POST", headers: headers, path: "/mcp")
        return validator.validate(request, context: context)?.statusCode
    }

    @Test func containerHostsWithoutOriginAllowed() {
        #expect(status(host: "host.containers.internal:8765") == nil)
        #expect(status(host: "host.docker.internal:8765") == nil)
        #expect(status(host: "192.168.1.10:8765") == nil)
        #expect(status(host: "[fd00::1]:8765") == nil)
        #expect(status(host: "127.0.0.1:8765") == nil)
        #expect(status(host: "localhost:8765") == nil)
    }

    @Test func maliciousOriginRejected() {
        #expect(status(host: "127.0.0.1:8765", origin: "https://evil.example.com") == 403)
        #expect(status(host: "host.containers.internal:8765", origin: "http://evil.example.com:8765") == 403)
        #expect(status(host: "192.168.1.10:8765", origin: "null") == 403)
    }

    @Test func loopbackOriginAllowed() {
        #expect(status(host: "127.0.0.1:8765", origin: "http://127.0.0.1:8765") == nil)
        #expect(status(host: "localhost:8765", origin: "http://localhost:8765") == nil)
    }

    @Test func unknownDNSHostRejected() {
        // DNS リバインディング: 攻撃者ドメイン名の Host は弾く。
        #expect(status(host: "evil.example.com:8765") == 421)
    }

    @Test func wrongPortRejected() {
        #expect(status(host: "host.containers.internal:9999") == 421)
        #expect(status(host: "127.0.0.1") == 421)
    }

    @Test func extraAllowedHost() {
        let validator = BridgeOriginValidator(port: 8765, extraAllowedHosts: ["my-mac.local"])
        let request = MCP.HTTPRequest(
            method: "POST", headers: ["Host": "my-mac.local:8765"], path: "/mcp"
        )
        #expect(validator.validate(request, context: context) == nil)
    }
}

extension OriginValidatorTests {
    @Test func loopbackDomainOriginRejected() {
        let validator = BridgeOriginValidator(port: 8765)
        let request = MCP.HTTPRequest(
            method: "POST",
            headers: [
                "Origin": "http://127.0.0.1.evil.example:8765",
                "Host": "127.0.0.1:8765",
            ],
            path: "/mcp"
        )
        let response = validator.validate(
            request, context: HTTPValidationContext(method: "POST")
        )
        #expect(response?.statusCode == 403)
    }
}
