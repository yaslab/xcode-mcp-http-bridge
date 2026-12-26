import Foundation
import MCP
import Subprocess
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
public final class UpstreamConnection: @unchecked Sendable {
    public let client: Client
    private let runTask: Task<Void, Never>
    private let toUpstreamWrite: FileDescriptor
    private let fromUpstreamRead: FileDescriptor
    private let stderrRead: FileDescriptor
    private let lock = NSLock()
    private var closed = false
    private var running = true

    private init(
        client: Client,
        runTask: Task<Void, Never>,
        toUpstreamWrite: FileDescriptor,
        fromUpstreamRead: FileDescriptor,
        stderrRead: FileDescriptor
    ) {
        self.client = client
        self.runTask = runTask
        self.toUpstreamWrite = toUpstreamWrite
        self.fromUpstreamRead = fromUpstreamRead
        self.stderrRead = stderrRead
    }

    /// 環境変数で素通しするキー（対象Xcodeの指定・安定セッションID）。
    static let passthroughEnvironmentKeys = ["MCP_XCODE_PID", "MCP_XCODE_SESSION_ID"]

    public static func connect(config: BridgeConfig, audit: AuditLog) async throws -> UpstreamConnection {
        let command = config.upstreamCommand

        // 子プロセスの stdin/stdout/stderr と親側を結ぶパイプ。
        // 子側の端は swift-subprocess に渡し、起動後に閉じさせる。
        // 親側の端は StdioTransport と stderr 読み捨てに使う。
        let toUpstream = try FileDescriptor.pipe()
        let fromUpstream = try FileDescriptor.pipe()
        let stderrPipe = try FileDescriptor.pipe()

        var platformOptions = PlatformOptions()
        // キャンセル時に SIGTERM → 5秒猶予 → SIGKILL の順で終わらせる。
        platformOptions.teardownSequence = [
            .gracefulShutDown(allowedDurationToNextStep: .seconds(5))
        ]
        // 親プロセスの環境変数を引き継ぐため、passthroughEnvironmentKeys は
        // そのまま上流へ渡る。設定側の upstreamEnvironment が優先される。
        let overrides = Dictionary(
            uniqueKeysWithValues: config.upstreamEnvironment.map {
                (Environment.Key(stringLiteral: $0.key), Optional($0.value))
            }
        )
        let configuration = Configuration(
            executable: .path(FilePath(command[0])),
            arguments: Arguments(Array(command.dropFirst())),
            environment: Environment.inherit.updating(overrides),
            platformOptions: platformOptions
        )

        // mcpbridge相手に server/discover プローブを送らないよう handshake 固定にする。
        let client = Client(
            name: "xcode-mcp-http-bridge",
            version: "0.1.0",
            configuration: Client.Configuration(protocolMode: .handshake)
        )
        let transport = StdioTransport(
            input: fromUpstream.readEnd,
            output: toUpstream.writeEnd
        )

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
                    await audit.log(
                        event: "upstream_spawn_failed",
                        fields: ["error": String(describing: error)]
                    )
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
        state.connection = connection
        connection.startDrainingStderr(audit: audit)

        do {
            // 上流が応答しないまま initialize が無期限に待つのを防ぐ。
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { _ = try await client.connect(transport: transport) }
                group.addTask {
                    try await Task.sleep(for: .seconds(60))
                    throw UpstreamError.connectTimeout
                }
                try await group.next()
                group.cancelAll()
            }
        } catch {
            await connection.close()
            throw error
        }
        return connection
    }

    private func startDrainingStderr(audit: AuditLog) {
        // FileHandle.bytes はLinuxに無いため readabilityHandler で読む。
        // 行単位に区切って監査ログへ流し、パイプ詰まりで子を止めない。
        let handle = FileHandle(fileDescriptor: stderrRead.rawValue, closeOnDealloc: false)
        let buffer = StderrBuffer()
        handle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                // stderr の EOF は子プロセス終了の合図。run の body は
                // キャンセルまで待つため、ここで終了を記録する。
                self.markFinished()
                if let line = buffer.flush() {
                    Task { await audit.log(event: "upstream_stderr", fields: ["line": line]) }
                }
                return
            }
            for line in buffer.append(data) {
                Task { await audit.log(event: "upstream_stderr", fields: ["line": line]) }
            }
        }
    }

    public var isRunning: Bool {
        lock.withLock { running }
    }

    fileprivate func markFinished() {
        lock.withLock { running = false }
    }

    /// 冪等。disconnect → stdinを閉じる → キャンセルで teardown
    /// （SIGTERM → 5秒猶予 → SIGKILL）を起動し、子プロセスの終了を待つ。
    /// swift-subprocess が wait するためゾンビは残らない。
    public func close() async {
        let firstClose = lock.withLock {
            if closed { return false }
            closed = true
            return true
        }
        guard firstClose else { return }

        await client.disconnect()
        try? toUpstreamWrite.close()
        runTask.cancel()
        await runTask.value
        try? fromUpstreamRead.close()
        try? stderrRead.close()
    }
}

/// runTask 完了を接続へ伝えるための弱参照ホルダ。
private final class RunState: @unchecked Sendable {
    weak var connection: UpstreamConnection?
    func markFinished() { connection?.markFinished() }
}

public enum UpstreamError: Error, CustomStringConvertible {
    case connectTimeout

    public var description: String {
        switch self {
        case .connectTimeout:
            return "上流への接続がタイムアウトしました（60秒）"
        }
    }
}

/// stderr の行バッファ。readabilityHandler は任意のキューから呼ばれるためロックで守る。
private final class StderrBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) -> [String] {
        lock.withLock {
            data.append(chunk)
            var lines: [String] = []
            while let index = data.firstIndex(of: 0x0A) {
                let line = data[..<index]
                if !line.isEmpty {
                    lines.append(String(decoding: line, as: UTF8.self))
                }
                data.removeSubrange(...index)
            }
            return lines
        }
    }

    func flush() -> String? {
        lock.withLock {
            guard !data.isEmpty else { return nil }
            defer { data.removeAll() }
            return String(decoding: data, as: UTF8.self)
        }
    }
}
