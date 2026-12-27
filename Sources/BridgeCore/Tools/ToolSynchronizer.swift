import Foundation
import MCP
import Synchronization

/// 登録済みツールと上流ツール一覧の差分。副作用のない純粋な計算として分離する。
struct ToolChanges: Equatable {
    /// 登録解除するツール名（名前順）。
    let removedNames: [String]
    /// 追加・置換するツール（上流の並び順）。
    let upsertedTools: [Tool]
    /// フィルタ通過後のツール数（監査ログ用）。
    let allowedCount: Int
    /// フィルタで除外されたツール数（監査ログ用）。
    let filteredOutCount: Int

    /// 上流一覧へ許可フィルタを適用し、登録済みとの差分を求める。
    /// 許可されていないツールは登録対象にならないため、登録済みなら削除になる。
    static func compute(current: [String: Tool], upstreamTools: [Tool], filter: ToolFilter) -> ToolChanges {
        let allowed = upstreamTools.filter { filter.isAllowed($0.name) }
        let currentNames = Set(allowed.map(\.name))
        let removedNames = current.keys.filter { !currentNames.contains($0) }.sorted()
        // 同名ツールが重複しても従来どおり順に比較できるよう、登録済みを
        // 更新しながら判定する。
        var simulated = current
        var upsertedTools: [Tool] = []
        for tool in allowed where simulated[tool.name] != tool {
            simulated[tool.name] = tool
            upsertedTools.append(tool)
        }
        return ToolChanges(
            removedNames: removedNames,
            upsertedTools: upsertedTools,
            allowedCount: allowed.count,
            filteredOutCount: upstreamTools.count - allowed.count
        )
    }
}

/// ツール同期の失敗。初期化時はセッション開始失敗として扱う。
enum ToolSyncError: Error, CustomStringConvertible {
    case timeout
    case repeatedCursor(String)
    case tooManyPages(limit: Int)

    var description: String {
        switch self {
        case .timeout:
            return "tools/list がタイムアウトしました"
        case .repeatedCursor(let cursor):
            return "tools/list の cursor が繰り返されました: \(cursor)"
        case .tooManyPages(let limit):
            return "tools/list のページ数が上限（\(limit)）を超えました"
        }
    }
}

/// 登録先へ発行したツール登録のハンドル。解除は発行済み操作として
/// キャンセルされても完了する前提で、完了まで待つ。
struct ToolRegistrationHandle: Sendable {
    let id: UUID
    private let removeAction: @Sendable () async -> Void

    init(id: UUID = UUID(), remove: @escaping @Sendable () async -> Void) {
        self.id = id
        self.removeAction = remove
    }

    func remove() async {
        await removeAction()
    }
}

/// 同期が開始した世代番号を、失敗時にも呼び出し側へ伝えるための箱。
/// 再同期ループが「自分の試行の世代」と「集約された新しい世代の中断」を
/// 区別するために使う。
private final class GenerationBox: Sendable {
    private let value = Mutex<Int?>(nil)

    var generation: Int? { value.withLock { $0 } }

    func record(_ generation: Int) {
        value.withLock { $0 = generation }
    }
}

/// 上流の tools/list をHTTP側サーバーのツール登録へ同期する。
///
/// 取得（tools/list）と適用（登録・解除）を分離する。取得は世代ごとに
/// 並行して進みうるが、適用はFIFOロックで直列化し、差分はロック取得後の
/// 最新の登録状態に対して計算する。適用開始時と各変更の直前に、世代・
/// 世代deadline・キャンセル・shutdownを検証するため、タイムアウト後に
/// 遅れて戻った旧世代の取得結果や、発行済み1件の完了後に続く変更が
/// 登録を書き換えることはない。発行済みの登録・解除は完了まで待ち、
/// 結果を登録状態へ記録してSDKの実状態と一致させる。中断した場合は
/// 再同期を予約し、最終状態を上流へ収束させる。
///
/// 再同期の再試行方針: タイムアウトと一時的な上流エラーは最大3試行
/// まで再試行する。cursorの繰り返しとページ数超過は再試行しても
/// 直らないため記録して終了する。一時的な上流エラーの後は、すぐ
/// 同じ失敗を繰り返さないよう短く待ってから試行する。予約した世代の
/// 再実行が成功するか、再試行しても直らないエラーで終わった場合は
/// 何もしない。shutdown時は再試行しない。再同期中に
/// 外部から同期が要求された場合は、その外部同期へ委ねて終了する。
/// 成功以外の終了はすべて `tools_resync_failed` に理由・試行回数・
/// エラーを記録する。
///
/// 登録ハンドラーは `ToolInvoker` だけを強参照し、上流の変更通知
/// ハンドラーは本オブジェクトを弱参照する（循環参照回避）。
actor ToolSynchronizer {
    /// 上流ツール一覧の取得。残り時間を受け取り、全ページ分を返す。
    typealias FetchTools = @Sendable (_ timeout: Duration) async throws -> [Tool]
    /// ツール1件の登録発行。完了した登録のハンドルを返す。
    typealias AddTool = @Sendable (_ tool: Tool) async -> ToolRegistrationHandle

    private let fetchTools: FetchTools
    private let addTool: AddTool
    /// 変更通知の購読先。本番初期化でのみ保持し、テスト用初期化では nil。
    private let upstream: UpstreamConnection?
    private let toolFilter: ToolFilter
    private let audit: AuditLog
    /// tools/list 同期全体の上限時間。初回は初期化全体の残り時間で短縮される。
    private let toolSyncTimeout: Duration
    /// 一時的な上流エラーの後、次の再同期を試行するまでの待ち時間。
    private let resyncRetryDelay: Duration
    private var registrations: [String: ToolRegistrationHandle] = [:]
    private var registeredTools: [String: Tool] = [:]
    /// 同期の同時実行抑制・再実行・待機者通知と絶対deadlineの管理。
    private let coordinator = ToolSyncCoordinator()
    /// 実行を開始した最新の同期世代。deadline超過で置き換わった
    /// 旧世代の処理が後から登録を書き換えないよう照合する。
    private var latestSyncGeneration = 0
    /// 最後の試行の結果、再同期が不要になった同期世代。適用まで成功したか、
    /// 再試行しても直らないエラーで終わった場合に記録する。その後の再実行が
    /// 一時的なエラーになったら nil に戻す（古い結果で再同期を省かないため）。
    private var settledGeneration: Int?
    private var isShutdown = false
    /// 適用フェーズに入っている処理の数（ロック待ちを含む）。
    /// shutdown は取得の完了を待たないが、適用の中断完了は待つ。
    private var applyingCount = 0
    private var shutdownWaiters: [CheckedContinuation<Void, Never>] = []
    /// 適用のFIFOロック。保持者がいる間、後続は到着順に並ぶ。
    /// キャンセルされても列を離れず、順番が来たら検証で弾かれる。
    private var applyLockHeld = false
    private var applyLockWaiters: [CheckedContinuation<Void, Never>] = []
    /// 中断後の再同期予約。実行中・予約中のタスクへ集約する。
    private var resyncTask: Task<Void, Never>?
    private var resyncScheduledGeneration: Int?
    /// 再同期中に外部から同期が要求されたか。要求された場合は
    /// 再試行を続けず、その外部同期へ委ねる。
    private var externalSyncRequestedDuringResync = false

    /// テスト用: 現在の登録状態。
    var registeredToolsSnapshot: [String: Tool] { registeredTools }
    /// テスト用: 再同期が予約中か実行中か。
    var isResyncScheduled: Bool { resyncTask != nil }
    /// テスト用: 実行中の同期の完了を待っている呼び出しの数。
    var pendingSyncCount: Int { get async { await coordinator.pendingWaiterCount } }

    init(server: Server, upstream: UpstreamConnection, invoker: ToolInvoker, toolFilter: ToolFilter, audit: AuditLog, toolSyncTimeout: Duration) {
        self.fetchTools = { timeout in
            try await Self.fetchAllTools(upstream: upstream, timeout: timeout)
        }
        self.addTool = { tool in
            let toolName = tool.name
            let registration = await server.addTool(tool) { arguments, context in
                try await invoker.invoke(toolName: toolName, arguments: arguments, context: context)
            }
            return ToolRegistrationHandle { await registration.remove() }
        }
        self.upstream = upstream
        self.toolFilter = toolFilter
        self.audit = audit
        self.toolSyncTimeout = toolSyncTimeout
        self.resyncRetryDelay = Self.defaultResyncRetryDelay
    }

    /// テスト用: 取得と登録先を差し替える。
    init(fetchTools: @escaping FetchTools, addTool: @escaping AddTool, toolFilter: ToolFilter = ToolFilter(), audit: AuditLog, toolSyncTimeout: Duration, resyncRetryDelay: Duration = .milliseconds(20)) {
        self.fetchTools = fetchTools
        self.addTool = addTool
        self.upstream = nil
        self.toolFilter = toolFilter
        self.audit = audit
        self.toolSyncTimeout = toolSyncTimeout
        self.resyncRetryDelay = resyncRetryDelay
    }

    /// 上流の tools/list を全ページ取得し、HTTP側の登録を同期する。
    /// 追加・置換はSDKが list_changed 通知を送る。消えたツールは登録解除する。
    ///
    /// 実行中に届いた再同期要求は再実行としてまとめられ、再実行を
    /// 含めた全体が世代開始時の絶対deadline内に収まる（list_changed が
    /// 連続しても初期化の制限時間を超えない）。失敗は待機者にも伝える
    /// （初回同期が失敗したのにツール空のセッションが始まるのを防ぐ）。
    func sync(timeout: Duration? = nil) async throws {
        if resyncTask != nil {
            externalSyncRequestedDuringResync = true
        }
        let generationBox = GenerationBox()
        try await syncInternal(timeout: timeout ?? toolSyncTimeout, generationBox: generationBox)
    }

    private func syncInternal(timeout: Duration, generationBox: GenerationBox) async throws {
        guard !isShutdown else { throw CancellationError() }
        try await coordinator.sync(timeout: timeout) { [self] remaining, generation, deadline in
            generationBox.record(generation)
            try await self.syncOnce(timeout: remaining, generation: generation, deadline: deadline)
        }
    }

    /// 待機者を解放し、以後の同期を拒否する。セッション終了時に呼ぶ。
    ///
    /// 取得フェーズの完了は待たない（遅れて戻った取得結果は適用開始時の
    /// shutdown検証で弾かれる）。適用フェーズに入っている処理は、発行済み
    /// 1件の記録と中断まで待つため、戻った後に登録が書き換わることはない。
    func shutdown() async {
        if !isShutdown {
            isShutdown = true
            resyncTask?.cancel()
            await coordinator.shutdown()
        }
        if applyingCount > 0 {
            await withCheckedContinuation { continuation in
                shutdownWaiters.append(continuation)
            }
        }
    }

    /// tools/list の最大ページ数。cursor が進まない上流で無限に回るのを防ぐ。
    static let maxToolListPages = 100

    /// 上流の tools/list を全ページ取得する。
    private static func fetchAllTools(upstream: UpstreamConnection, timeout: Duration) async throws -> [Tool] {
        var tools: [Tool] = []
        var cursor: String? = nil
        var seenCursors: Set<String> = []
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        for _ in 0..<maxToolListPages {
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { throw ToolSyncError.timeout }
            // ページごとに残り時間を上限として渡す。SDKがタイムアウト時に
            // 待機中リクエストをキャンセルする（tools/call には付けない）。
            let page: ListTools.Result
            do {
                page = try await upstream.client.send(ListTools.request(.init(cursor: cursor))).value(timeout: remaining)
            } catch is RequestTimeoutError {
                throw ToolSyncError.timeout
            }
            tools.append(contentsOf: page.tools)
            guard let nextCursor = page.nextCursor else {
                cursor = nil
                break
            }
            guard seenCursors.insert(nextCursor).inserted else {
                throw ToolSyncError.repeatedCursor(nextCursor)
            }
            cursor = nextCursor
        }
        if cursor != nil {
            throw ToolSyncError.tooManyPages(limit: maxToolListPages)
        }
        return tools
    }

    private func syncOnce(timeout: Duration, generation: Int, deadline: ContinuousClock.Instant) async throws {
        latestSyncGeneration = max(latestSyncGeneration, generation)
        let tools: [Tool]
        do {
            tools = try await fetchTools(timeout)
        } catch {
            scheduleResyncIfNeeded(generation: generation, error: error)
            throw error
        }
        try await apply(tools: tools, generation: generation, deadline: deadline)
    }

    /// 取得済みスナップショットを登録状態へ適用する。
    ///
    /// FIFOロックで直列化し、差分はロック取得後の最新状態で計算する。
    /// 適用開始時・ロック取得後・各変更の直前に世代・deadline・
    /// キャンセル・shutdownを検証し、中断時はそれ以上変更しない。
    /// 発行済みの登録・解除は完了まで待ち、結果を記録する。
    private func apply(tools: [Tool], generation: Int, deadline: ContinuousClock.Instant) async throws {
        applyingCount += 1
        defer { finishApply() }
        let changes: ToolChanges
        do {
            try checkValidity(generation: generation, deadline: deadline)
            await acquireApplyLock()
            do {
                try checkValidity(generation: generation, deadline: deadline)
                // 許可されていないツールは登録しない（tools/list に出さない）。
                // list_changed での再同期でも同じ判定を適用する。
                changes = ToolChanges.compute(current: registeredTools, upstreamTools: tools, filter: toolFilter)
                for name in changes.removedNames {
                    try checkValidity(generation: generation, deadline: deadline)
                    // 先に登録状態から外してから解除を発行する。解除の
                    // 完了前に中断しても、状態とSDKの実状態は一致する。
                    let registration = registrations.removeValue(forKey: name)
                    registeredTools.removeValue(forKey: name)
                    await registration?.remove()
                }
                for tool in changes.upsertedTools {
                    try checkValidity(generation: generation, deadline: deadline)
                    let registration = await addTool(tool)
                    // 発行済み登録は完了した事実として必ず記録する。
                    // 中断判定は次の変更の直前（または最後の検証）で行う。
                    registrations[tool.name] = registration
                    registeredTools[tool.name] = tool
                }
                try checkValidity(generation: generation, deadline: deadline)
                settledGeneration = generation
            } catch {
                releaseApplyLock()
                throw error
            }
            releaseApplyLock()
        } catch {
            scheduleResyncIfNeeded(generation: generation, error: error)
            throw error
        }
        await audit.log(event: "tools_synced", fields: ["count": String(changes.allowedCount), "filteredOut": String(changes.filteredOutCount)])
    }

    /// 適用を続けてよいか検証する。世代が置き換わった・deadlineを
    /// 過ぎた・キャンセルされた・shutdownした場合は中断する。
    private func checkValidity(generation: Int, deadline: ContinuousClock.Instant) throws {
        guard !isShutdown else { throw CancellationError() }
        guard generation == latestSyncGeneration else { throw CancellationError() }
        guard !Task.isCancelled else { throw CancellationError() }
        guard ContinuousClock.now < deadline else { throw ToolSyncError.timeout }
    }

    private func acquireApplyLock() async {
        guard applyLockHeld else {
            applyLockHeld = true
            return
        }
        await withCheckedContinuation { continuation in
            applyLockWaiters.append(continuation)
        }
    }

    private func releaseApplyLock() {
        if applyLockWaiters.isEmpty {
            applyLockHeld = false
        } else {
            // 所有権を先頭の待機者へ渡す（applyLockHeld は true のまま）。
            applyLockWaiters.removeFirst().resume()
        }
    }

    private func finishApply() {
        applyingCount -= 1
        if applyingCount == 0, isShutdown {
            let waiters = shutdownWaiters
            shutdownWaiters = []
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    /// 中断（タイムアウト・キャンセル）や一時的な上流エラーで同期が
    /// 終わらなかった場合に再同期を予約する。再試行しても直らない
    /// エラーでは予約しない。新しい世代が既に始まっている場合は、その世代が
    /// 収束させる（中断すればその世代が改めて予約する）ため予約しない。
    /// shutdown時は予約しない。
    private func scheduleResyncIfNeeded(generation: Int, error: any Error) {
        guard !isShutdown, generation >= latestSyncGeneration else { return }
        guard !Self.isNonRetryableResyncError(error) else {
            // 同じ世代の先行する一時的なエラーで作られた予約も無効にする。
            settledGeneration = generation
            return
        }
        if settledGeneration == generation {
            settledGeneration = nil
        }
        resyncScheduledGeneration = max(resyncScheduledGeneration ?? generation, generation)
        guard resyncTask == nil else { return }
        resyncTask = Task { [weak self] in
            await self?.runResync(delayFirstAttempt: !Self.isInterruption(error))
        }
    }

    /// 中断（タイムアウト・キャンセル）によるエラーか。それ以外の
    /// 上流エラーは即座に返るため、次の試行まで待ち時間を置く。
    private static func isInterruption(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let syncError = error as? ToolSyncError, case .timeout = syncError { return true }
        return false
    }

    static let defaultResyncRetryDelay: Duration = .milliseconds(500)

    /// 再同期の最大試行回数。
    static let maxResyncAttempts = 3

    /// 再試行しても直らないエラーか。cursorの繰り返しとページ数超過は
    /// 上流の応答形式の問題であり、再試行対象にしない。タイムアウトと
    /// その他の上流エラーは一時的なものとして再試行する。
    private static func isNonRetryableResyncError(_ error: any Error) -> Bool {
        guard let syncError = error as? ToolSyncError else { return false }
        switch syncError {
        case .timeout:
            return false
        case .repeatedCursor, .tooManyPages:
            return true
        }
    }

    /// 再同期の失敗を監査ログへ記録する。記録の await 中に新しい中断が
    /// 集約されていたら true を返し、呼び出し側はその分を改めて試行する。
    private func logResyncFailed(
        reason: String, attempts: Int, error: (any Error)?,
        handledScheduledGeneration: Int, ownGenerations: Set<Int>
    ) async -> Bool {
        await audit.log(
            event: "tools_resync_failed",
            fields: [
                "reason": reason,
                "attempts": String(attempts),
                "error": error.map { String(describing: $0) } ?? "",
            ])
        guard !isShutdown, !Task.isCancelled, let scheduled = resyncScheduledGeneration else { return false }
        return scheduled > handledScheduledGeneration && !ownGenerations.contains(scheduled)
    }

    private func runResync(delayFirstAttempt: Bool) async {
        var attempts = 0
        var needsDelay = delayFirstAttempt
        /// 終了を確認済みの予約世代。
        var endedGeneration: Int?
        var lastError: (any Error)?
        /// 自分自身の試行で開始した世代。通常エラーで失敗しても
        /// 自分の世代を「外部の新しい世代」と誤認して打ち切らない。
        var ownGenerations: Set<Int> = []
        /// 対応済みの予約世代。これより新しい予約が集約されたら
        /// 試行回数を数え直す。
        var handledScheduledGeneration = resyncScheduledGeneration ?? 0
        resyncLoop: while true {
            if isShutdown || Task.isCancelled {
                if await logResyncFailed(
                    reason: "shutdown", attempts: attempts, error: lastError,
                    handledScheduledGeneration: handledScheduledGeneration, ownGenerations: ownGenerations
                ) {
                    continue resyncLoop
                }
                break resyncLoop
            }
            guard let scheduled = resyncScheduledGeneration else {
                if await logResyncFailed(
                    reason: "missing_schedule", attempts: attempts, error: lastError,
                    handledScheduledGeneration: handledScheduledGeneration, ownGenerations: ownGenerations
                ) {
                    continue resyncLoop
                }
                break resyncLoop
            }
            if scheduled > handledScheduledGeneration, !ownGenerations.contains(scheduled) {
                // 試行中に集約された新しい中断分は試行回数を数え直す。
                handledScheduledGeneration = scheduled
                attempts = 0
                externalSyncRequestedDuringResync = false
            }
            if settledGeneration == scheduled {
                // 予約後に同じ世代の再実行が成功したか、再試行しても
                // 直らないエラーで終わった（エラーは同期の要求元へ伝わる）。
                break resyncLoop
            }
            if latestSyncGeneration > scheduled, !ownGenerations.contains(latestSyncGeneration) {
                // 予約後に外部の世代が始まっていたら、その世代に委ねる。
                if await logResyncFailed(
                    reason: "delegated_to_external_sync", attempts: attempts, error: lastError,
                    handledScheduledGeneration: handledScheduledGeneration, ownGenerations: ownGenerations
                ) {
                    continue resyncLoop
                }
                break resyncLoop
            }
            if externalSyncRequestedDuringResync, attempts > 0 {
                if await logResyncFailed(
                    reason: "delegated_to_external_sync", attempts: attempts, error: lastError,
                    handledScheduledGeneration: handledScheduledGeneration, ownGenerations: ownGenerations
                ) {
                    continue resyncLoop
                }
                break resyncLoop
            }
            guard attempts < Self.maxResyncAttempts else {
                if await logResyncFailed(
                    reason: "max_attempts_exceeded", attempts: attempts, error: lastError,
                    handledScheduledGeneration: handledScheduledGeneration, ownGenerations: ownGenerations
                ) {
                    continue resyncLoop
                }
                break resyncLoop
            }
            if needsDelay {
                needsDelay = false
                do {
                    try await Task.sleep(for: resyncRetryDelay)
                } catch {
                    // キャンセルで起こされた場合。先頭の判定で終了する。
                }
                // 待つ間に shutdown や外部同期が起きうるため、先頭から判定し直す。
                continue resyncLoop
            }
            if endedGeneration != scheduled {
                // 予約した世代は、合流した同期要求のために再実行中のことが
                // ある。成功すれば再同期は不要なので、終了を待って判定し直す。
                endedGeneration = scheduled
                await coordinator.waitForGenerationEnd(scheduled)
                continue resyncLoop
            }
            attempts += 1
            let generationBox = GenerationBox()
            do {
                try await syncInternal(timeout: toolSyncTimeout, generationBox: generationBox)
                if let attemptGeneration = generationBox.generation {
                    ownGenerations.insert(attemptGeneration)
                }
                // 試行中に新しい中断が集約されていたら、その分を
                // 改めて試行する（ループ先頭で試行回数を数え直す）。
                if let scheduledNow = resyncScheduledGeneration,
                    scheduledNow > handledScheduledGeneration,
                    !ownGenerations.contains(scheduledNow), !isShutdown
                {
                    continue resyncLoop
                }
                break resyncLoop
            } catch {
                if let attemptGeneration = generationBox.generation {
                    ownGenerations.insert(attemptGeneration)
                }
                lastError = error
                if isShutdown || Task.isCancelled {
                    if await logResyncFailed(
                        reason: "shutdown", attempts: attempts, error: lastError,
                        handledScheduledGeneration: handledScheduledGeneration, ownGenerations: ownGenerations
                    ) {
                        continue resyncLoop
                    }
                    break resyncLoop
                }
                // 試行中に集約された新しい中断分は、試行回数を
                // 数え直して改めて試行する。自分の試行のタイムアウトで
                // 予約世代が自分の世代へ進んだ場合は集約ではない。
                if let scheduledNow = resyncScheduledGeneration,
                    scheduledNow > handledScheduledGeneration,
                    !ownGenerations.contains(scheduledNow)
                {
                    continue resyncLoop
                }
                if externalSyncRequestedDuringResync
                    || (latestSyncGeneration > (generationBox.generation ?? 0)
                        && !ownGenerations.contains(latestSyncGeneration))
                {
                    if await logResyncFailed(
                        reason: "delegated_to_external_sync", attempts: attempts, error: lastError,
                        handledScheduledGeneration: handledScheduledGeneration, ownGenerations: ownGenerations
                    ) {
                        continue resyncLoop
                    }
                    break resyncLoop
                }
                if Self.isNonRetryableResyncError(error) {
                    if await logResyncFailed(
                        reason: "non_retryable_error", attempts: attempts, error: lastError,
                        handledScheduledGeneration: handledScheduledGeneration, ownGenerations: ownGenerations
                    ) {
                        continue resyncLoop
                    }
                    break resyncLoop
                }
                if attempts >= Self.maxResyncAttempts {
                    if await logResyncFailed(
                        reason: "max_attempts_exceeded", attempts: attempts, error: lastError,
                        handledScheduledGeneration: handledScheduledGeneration, ownGenerations: ownGenerations
                    ) {
                        continue resyncLoop
                    }
                    break resyncLoop
                }
                // タイムアウト・一時的な上流エラーは上限まで再試行する。
                needsDelay = !Self.isInterruption(error)
                continue resyncLoop
            }
        }
        resyncTask = nil
        resyncScheduledGeneration = nil
        externalSyncRequestedDuringResync = false
    }

    func observeToolListChanges() async {
        guard let upstream else { return }
        await upstream.client.addNotificationHandler(for: ToolListChangedNotification.self) {
            [weak self] _ in
            guard let self else { return }
            do {
                try await self.sync()
            } catch is CancellationError {
                // セッション終了に伴う打ち切りは失敗として記録しない。
            } catch {
                await self.audit.log(
                    event: "tools_sync_failed", fields: ["error": String(describing: error)]
                )
            }
        }
    }
}
