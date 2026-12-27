import Foundation
import MCP

/// パスマッピング1件。`from`（コンテナ側）→ `to`（Mac側）。
public struct PathMapping: Codable, Sendable, Equatable {
    public var from: String
    public var to: String

    public init(from: String, to: String) {
        self.from = Self.normalize(from)
        self.to = Self.normalize(to)
    }

    private enum CodingKeys: String, CodingKey { case from, to }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        from = Self.normalize(try container.decode(String.self, forKey: .from))
        to = Self.normalize(try container.decode(String.self, forKey: .to))
    }

    /// 末尾のスラッシュを取り除く（ルート "/" はそのまま）。
    static func normalize(_ path: String) -> String {
        var path = path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }
}

/// ツール引数・結果中のパス文字列を書き換える。
///
/// 引数は文字列全体がマッピングのプレフィックスと一致する場合（と
/// `file://` URI）にだけ置き換える。結果のテキスト・structuredContent・
/// エラーメッセージは、埋め込まれたパスも置き換える。structuredContent
/// などの値全体が1つのパスなら、引数と同じ厳密な照合を使う。ただしファイル本文を
/// 返すツールでは本文中のパスまで書き換わると編集が壊れるため、
/// `disableResultTextPathMappingTools` に一致するツールでは結果テキストの
/// 変換を無効にできる（structuredContent はプレフィックス一致のみ残る）。
///
/// 制限: 括弧などの記号を含む隣のディレクトリ（`/Users/me/app(old)`）は、
/// structuredContent の値全体がそのパスなら変換しないが、文章中では区切りと
/// 区別できず途中まで変換するため、両者の結果が異なる。空白を含むディレクトリ名は曖昧なため、`/Users/me/foo bar/x` の
/// ようなパスは `/Users/me/foo` のマッピングで途中まで変換される。
public struct PathMapper: Sendable {
    /// 変換ルール1件。境界プレフィックスまで初期化時に構築しておく。
    private struct Rule: Sendable {
        let from: String
        let to: String
        /// 全体一致でない場合に要求するプレフィックス。
        /// ルート "/" は全ての絶対パスのプレフィックスとして扱う。
        let boundaryPrefix: String

        init(from: String, to: String) {
            self.from = from
            self.to = to
            self.boundaryPrefix = from == "/" ? "/" : from + "/"
        }
    }

    /// コンテナ側 → Mac側。`from` の長い順（最長一致）。
    private let toHostRules: [Rule]
    /// Mac側 → コンテナ側。`from`（マッピングの `to`）の長い順（最長一致）。
    /// テキスト中の埋め込みパス変換でも同じ表を使う。
    private let toContainerRules: [Rule]
    private let textMappingDisabledTools: [ToolNamePattern]

    public init(mappings: [PathMapping], disableResultTextPathMappingTools: [String] = []) {
        // 双方向の変換テーブルを初期化時に構築・ソートしておく。
        // 同じ長さ同士の順序（安定ソート）も従来どおりになるよう、
        // まず from の長い順に並べ、その並びから逆方向を導く。
        let sorted = mappings.sorted { $0.from.count > $1.from.count }
        self.toHostRules = sorted.map { Rule(from: $0.from, to: $0.to) }
        self.toContainerRules =
            sorted
            .map { Rule(from: $0.to, to: $0.from) }
            .sorted { $0.from.count > $1.from.count }
        self.textMappingDisabledTools = [ToolNamePattern](disableResultTextPathMappingTools)
    }

    public var isEmpty: Bool { toHostRules.isEmpty }

    private func isTextMappingDisabled(toolName: String?) -> Bool {
        guard let toolName else { return false }
        return textMappingDisabledTools.matches(toolName)
    }

    /// コンテナ側 → Mac側（ツール引数用）。全体一致と file:// URI のみ。
    public func mapToHost(_ string: String) -> String {
        guard !isEmpty else { return string }
        if let mapped = mapFileURI(string, rules: toHostRules) { return mapped }
        return rewrite(string, rules: toHostRules)
    }

    /// Mac側 → コンテナ側。全体一致と file:// URI のみ。
    public func mapToContainer(_ string: String) -> String {
        guard !isEmpty else { return string }
        if let mapped = mapFileURI(string, rules: toContainerRules) { return mapped }
        return rewrite(string, rules: toContainerRules)
    }

    private func mapFileURI(_ string: String, rules: [Rule]) -> String? {
        guard string.hasPrefix("file://") else { return nil }
        let rest = String(string.dropFirst("file://".count))
        // file:///path のみ変換する。host がある場合は変換しない。
        guard rest.hasPrefix("/") else { return string }
        // `#L10` などのフラグメントやクエリはパスに含めない。
        // パーセントエンコーディングは解釈せず、そのままプレフィックス照合する。
        let path = rest.prefix { $0 != "#" && $0 != "?" }
        return "file://" + rewrite(String(path), rules: rules) + rest.dropFirst(path.count)
    }

    private func rewrite(_ string: String, rules: [Rule]) -> String {
        for rule in rules {
            if string == rule.from { return rule.to }
            if string.hasPrefix(rule.boundaryPrefix) {
                let rest = rule.from == "/" ? string : String(string.dropFirst(rule.from.count))
                return rule.to == "/" ? rest : rule.to + rest
            }
        }
        return string
    }

    /// Value 中の全文字列を再帰的に書き換える（引数用、全体一致のみ）。
    public func mapValueToHost(_ value: Value) -> Value {
        guard !isEmpty else { return value }
        return mapValue(value, transform: mapToHost)
    }

    public func mapValueToContainer(_ value: Value) -> Value {
        guard !isEmpty else { return value }
        return mapValue(value, transform: mapToContainer)
    }

    private func mapValue(_ value: Value, transform: (String) -> String) -> Value {
        switch value {
        case .string(let string):
            return .string(transform(string))
        case .array(let array):
            return .array(array.map { mapValue($0, transform: transform) })
        case .object(let object):
            return .object(object.mapValues { mapValue($0, transform: transform) })
        case .null, .bool, .int, .double:
            return value
        }
    }

    /// ツール結果中のテキストと structuredContent のパスを逆変換する。
    public func mapResultToContainer(_ result: CallTool.Result, toolName: String? = nil) -> CallTool.Result {
        guard !isEmpty else { return result }
        let textEnabled = !isTextMappingDisabled(toolName: toolName)
        var result = result
        result.content = result.content.map { block in
            switch block {
            case .text(let text, let annotations, let meta):
                return .text(
                    textEnabled ? mapTextToContainer(text) : text,
                    annotations: annotations, meta: meta
                )
            case .resource(var content, let annotations, let meta):
                content.uri = mapToContainer(content.uri)
                if textEnabled, case .text(let text) = content.body {
                    content.body = .text(mapTextToContainer(text))
                }
                return .resource(content, annotations: annotations, meta: meta)
            case .resourceLink(var resource):
                resource.uri = mapToContainer(resource.uri)
                if textEnabled, let description = resource.description {
                    resource.description = mapTextToContainer(description)
                }
                return .resourceLink(resource)
            case .unknown(let type, let value):
                return .unknown(
                    type: type,
                    textEnabled
                        ? mapValue(value, transform: mapStructuredStringToContainer)
                        : mapValueToContainer(value)
                )
            default:
                return block
            }
        }
        if let structured = result.structuredContent {
            // 文章はテキストと同じ変換を適用し、content と結果を揃える。
            result.structuredContent =
                textEnabled
                ? mapValue(structured, transform: mapStructuredStringToContainer)
                : mapValueToContainer(structured)
        }
        return result
    }

    /// 上流のエラーメッセージ中のMac側パスを逆変換する。
    public func mapErrorToContainer(_ error: any Error) -> any Error {
        guard !isEmpty, let mcpError = error as? MCPError else { return error }
        func map(_ message: String?) -> String? { message.map(mapTextToContainer) }
        switch mcpError {
        case .parseError(let message):
            return MCPError.parseError(map(message))
        case .invalidRequest(let message):
            return MCPError.invalidRequest(map(message))
        case .methodNotFound(let message):
            return MCPError.methodNotFound(map(message))
        case .invalidParams(let message):
            return MCPError.invalidParams(map(message))
        case .internalError(let message):
            return MCPError.internalError(map(message))
        case .serverError(let code, let message, let data):
            return MCPError.serverError(
                code: code, message: mapTextToContainer(message),
                data: data.map { mapValue($0, transform: mapStructuredStringToContainer) }
            )
        case .resourceNotFound(let uri, let message):
            return MCPError.resourceNotFound(uri: mapToContainer(uri), message: map(message))
        case .headerMismatch(let message):
            return MCPError.headerMismatch(map(message))
        default:
            return error
        }
    }

    /// 構造化データ中の文字列を変換する。値全体が1つのパスなら境界が
    /// 明確なので厳密に照合し、`/Users/me/app(old)` のような隣の
    /// ディレクトリを途中まで変換しない。それ以外は文章として扱う。
    private func mapStructuredStringToContainer(_ string: String) -> String {
        Self.isSinglePath(string) ? mapToContainer(string) : mapTextToContainer(string)
    }

    /// 文字列全体が1つの絶対パス（または file URI）とみなせるか。
    /// 空白や区切り文字を含むものは、`path:10: error` やパスの列挙と
    /// 区別できないため対象にしない。末尾の `.` は文末と区別できない。
    private static func isSinglePath(_ string: String) -> Bool {
        let path = string.hasPrefix("file:///") ? string.dropFirst("file://".count) : string[...]
        guard path.hasPrefix("/"), !path.hasSuffix(".") else { return false }
        return !path.contains { $0.isWhitespace || ":,;\"'`".contains($0) }
    }

    /// テキスト中に埋め込まれたパスも置き換える（Mac側 → コンテナ側）。
    public func mapTextToContainer(_ text: String) -> String {
        guard !isEmpty else { return text }
        return mapText(text, rules: toContainerRules)
    }

    /// 元の文字列を一度だけ走査し、各位置で最長一致を適用する。
    /// 変換済みの部分は再評価しないため連鎖変換されない。
    /// 一致位置の直前がパス構成文字の場合（`/private/tmp/app` 中の
    /// `/tmp/app` など）は、より長いパスの途中なので置き換えない。
    private func mapText(_ text: String, rules: [Rule]) -> String {
        var result = ""
        var index = text.startIndex
        var previous: Character?
        while index < text.endIndex {
            let rest = text[index...]
            var matched = false
            for rule in rules where !rule.from.isEmpty && rest.hasPrefix(rule.from) {
                let (from, to) = (rule.from, rule.to)
                if let previous, Self.isPathConstituent(previous) { continue }
                let after = rest.dropFirst(from.count)
                if from == "/" {
                    // ルートは、直後がパス構成文字で始まる絶対パスだけを対象にする
                    // （"a / b" のようなパスでない "/" は置き換えない）。
                    guard let first = after.first, Self.isPathConstituent(first) else { continue }
                    result += to == "/" ? "/" : to + "/"
                    index = text.index(after: index)
                    previous = "/"
                    matched = true
                    break
                }
                guard Self.isRightBoundary(after) else { continue }
                // 置換先がルート "/" で残りも "/" から始まる場合は、
                // 残りのスラッシュを利用して二重スラッシュにしない
                // （mapToContainer の結果と一致させる）。
                if !(to == "/" && after.first == "/") {
                    result += to
                }
                index = text.index(index, offsetBy: from.count)
                previous = from.last
                matched = true
                break
            }
            if !matched {
                result.append(text[index])
                previous = text[index]
                index = text.index(after: index)
            }
        }
        return result
    }

    private static func isPathConstituent(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "-"
            || character == "." || character == "~"
    }

    /// 一致の直後がパスの続きでないこと。
    /// 末尾の `.` は、次の文字が英数字のときだけパスの続きとみなす
    /// （文末のピリオドでは変換し、`foo.swift` では変換しない）。
    private static func isRightBoundary(_ after: Substring) -> Bool {
        guard let first = after.first else { return true }
        if first == "/" { return true }
        if first == "." {
            let next = after.dropFirst().first
            return !(next?.isLetter == true || next?.isNumber == true)
        }
        // `app+old`・`app@2x`・`app%20copy` は別のディレクトリ名。左境界では
        // `@/path/args.resp` のように直前に来るため、右境界だけで見る。
        if first == "+" || first == "@" || first == "%" { return false }
        return !isPathConstituent(first)
    }
}
