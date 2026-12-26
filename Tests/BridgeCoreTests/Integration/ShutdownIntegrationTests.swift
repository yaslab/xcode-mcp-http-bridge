import Foundation
import MCP
import Testing

@testable import BridgeCore

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

extension BridgeIntegrationTests {
    /// shutdown時の挙動。
    @Suite
    struct Shutdown: IntegrationTestSupport {
        @Test func shutdownRejectsNewInitialize() async throws {
            let router = try makeRouter()
            await router.start()
            _ = try await openSession(router)
            await router.shutdown()
            let response = await post(router, body: Self.initializeBody)
            #expect(response.statusCode == 503)
        }
        @Test func shutdownDuringInitializeLeavesNoSession() async throws {
            let pidFile = NSTemporaryDirectory() + "bridge-pid-\(UUID().uuidString)"
            defer { try? FileManager.default.removeItem(atPath: pidFile) }
            let router = try makeRouter(
                upstreamEnvironment: ["MOCK_DELAY_LIST_TOOLS_SECONDS": "30", "MOCK_PID_FILE": pidFile],
                initializationTimeout: .seconds(60))
            await router.start()

            // initialize 処理中（tools/list 待ち）に shutdown する。
            let initializeTask = Task { await post(router, body: Self.initializeBody) }
            try await waitUntil { FileManager.default.fileExists(atPath: pidFile) }
            try await Task.sleep(for: .milliseconds(500))
            let started = Date()
            await router.shutdown()
            // キャンセルで打ち切られるため、30秒待たずに完了する。
            #expect(Date().timeIntervalSince(started) < 10)
            let response = await initializeTask.value
            #expect(response.statusCode == 503)
            let count = await router.activeSessionCount
            #expect(count == 0)

            // 上流プロセスも残っていない。
            let pidText = try String(contentsOfFile: pidFile, encoding: .utf8)
            let pid = try #require(Int32(pidText.trimmingCharacters(in: .whitespaces)))
            try await waitUntil { kill(pid, 0) != 0 }
        }
    }
}
