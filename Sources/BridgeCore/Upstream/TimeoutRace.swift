import Foundation
import Synchronization

/// 処理・タイムアウト・呼び出し側キャンセルの競合を調停し、
/// 先に決着した結果で continuation をちょうど一度だけ resume する。
///
/// 決着（`finish`）・continuation 登録・タスク登録は任意の順序で
/// 起こりうる（呼び出し前キャンセルでは `finish` が登録より先に走る）。
/// 状態を enum で表し、決着済みなら結果を保持して後から登録された
/// continuation を即座に resume することで、どの実行順序でも
/// 永久待機にならないようにする。
final class TimeoutRace<T: Sendable>: Sendable {
    private enum Phase {
        /// 未決着。continuation / タスクは登録済みの場合のみ保持する。
        case pending
        /// 決着済み。continuation 未登録なら結果を保持し、登録時に resume する。
        case finished(Result<T, any Error>)
    }

    private struct State {
        var phase: Phase = .pending
        var continuation: CheckedContinuation<T, any Error>?
        var operationTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?
        var continuationResumed = false
    }

    private let state = Mutex(State())

    var isFinished: Bool {
        state.withLock {
            if case .finished = $0.phase { return true }
            return false
        }
    }

    func setContinuation(_ continuation: CheckedContinuation<T, any Error>) {
        let resume: (CheckedContinuation<T, any Error>, Result<T, any Error>)? = state.withLock { state in
            if case .finished(let result) = state.phase, !state.continuationResumed {
                state.continuationResumed = true
                return (continuation, result)
            }
            if state.continuation == nil, !state.continuationResumed {
                state.continuation = continuation
                return nil
            }
            // 二重登録は想定外だが、漏らして永久待機にしない。
            return (continuation, .failure(CancellationError()))
        }
        if let (continuation, result) = resume {
            continuation.resume(with: result)
        }
    }

    func setTasks(operation: Task<Void, Never>, timeout: Task<Void, Never>) {
        let alreadyFinished = state.withLock { state in
            if case .finished = state.phase { return true }
            state.operationTask = operation
            state.timeoutTask = timeout
            return false
        }
        if alreadyFinished {
            operation.cancel()
            timeout.cancel()
        }
    }

    /// 最初の決着だけが有効。以後の呼び出しは何もしない。
    func finish(_ result: Result<T, any Error>) {
        let action: (continuation: CheckedContinuation<T, any Error>?, tasks: [Task<Void, Never>])? = state.withLock { state in
            guard case .pending = state.phase else { return nil }
            state.phase = .finished(result)
            let tasks = [state.operationTask, state.timeoutTask].compactMap { $0 }
            state.operationTask = nil
            state.timeoutTask = nil
            var continuation: CheckedContinuation<T, any Error>?
            if let registered = state.continuation, !state.continuationResumed {
                state.continuationResumed = true
                continuation = registered
                state.continuation = nil
            }
            return (continuation, tasks)
        }
        guard let action else { return }
        for task in action.tasks {
            task.cancel()
        }
        action.continuation?.resume(with: result)
    }
}

/// 処理とタイムアウトを競わせ、先に決着した方を返す。
///
/// タイムアウト時は処理側タスクをキャンセルするが、その完了は待たない
/// （キャンセルに応じない処理があっても呼び出し側は解放される）。
/// 呼び出し側タスクのキャンセルも両方へ伝える。呼び出し前に
/// キャンセルされていた場合も、処理を開始せず CancellationError を返す。
func withTimeout<T: Sendable>(_ timeout: Duration, error: any Error, operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let race = TimeoutRace<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.setContinuation(continuation)
            // 既に決着済み（呼び出し前キャンセル等）なら処理を開始しない。
            guard !race.isFinished else { return }
            let operationTask = Task {
                guard !Task.isCancelled else {
                    race.finish(.failure(CancellationError()))
                    return
                }
                do {
                    race.finish(.success(try await operation()))
                } catch let operationError {
                    race.finish(.failure(operationError))
                }
            }
            let timeoutTask = Task {
                do {
                    try await Task.sleep(for: timeout)
                    race.finish(.failure(error))
                } catch {
                    // キャンセルされた場合は何もしない（決着済み）。
                }
            }
            race.setTasks(operation: operationTask, timeout: timeoutTask)
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}
