import Foundation
import Testing

@testable import BridgeCore

/// SessionRegistry の状態遷移を、実セッションなしで確認する。
struct SessionRegistryTests {
    private final class FakeSession: @unchecked Sendable {
        var hasRunningToolCalls = false
        var isUpstreamRunning = true
    }

    private typealias Registry = SessionRegistry<FakeSession>

    private let t0 = ContinuousClock.now

    private func makeRegistryWithSession(id: String = "s1", session: FakeSession = FakeSession()) -> Registry {
        var registry = Registry()
        let registered = registry.register(id: id, session: session, now: t0, startingID: UUID())
        #expect(registered)
        // initialize リクエスト分の処理中カウントを終了させ、素の登録状態にする。
        registry.finishRequest(id: id, isNotificationStream: false, now: t0)
        return registry
    }

    @Test func reserveCountsStartingAndRegisteredTowardLimit() {
        var registry = Registry()
        let first = UUID()
        let second = UUID()
        #expect(registry.reserve(id: first, maxSessions: 2) == .reserved)
        #expect(registry.reserve(id: second, maxSessions: 2) == .reserved)
        #expect(registry.reserve(id: UUID(), maxSessions: 2) == .limitReached)
        #expect(registry.startingSlotCount == 2)
        #expect(registry.occupiedCount == 2)

        // 初期化が終われば枠が空く。無関係なIDでは解放されない。
        registry.finishStarting(id: UUID())
        #expect(registry.startingSlotCount == 2)
        registry.finishStarting(id: first)
        #expect(registry.startingSlotCount == 1)
        #expect(registry.reserve(id: UUID(), maxSessions: 2) == .reserved)

        // 登録済みセッションも上限に数える。
        var full = makeRegistryWithSession()
        #expect(full.reserve(id: UUID(), maxSessions: 1) == .limitReached)
        #expect(full.reserve(id: UUID(), maxSessions: 2) == .reserved)
        #expect(full.reserve(id: UUID(), maxSessions: 2) == .limitReached)
    }

    @Test func registerTransitionsReservationWithoutDoubleCounting() {
        // maxSessions=2 で1件目が登録された直後（初期化タスク完了前）でも
        // 消費枠は1つだけであり、次の initialize を開始できる。
        var registry = Registry()
        let first = UUID()
        #expect(registry.reserve(id: first, maxSessions: 2) == .reserved)
        #expect(registry.occupiedCount == 1)
        let registered = registry.register(id: "s1", session: FakeSession(), now: t0, startingID: first)
        #expect(registered)
        #expect(registry.count == 1)
        #expect(registry.startingSlotCount == 0)
        #expect(registry.occupiedCount == 1)

        let second = UUID()
        #expect(registry.reserve(id: second, maxSessions: 2) == .reserved)
        #expect(registry.occupiedCount == 2)
        #expect(registry.reserve(id: UUID(), maxSessions: 2) == .limitReached)

        // 初期化タスク完了時の finishStarting で二重に解放されない。
        registry.finishStarting(id: first)
        #expect(registry.occupiedCount == 2)
        #expect(registry.reserve(id: UUID(), maxSessions: 2) == .limitReached)
    }

    @Test func registerFailureReleasesReservation() {
        // shutdown 開始後の登録失敗でも予約枠は解放される。
        var registry = Registry()
        let taskID = UUID()
        #expect(registry.reserve(id: taskID, maxSessions: 2) == .reserved)
        registry.beginShutdown()
        let registered = registry.register(id: "s1", session: FakeSession(), now: t0, startingID: taskID)
        #expect(!registered)
        #expect(registry.count == 0)
        #expect(registry.occupiedCount == 0)
        registry.finishStarting(id: taskID)
        #expect(registry.occupiedCount == 0)

        // ID重複での登録失敗でも予約枠は解放され、既存セッションは残る。
        var duplicate = makeRegistryWithSession()
        let duplicateTask = UUID()
        #expect(duplicate.reserve(id: duplicateTask, maxSessions: 2) == .reserved)
        #expect(duplicate.occupiedCount == 2)
        let duplicateRegistered = duplicate.register(id: "s1", session: FakeSession(), now: t0, startingID: duplicateTask)
        #expect(!duplicateRegistered)
        #expect(duplicate.count == 1)
        #expect(duplicate.occupiedCount == 1)
    }

    @Test func concurrentReservationsDoNotExceedLimit() {
        // 同時 initialize 相当: 予約判定と枠確保が同期的な1操作のため、
        // どれだけ同時に来ても上限を超えて予約されない。
        var registry = Registry()
        var reserved = 0
        for _ in 0..<10 {
            if registry.reserve(id: UUID(), maxSessions: 3) == .reserved {
                reserved += 1
            }
        }
        #expect(reserved == 3)
        #expect(registry.occupiedCount == 3)
    }

    @Test func registerStartsWithOneActiveRequest() {
        var registry = Registry()
        let registered = registry.register(id: "s1", session: FakeSession(), now: t0, startingID: UUID())
        #expect(registered)
        let entry = registry.entry(id: "s1")
        #expect(entry?.activeRequests == 1)
        #expect(entry?.notificationStreams == 0)
        #expect(entry?.lastUsed == t0)
        #expect(registry.count == 1)
    }

    @Test func shutdownRejectsReserveAndRegister() {
        var registry = makeRegistryWithSession()
        let firstShutdown = registry.beginShutdown()
        #expect(firstShutdown)
        let secondShutdown = registry.beginShutdown()
        #expect(!secondShutdown)
        #expect(registry.isShuttingDown)
        #expect(registry.reserve(id: UUID(), maxSessions: 4) == .shuttingDown)
        let registered = registry.register(id: "s2", session: FakeSession(), now: t0, startingID: UUID())
        #expect(!registered)
        #expect(registry.count == 1)
    }

    @Test func activeRequestUpdatesLastUsedAndCounts() {
        var registry = makeRegistryWithSession()
        let later = t0.advanced(by: .seconds(60))
        #expect(registry.beginRequest(id: "s1", kind: .active, now: later) != nil)
        #expect(registry.entry(id: "s1")?.activeRequests == 1)
        #expect(registry.entry(id: "s1")?.lastUsed == later)

        let finishedAt = later.advanced(by: .seconds(30))
        registry.finishRequest(id: "s1", isNotificationStream: false, now: finishedAt)
        #expect(registry.entry(id: "s1")?.activeRequests == 0)
        #expect(registry.entry(id: "s1")?.lastUsed == finishedAt)

        // 二重終了でも負にならない。
        registry.finishRequest(id: "s1", isNotificationStream: false, now: finishedAt)
        #expect(registry.entry(id: "s1")?.activeRequests == 0)
    }

    @Test func notificationStreamDoesNotExtendIdleUnlessRequested() {
        var registry = makeRegistryWithSession()
        let later = t0.advanced(by: .seconds(60))
        #expect(registry.beginRequest(id: "s1", kind: .notificationStream(extendIdle: false), now: later) != nil)
        #expect(registry.entry(id: "s1")?.notificationStreams == 1)
        #expect(registry.entry(id: "s1")?.activeRequests == 0)
        #expect(registry.entry(id: "s1")?.lastUsed == t0)

        // Last-Event-ID 付き再接続に相当する延命ありの接続。
        #expect(registry.beginRequest(id: "s1", kind: .notificationStream(extendIdle: true), now: later) != nil)
        #expect(registry.entry(id: "s1")?.notificationStreams == 2)
        #expect(registry.entry(id: "s1")?.lastUsed == later)

        // 通知接続の終了は lastUsed を更新しない。
        registry.finishRequest(id: "s1", isNotificationStream: true, now: later.advanced(by: .seconds(600)))
        #expect(registry.entry(id: "s1")?.notificationStreams == 1)
        #expect(registry.entry(id: "s1")?.lastUsed == later)
    }

    @Test func unknownSessionIsIgnored() {
        var registry = Registry()
        #expect(registry.beginRequest(id: "missing", kind: .active, now: t0) == nil)
        registry.finishRequest(id: "missing", isNotificationStream: false, now: t0)
        registry.touch(id: "missing", now: t0)
        #expect(registry.remove(id: "missing") == nil)
        #expect(registry.count == 0)
    }

    @Test func touchUpdatesLastUsed() {
        var registry = makeRegistryWithSession()
        let later = t0.advanced(by: .seconds(120))
        registry.touch(id: "s1", now: later)
        #expect(registry.entry(id: "s1")?.lastUsed == later)
    }

    @Test func idleExtractionRespectsTimeoutBoundary() {
        var registry = makeRegistryWithSession()
        // ちょうどタイムアウトでは回収しない（超過で回収）。
        var extracted = registry.extractIdleSessions(now: t0.advanced(by: .seconds(600)), idleTimeout: .seconds(600)) { _ in false }
        #expect(extracted.isEmpty)
        #expect(registry.count == 1)

        extracted = registry.extractIdleSessions(now: t0.advanced(by: .seconds(601)), idleTimeout: .seconds(600)) { _ in false }
        #expect(extracted.map(\.id) == ["s1"])
        #expect(registry.count == 0)
    }

    @Test func idleExtractionSkipsActiveRequestsAndRunningTools() {
        var registry = makeRegistryWithSession()
        let later = t0.advanced(by: .seconds(3600))

        // 処理中リクエストがある間は回収しない。
        _ = registry.beginRequest(id: "s1", kind: .active, now: t0)
        #expect(registry.extractIdleSessions(now: later, idleTimeout: .seconds(600)) { _ in false }.isEmpty)
        registry.finishRequest(id: "s1", isNotificationStream: false, now: t0)

        // 実行中ツールがある間は回収しない。
        #expect(registry.extractIdleSessions(now: later, idleTimeout: .seconds(600)) { _ in true }.isEmpty)

        // 通知待ちSSE接続だけでは回収を妨げない。
        _ = registry.beginRequest(id: "s1", kind: .notificationStream(extendIdle: false), now: t0)
        #expect(registry.extractIdleSessions(now: later, idleTimeout: .seconds(600)) { _ in false }.map(\.id) == ["s1"])
    }

    @Test func deadExtractionRequiresStoppedUpstreamAndNoActivity() {
        let session = FakeSession()
        var registry = makeRegistryWithSession(session: session)
        func extract() -> [Registry.Entry] {
            registry.extractDeadSessions(
                hasRunningToolCalls: { $0.hasRunningToolCalls },
                isUpstreamRunning: { $0.isUpstreamRunning }
            )
        }

        // 上流が動いている間は回収しない。
        #expect(extract().isEmpty)

        session.isUpstreamRunning = false
        // 処理中リクエストがある間は回収しない。
        _ = registry.beginRequest(id: "s1", kind: .active, now: t0)
        #expect(extract().isEmpty)
        registry.finishRequest(id: "s1", isNotificationStream: false, now: t0)

        // 実行中ツールがある間は回収しない。
        session.hasRunningToolCalls = true
        #expect(extract().isEmpty)
        session.hasRunningToolCalls = false

        // 通知待ちSSE接続は解放を妨げない。
        _ = registry.beginRequest(id: "s1", kind: .notificationStream(extendIdle: false), now: t0)
        #expect(extract().map(\.id) == ["s1"])
        #expect(registry.count == 0)
    }

    @Test func removeAndDrainReturnEntriesOnce() {
        var registry = makeRegistryWithSession()
        let registered = registry.register(id: "s2", session: FakeSession(), now: t0, startingID: UUID())
        #expect(registered)
        #expect(registry.remove(id: "s1")?.id == "s1")
        #expect(registry.remove(id: "s1") == nil)

        let drained = registry.drainSessions()
        #expect(drained.map(\.id) == ["s2"])
        #expect(registry.count == 0)
        #expect(registry.drainSessions().isEmpty)
    }
}
