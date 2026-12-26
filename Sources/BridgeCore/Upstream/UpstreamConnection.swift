import Foundation
import MCP
import Subprocess
import Synchronization

#if canImport(System)
    import System
#else
    import SystemPackage
#endif

/// 上流の stdio MCPサーバー（`xcrun mcpbridge`）への接続。
///
/// swift-subprocess で子プロセスを起動し、パイプのファイルディスクリプタを
/// `StdioTransport` に渡してSDKの `Client` で接続する。
/// stderrはstdoutパイプに混ぜず、読み捨てつつ監査ログへ流す（詰まると子が止まるため）。
public final class UpstreamConnection: Sendable {
    public let client: Client
    private let runTask: Task<Void, Never>
    private let toUpstreamWrite: FileDescriptor
    private let fromUpstreamRead: FileDescriptor
    private let stderrRead: FileDescriptor
    private let state = Mutex(State())

    private struct State {
        var closed = false
        var running = true
        var instructions: String?
    }

    /// 上流が initialize で返した instructions（下流へ中継する）。
    public var instructions: String? {
        state.withLock { $0.instructions }
    }

    private func setInstructions(_ instructions: String?) {
        state.withLock { $0.instructions = instructions }
    }

    private init(client: Client, runTask: Task<Void, Never>, toUpstreamWrite: FileDescriptor, fromUpstreamRead: FileDescriptor, stderrRead: FileDescriptor) {
        self.client = client
        self.runTask = runTask
        self.toUpstreamWrite = toUpstreamWrite
        self.fromUpstreamRead = fromUpstreamRead
        self.stderrRead = stderrRead
    }

    /// 環境変数で素通しするキー（対象Xcodeの指定・安定セッションID）。
    static let passthroughEnvironmentKeys = ["MCP_XCODE_PID", "MCP_XCODE_SESSION_ID"]

    public static func connect(config: BridgeConfig, audit: AuditLog, timeout: Duration = .seconds(60)) async throws
        -> UpstreamConnection
    {
        let command = config.upstreamCommand

        // 子プロセスの stdin/stdout/stderr と親側を結ぶパイプ。
        // 子側の端は swift-subprocess に渡し、起動後に閉じさせる。
        // 親側の端は StdioTransport と stderr 読み捨てに使う。
        let toUpstream = try FileDescriptor.pipe()
        let fromUpstream = try FileDescriptor.pipe()
        let stderrPipe = try FileDescriptor.pipe()

        var platformOptions = PlatformOptions()
        // キャンセル時に SIGTERM → 5秒猶予 → SIGKILL の順で終わらせる。
        platformOptions.teardownSequence = [.gracefulShutDown(allowedDurationToNextStep: .seconds(5))]
        // 親プロセスの環境変数を引き継ぐため、passthroughEnvironmentKeys は
        // そのまま上流へ渡る。設定側の upstreamEnvironment が優先される。
        let overrides = Dictionary(uniqueKeysWithValues: config.upstreamEnvironment.map { (Environment.Key(stringLiteral: $0.key), Optional($0.value)) })
        let configuration = Configuration(
            executable: .path(FilePath(command[0])),
            arguments: Arguments(Array(command.dropFirst())),
            environment: Environment.inherit.updating(overrides),
            platformOptions: platformOptions
        )

        // mcpbridge相手に server/discover プローブを送らないよう handshake 固定にする。
        let client = Client(name: BridgeInfo.name, version: BridgeInfo.version, configuration: Client.Configuration(protocolMode: .handshake))
        let transport = StdioTransport(input: fromUpstream.readEnd, output: toUpstream.writeEnd)

        // run は子プロセスが終わるまで戻らない。body はキャンセルされるまで待ち、
        // キャンセルが teardownSequence（SIGTERM→猶予→SIGKILL）を起動する。
        let state = RunState()
        let runTask = Task {
            do {
                _ = try await Subprocess.run(
                    configuration,
                    input: .fileDescriptor(toUpstream.readEnd, closeAfterSpawningProcess: true),
                    output: .fileDescriptor(fromUpstream.writeEnd, closeAfterSpawningProcess: true),
                    error: .fileDescriptor(stderrPipe.writeEnd, closeAfterSpawningProcess: true)
                ) { _ in
                    // body が戻っても run は子プロセスの終了まで待つ。
                    // キャンセル時は teardownSequence が子を終わらせる。
                }
            } catch {
                if !Task.isCancelled {
                    await audit.log(event: "upstream_spawn_failed", fields: ["error": String(describing: error)])
                }
            }
            state.markFinished()
        }

        let connection = UpstreamConnection(
            client: client,
            runTask: runTask,
            toUpstreamWrite: toUpstream.writeEnd,
            fromUpstreamRead: fromUpstream.readEnd,
            stderrRead: stderrPipe.readEnd
        )
        state.attach(connection)
        connection.startDrainingStderr(audit: audit)

        do {
            // 上流が応答しないまま initialize が無期限に待つのを防ぐ。
            // 構造化並行性だとキャンセルに応じない処理の完了まで待ってしまうため、
            // タイムアウト側が先に返るレースにする（後始末は close() が行う）。
            let instructions = try await withTimeout(timeout, error: UpstreamError.connectTimeout(timeout)) {
                try await client.connect(transport: transport).instructions
            }
            connection.setInstructions(instructions)
        } catch {
            if case UpstreamError.connectTimeout = error {
                await audit.log(event: "upstream_connect_timeout", fields: ["timeoutSeconds": String(timeout.components.seconds)])
            }
            await connection.close()
            throw error
        }
        return connection
    }

    private func startDrainingStderr(audit: AuditLog) {
        // fd の所有権は読み取りスレッド（StderrDrainer）に移す。
        // 接続が閉じられたらスレッド側が自分で fd を閉じて終わる。
        StderrDrainer.start(fd: stderrRead, audit: audit) { [weak self] in
            guard let self else { return true }
            return self.state.withLock { $0.closed }
        }
    }

    public var isRunning: Bool {
        state.withLock { $0.running }
    }

    fileprivate func markFinished() {
        state.withLock { $0.running = false }
    }

    /// 冪等。disconnect → stdinを閉じる → キャンセルで teardown
    /// （SIGTERM → 5秒猶予 → SIGKILL）を起動し、子プロセスの終了を待つ。
    /// swift-subprocess が wait するためゾンビは残らない。
    public func close() async {
        let firstClose = state.withLock {
            if $0.closed { return false }
            $0.closed = true
            return true
        }
        guard firstClose else { return }

        await client.disconnect()
        // 終了処理中の fd close 失敗（既に閉じている等）は結果に影響しないため無視してよい。
        try? toUpstreamWrite.close()
        runTask.cancel()
        await runTask.value
        // 同上。終了処理中の close 失敗は結果に影響しない。
        try? fromUpstreamRead.close()
        // stderrRead は読み取りスレッドが所有し、終了時に閉じる。
    }
}

/// runTask 完了を接続へ伝えるための弱参照ホルダ。
/// run が接続オブジェクトの設定前に完了しても取りこぼさないよう、
/// 終了状態自体を保持し、接続時に伝える。
private final class RunState: Sendable {
    private struct State {
        weak var connection: UpstreamConnection?
        var finished = false
    }

    private let state = Mutex(State())

    func attach(_ connection: UpstreamConnection) {
        let alreadyFinished = state.withLock {
            $0.connection = connection
            return $0.finished
        }
        if alreadyFinished {
            connection.markFinished()
        }
    }

    func markFinished() {
        let connection = state.withLock {
            $0.finished = true
            return $0.connection
        }
        connection?.markFinished()
    }
}

public enum UpstreamError: Error, CustomStringConvertible {
    case connectTimeout(Duration)

    public var description: String {
        switch self {
        case .connectTimeout(let timeout):
            return "上流への接続がタイムアウトしました（\(timeout.components.seconds)秒）"
        }
    }
}
