import MCP
import Testing

@testable import BridgeCore

struct ToolChangesTests {
    private func tool(_ name: String, description: String = "desc", schema: Value = ["type": "object", "properties": [:]]) -> Tool {
        Tool(name: name, description: description, inputSchema: schema)
    }

    @Test func addition() {
        let changes = ToolChanges.compute(current: [:], upstreamTools: [tool("A"), tool("B")], filter: ToolFilter())
        #expect(changes.removedNames == [])
        #expect(changes.upsertedTools.map(\.name) == ["A", "B"])
        #expect(changes.allowedCount == 2)
        #expect(changes.filteredOutCount == 0)
    }

    @Test func removal() {
        let changes = ToolChanges.compute(
            current: ["A": tool("A"), "B": tool("B")],
            upstreamTools: [tool("A")],
            filter: ToolFilter()
        )
        #expect(changes.removedNames == ["B"])
        #expect(changes.upsertedTools == [])
    }

    @Test func schemaChangeIsUpsert() {
        let changed = tool("A", schema: ["type": "object", "properties": ["path": ["type": "string"]]])
        let changes = ToolChanges.compute(current: ["A": tool("A")], upstreamTools: [changed], filter: ToolFilter())
        #expect(changes.removedNames == [])
        #expect(changes.upsertedTools == [changed])
    }

    @Test func descriptionChangeIsUpsert() {
        let changed = tool("A", description: "new description")
        let changes = ToolChanges.compute(current: ["A": tool("A")], upstreamTools: [changed], filter: ToolFilter())
        #expect(changes.removedNames == [])
        #expect(changes.upsertedTools == [changed])
    }

    @Test func noChange() {
        let changes = ToolChanges.compute(
            current: ["A": tool("A"), "B": tool("B")],
            upstreamTools: [tool("B"), tool("A")],
            filter: ToolFilter()
        )
        #expect(changes.removedNames == [])
        #expect(changes.upsertedTools == [])
        #expect(changes.allowedCount == 2)
    }

    @Test func filteredOutToolIsRemoved() {
        // 登録済みでも、フィルタで許可されなくなれば削除になる。
        let changes = ToolChanges.compute(
            current: ["A": tool("A"), "B": tool("B")],
            upstreamTools: [tool("A"), tool("B")],
            filter: ToolFilter(deniedTools: ["B"])
        )
        #expect(changes.removedNames == ["B"])
        #expect(changes.upsertedTools == [])
        #expect(changes.allowedCount == 1)
        #expect(changes.filteredOutCount == 1)
    }

    @Test func emptyAllowedListRemovesAll() {
        // allowedTools が空配列なら全拒否。登録済みはすべて削除になる。
        let changes = ToolChanges.compute(
            current: ["A": tool("A")],
            upstreamTools: [tool("A")],
            filter: ToolFilter(allowedTools: [])
        )
        #expect(changes.removedNames == ["A"])
        #expect(changes.upsertedTools == [])
        #expect(changes.allowedCount == 0)
        #expect(changes.filteredOutCount == 1)
    }
}
