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
/// 文字列がマッピングのプレフィックスと一致するか、プレフィックス + "/" で
/// 始まる場合に置き換える。長いプレフィックスを優先する。
public struct PathMapper: Sendable {
    private let mappings: [PathMapping]

    public init(mappings: [PathMapping]) {
        self.mappings = mappings.sorted { $0.from.count > $1.from.count }
    }

    public var isEmpty: Bool { mappings.isEmpty }

    /// コンテナ側 → Mac側（ツール引数用）。
    public func mapToHost(_ string: String) -> String {
        rewrite(string, pairs: mappings.map { ($0.from, $0.to) })
    }

    /// Mac側 → コンテナ側（ツール結果用）。
    public func mapToContainer(_ string: String) -> String {
        let pairs = mappings.map { ($0.to, $0.from) }.sorted { $0.0.count > $1.0.count }
        return rewrite(string, pairs: pairs)
    }

    private func rewrite(_ string: String, pairs: [(String, String)]) -> String {
        for (from, to) in pairs {
            if string == from {
                return to
            }
            // ルート "/" は全ての絶対パスのプレフィックスとして扱う。
            let prefix = from == "/" ? "/" : from + "/"
            if string.hasPrefix(prefix) {
                let rest = from == "/" ? string : String(string.dropFirst(from.count))
                return to == "/" ? rest : to + rest
            }
        }
        return string
    }

    /// Value 中の全文字列を再帰的に書き換える。
    public func mapValueToHost(_ value: Value) -> Value {
        mapValue(value, transform: mapToHost)
    }

    public func mapValueToContainer(_ value: Value) -> Value {
        mapValue(value, transform: mapToContainer)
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
    public func mapResultToContainer(_ result: CallTool.Result) -> CallTool.Result {
        guard !isEmpty else { return result }
        var result = result
        result.content = result.content.map { block in
            switch block {
            case .text(let text, let annotations, let meta):
                return .text(mapTextToContainer(text), annotations: annotations, meta: meta)
            default:
                return block
            }
        }
        if let structured = result.structuredContent {
            result.structuredContent = mapValueToContainer(structured)
        }
        return result
    }

    /// テキスト中に埋め込まれたパスも置き換える。
    /// プレフィックスの直後がパス区切りか終端・非パス文字の場合だけ置き換え、
    /// `/Users/me/foobar` のような部分一致の誤爆を避ける。
    private func mapTextToContainer(_ text: String) -> String {
        var text = text
        for mapping in mappings.sorted(by: { $0.to.count > $1.to.count }) {
            text = Self.replacePathPrefix(in: text, from: mapping.to, to: mapping.from)
        }
        return text
    }

    static func replacePathPrefix(in text: String, from: String, to: String) -> String {
        guard !from.isEmpty else { return text }
        var result = ""
        var rest = Substring(text)
        while let range = rest.range(of: from) {
            let after = rest[range.upperBound...]
            let boundaryOK = after.isEmpty || after.first == "/"
                || !(after.first!.isLetter || after.first!.isNumber || after.first == "_" || after.first == "-" || after.first == ".")
            result += rest[..<range.lowerBound]
            result += boundaryOK ? to : from
            rest = after
        }
        result += rest
        return result
    }
}
