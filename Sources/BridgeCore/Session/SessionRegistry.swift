import Foundation

/// `BridgeRouter` のセッション状態（登録済みセッション、初期化中の数、
/// shutdown 開始フラグ）を集約する同期的な状態遷移の集合。
///
/// 非同期処理（セッションの close、監査ログ、初期化タスクのキャンセル実行）は
/// ここでは行わず、対象を受け取ったルーターが実行する。本型はルーター actor の
/// 中でのみ操作され、メソッド内には await がないため、判定と状態変更が
/// actor 再入で割り込まれることはない。
struct SessionRegistry<Session: Sendable> {
    struct Entry {
        let id: String
        let session: Session
        /// 最終利用時刻（単調時計。壁時計の変更に影響されない）。
        var lastUsed: ContinuousClock.Instant
        /// 処理中のリクエスト数（GETの通知待ちSSE接続は含めない）。
        var activeRequests: Int
        /// GETによる通知待ちSSE接続数。セッションの延命には使わない。
        var notificationStreams: Int
    }

    /// initialize の予約結果。
    enum Reservation {
        case reserved
        case limitReached
        case shuttingDown
    }

    /// リクエスト開始の種別。
    enum RequestKind {
        /// 通常リクエスト。処理中として数え、lastUsed を更新する。
        case active
        /// GETによる通知待ちSSE接続。処理中とは別に数える。
        /// `extendIdle` は Last-Event-ID 付き再接続など、延命する場合に true。
        case notificationStream(extendIdle: Bool)
    }

    private var sessions: [String: Entry] = [:]
    /// initialize 予約で確保中のセッション枠。登録への遷移で解放される。
    /// shutdown の完了待ち対象（初期化タスク）はルーター側で別に保持し、
    /// 枠の消費数とは区別する（登録後もタスク完了までは待つが、
    /// 枠は登録済みセッションとして1つだけ数える）。
    private var startingSlotIDs: Set<UUID> = []
    /// shutdown 開始後は新規 initialize を受け付けない。
    private(set) var isShuttingDown = false

    var count: Int { sessions.count }
    /// 予約中の枠数。
    var startingSlotCount: Int { startingSlotIDs.count }
    /// 上限判定に使う消費枠数（登録済み＋予約中）。二重計上しない。
    var occupiedCount: Int { sessions.count + startingSlotIDs.count }

    func entry(id: String) -> Entry? { sessions[id] }

    // MARK: - initialize の予約と登録

    /// セッション枠を1つ予約する。登録済みと予約中の合計が
    /// `maxSessions` に達していれば予約しない。
    mutating func reserve(id: UUID, maxSessions: Int) -> Reservation {
        if isShuttingDown { return .shuttingDown }
        guard occupiedCount < maxSessions else { return .limitReached }
        startingSlotIDs.insert(id)
        return .reserved
    }

    /// initialize タスクの完了で、残っていれば予約枠を解放する。
    /// 登録済みの場合は遷移時に解放済みのため何もしない（冪等）。
    /// 他の予約の枠を解放することはない。
    mutating func finishStarting(id: UUID) {
        startingSlotIDs.remove(id)
    }

    /// 予約から登録へ同期的に遷移する。予約枠の解放とセッション登録を
    /// 1操作で行うため、登録直後に二重計上される期間がない。
    /// initialize リクエスト自体が処理中のため activeRequests は1から始まる。
    /// shutdown 開始後やID重複では登録せず false を返す
    /// （呼び出し側がセッションを閉じる）。その場合も予約枠は解放される。
    mutating func register(id: String, session: Session, now: ContinuousClock.Instant, startingID: UUID) -> Bool {
        startingSlotIDs.remove(startingID)
        guard !isShuttingDown, sessions[id] == nil else { return false }
        sessions[id] = Entry(id: id, session: session, lastUsed: now, activeRequests: 1, notificationStreams: 0)
        return true
    }

    /// 登録を取り除き、取り除いたエントリを返す（close は呼び出し側）。
    @discardableResult
    mutating func remove(id: String) -> Entry? {
        sessions.removeValue(forKey: id)
    }

    // MARK: - リクエストの開始と終了

    /// リクエスト開始を記録し、対象セッションを返す。未登録なら nil。
    mutating func beginRequest(id: String, kind: RequestKind, now: ContinuousClock.Instant) -> Session? {
        guard var entry = sessions[id] else { return nil }
        switch kind {
        case .active:
            entry.lastUsed = now
            entry.activeRequests += 1
        case .notificationStream(let extendIdle):
            entry.notificationStreams += 1
            // 通知接続だけでは延命しない。結果を受け取りに来た再接続のみ延命する。
            if extendIdle { entry.lastUsed = now }
        }
        sessions[id] = entry
        return entry.session
    }

    /// リクエスト（SSEストリーム含む）の終了を記録する。
    /// 通常リクエストの終了は lastUsed も更新するが、通知接続の終了はしない。
    mutating func finishRequest(id: String, isNotificationStream: Bool, now: ContinuousClock.Instant) {
        guard var entry = sessions[id] else { return }
        if isNotificationStream {
            entry.notificationStreams = max(0, entry.notificationStreams - 1)
        } else {
            entry.activeRequests = max(0, entry.activeRequests - 1)
            entry.lastUsed = now
        }
        sessions[id] = entry
    }

    /// ツール完了時に lastUsed を更新する。
    mutating func touch(id: String, now: ContinuousClock.Instant) {
        guard var entry = sessions[id] else { return }
        entry.lastUsed = now
        sessions[id] = entry
    }

    // MARK: - 回収

    /// 上流プロセスが終了したセッションを取り除いて返す。
    /// 処理中のリクエストや実行中ツールがある間は対象にしないが、
    /// 通知待ちSSE接続は解放を妨げない。
    mutating func extractDeadSessions(hasRunningToolCalls: (Session) -> Bool, isUpstreamRunning: (Session) -> Bool) -> [Entry] {
        extract { entry in
            entry.activeRequests == 0 && !hasRunningToolCalls(entry.session) && !isUpstreamRunning(entry.session)
        }
    }

    /// アイドルタイムアウトを超えたセッションを取り除いて返す。
    /// 処理中のリクエストや実行中ツールがあるセッションは回収しない。
    /// 通知待ちSSE接続だけでは延命しない。
    mutating func extractIdleSessions(now: ContinuousClock.Instant, idleTimeout: Duration, hasRunningToolCalls: (Session) -> Bool) -> [Entry] {
        extract { entry in
            entry.activeRequests == 0 && !hasRunningToolCalls(entry.session)
                && entry.lastUsed.duration(to: now) > idleTimeout
        }
    }

    private mutating func extract(where shouldExtract: (Entry) -> Bool) -> [Entry] {
        var extracted: [Entry] = []
        for (id, entry) in sessions where shouldExtract(entry) {
            extracted.append(entry)
            sessions.removeValue(forKey: id)
        }
        return extracted
    }

    // MARK: - shutdown

    /// shutdown を開始する。以後の予約・登録は拒否される。
    /// 初期化中タスクのキャンセルと完了待ちは、タスクハンドルを
    /// 保持するルーター側で行う。新たに開始した場合に true を返す。
    @discardableResult
    mutating func beginShutdown() -> Bool {
        guard !isShuttingDown else { return false }
        isShuttingDown = true
        return true
    }

    /// 登録済みセッションをすべて取り除いて返す（close は呼び出し側）。
    mutating func drainSessions() -> [Entry] {
        let drained = Array(sessions.values)
        sessions = [:]
        return drained
    }
}
