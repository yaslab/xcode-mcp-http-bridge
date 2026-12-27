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
        /// SDKの `Client` が上流とつながっているか。プロセスが生きていても、
        /// stdout の EOF・読み取りエラー・長すぎるメッセージで切れることがある。
        var connected = true
        var instructions: String?
        /// stderr の読み取りと監査ログへの転送。close() が完了を待つ。
        var stderrTask: Task<Void, Never>?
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

    /// 上流から受け取る1メッセージの上限。超えるとSDKが接続を閉じ、
    /// セッションは解放される（クライアントは再初期化できる）。
    static let maximumMessageLength = 16 << 20

    public static func connect(config: BridgeConfig, audit: AuditLog, timeout: Duration = .seconds(60)) async throws
        -> UpstreamConnection
    {
        let command = config.upstreamCommand

        // 子プロセスの stdin/stdout/stderr と親側を結ぶパイプ。
        // 子側の端は swift-subprocess に渡し、起動後に閉じさせる。
        // 親側の端は StdioTransport と stderr 読み捨てに使う。
        let pipes = try UpstreamPipes.make()
        let toUpstream = pipes.toUpstream
        let fromUpstream = pipes.fromUpstream
        let stderrPipe = pipes.stderr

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
        let transport = StdioTransport(input: fromUpstream.readEnd, output: toUpstream.writeEnd, maximumMessageLength: maximumMessageLength)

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
            connection.startWatchingDisconnect(audit: audit)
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
        // 終了処理中の出力も読めるよう、close() の開始ではなく子プロセスの
        // 終了を待ってから、スレッド側が自分で fd を閉じて終わる。
        let task = StderrDrainer.start(fd: stderrRead, audit: audit) { [weak self] in
            guard let self else { return true }
            return self.state.withLock { !$0.running }
        }
        state.withLock { $0.stderrTask = task }
    }

    /// クライアント接続の切断を監視する。プロセスが生きたまま接続だけが
    /// 切れると以後の呼び出しは必ず失敗するため、上流死と同じ扱いにする。
    /// close() の disconnect でも待機は終わるので、タスクは残らない。
    private func startWatchingDisconnect(audit: AuditLog) {
        let client = self.client
        Task { [weak self] in
            var reason = "connection closed"
            do {
                try await client.waitUntilDisconnected()
            } catch {
                reason = String(describing: error)
            }
            guard let self else { return }
            let unexpected = self.state.withLock { state in
                state.connected = false
                return !state.closed
            }
            if unexpected {
                await audit.log(event: "upstream_disconnected", fields: ["reason": reason])
            }
        }
    }

    /// 上流が使えるか。プロセスの生存とクライアント接続の両方を見る。
    public var isRunning: Bool {
        state.withLock { $0.running && $0.connected }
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
        // 終了直前の出力が監査ログのキューに入るまで待つ。読み取りには上限
        // 時間があり、記録は書き込みを待たないため、出力先が詰まっても止まらない。
        let stderrTask = state.withLock { $0.stderrTask }
        await stderrTask?.value
    }
}

/// 子プロセスとの間に張る3本のパイプ。
struct UpstreamPipes {
    typealias Pipe = (readEnd: FileDescriptor, writeEnd: FileDescriptor)

    let toUpstream: Pipe
    let fromUpstream: Pipe
    let stderr: Pipe

    /// 3本まとめて作る。途中で失敗したら、作成済みの分を閉じてから投げる
    /// （fd不足のときに再試行のたびに漏れて悪化するのを防ぐ）。
    /// 作成と解放はテストで失敗を注入できるよう差し替え可能にする。
    static func make(
        createPipe: () throws -> Pipe = { try FileDescriptor.pipe() },
        close: (FileDescriptor) -> Void = {
            // 未使用のパイプの後始末であり、close に失敗しても元のエラーを伝えれば足りるため無視してよい。
            try? $0.close()
        }
    ) throws -> UpstreamPipes {
        var created: [Pipe] = []
        do {
            for _ in 0..<3 {
                created.append(try createPipe())
            }
        } catch {
            for pipe in created {
                close(pipe.readEnd)
                close(pipe.writeEnd)
            }
            throw error
        }
        return UpstreamPipes(toUpstream: created[0], fromUpstream: created[1], stderr: created[2])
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
