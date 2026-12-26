import Foundation

/// ブリッジ設定。JSONファイルから読み込む。
public struct BridgeConfig: Codable, Sendable {
    /// バインドするホスト。ローカル利用のみのため 127.0.0.1 / localhost のみ許可する。
    public var host: String
    public var port: Int
    /// 上流（stdio MCPサーバー）の起動コマンド。既定は `xcrun mcpbridge`。
    public var upstreamCommand: [String]
    /// 上流プロセスへ追加で渡す環境変数。
    public var upstreamEnvironment: [String: String]
    /// パスマッピング（コンテナ側プレフィックス → Mac側プレフィックス）。
    public var pathMappings: [PathMapping]
    /// 監査ログの出力先ファイル。nil なら標準エラーへ書く。
    public var auditLogPath: String?
    /// セッションのアイドルタイムアウト（秒）。
    public var idleTimeoutSeconds: Int

    public init(
        host: String = "127.0.0.1",
        port: Int = 8765,
        upstreamCommand: [String] = ["/usr/bin/xcrun", "mcpbridge"],
        upstreamEnvironment: [String: String] = [:],
        pathMappings: [PathMapping] = [],
        auditLogPath: String? = nil,
        idleTimeoutSeconds: Int = 600
    ) {
        self.host = host
        self.port = port
        self.upstreamCommand = upstreamCommand
        self.upstreamEnvironment = upstreamEnvironment
        self.pathMappings = pathMappings
        self.auditLogPath = auditLogPath
        self.idleTimeoutSeconds = idleTimeoutSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case host, port, upstreamCommand, upstreamEnvironment, pathMappings, auditLogPath, idleTimeoutSeconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = BridgeConfig()
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? defaults.host
        port = try container.decodeIfPresent(Int.self, forKey: .port) ?? defaults.port
        upstreamCommand = try container.decodeIfPresent([String].self, forKey: .upstreamCommand) ?? defaults.upstreamCommand
        upstreamEnvironment = try container.decodeIfPresent([String: String].self, forKey: .upstreamEnvironment) ?? defaults.upstreamEnvironment
        pathMappings = try container.decodeIfPresent([PathMapping].self, forKey: .pathMappings) ?? defaults.pathMappings
        auditLogPath = try container.decodeIfPresent(String.self, forKey: .auditLogPath)
        idleTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .idleTimeoutSeconds) ?? defaults.idleTimeoutSeconds
    }

    public static func load(from url: URL) throws -> BridgeConfig {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(BridgeConfig.self, from: data)
    }

    public func validate() throws {
        guard host == "127.0.0.1" || host == "localhost" else {
            throw ConfigError.nonLoopbackHost(host)
        }
        guard (1...65535).contains(port) else {
            throw ConfigError.invalidPort(port)
        }
        guard !upstreamCommand.isEmpty else {
            throw ConfigError.emptyUpstreamCommand
        }
        guard upstreamCommand[0].hasPrefix("/") else {
            throw ConfigError.upstreamCommandNotAbsolute(upstreamCommand[0])
        }
        guard idleTimeoutSeconds > 0 else {
            throw ConfigError.invalidIdleTimeout(idleTimeoutSeconds)
        }
        var seenFrom: Set<String> = []
        var seenTo: Set<String> = []
        for mapping in pathMappings {
            guard mapping.from.hasPrefix("/"), mapping.to.hasPrefix("/") else {
                throw ConfigError.pathMappingNotAbsolute(mapping.from, mapping.to)
            }
            guard seenFrom.insert(mapping.from).inserted else {
                throw ConfigError.duplicatePathMapping(mapping.from)
            }
            guard seenTo.insert(mapping.to).inserted else {
                throw ConfigError.duplicatePathMapping(mapping.to)
            }
        }
    }
}

public enum ConfigError: Error, CustomStringConvertible {
    case nonLoopbackHost(String)
    case invalidPort(Int)
    case emptyUpstreamCommand
    case upstreamCommandNotAbsolute(String)
    case invalidIdleTimeout(Int)
    case pathMappingNotAbsolute(String, String)
    case duplicatePathMapping(String)

    public var description: String {
        switch self {
        case .nonLoopbackHost(let host):
            return "host は 127.0.0.1 か localhost のみ指定できます: \(host)"
        case .invalidPort(let port):
            return "port が範囲外です: \(port)"
        case .emptyUpstreamCommand:
            return "upstreamCommand が空です"
        case .upstreamCommandNotAbsolute(let command):
            return "upstreamCommand の先頭は絶対パスで指定してください: \(command)"
        case .invalidIdleTimeout(let seconds):
            return "idleTimeoutSeconds は正の値で指定してください: \(seconds)"
        case .pathMappingNotAbsolute(let from, let to):
            return "pathMappings は絶対パスで指定してください: \(from) -> \(to)"
        case .duplicatePathMapping(let path):
            return "pathMappings に重複があります: \(path)"
        }
    }
}
