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
/// タイミング依存のテストが多いため直列実行し、並行負荷で
/// 他のタイミング系テストを不安定にしない。
@Suite(.serialized)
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
            var queue: [(gate: Gate?, result: Result<[Tool], any Error>)] = []
            var callCount = 0
        }

        private let state = Mutex(State())

        var callCount: Int { state.withLock { $0.callCount } }

        func enqueue(_ tools: [Tool], gate: Gate? = nil) {
            state.withLock { $0.queue.append((gate, .success(tools))) }
        }

        func enqueueError(_ error: any Error, gate: Gate? = nil) {
            state.withLock { $0.queue.append((gate, .failure(error))) }
        }

        func fetch(timeout: Duration) async throws -> [Tool] {
            let next = state.withLock { state in
                state.callCount += 1
                return state.queue.isEmpty ? nil : state.queue.removeFirst()
            }
            guard let next else { return [] }
            await next.gate?.wait()
            return try next.result.get()
        }
    }

    /// 一時的な上流エラーの再現用。
    private struct TransientFetchError: Error, CustomStringConvertible {
        var description: String { "transient upstream error" }
    }

    /// 監査ログの記録先。JSON 1行ごとに保持する。
    private final class AuditCapture: Sendable {
        private let records = Mutex<[String]>([])

        var lines: [String] { records.withLock { $0 } }

        func append(_ data: Data) {
            let line = String(decoding: data, as: UTF8.self)
            records.withLock { $0.append(line) }
        }

        func contains(event: String, reason: String) -> Bool {
            lines.contains { $0.contains("\"event\":\"\(event)\"") && $0.contains("\"reason\":\"\(reason)\"") }
        }
    }

    private struct CaptureSink: AuditSink {
        let capture: AuditCapture

        mutating func write(_ data: Data) {
            capture.append(data)
        }
    }

    private struct DiscardSink: AuditSink {
        mutating func write(_ data: Data) {}
    }

    private func tool(_ name: String, description: String = "desc") -> Tool {
        Tool(name: name, description: description, inputSchema: ["type": "object", "properties": [:]])
    }

    private func makeSynchronizer(fetch: FakeFetch, registry: FakeToolRegistry, auditCapture: AuditCapture? = nil, audit: AuditLog? = nil) -> ToolSynchronizer {
        let auditLog: AuditLog
        if let audit {
            auditLog = audit
        } else if let auditCapture {
            auditLog = AuditLog(sink: CaptureSink(capture: auditCapture))
        } else {
            auditLog = AuditLog(sink: DiscardSink())
        }
        return ToolSynchronizer(
            fetchTools: { timeout in try await fetch.fetch(timeout: timeout) },
            addTool: { tool in await registry.add(tool) },
            audit: auditLog,
            toolSyncTimeout: .seconds(60)
        )
    }

    private func waitUntil(_ description: String, _ condition: () async -> Bool) async throws {
        // 全体実行時は並行負荷で進みが遅れるため、待機上限は長めに取る。
        for _ in 0..<5000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("条件が満たされませんでした: \(description)")
    }

    /// 適用の途中でタイムアウトさせるテストの制限時間。負荷の高い環境でも、
    /// 取得が終わって適用が始まるまでに切れない長さにする。
    private let applyTimeout: Duration = .seconds(1)

    /// ゲートで止めた最初の取得中に、同期をタイムアウトさせる。
    /// 負荷が高いと取得が始まる前に時間切れになり、その場合は再同期の
    /// 対象もないため、取得が始まるまで同期をやり直す。
    private func timeOutDuringFetch(_ synchronizer: ToolSynchronizer, _ fetch: FakeFetch) async throws {
        for _ in 0..<100 {
            await #expect(throws: ToolSyncError.self) {
                try await synchronizer.sync(timeout: .milliseconds(50))
            }
            if fetch.callCount > 0 { return }
            // 時間切れと入れ違いに始まった取得を見落とさないよう、少し待つ。
            try await Task.sleep(for: .milliseconds(50))
            if fetch.callCount > 0 { return }
        }
        Issue.record("取得が始まりませんでした")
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

        try await timeOutDuringFetch(synchronizer, fetch)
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
            try await synchronizer.sync(timeout: applyTimeout)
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
            try await synchronizer.sync(timeout: applyTimeout)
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
            try await synchronizer.sync(timeout: applyTimeout)
        }
        #expect(registry.addAttempts == ["a_tool"])
        addGate.release()

        try await waitUntil("再同期で b_tool まで登録される") {
            await synchronizer.registeredToolsSnapshot.keys.sorted() == ["a_tool", "b_tool"]
        }
        #expect(fetch.callCount == 2)
        #expect(registry.tools == (await synchronizer.registeredToolsSnapshot))
    }
    @Test func resyncContinuesAfterFirstAttemptTransientError() async throws {
        // タイムアウト後の再同期1回目が通常エラーでも、自分の世代で
        // 打ち切られず再試行を続ける（3回目で成功する）。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry)
        let fetchGate = Gate()
        fetch.enqueue([tool("old_tool")], gate: fetchGate)
        fetch.enqueueError(TransientFetchError())
        fetch.enqueueError(TransientFetchError())
        fetch.enqueue([tool("new_tool")])

        try await timeOutDuringFetch(synchronizer, fetch)
        fetchGate.release()

        try await waitUntil("再同期で new_tool が登録される") {
            await synchronizer.registeredToolsSnapshot.keys.sorted() == ["new_tool"]
        }
        #expect(fetch.callCount == 4)
        #expect(registry.tools == (await synchronizer.registeredToolsSnapshot))
    }

    @Test func resyncSecondAttemptSucceedsAfterTransientError() async throws {
        // 再同期1回目の通常エラーの後、2回目で成功して収束する。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry)
        let fetchGate = Gate()
        fetch.enqueue([tool("old_tool")], gate: fetchGate)
        fetch.enqueueError(TransientFetchError())
        fetch.enqueue([tool("new_tool")])

        try await timeOutDuringFetch(synchronizer, fetch)
        fetchGate.release()

        try await waitUntil("再同期で new_tool が登録される") {
            await synchronizer.registeredToolsSnapshot.keys.sorted() == ["new_tool"]
        }
        #expect(fetch.callCount == 3)
        #expect(registry.tools == (await synchronizer.registeredToolsSnapshot))
    }

    @Test func transientErrorOnSyncSchedulesResync() async throws {
        // list_changed 後の取得が一時的なエラーで失敗しても、次の通知を
        // 待たずに再同期して最新の一覧へ収束する。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry)
        fetch.enqueue([tool("old_tool")])
        fetch.enqueueError(TransientFetchError())
        fetch.enqueue([tool("new_tool")])

        try await synchronizer.sync()
        await #expect(throws: TransientFetchError.self) {
            try await synchronizer.sync()
        }

        try await waitUntil("再同期で new_tool に置き換わる") {
            await synchronizer.registeredToolsSnapshot.keys.sorted() == ["new_tool"]
        }
        #expect(fetch.callCount == 3)
        #expect(registry.tools == (await synchronizer.registeredToolsSnapshot))
    }

    @Test func nonRetryableErrorOnSyncDoesNotScheduleResync() async throws {
        let fetch = FakeFetch()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: FakeToolRegistry())
        fetch.enqueueError(ToolSyncError.repeatedCursor("same"))
        fetch.enqueue([tool("should_not_fetch")])

        await #expect(throws: ToolSyncError.self) {
            try await synchronizer.sync()
        }
        // 予約は失敗が呼び出し側へ返る前に行われるため、時間を待たずに確認できる。
        #expect(await synchronizer.isResyncScheduled == false)
        #expect(fetch.callCount == 1)
    }

    /// 取得中に合流した同期が同じ世代の再実行で成功したら、余分に取得しない。
    /// 再実行が再同期の待ち時間より早く終わる場合と、長引く場合の両方を見る。
    @Test(arguments: [false, true])
    func successfulRerunCancelsScheduledResync(rerunOutlastsDelay: Bool) async throws {
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let capture = AuditCapture()
        let audit = AuditLog(sink: CaptureSink(capture: capture))
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry, audit: audit)
        let (firstGate, rerunGate) = (Gate(), Gate())
        fetch.enqueueError(TransientFetchError(), gate: firstGate)
        fetch.enqueue([tool("new_tool")], gate: rerunGate)
        fetch.enqueue([tool("should_not_fetch")])

        let first = Task { try await synchronizer.sync() }
        try await waitUntil("最初の取得が始まる") { fetch.callCount == 1 }
        let joined = Task { try await synchronizer.sync() }
        try await waitUntil("2つ目の同期が合流する") { await synchronizer.pendingSyncCount == 2 }
        if !rerunOutlastsDelay { rerunGate.release() }
        firstGate.release()
        try await waitUntil("再実行の取得が始まる") { fetch.callCount == 2 }
        if rerunOutlastsDelay {
            // 再同期の待ち時間（20ミリ秒）を過ぎても、再実行の終了を待っている。
            try await Task.sleep(for: .milliseconds(100))
            #expect(await synchronizer.isResyncScheduled)
            rerunGate.release()
        }
        try await first.value
        try await joined.value

        try await waitUntil("予約が片付く") { await !synchronizer.isResyncScheduled }
        #expect(fetch.callCount == 2)
        #expect(registry.tools.keys.sorted() == ["new_tool"])
        // 記録は別スレッドで書かれるため、書き終わってから確認する。
        try #require(await audit.flush(timeout: .seconds(10)))
        #expect(capture.lines.contains { $0.contains("tools_synced") })
        #expect(!capture.lines.contains { $0.contains("tools_resync_failed") })
    }

    @Test func nonRetryableRerunCancelsScheduledResync() async throws {
        // 最初の取得の一時的なエラーで再同期が予約されていても、同じ世代の
        // 再実行が再試行しても直らないエラーで終わったら、それ以上取得しない。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry)
        let firstGate = Gate()
        fetch.enqueueError(TransientFetchError(), gate: firstGate)
        fetch.enqueueError(ToolSyncError.repeatedCursor("same"))
        fetch.enqueue([tool("should_not_fetch")])

        let first = Task { try await synchronizer.sync() }
        try await waitUntil("最初の取得が始まる") { fetch.callCount == 1 }
        let joined = Task { try await synchronizer.sync() }
        try await waitUntil("2つ目の同期が合流する") { await synchronizer.pendingSyncCount == 2 }
        firstGate.release()
        await #expect(throws: ToolSyncError.self) { try await first.value }
        await #expect(throws: ToolSyncError.self) { try await joined.value }

        try await waitUntil("予約が片付く") { await !synchronizer.isResyncScheduled }
        #expect(fetch.callCount == 2)
        #expect(registry.tools.isEmpty)
    }

    @Test func failedRerunAfterSuccessKeepsScheduledResync() async throws {
        // 上の逆順。同じ世代の最初の取得が成功していても、その後の再実行が
        // 失敗したら、再同期して最新の一覧へ収束する。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry)
        let firstGate = Gate()
        fetch.enqueue([tool("old_tool")], gate: firstGate)
        fetch.enqueueError(TransientFetchError())
        fetch.enqueue([tool("new_tool")])

        let first = Task { try await synchronizer.sync() }
        try await waitUntil("最初の取得が始まる") { fetch.callCount == 1 }
        let joined = Task { try await synchronizer.sync() }
        try await waitUntil("2つ目の同期が合流する") { await synchronizer.pendingSyncCount == 2 }
        firstGate.release()
        await #expect(throws: TransientFetchError.self) { try await first.value }
        await #expect(throws: TransientFetchError.self) { try await joined.value }

        try await waitUntil("再同期で new_tool に置き換わる") {
            await synchronizer.registeredToolsSnapshot.keys.sorted() == ["new_tool"]
        }
        #expect(fetch.callCount == 3)
        #expect(registry.tools == (await synchronizer.registeredToolsSnapshot))
    }

    @Test func resyncThreeTransientFailuresRecordAuditLog() async throws {
        // 再同期が3回連続で通常エラーになったら、理由・試行回数・
        // エラーを監査ログへ残して終了し、それ以上取得しない。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let capture = AuditCapture()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry, auditCapture: capture)
        let fetchGate = Gate()
        fetch.enqueue([tool("old_tool")], gate: fetchGate)
        fetch.enqueueError(TransientFetchError())
        fetch.enqueueError(TransientFetchError())
        fetch.enqueueError(TransientFetchError())
        fetch.enqueue([tool("should_not_fetch")])

        try await timeOutDuringFetch(synchronizer, fetch)
        fetchGate.release()

        try await waitUntil("tools_resync_failed が記録される") {
            capture.contains(event: "tools_resync_failed", reason: "max_attempts_exceeded")
        }
        #expect(capture.lines.contains { $0.contains("\"attempts\":\"3\"") && $0.contains("transient upstream error") })
        try await Task.sleep(for: .milliseconds(200))
        #expect(fetch.callCount == 4)
        #expect(await synchronizer.registeredToolsSnapshot.isEmpty)
    }

    @Test func resyncNonRetryableErrorRecordsAuditLogAndStops() async throws {
        // cursorの繰り返しは再試行せず、理由を記録して終了する。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let capture = AuditCapture()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry, auditCapture: capture)
        let fetchGate = Gate()
        fetch.enqueue([tool("old_tool")], gate: fetchGate)
        fetch.enqueueError(ToolSyncError.repeatedCursor("cursor-1"))
        fetch.enqueue([tool("should_not_fetch")])

        try await timeOutDuringFetch(synchronizer, fetch)
        fetchGate.release()

        try await waitUntil("tools_resync_failed が記録される") {
            capture.contains(event: "tools_resync_failed", reason: "non_retryable_error")
        }
        #expect(capture.lines.contains { $0.contains("\"attempts\":\"1\"") })
        try await Task.sleep(for: .milliseconds(200))
        #expect(fetch.callCount == 2)
    }

    @Test func externalSyncDuringResyncDelegatesAndStopsRetry() async throws {
        // 再同期中に外部から同期が要求されたら、再試行を続けず
        // その外部同期へ委ねて終了する。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let capture = AuditCapture()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry, auditCapture: capture)
        let fetchGate = Gate()
        let attemptGate = Gate()
        fetch.enqueue([tool("old_tool")], gate: fetchGate)
        fetch.enqueueError(TransientFetchError(), gate: attemptGate)
        fetch.enqueueError(TransientFetchError())
        fetch.enqueue([tool("should_not_fetch")])

        try await timeOutDuringFetch(synchronizer, fetch)
        fetchGate.release()
        try await waitUntil("再同期の取得が始まる") { fetch.callCount == 2 }

        let external = Task { try await synchronizer.sync() }
        // 外部同期が実行中世代への再実行予約として登録されるまで待つ。
        try await waitUntil("外部同期が合流する") { await synchronizer.pendingSyncCount == 2 }
        attemptGate.release()
        await #expect(throws: TransientFetchError.self) {
            try await external.value
        }

        try await waitUntil("委譲が記録される") {
            capture.contains(event: "tools_resync_failed", reason: "delegated_to_external_sync")
        }
        try await Task.sleep(for: .milliseconds(200))
        // 初回＋再同期試行＋外部同期の再実行分だけで、それ以上取得しない。
        #expect(fetch.callCount == 3)
        #expect(await synchronizer.registeredToolsSnapshot.isEmpty)
    }

    @Test func shutdownDuringResyncDoesNotStartNewAttempt() async throws {
        // 再試行中の shutdown では新しい試行を開始せず、理由を記録する。
        let fetch = FakeFetch()
        let registry = FakeToolRegistry()
        let capture = AuditCapture()
        let synchronizer = makeSynchronizer(fetch: fetch, registry: registry, auditCapture: capture)
        let fetchGate = Gate()
        let attemptGate = Gate()
        fetch.enqueue([tool("old_tool")], gate: fetchGate)
        fetch.enqueue([tool("new_tool")], gate: attemptGate)
        fetch.enqueue([tool("should_not_fetch")])

        try await timeOutDuringFetch(synchronizer, fetch)
        fetchGate.release()
        try await waitUntil("再同期の取得が始まる") { fetch.callCount == 2 }

        await synchronizer.shutdown()
        attemptGate.release()

        try await waitUntil("shutdown が記録される") {
            capture.contains(event: "tools_resync_failed", reason: "shutdown")
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(fetch.callCount == 2)
        #expect(await synchronizer.registeredToolsSnapshot.isEmpty)
        #expect(registry.addAttempts.isEmpty)
    }
}
