/// ツール名パターン。完全一致と、末尾 `*` の前方一致（例 `Xcode*`）を
/// サポートする。`*` のみは全ツールに一致する。末尾以外の `*` は
/// ワイルドカードではなく文字どおり照合する。
///
/// `allowedTools` / `deniedTools` /
/// `disableResultTextPathMappingTools` で共通に使う。初期化時に
/// 前方一致プレフィックスを切り出しておく。
public struct ToolNamePattern: Sendable, Equatable, Hashable {
    /// 設定に書かれたパターンそのもの。
    public let rawValue: String
    /// 末尾 `*` の場合の前方一致プレフィックス。完全一致なら nil。
    private let prefix: String?

    public init(_ rawValue: String) {
        self.rawValue = rawValue
        self.prefix = rawValue.hasSuffix("*") ? String(rawValue.dropLast()) : nil
    }

    public func matches(_ toolName: String) -> Bool {
        if let prefix {
            return toolName.hasPrefix(prefix)
        }
        return rawValue == toolName
    }
}

extension [ToolNamePattern] {
    /// 文字列パターン列から構築する。
    init(_ patterns: [String]) {
        self = patterns.map(ToolNamePattern.init)
    }

    /// いずれかのパターンに一致するか。
    func matches(_ toolName: String) -> Bool {
        contains { $0.matches(toolName) }
    }

    /// 元の文字列パターン列。
    var rawValues: [String] {
        map(\.rawValue)
    }
}
