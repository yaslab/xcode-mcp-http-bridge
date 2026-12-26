import Testing

@testable import BridgeCore

struct ToolNamePatternTests {
    @Test func exactMatchOnly() {
        let pattern = ToolNamePattern("BuildProject")
        #expect(pattern.matches("BuildProject"))
        #expect(!pattern.matches("BuildProjectExtra"))
        #expect(!pattern.matches("Build"))
        #expect(!pattern.matches(""))
    }

    @Test func trailingStarIsPrefixMatch() {
        let pattern = ToolNamePattern("Xcode*")
        #expect(pattern.matches("XcodeListWindows"))
        #expect(pattern.matches("Xcode"))
        #expect(!pattern.matches("BuildProject"))
        // `*` のみは全ツール（空文字含む）に一致する。
        #expect(ToolNamePattern("*").matches("anything"))
        #expect(ToolNamePattern("*").matches(""))
    }

    @Test func nonTrailingStarIsLiteral() {
        // 末尾以外の `*` はワイルドカードではない。
        let middle = ToolNamePattern("X*code")
        #expect(middle.matches("X*code"))
        #expect(!middle.matches("Xcode"))
        // 末尾の `*` だけが前方一致になり、残りの `*` は文字どおり照合する。
        let double = ToolNamePattern("Xcode**")
        #expect(double.matches("Xcode*ListWindows"))
        #expect(!double.matches("XcodeListWindows"))
    }

    @Test func matchingIsCaseSensitive() {
        #expect(!ToolNamePattern("BuildProject").matches("buildproject"))
        #expect(!ToolNamePattern("Xcode*").matches("xcodeListWindows"))
    }

    @Test func collectionMatchesAnyAndKeepsRawValues() {
        let patterns = [ToolNamePattern](["BuildProject", "Xcode*"])
        #expect(patterns.matches("BuildProject"))
        #expect(patterns.matches("XcodeListWindows"))
        #expect(!patterns.matches("RunAllTests"))
        #expect(patterns.rawValues == ["BuildProject", "Xcode*"])
        #expect(![ToolNamePattern]([]).matches("BuildProject"))
    }
}
