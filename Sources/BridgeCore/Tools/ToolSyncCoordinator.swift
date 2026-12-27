import Foundation

/// ツール同期の同時実行抑制・再実行・待機者通知を調停する。
///
/// 同期は「世代」単位で実行し、世代の開始時に絶対deadlineを固定する。
/// 実行中に届いた再同期要求（list_changed）は世代内の再実行として
/// まとめられ、再実行のたびに制限時間がリセットされることはない。
/// 待機者は自分の制限時間と世代deadlineの早い方までだけ待ち、
/// キャンセル・タイムアウト・shutdown・世代の成否のいずれでも
/// 必ず一度だけ resume される。世代自体もdeadlineで打ち切られるため、
/// 処理がキャンセルに応じなくても次の同期を開始できる。
actor ToolSyncCoordinator {
    /// 同期処理本体。残り時間・世代番号・世代の絶対deadlineを受け取る。
    /// 世代番号とdeadlineは、deadline超過で置き換わった旧世代の処理が
    /// 後から結果を適用しないための照合に使う（適用フェーズの各変更の
    /// 直前に検証する）。
    typealias Operation = @Sendable (_ remaining: Duration, _ generation: Int, _ deadline: ContinuousClock.Instant) async throws -> Void

    private struct Waiter {
        let generation: Int
        let continuation: CheckedContinuation<Void, any Error>
        var timeoutTask: Task<Void, Never>?
    }

    private let clock = ContinuousClock()
    private var waiters: [UUID: Waiter] = [:]
    /// deadline超過した世代の後始末を待つ者。完了後に新世代で再判定する。
    private var generationEndWaiters: [UUID: Waiter] = [:]
    private var running = false
    private var pending = false
    private var generation = 0
    private var generationDeadline: ContinuousClock.Instant?
    private var generationTask: Task<Void, Never>?
    private var isShutdown = false

    /// テスト用: 現在の待機者数。
    var pendingWaiterCount: Int { waiters.count }

    /// 同期を要求する。実行中の世代があれば再実行を予約してその
    /// 世代の完了まで待ち、なければ新しい世代を開始する。
    /// どちらの場合も `timeout` と世代deadlineの早い方を超えて待たない。
    func sync(timeout: Duration, operation: @escaping Operation) async throws {
        let ownDeadline = clock.now.advanced(by: timeout)
        while true {
            guard !isShutdown else { throw CancellationError() }
            let now = clock.now
            if running, let deadline = generationDeadline, deadline <= now {
                // deadline超過した世代の後始末中。自分の制限時間内で
                // 終了を待ち、新しい世代として再判定する（超過した
                // 世代へ合流して即タイムアウトにはしない）。
                if Task.isCancelled { throw CancellationError() }
                guard ownDeadline > now else { throw ToolSyncError.timeout }
                let endWaiterID = UUID()
                let waitedGeneration = generation
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        registerWaiter(
                            id: endWaiterID, generation: waitedGeneration, deadline: ownDeadline,
                            continuation: continuation, in: &generationEndWaiters
                        )
                    }
                } onCancel: {
                    Task { await self.cancelGenerationEndWaiter(id: endWaiterID) }
                }
                continue
            }
            let waiterGeneration: Int
            let waiterDeadline: ContinuousClock.Instant
            if running, let deadline = generationDeadline {
                // 実行中なら完了後にもう一度回すよう予約し、その世代
                // （再実行分を含む）の完了まで待つ。deadlineは共有する。
                pending = true
                waiterGeneration = generation
                waiterDeadline = min(ownDeadline, deadline)
            } else {
                guard ownDeadline > now else { throw ToolSyncError.timeout }
                generation += 1
                waiterGeneration = generation
                running = true
                pending = false
                generationDeadline = ownDeadline
                waiterDeadline = ownDeadline
                startGeneration(generation: generation, deadline: ownDeadline, operation: operation)
            }
            // 世代の開始・予約から待機者登録までは await がないため、
            // 世代の完了や shutdown が登録を取りこぼすことはない。
            // キャンセル済みなら登録せず即座に返す（世代自体は
            // deadlineまで進み、他の待機者へ結果を通知する）。
            if Task.isCancelled { throw CancellationError() }
            guard waiterDeadline > clock.now else { throw ToolSyncError.timeout }
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    registerWaiter(
                        id: waiterID, generation: waiterGeneration, deadline: waiterDeadline,
                        continuation: continuation, in: &waiters
                    )
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterID) }
            }
            return
        }
    }

    /// 指定した世代が実行中なら、その終了まで待つ（結果は問わない）。
    /// 世代はdeadlineで必ず終わるため、待ち続けることはない。
    func waitForGenerationEnd(_ target: Int) async {
        guard running, generation == target, let deadline = generationDeadline, !Task.isCancelled else { return }
        let id = UUID()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    registerWaiter(id: id, generation: target, deadline: deadline, continuation: continuation, in: &generationEndWaiters)
                }
            } onCancel: {
                Task { await self.cancelGenerationEndWaiter(id: id) }
            }
        } catch {
            // deadline超過・キャンセル・shutdown。いずれも待つ必要がなくなった
            // だけで、呼び出し側が状態を判定し直すため、エラーは使わない。
        }
    }

    /// 待機者全員を CancellationError で解放し、以後の同期を拒否する。
    /// 実行中の世代はキャンセルされ、遅れて戻っても結果は適用されない。
    func shutdown() {
        guard !isShutdown else { return }
        isShutdown = true
        running = false
        pending = false
        generationDeadline = nil
        // 実行中の世代を無効化し、遅れて戻った処理が状態を触らないようにする。
        generation += 1
        let task = generationTask
        generationTask = nil
        task?.cancel()
        let allWaiters = Array(waiters.values) + Array(generationEndWaiters.values)
        waiters = [:]
        generationEndWaiters = [:]
        for waiter in allWaiters {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func startGeneration(generation: Int, deadline: ContinuousClock.Instant, operation: @escaping Operation) {
        let timeout = clock.now.duration(to: deadline)
        generationTask = Task {
            do {
                // 処理が残り時間を守らなくても世代はdeadlineで終わる。
                // その場合、処理タスクはキャンセルされるが完了は待たない。
                try await withTimeout(timeout, error: ToolSyncError.timeout) {
                    try await self.runGeneration(generation: generation, deadline: deadline, operation: operation)
                }
            } catch {
                self.finishGeneration(generation: generation, result: .failure(error))
            }
        }
    }

    private func runGeneration(generation: Int, deadline: ContinuousClock.Instant, operation: Operation) async throws {
        while true {
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else {
                finishGenerationLocked(generation: generation, result: .failure(ToolSyncError.timeout))
                throw ToolSyncError.timeout
            }
            pending = false
            do {
                try await operation(remaining, generation, deadline)
            } catch {
                guard isCurrent(generation) else { throw error }
                // deadline超過後の失敗（タイムアウトによるキャンセル含む）は
                // タイムアウトとして通知する。
                guard clock.now < deadline else {
                    finishGenerationLocked(generation: generation, result: .failure(ToolSyncError.timeout))
                    throw ToolSyncError.timeout
                }
                // 予約があれば、失敗後でもdeadline内にもう一度実行する。
                if pending { continue }
                finishGenerationLocked(generation: generation, result: .failure(error))
                throw error
            }
            guard isCurrent(generation) else { return }
            if pending {
                // 再実行してもdeadlineは延びない。残りがなければ
                // 世代全体をタイムアウトとして待機者へ通知する。
                guard clock.now < deadline else {
                    finishGenerationLocked(generation: generation, result: .failure(ToolSyncError.timeout))
                    throw ToolSyncError.timeout
                }
                continue
            }
            finishGenerationLocked(generation: generation, result: .success(()))
            return
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        running && self.generation == generation && !isShutdown
    }

    /// 世代の完了を待機者へ通知する。既に完了・置換済みなら何もしない。
    private func finishGeneration(generation: Int, result: Result<Void, any Error>) {
        guard isCurrent(generation) else { return }
        finishGenerationLocked(generation: generation, result: result)
    }

    /// 判定と待機者の取り出しを await なしで行い、resume は一度だけにする。
    private func finishGenerationLocked(generation: Int, result: Result<Void, any Error>) {
        running = false
        pending = false
        generationDeadline = nil
        generationTask = nil
        let finishedWaiters = waiters.filter { $0.value.generation == generation }
        for id in finishedWaiters.keys {
            waiters.removeValue(forKey: id)
        }
        for waiter in finishedWaiters.values {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume(with: result)
        }
        let endWaiters = generationEndWaiters.filter { $0.value.generation == generation }
        for id in endWaiters.keys {
            generationEndWaiters.removeValue(forKey: id)
        }
        for waiter in endWaiters.values {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume()
        }
    }

    private func registerWaiter(
        id: UUID, generation: Int, deadline: ContinuousClock.Instant,
        continuation: CheckedContinuation<Void, any Error>, in waiters: inout [UUID: Waiter]
    ) {
        // タイムアウト時はどちらの辞書にあるか分からないため両方から探す。
        let clock = self.clock
        let timeoutTask = Task {
            do {
                try await Task.sleep(until: deadline, clock: clock)
            } catch {
                return
            }
            self.expireWaiter(id: id)
        }
        waiters[id] = Waiter(generation: generation, continuation: continuation, timeoutTask: timeoutTask)
    }

    private func cancelWaiter(id: UUID) {
        resumeWaiter(id: id, in: &waiters, throwing: CancellationError())
    }

    private func cancelGenerationEndWaiter(id: UUID) {
        resumeWaiter(id: id, in: &generationEndWaiters, throwing: CancellationError())
    }

    private func expireWaiter(id: UUID) {
        if waiters[id] != nil {
            resumeWaiter(id: id, in: &waiters, throwing: ToolSyncError.timeout)
        } else {
            resumeWaiter(id: id, in: &generationEndWaiters, throwing: ToolSyncError.timeout)
        }
    }

    private func resumeWaiter(id: UUID, in waiters: inout [UUID: Waiter], throwing error: any Error) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.timeoutTask?.cancel()
        waiter.continuation.resume(throwing: error)
    }
}
