import Foundation

/// ツール許可リスト判定。
///
/// - `allowedTools` が nil なら全許可。配列なら、そのパターンに一致する
///   ツールだけ許可する（空配列は全拒否）。
/// - `deniedTools` のパターンに一致するツールは、許可リストにあっても拒否する
///   （denied が優先）。
/// - パターンは完全一致と、末尾 `*` の前方一致（例 `Xcode*`）をサポートする。
///   `*` のみは全ツールに一致する。
public struct ToolFilter: Sendable, Equatable {
    public var allowedTools: [String]?
    public var deniedTools: [String]

    public init(allowedTools: [String]? = nil, deniedTools: [String] = []) {
        self.allowedTools = allowedTools
        self.deniedTools = deniedTools
    }

    public func isAllowed(_ toolName: String) -> Bool {
        if deniedTools.contains(where: { Self.matches(pattern: $0, toolName: toolName) }) {
            return false
        }
        guard let allowedTools else { return true }
        return allowedTools.contains { Self.matches(pattern: $0, toolName: toolName) }
    }

    static func matches(pattern: String, toolName: String) -> Bool {
        if pattern.hasSuffix("*") {
            return toolName.hasPrefix(pattern.dropLast())
        }
        return pattern == toolName
    }
}
