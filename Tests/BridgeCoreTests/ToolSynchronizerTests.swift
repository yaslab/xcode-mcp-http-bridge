import Foundation
import MCP
import Synchronization
import Testing

@testable import BridgeCore

/// ToolSynchronizer の取得／適用分離、適用直列化、世代・キャンセル・
/// shutdown 検証、中断後の再同期を確認する。
///
/// 登録先は SDK の Server の代わりにフェイクを使い、登録・解除の発行を
/// ゲートで止めて「発行中」に次世代や shutdown を割り込ませる。
struct ToolSynchronizerTests {
    /// キャンセルに応じない待機ゲート。解放後は素通りする。
    private final class Gate: Sendable {
        private struct State {
            var continuations: [CheckedContinuation<Void, Never>] = []
            var released = false
        }

        private let state = Mutex(State())

        func wait() async {
            await withCheckedContinuation { continuation in
                let alreadyReleased = state.withLock { state in
                    if state.released { return true }
                    state.continuations.append(continuation)
                    return false
                }
                if alreadyReleased {
                    continuation.resume()
                }
            }
        }

        func release() {
            let continuations = state.withLock { state in
                state.released = true
                defer { state.continuations = [] }
                return state.continuations
            }
            for continuation in continuations {
                continuation.resume()
            }
        }
    }

    /// フェイク登録先。SDK と同じく、同名の再登録は置換になり、
    /// 古いハンドルの remove は何もしない。
    private final class FakeToolRegistry: Sendable {
        private struct State {
            var tools: [String: Tool] = [:]
            var handleIDs: [String: UUID] = [:]
            var addAttempts: [String] = []
            var removeAttempts: [String] = []
            var addGates: [String: Gate] = [:]
            var removeGates: [String: Gate] = [:]
        }

        private let state = Mutex(State())

        var tools: [String: Tool] { state.withLock { $0.tools } }
        var addAttempts: [String] { state.withLock { $0.addAttempts } }
        var removeAttempts: [String] { state.withLock { $0.removeAttempts } }

        func gateAdd(of name: String) -> Gate {
            let gate = Gate()
            state.withLock { $0.addGates[name] = gate }
            return gate
        }

        func gateRemove(of name: String) -> Gate {
            let gate = Gate()
            state.withLock { $0.removeGates[name] = gate }
            return gate
        }

        func add(_ tool: Tool) async -> ToolRegistrationHandle {
            let gate = state.withLock { state in
                state.addAttempts.append(tool.name)
                return state.addGates[tool.name]
            }
            // 発行済み登録はキャンセルされても完了する前提を再現する。
            await gate?.wait()
            let id = UUID()
            state.withLock { state in
                state.tools[tool.name] = tool
                state.handleIDs[tool.name] = id
            }
            return ToolRegistrationHandle(id: id) { [self] in
                await remove(name: tool.name, id: id)
            }
        }

        private func remove(name: String, id: UUID) async {
            let gate = state.withLock { state in
                state.removeAttempts.append(name)
                return state.removeGates[name]
            }
            await gate?.wait()
            state.withLock { state in
                // 置換済みの古いハンドルでは消さない（SDK の登録ID照合）。
                guard state.handleIDs[name] == id else { return }
                state.tools.removeValue(forKey: name)
                state.handleIDs.removeValue(forKey: name)
            }
        }
    }

    /// 取得結果を順に返すフェイク。ゲート付きの取得はキャンセルに
    /// 応じず、解放後に正常終了する（遅れて戻る旧世代の再現）。
    private final class FakeFetch: Sendable {
        private struct State {
            var queue: [(gate: Gate?, tools: [Tool])] = []
            var callCount = 0
        }

        private let state = Mutex(State())

        var callCount: Int { state.withLock { $0.callCount } }

        func enqueue(_ tools: [Tool], gate: Gate? = nil) {
            state.withLock { $0.queue.append((gate, tools)) }
        }

        func fetch(timeout: Duration) async throws -> [Tool] {
            let next = state.withLock { state in
                state.callCount += 1
                return state.queue.isEmpty ? nil : state.queue.removeFirst()
            }
            guard let next else { return [] }
            await next.gate?.wait()
            return next.tools
        }
    }

    private struct DiscardSink: AuditSink {
        mutating func write(_ data: Data) {}
    }

    private func tool(_ name: String, description: String = "desc") -> Tool {
        Tool(name: name, description: description, inputSchema: ["type": "object", "properties": [:]])
    }

    private func makeSynchronizer(fetch: FakeFetch, registry: FakeToolRegistry) -> ToolSynchronizer {
        ToolSynchronizer(
            fetchTools: { timeout in try await fetch.fetch(timeout: timeout) },
            addTool: { tool in await registry.add(tool) },
            audit: AuditLog(sink: DiscardSink()),
            toolSyncTimeout: .seconds(60))
    }

    private func waitUntil(_ description: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<1000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("条件が満たされませんでした: \(description)")
    }

    @Test func lateFetchAfterTimeoutDoesNotApplyOldSnapshot() async throws {
        // タイムアウト後に旧世代の取得が正常終了しても、その古い
        // スナップショットは適用されず、再同期の新しい取得で収束する。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry)
        let fetchGate = Gate()
        fetch.enqueue([tool("old_tool")], gate: fetchGate)
        fetch.enqueue([tool("new_tool")])

        await #expect(throws: ToolSyncError.self) {
            try await synchronizer.sync(timeout: .milliseconds(50))
        }
        // 旧世代の取得を遅れて正常終了させる。
        fetchGate.release()

        try await waitUntil("再同期で new_tool が登録される") {
            await synchronizer.registeredToolsSnapshot.keys.sorted() == ["new_tool"]
        }
        #expect(registry.addAttempts == ["new_tool"])
        #expect(registry.tools == (await synchronizer.registeredToolsSnapshot))
    }

    @Test func nextGenerationDuringAddConvergesToLatestSnapshot() async throws {
        // 登録発行中に旧世代がタイムアウトし、次世代が始まっても、
        // 適用は直列化され最終状態は次世代のスナップショットに一致する。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry)
        fetch.enqueue([tool("a_tool")])
        try await synchronizer.sync()

        let addGate = registry.gateAdd(of: "b_tool")
        fetch.enqueue([tool("a_tool"), tool("b_tool")])
        await #expect(throws: ToolSyncError.self) {
            try await synchronizer.sync(timeout: .milliseconds(200))
        }
        #expect(registry.addAttempts == ["a_tool", "b_tool"])

        // b_tool が消えた新しいスナップショットの次世代を開始する。
        // 取得は進むが適用は旧世代の発行完了まで待つ。
        fetch.enqueue([tool("a_tool")])
        let next = Task { try await synchronizer.sync() }
        try await waitUntil("次世代の取得が始まる") { fetch.callCount == 3 }
        addGate.release()
        try await next.value

        #expect(registry.removeAttempts == ["b_tool"])
        #expect(registry.tools.keys.sorted() == ["a_tool"])
        #expect(registry.tools == (await synchronizer.registeredToolsSnapshot))
    }

    @Test func nextGenerationDuringRemoveConvergesToLatestSnapshot() async throws {
        // 解除発行中に旧世代がタイムアウトし、次世代が同名ツールを
        // 再登録しても、古い解除で新しい登録が消えたりしない。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry)
        fetch.enqueue([tool("a_tool"), tool("b_tool")])
        try await synchronizer.sync()

        let removeGate = registry.gateRemove(of: "b_tool")
        fetch.enqueue([tool("a_tool")])
        await #expect(throws: ToolSyncError.self) {
            try await synchronizer.sync(timeout: .milliseconds(200))
        }
        #expect(registry.removeAttempts == ["b_tool"])

        // b_tool が新しい定義で戻った次世代を開始する。
        let updated = tool("b_tool", description: "updated")
        fetch.enqueue([tool("a_tool"), updated])
        let next = Task { try await synchronizer.sync() }
        try await waitUntil("次世代の取得が始まる") { fetch.callCount == 3 }
        removeGate.release()
        try await next.value

        #expect(registry.tools["b_tool"] == updated)
        #expect(registry.tools == (await synchronizer.registeredToolsSnapshot))
    }

    @Test func shutdownDuringFetchDoesNotApply() async throws {
        // 取得中の shutdown は取得の完了を待たずに戻り、遅れて戻った
        // 取得結果は適用されない。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry)
        let fetchGate = Gate()
        fetch.enqueue([tool("a_tool")], gate: fetchGate)

        let syncing = Task { try await synchronizer.sync() }
        try await waitUntil("取得が始まる") { fetch.callCount == 1 }
        await synchronizer.shutdown()
        await #expect(throws: CancellationError.self) {
            try await syncing.value
        }

        fetchGate.release()
        // 遅れて戻った取得が適用フェーズで弾かれるまで待つ。
        try await Task.sleep(for: .milliseconds(200))
        #expect(registry.addAttempts.isEmpty)
        #expect(registry.tools.isEmpty)
        #expect(await synchronizer.registeredToolsSnapshot.isEmpty)
    }

    @Test func shutdownDuringAddWaitsAndStopsFurtherChanges() async throws {
        // 適用中の shutdown は発行済み1件の記録まで待ち、それ以降の
        // 変更は行われない。戻った後に登録が書き換わることもない。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry)
        let addGate = registry.gateAdd(of: "a_tool")
        fetch.enqueue([tool("a_tool"), tool("b_tool")])

        let syncing = Task { try await synchronizer.sync() }
        try await waitUntil("a_tool の登録が発行される") { registry.addAttempts == ["a_tool"] }

        let shutdownFinished = Mutex(false)
        let shuttingDown = Task {
            await synchronizer.shutdown()
            shutdownFinished.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(shutdownFinished.withLock { $0 } == false)

        addGate.release()
        await shuttingDown.value
        await #expect(throws: CancellationError.self) {
            try await syncing.value
        }
        // 発行済みの a_tool だけが残り、b_tool は登録されない。
        #expect(registry.addAttempts == ["a_tool"])
        #expect(registry.tools.keys.sorted() == ["a_tool"])
        #expect(registry.tools == (await synchronizer.registeredToolsSnapshot))
    }

    @Test func partialApplyTimeoutResyncsToFinalState() async throws {
        // 適用途中でタイムアウトして中断しても、再同期で最終状態が
        // 上流スナップショットに一致する。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry)
        let addGate = registry.gateAdd(of: "a_tool")
        fetch.enqueue([tool("a_tool"), tool("b_tool")])
        fetch.enqueue([tool("a_tool"), tool("b_tool")])

        await #expect(throws: ToolSyncError.self) {
            try await synchronizer.sync(timeout: .milliseconds(200))
        }
        #expect(registry.addAttempts == ["a_tool"])
        addGate.release()

        try await waitUntil("再同期で b_tool まで登録される") {
            await synchronizer.registeredToolsSnapshot.keys.sorted() == ["a_tool", "b_tool"]
        }
        #expect(fetch.callCount == 2)
        #expect(registry.tools == (await synchronizer.registeredToolsSnapshot))
    }
}
