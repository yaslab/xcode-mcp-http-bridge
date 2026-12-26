import Foundation
import Synchronization
import Testing

@testable import BridgeCore

/// TimeoutRace / withTimeout の競合（キャンセル・タイムアウト・完了の
/// 実行順序）で永久待機や二重 resume が起きないことを確認する。
struct TimeoutRaceTests {
    private enum TestError: Error, Equatable {
        case operation
        case timeout
    }

    /// キャンセルに応じない待機ゲート。release まで処理を止める。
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

    // MARK: - 登録順序（continuation 登録前後の決着）

    @Test func finishBeforeContinuationRegistrationResumes() async throws {
        // 呼び出し前キャンセル相当: finish が登録より先に走っても
        // 後から登録された continuation が resume される。
        let race = TimeoutRace<Int>()
        race.finish(.success(42))
        let value = try await withCheckedThrowingContinuation { continuation in
            race.setContinuation(continuation)
        }
        #expect(value == 42)
    }

    @Test func cancellationBeforeContinuationRegistrationResumes() async {
        let race = TimeoutRace<Int>()
        race.finish(.failure(CancellationError()))
        await #expect(throws: CancellationError.self) {
            try await withCheckedThrowingContinuation { continuation in
                race.setContinuation(continuation)
            }
        }
    }

    @Test func finishAfterContinuationRegistrationResumesOnce() async throws {
        let race = TimeoutRace<Int>()
        let task = Task {
            try await withCheckedThrowingContinuation { continuation in
                race.setContinuation(continuation)
            }
        }
        // 登録直後の決着。二重 finish でも最初の結果だけが返る
        // （二重 resume なら CheckedContinuation が trap する）。
        race.finish(.success(1))
        race.finish(.success(2))
        race.finish(.failure(TestError.operation))
        #expect(try await task.value == 1)
    }

    @Test func tasksRegisteredAfterFinishAreCancelled() async {
        let race = TimeoutRace<Int>()
        race.finish(.failure(CancellationError()))
        let operationCancelled = Mutex(false)
        let timeoutCancelled = Mutex(false)
        let operation = Task {
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                operationCancelled.withLock { $0 = true }
            }
        }
        let timeout = Task {
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                timeoutCancelled.withLock { $0 = true }
            }
        }
        race.setTasks(operation: operation, timeout: timeout)
        await operation.value
        await timeout.value
        #expect(operationCancelled.withLock { $0 })
        #expect(timeoutCancelled.withLock { $0 })
    }

    // MARK: - withTimeout の通常系

    @Test func returnsOperationValue() async throws {
        let value = try await withTimeout(.seconds(10), error: TestError.timeout) { 7 }
        #expect(value == 7)
    }

    @Test func propagatesOperationError() async {
        await #expect(throws: TestError.operation) {
            try await withTimeout(.seconds(10), error: TestError.timeout) {
                throw TestError.operation
            }
        }
    }

    @Test func timeoutReturnsPromptlyAndCancelsOperation() async throws {
        let operationCancelled = Mutex(false)
        let started = ContinuousClock.now
        await #expect(throws: TestError.timeout) {
            try await withTimeout(.milliseconds(50), error: TestError.timeout) {
                await withTaskCancellationHandler {
                    // タイムアウトでキャンセルされることが検証対象のため、キャンセルエラーは無視してよい。
                    try? await Task.sleep(for: .seconds(60))
                } onCancel: {
                    operationCancelled.withLock { $0 = true }
                }
                return 1
            }
        }
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(operationCancelled.withLock { $0 })
    }

    @Test func timeoutDoesNotWaitForUncancellableOperation() async throws {
        let gate = Gate()
        let started = ContinuousClock.now
        await #expect(throws: TestError.timeout) {
            try await withTimeout(.milliseconds(50), error: TestError.timeout) {
                await gate.wait()
                return 1
            }
        }
        #expect(ContinuousClock.now - started < .seconds(5))
        gate.release()
    }

    // MARK: - キャンセル

    @Test func cancellationBeforeCallReturnsCancellationError() async {
        let gate = Gate()
        let operationStarted = Mutex(false)
        let task = Task {
            try await withTimeout(.seconds(60), error: TestError.timeout) {
                operationStarted.withLock { $0 = true }
                await gate.wait()
                return 1
            }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        gate.release()
        _ = operationStarted
    }

    @Test func cancellationDuringUncancellableOperationReturnsPromptly() async throws {
        let gate = Gate()
        let started = Mutex(false)
        let task = Task {
            try await withTimeout(.seconds(60), error: TestError.timeout) {
                started.withLock { $0 = true }
                await gate.wait()
                return 1
            }
        }
        // 処理開始直後（登録直後相当）のキャンセル。
        while !started.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(1))
        }
        let cancelledAt = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(ContinuousClock.now - cancelledAt < .seconds(5))
        gate.release()
    }

    // MARK: - 同時決着

    @Test func completionAndTimeoutSimultaneousSettlesOnce() async throws {
        for _ in 0..<50 {
            do {
                let value = try await withTimeout(.milliseconds(10), error: TestError.timeout) {
                    try await Task.sleep(for: .milliseconds(10))
                    return 3
                }
                #expect(value == 3)
            } catch let error as TestError {
                #expect(error == .timeout)
            }
        }
    }

    @Test func cancellationAndTimeoutSimultaneousSettlesOnce() async throws {
        for _ in 0..<50 {
            let gate = Gate()
            let task = Task {
                try await withTimeout(.milliseconds(10), error: TestError.timeout) {
                    await gate.wait()
                    return 3
                }
            }
            try await Task.sleep(for: .milliseconds(10))
            task.cancel()
            do {
                _ = try await task.value
                Issue.record("キャンセルかタイムアウトで失敗するはず")
            } catch is CancellationError {
                // どちらが先でもよい。
            } catch let error as TestError {
                #expect(error == .timeout)
            }
            gate.release()
        }
    }
}
