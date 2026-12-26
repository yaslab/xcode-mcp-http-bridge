import Foundation
import Synchronization
import Testing

@testable import BridgeCore

/// ToolSyncCoordinator の絶対deadline共有・待機者のキャンセル/
/// タイムアウト/shutdown・エラー通知を確認する。
struct ToolSyncCoordinatorTests {
    private enum TestError: Error, Equatable {
        case operation
    }

    /// キャンセルに応じない待機ゲート。
    private final class Gate: Sendable {
        private struct State {
            var continuation: CheckedContinuation<Void, Never>?
            var released = false
        }

        private let state = Mutex(State())

        func wait() async {
            await withCheckedContinuation { continuation in
                let alreadyReleased = state.withLock { state in
                    if state.released { return true }
                    state.continuation = continuation
                    return false
                }
                if alreadyReleased {
                    continuation.resume()
                }
            }
        }

        func release() {
            let continuation = state.withLock { state in
                state.released = true
                defer { state.continuation = nil }
                return state.continuation
            }
            continuation?.resume()
        }
    }

    /// 実行回数と各実行に渡された残り時間を記録する。
    private final class Recorder: Sendable {
        private let remainings = Mutex<[Duration]>([])

        func record(_ remaining: Duration) {
            remainings.withLock { $0.append(remaining) }
        }

        var count: Int { remainings.withLock { $0.count } }
        var recordedRemainings: [Duration] { remainings.withLock { $0 } }
    }

    private func waitUntilWaiters(_ coordinator: ToolSyncCoordinator, _ count: Int) async throws {
        for _ in 0..<500 {
            if await coordinator.pendingWaiterCount == count { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("待機者が \(count) 人になりませんでした")
    }

    @Test func rerunsShareAbsoluteDeadline() async throws {
        // 1回100msかかる同期に、実行中ずっと再同期要求が届く状況。
        // 再実行ごとに制限時間がリセットされると全体は際限なく延びるが、
        // 絶対deadline共有では250msで全員タイムアウトになる。
        let coordinator = ToolSyncCoordinator()
        let recorder = Recorder()
        let operation: ToolSyncCoordinator.Operation = { remaining, _, _ in
            recorder.record(remaining)
            try await Task.sleep(for: .milliseconds(100))
        }
        let started = ContinuousClock.now
        let first = Task { try await coordinator.sync(timeout: .milliseconds(250), operation: operation) }
        try await Task.sleep(for: .milliseconds(30))
        let second = Task { try await coordinator.sync(timeout: .seconds(60), operation: operation) }
        try await Task.sleep(for: .milliseconds(100))
        let third = Task { try await coordinator.sync(timeout: .seconds(60), operation: operation) }

        for task in [first, second, third] {
            await #expect(throws: ToolSyncError.self) {
                try await task.value
            }
        }
        // 250msのdeadlineを大きく超えて待たされていない。
        #expect(ContinuousClock.now - started < .milliseconds(600))
        // 実行はdeadline内の3回まで（0/100/200ms開始）で、残り時間は減っていく。
        #expect(recorder.count == 3)
        let remainings = recorder.recordedRemainings
        #expect(remainings[0] > remainings[1])
        #expect(remainings[1] > remainings[2])
        #expect(remainings[2] < .milliseconds(100))
    }

    @Test func waiterCancellationResumesPromptly() async throws {
        let coordinator = ToolSyncCoordinator()
        let gate = Gate()
        let operation: ToolSyncCoordinator.Operation = { _, _, _ in await gate.wait() }
        let first = Task { try await coordinator.sync(timeout: .seconds(60), operation: operation) }
        try await waitUntilWaiters(coordinator, 1)
        let waiter = Task { try await coordinator.sync(timeout: .seconds(60), operation: operation) }
        try await waitUntilWaiters(coordinator, 2)

        let cancelledAt = ContinuousClock.now
        waiter.cancel()
        await #expect(throws: CancellationError.self) {
            try await waiter.value
        }
        #expect(ContinuousClock.now - cancelledAt < .seconds(5))

        // 世代自体は継続し、完了すれば最初の呼び出しは成功する
        // （待機者の予約による再実行もゲート解放後は即座に終わる）。
        gate.release()
        try await first.value
    }

    @Test func shutdownResumesAllWaiters() async throws {
        let coordinator = ToolSyncCoordinator()
        let gate = Gate()
        let operation: ToolSyncCoordinator.Operation = { _, _, _ in await gate.wait() }
        let first = Task { try await coordinator.sync(timeout: .seconds(60), operation: operation) }
        try await waitUntilWaiters(coordinator, 1)
        let waiter = Task { try await coordinator.sync(timeout: .seconds(60), operation: operation) }
        try await waitUntilWaiters(coordinator, 2)

        await coordinator.shutdown()
        for task in [first, waiter] {
            await #expect(throws: CancellationError.self) {
                try await task.value
            }
        }
        // shutdown後の同期は即座に拒否される。
        await #expect(throws: CancellationError.self) {
            try await coordinator.sync(timeout: .seconds(60), operation: operation)
        }
        gate.release()
    }

    @Test func waiterOwnTimeoutShorterThanGeneration() async throws {
        let coordinator = ToolSyncCoordinator()
        let gate = Gate()
        let operation: ToolSyncCoordinator.Operation = { _, _, _ in await gate.wait() }
        let first = Task { try await coordinator.sync(timeout: .seconds(60), operation: operation) }
        try await waitUntilWaiters(coordinator, 1)

        // 世代のdeadline（60秒）より短い自分の制限時間でタイムアウトする。
        let started = ContinuousClock.now
        await #expect(throws: ToolSyncError.self) {
            try await coordinator.sync(timeout: .milliseconds(50), operation: operation)
        }
        #expect(ContinuousClock.now - started < .seconds(5))

        gate.release()
        try await first.value
    }

    @Test func operationErrorResumesAllWaitersAndNextSyncSucceeds() async throws {
        let coordinator = ToolSyncCoordinator()
        let gate = Gate()
        let failing: ToolSyncCoordinator.Operation = { _, _, _ in
            await gate.wait()
            throw TestError.operation
        }
        let first = Task { try await coordinator.sync(timeout: .seconds(60), operation: failing) }
        try await waitUntilWaiters(coordinator, 1)
        let waiter = Task { try await coordinator.sync(timeout: .seconds(60), operation: failing) }
        try await waitUntilWaiters(coordinator, 2)
        gate.release()

        // 予約済みの再実行も失敗し、全待機者へエラーが伝わる。
        for task in [first, waiter] {
            await #expect(throws: TestError.operation) {
                try await task.value
            }
        }

        // エラー後も次の同期は新しい世代で成功できる。
        let recorder = Recorder()
        try await coordinator.sync(timeout: .seconds(60)) { remaining, _, _ in
            recorder.record(remaining)
        }
        #expect(recorder.count == 1)
    }

    @Test func timeoutThenNextSyncSucceeds() async throws {
        let coordinator = ToolSyncCoordinator()
        let gate = Gate()
        // キャンセルに応じない処理でもdeadlineで世代が終わる。
        let started = ContinuousClock.now
        await #expect(throws: ToolSyncError.self) {
            try await coordinator.sync(timeout: .milliseconds(50)) { _, _, _ in
                await gate.wait()
            }
        }
        #expect(ContinuousClock.now - started < .seconds(5))
        gate.release()

        // タイムアウト後の次の同期（次initialize相当）は成功する。
        let recorder = Recorder()
        try await coordinator.sync(timeout: .seconds(60)) { remaining, _, _ in
            recorder.record(remaining)
        }
        #expect(recorder.count == 1)
    }

    @Test func sequentialSyncsStartNewGenerations() async throws {
        let coordinator = ToolSyncCoordinator()
        let recorder = Recorder()
        let operation: ToolSyncCoordinator.Operation = { remaining, _, _ in
            recorder.record(remaining)
        }
        try await coordinator.sync(timeout: .milliseconds(500), operation: operation)
        try await coordinator.sync(timeout: .milliseconds(500), operation: operation)
        #expect(recorder.count == 2)
        // 世代ごとに残り時間が新たに与えられる。
        #expect(recorder.recordedRemainings.allSatisfy { $0 > .milliseconds(400) })
    }

    @Test func zeroTimeoutFailsImmediately() async {
        let coordinator = ToolSyncCoordinator()
        await #expect(throws: ToolSyncError.self) {
            try await coordinator.sync(timeout: .zero) { _, _, _ in }
        }
    }
}
