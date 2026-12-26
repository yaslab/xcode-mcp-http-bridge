import Foundation
import MCP

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Origin / Host 検証。ブラウザ経由の攻撃と DNS リバインディングを防ぐ。
///
/// SDK の `OriginValidator` は許可リストの完全一致（ポートの `:*` のみ）で、
/// IP アドレスの Host をまとめて許可できない。dev container からは
/// `Host: host.containers.internal:8765` や IP アドレスで来るため自前で検証する。
///
/// - `Origin` がある場合（ブラウザは必ず付ける）: ループバックの Origin のみ許可。
///   悪意ある Web ページから localhost や LAN 内アドレスへ POST されても弾く。
/// - `Origin` が無い場合（非ブラウザの MCP クライアント）: Host が
///   ループバック、`host.containers.internal`、`host.docker.internal`、
///   IP アドレスリテラル、または設定した待ち受けホスト名なら許可する。
///   それ以外の DNS 名は、攻撃者ドメインがこのマシンへ解決される
///   DNS リバインディングの可能性があるため弾く。
public struct BridgeOriginValidator: HTTPRequestValidator {
    public let port: Int
    /// 待ち受けホスト名など、追加で許可する Host 名（小文字で保持）。
    public let extraAllowedHosts: Set<String>

    private static let allowedHostNames: Set<String> = [
        "localhost",
        "host.containers.internal",
        "host.docker.internal",
    ]

    public init(port: Int, extraAllowedHosts: [String] = []) {
        self.port = port
        self.extraAllowedHosts = Set(
            extraAllowedHosts.map { $0.lowercased() }.filter { $0 != "0.0.0.0" && $0 != "::" })
    }

    public func validate(_ request: MCP.HTTPRequest, context: HTTPValidationContext)
        -> MCP.HTTPResponse?
    {
        if let origin = request.value(forHeader: HTTPHeaderName.origin) {
            guard Self.isLoopbackOrigin(origin, port: port) else {
                return .error(
                    statusCode: 403,
                    .invalidRequest("Forbidden: Origin not allowed"),
                    sessionID: nil
                )
            }
        }
        if let host = request.value(forHeader: HTTPHeaderName.host) {
            guard isAllowedHost(host) else {
                return .error(
                    statusCode: 421,
                    .invalidRequest("Misdirected Request: Host header not allowed"),
                    sessionID: nil
                )
            }
        }
        return nil
    }

    private func isAllowedHost(_ header: String) -> Bool {
        guard let (host, headerPort) = Self.splitHostPort(header) else { return false }
        // ポートが書かれていれば待ち受けポートと一致すること。
        // 書かれていない場合は既定ポート（80）扱いのため、待ち受けが 80 のときのみ許可する。
        if let headerPort {
            guard headerPort == port else { return false }
        } else {
            guard port == 80 else { return false }
        }
        return Self.allowedHostNames.contains(host)
            || extraAllowedHosts.contains(host)
            || Self.isIPLiteral(host)
    }

    /// `http://127.0.0.1:8765` のようなループバック Origin かどうか。
    static func isLoopbackOrigin(_ origin: String, port: Int) -> Bool {
        let lower = origin.lowercased()
        guard lower.hasPrefix("http://") else { return false }
        let authority = String(lower.dropFirst("http://".count))
        guard !authority.contains("/"), let (host, originPort) = splitHostPort(authority)
        else { return false }
        if let originPort {
            guard originPort == port else { return false }
        } else {
            guard port == 80 else { return false }
        }
        return host == "localhost" || host == "::1"
            || (host.hasPrefix("127.") && isIPLiteral(host))
    }

    /// Host ヘッダー（または Origin の authority）をホスト名とポートに分ける。
    /// ホスト名は小文字化し、IPv6 の角括弧は外す。
    static func splitHostPort(_ value: String) -> (host: String, port: Int?)? {
        let trimmed = value.trimmingCharacters(in: .whitespaces).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let rest = trimmed[trimmed.index(after: close)...]
            if rest.isEmpty { return (host, nil) }
            guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()), (0...65535).contains(port)
            else { return nil }
            return (host, port)
        }
        // 角括弧なしでコロンが複数あるものは IPv6 リテラルそのもの（ポートなし）。
        if trimmed.filter({ $0 == ":" }).count > 1 {
            return (trimmed, nil)
        }
        if let colon = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<colon])
            guard !host.isEmpty, let port = Int(trimmed[trimmed.index(after: colon)...]),
                (0...65535).contains(port)
            else { return nil }
            return (host, port)
        }
        return (trimmed, nil)
    }

    static func isIPLiteral(_ host: String) -> Bool {
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 { return true }
        var ipv6 = in6_addr()
        return inet_pton(AF_INET6, host, &ipv6) == 1
    }
}
