import Foundation

/// ツール許可リスト判定。
///
/// - `allowedTools` が nil なら全許可。配列なら、そのパターンに一致する
///   ツールだけ許可する（空配列は全拒否）。
/// - `deniedTools` のパターンに一致するツールは、許可リストにあっても拒否する
///   （denied が優先）。
/// - パターンは `ToolNamePattern`（完全一致または末尾 `*` の前方一致）。
public struct ToolFilter: Sendable, Equatable {
    private var allowedPatterns: [ToolNamePattern]?
    private var deniedPatterns: [ToolNamePattern]

    /// 許可パターン。nil なら全許可、空配列は全拒否。
    public var allowedTools: [String]? {
        get { allowedPatterns?.rawValues }
        set { allowedPatterns = newValue.map { [ToolNamePattern]($0) } }
    }

    /// 拒否パターン。`allowedTools` より優先する。
    public var deniedTools: [String] {
        get { deniedPatterns.rawValues }
        set { deniedPatterns = [ToolNamePattern](newValue) }
    }

    public init(allowedTools: [String]? = nil, deniedTools: [String] = []) {
        self.allowedPatterns = allowedTools.map { [ToolNamePattern]($0) }
        self.deniedPatterns = [ToolNamePattern](deniedTools)
    }

    public func isAllowed(_ toolName: String) -> Bool {
        if deniedPatterns.matches(toolName) {
            return false
        }
        guard let allowedPatterns else { return true }
        return allowedPatterns.matches(toolName)
    }
}
