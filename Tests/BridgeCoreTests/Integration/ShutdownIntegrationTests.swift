import Foundation
import MCP
import Synchronization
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
            defer { removeTemporaryFile(pidFile) }
            let router = try makeRouter(
                upstreamEnvironment: ["MOCK_DELAY_LIST_TOOLS_SECONDS": "30", "MOCK_PID_FILE": pidFile],
                initializationTimeout: .seconds(60)
            )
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

        /// 完了フラグ。タスクが先に戻っていないことの確認に使う。
        private final class CompletionFlag: Sendable {
            private let value = Mutex(false)

            var isSet: Bool { value.withLock { $0 } }

            func set() {
                value.withLock { $0 = true }
            }
        }

        /// SIGTERMを無視するラッパー越しにモックを起動するルーター。
        /// closeはSIGTERM→5秒猶予→SIGKILLで約5秒かかる。stdinのEOFで
        /// モックが先に終了しないよう、入力はFIFO経由で中継し、モック
        /// 自身がFIFOの書き込み側も保持する（EOFにならない）。
        private func makeTermIgnoringRouter(
            pidFile: String, idleTimeoutSeconds: Int = 600,
            reaperInterval: Duration = .seconds(30)
        ) throws -> BridgeRouter {
            let mock = try mockServerPath()
            // バックグラウンドのcatはstdinが/dev/nullへ差し替わるため、
            // 元のstdinをfd3へ退避してから中継させる。
            let wrapper = "d=$(mktemp -d); mkfifo \"$d/fifo\"; trap '' TERM; exec 3<&0; cat <&3 >\"$d/fifo\" & exec \"$0\" <>\"$d/fifo\" 3<&-"
            return try makeRouter(
                idleTimeoutSeconds: idleTimeoutSeconds,
                upstreamEnvironment: ["MOCK_PID_FILE": pidFile],
                upstreamCommand: ["/bin/sh", "-c", wrapper, mock],
                reaperInterval: reaperInterval
            )
        }

        private func upstreamPID(_ pidFile: String) throws -> Int32 {
            let pidText = try String(contentsOfFile: pidFile, encoding: .utf8)
            return try #require(Int32(pidText.trimmingCharacters(in: .whitespaces)))
        }

        @Test func shutdownDuringDeleteWaitsForClose() async throws {
            // DELETEのclose中にshutdownしても、close完了前にshutdownが
            // 戻ったり上流プロセスが残ったりしない。
            let pidFile = NSTemporaryDirectory() + "bridge-pid-\(UUID().uuidString)"
            defer { removeTemporaryFile(pidFile) }
            let router = try makeTermIgnoringRouter(pidFile: pidFile)
            await router.start()
            let sessionID = try await openSession(router)
            let pid = try upstreamPID(pidFile)

            let deleteFinished = CompletionFlag()
            let deleteTask = Task {
                let response = await router.handle(
                    MCP.HTTPRequest(
                        method: "DELETE",
                        headers: ["Host": "127.0.0.1:18765", "Mcp-Session-Id": sessionID],
                        path: "/mcp"
                    )
                )
                deleteFinished.set()
                return response
            }
            // registryから外れた時点で終了タスク登録済み。closeは進行中。
            try await waitUntil { await router.activeSessionCount == 0 }

            let started = Date()
            let shutdownFinished = CompletionFlag()
            let shutdownTask = Task {
                await router.shutdown()
                shutdownFinished.set()
            }
            try await Task.sleep(for: .seconds(1))
            #expect(deleteFinished.isSet == false)
            #expect(shutdownFinished.isSet == false)
            #expect(kill(pid, 0) == 0)

            await shutdownTask.value
            let deleteResponse = await deleteTask.value
            #expect(deleteResponse.statusCode == 200)
            #expect(Date().timeIntervalSince(started) > 3)
            #expect(Date().timeIntervalSince(started) < 10)
            try await waitUntil { kill(pid, 0) != 0 }
        }

        @Test func shutdownDuringReapWaitsForClose() async throws {
            // アイドル回収のclose中にshutdownしても、close完了前に
            // shutdownが戻ったり上流プロセスが残ったりしない。
            let pidFile = NSTemporaryDirectory() + "bridge-pid-\(UUID().uuidString)"
            defer { removeTemporaryFile(pidFile) }
            let router = try makeTermIgnoringRouter(
                pidFile: pidFile, idleTimeoutSeconds: 1,
                reaperInterval: .milliseconds(100)
            )
            await router.start()
            _ = try await openSession(router)
            let pid = try upstreamPID(pidFile)

            // 回収でregistryから外れた時点で終了タスク登録済み。
            try await waitUntil(timeoutSeconds: 10) { await router.activeSessionCount == 0 }

            let started = Date()
            let shutdownFinished = CompletionFlag()
            let shutdownTask = Task {
                await router.shutdown()
                shutdownFinished.set()
            }
            try await Task.sleep(for: .seconds(1))
            #expect(shutdownFinished.isSet == false)
            #expect(kill(pid, 0) == 0)

            await shutdownTask.value
            #expect(Date().timeIntervalSince(started) > 3)
            #expect(Date().timeIntervalSince(started) < 10)
            try await waitUntil { kill(pid, 0) != 0 }
        }

        @Test func multipleShutdownsWaitForSameCompletion() async throws {
            // 複数のshutdownは同じ完了まで全員待ち、二重startと
            // shutdown後のstartは無視される。
            let pidFile = NSTemporaryDirectory() + "bridge-pid-\(UUID().uuidString)"
            defer { removeTemporaryFile(pidFile) }
            let router = try makeTermIgnoringRouter(pidFile: pidFile)
            await router.start()
            await router.start()
            _ = try await openSession(router)
            let pid = try upstreamPID(pidFile)

            let started = Date()
            let flags = [CompletionFlag(), CompletionFlag(), CompletionFlag()]
            let shutdownTasks = flags.map { flag in
                Task {
                    await router.shutdown()
                    flag.set()
                }
            }
            try await Task.sleep(for: .seconds(1))
            #expect(flags.allSatisfy { !$0.isSet })
            #expect(kill(pid, 0) == 0)

            for task in shutdownTasks {
                await task.value
            }
            #expect(flags.allSatisfy { $0.isSet })
            #expect(Date().timeIntervalSince(started) > 3)
            #expect(Date().timeIntervalSince(started) < 10)
            try await waitUntil { kill(pid, 0) != 0 }

            await router.start()
            let response = await post(router, body: Self.initializeBody)
            #expect(response.statusCode == 503)
            let count = await router.activeSessionCount
            #expect(count == 0)
        }
    }
}
