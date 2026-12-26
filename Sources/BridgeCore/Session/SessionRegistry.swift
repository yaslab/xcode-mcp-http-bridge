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
        var lastUsed: Date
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
    /// initialize 処理中（上流起動中）の数。上限判定に含める。
    private var starting = 0
    /// initialize 処理中タスクのキャンセル手段。shutdown 時にルーターが実行する。
    private var startingCancellations: [UUID: @Sendable () -> Void] = [:]
    /// shutdown 開始後は新規 initialize を受け付けない。
    private(set) var isShuttingDown = false

    var count: Int { sessions.count }
    var startingCount: Int { starting }

    func entry(id: String) -> Entry? { sessions[id] }

    // MARK: - initialize の予約と登録

    /// セッション枠を1つ予約する。登録済みと初期化中の合計が
    /// `maxSessions` に達していれば予約しない。
    mutating func reserve(maxSessions: Int) -> Reservation {
        if isShuttingDown { return .shuttingDown }
        guard sessions.count + starting < maxSessions else { return .limitReached }
        starting += 1
        return .reserved
    }

    /// 予約した initialize タスクのキャンセル手段を紐付ける。
    /// 予約からここまでは await なしで呼ぶこと（shutdown と競合させないため）。
    mutating func attachStartingCancellation(id: UUID, cancel: @escaping @Sendable () -> Void) {
        startingCancellations[id] = cancel
    }

    /// initialize の完了（成功・失敗とも）で予約を解放する。
    mutating func finishStarting(id: UUID) {
        startingCancellations.removeValue(forKey: id)
        starting = max(0, starting - 1)
    }

    /// 初期化済みセッションを登録する。initialize リクエスト自体が
    /// 処理中のため activeRequests は1から始まる。
    /// shutdown 開始後は登録せず false を返す（呼び出し側がセッションを閉じる）。
    mutating func register(id: String, session: Session, now: Date) -> Bool {
        guard !isShuttingDown else { return false }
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
    mutating func beginRequest(id: String, kind: RequestKind, now: Date) -> Session? {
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
    mutating func finishRequest(id: String, isNotificationStream: Bool, now: Date) {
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
    mutating func touch(id: String, now: Date) {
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
    mutating func extractIdleSessions(now: Date, idleTimeout: TimeInterval, hasRunningToolCalls: (Session) -> Bool) -> [Entry] {
        extract { entry in
            entry.activeRequests == 0 && !hasRunningToolCalls(entry.session)
                && now.timeIntervalSince(entry.lastUsed) > idleTimeout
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

    /// shutdown を開始し、初期化中タスクのキャンセル手段を返す（実行は呼び出し側）。
    /// 以後の予約・登録は拒否される。初期化中の完了待ちは `startingCount` で行う。
    mutating func beginShutdown() -> [@Sendable () -> Void] {
        isShuttingDown = true
        return Array(startingCancellations.values)
    }

    /// 登録済みセッションをすべて取り除いて返す（close は呼び出し側）。
    mutating func drainSessions() -> [Entry] {
        let drained = Array(sessions.values)
        sessions = [:]
        return drained
    }
}
