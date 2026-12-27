import Foundation

/// ブリッジ設定。JSONファイルから読み込む。
public struct BridgeConfig: Codable, Sendable {
    /// 待ち受けホスト。既定はループバックのみ。
    /// dev container から到達させる場合は "0.0.0.0" 等を指定するが、
    /// 認証はないため LAN 内の他端末からも到達できるようになる。
    public var listenHost: String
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
    /// 同時セッション数の上限。セッションごとに上流を1つ起動する。
    public var maxSessions: Int
    /// 許可するツールのパターン（完全一致または末尾 `*` の前方一致）。
    /// nil なら全許可。空配列は全拒否。
    public var allowedTools: [String]?
    /// 拒否するツールのパターン。`allowedTools` より優先する。
    public var deniedTools: [String]
    /// 結果テキストのパスマッピングを無効にするツールのパターン。
    /// ファイル本文を返すツールで本文中のパスが書き換わるのを防ぐ。
    public var disableResultTextPathMappingTools: [String]

    public init(
        listenHost: String = "127.0.0.1",
        port: Int = 8765,
        upstreamCommand: [String] = ["/usr/bin/xcrun", "mcpbridge"],
        upstreamEnvironment: [String: String] = [:],
        pathMappings: [PathMapping] = [],
        auditLogPath: String? = nil,
        idleTimeoutSeconds: Int = 600,
        maxSessions: Int = 4,
        allowedTools: [String]? = nil,
        deniedTools: [String] = [],
        disableResultTextPathMappingTools: [String] = []
    ) {
        self.listenHost = listenHost
        self.port = port
        self.upstreamCommand = upstreamCommand
        self.upstreamEnvironment = upstreamEnvironment
        self.pathMappings = pathMappings
        self.auditLogPath = auditLogPath
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.maxSessions = maxSessions
        self.allowedTools = allowedTools
        self.deniedTools = deniedTools
        self.disableResultTextPathMappingTools = disableResultTextPathMappingTools
    }

    /// 設定から作るツール許可リスト判定。
    public var toolFilter: ToolFilter {
        ToolFilter(allowedTools: allowedTools, deniedTools: deniedTools)
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case listenHost, port, upstreamCommand, upstreamEnvironment, pathMappings, auditLogPath,
            idleTimeoutSeconds, maxSessions, allowedTools, deniedTools,
            disableResultTextPathMappingTools
    }

    private struct AnyCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    /// 旧設定キー。`listenHost` が無い場合のみ読む。
    private enum LegacyCodingKeys: String, CodingKey {
        case host
    }

    public init(from decoder: Decoder) throws {
        // 未知のキーは誤記の可能性が高い。特に allowedTools の誤記が
        // 全ツール許可につながるため、警告でなくエラーにする。
        let allKeys = try decoder.container(keyedBy: AnyCodingKey.self)
        let known = Set(CodingKeys.allCases.map(\.rawValue) + ["host"])
        for key in allKeys.allKeys where !known.contains(key.stringValue) {
            throw ConfigError.unknownKey(key.stringValue)
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = BridgeConfig()
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        listenHost =
            try container.decodeIfPresent(String.self, forKey: .listenHost)
            ?? legacy.decodeIfPresent(String.self, forKey: .host)
            ?? defaults.listenHost
        port = try container.decodeIfPresent(Int.self, forKey: .port) ?? defaults.port
        upstreamCommand =
            try container.decodeIfPresent([String].self, forKey: .upstreamCommand)
            ?? defaults.upstreamCommand
        upstreamEnvironment =
            try container.decodeIfPresent([String: String].self, forKey: .upstreamEnvironment)
            ?? defaults.upstreamEnvironment
        pathMappings =
            try container.decodeIfPresent([PathMapping].self, forKey: .pathMappings)
            ?? defaults.pathMappings
        auditLogPath = try container.decodeIfPresent(String.self, forKey: .auditLogPath)
        idleTimeoutSeconds =
            try container.decodeIfPresent(Int.self, forKey: .idleTimeoutSeconds)
            ?? defaults.idleTimeoutSeconds
        maxSessions =
            try container.decodeIfPresent(Int.self, forKey: .maxSessions) ?? defaults.maxSessions
        allowedTools = try container.decodeIfPresent([String].self, forKey: .allowedTools)
        deniedTools =
            try container.decodeIfPresent([String].self, forKey: .deniedTools)
            ?? defaults.deniedTools
        disableResultTextPathMappingTools =
            try container.decodeIfPresent([String].self, forKey: .disableResultTextPathMappingTools)
            ?? defaults.disableResultTextPathMappingTools
    }

    public static func load(from url: URL) throws -> BridgeConfig {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(BridgeConfig.self, from: data)
    }

    /// 待ち受けがループバックのみかどうか。非ループバックでは起動時に警告を出す。
    public var isLoopbackListenHost: Bool {
        let host = listenHost.lowercased()
        return host == "localhost" || host == "::1" || host == "[::1]"
            || Self.isLoopbackIPv4(host)
    }

    /// `127.` で始まるドメイン名（127.0.0.1.evil.example 等）を
    /// ループバックと誤認しないよう、IPv4リテラルとして検証する。
    static func isLoopbackIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "127" else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy(\.isNumber) && Int(part).map { $0 <= 255 } == true
        }
    }

    public func validate() throws {
        guard !listenHost.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ConfigError.emptyListenHost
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
        guard maxSessions > 0 else {
            throw ConfigError.invalidMaxSessions(maxSessions)
        }
        for pattern in (allowedTools ?? []) + deniedTools + disableResultTextPathMappingTools {
            guard !pattern.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw ConfigError.emptyToolPattern
            }
            // 末尾の * の直前の空白（"Xcode *"）も、前方一致の文字列の一部になり誤記に気付けない。
            let name = pattern.hasSuffix("*") ? String(pattern.dropLast()) : pattern
            // 解釈できないパターンは何にも一致しない。特に deniedTools では
            // 拒否したつもりのツールが許可されるため、起動時エラーにする。
            guard pattern == pattern.trimmingCharacters(in: .whitespacesAndNewlines), name == name.trimmingCharacters(in: .whitespacesAndNewlines) else {
                throw ConfigError.toolPatternHasSurroundingWhitespace(pattern)
            }
            guard !name.contains("*") else {
                throw ConfigError.unsupportedToolPattern(pattern)
            }
        }
        var seenFrom: Set<String> = []
        var seenTo: Set<String> = []
        for mapping in pathMappings {
            guard mapping.from.hasPrefix("/"), mapping.to.hasPrefix("/") else {
                throw ConfigError.pathMappingNotAbsolute(mapping.from, mapping.to)
            }
            // to がルートだと全パスが対象になり誤変換が避けられないため拒否する。
            guard mapping.to != "/" else {
                throw ConfigError.pathMappingToRoot(mapping.from)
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
    case emptyListenHost
    case invalidPort(Int)
    case emptyUpstreamCommand
    case upstreamCommandNotAbsolute(String)
    case invalidIdleTimeout(Int)
    case invalidMaxSessions(Int)
    case pathMappingNotAbsolute(String, String)
    case duplicatePathMapping(String)
    case emptyToolPattern
    case toolPatternHasSurroundingWhitespace(String)
    case unsupportedToolPattern(String)
    case unknownKey(String)
    case pathMappingToRoot(String)

    public var description: String {
        switch self {
        case .emptyListenHost:
            return "listenHost が空です"
        case .invalidPort(let port):
            return "port が範囲外です: \(port)"
        case .emptyUpstreamCommand:
            return "upstreamCommand が空です"
        case .upstreamCommandNotAbsolute(let command):
            return "upstreamCommand の先頭は絶対パスで指定してください: \(command)"
        case .invalidIdleTimeout(let seconds):
            return "idleTimeoutSeconds は正の値で指定してください: \(seconds)"
        case .invalidMaxSessions(let count):
            return "maxSessions は正の値で指定してください: \(count)"
        case .pathMappingNotAbsolute(let from, let to):
            return "pathMappings は絶対パスで指定してください: \(from) -> \(to)"
        case .duplicatePathMapping(let path):
            return "pathMappings に重複があります: \(path)"
        case .emptyToolPattern:
            return "ツールのパターンに空のものがあります"
        case .toolPatternHasSurroundingWhitespace(let pattern):
            return "ツールのパターンの前後、または末尾の * の直前に空白があります: \"\(pattern)\""
        case .unsupportedToolPattern(let pattern):
            return "ツールのパターンで * を使えるのは末尾の1つだけです: \(pattern)"
        case .unknownKey(let key):
            return "設定に未知のキーがあります（誤記ではありませんか）: \(key)"
        case .pathMappingToRoot(let from):
            return "pathMappings の to にルート \"/\" は指定できません: \(from)"
        }
    }
}
