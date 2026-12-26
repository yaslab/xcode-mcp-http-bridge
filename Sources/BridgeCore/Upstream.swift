import Foundation
import MCP
#if canImport(System)
    import System
#else
    import SystemPackage
#endif

/// 上流の stdio MCPサーバー（`xcrun mcpbridge`）への接続。
///
/// 子プロセスを起動し、パイプを `StdioTransport` に渡してSDKの `Client` で接続する。
/// stderrはstdoutパイプに混ぜず、読み捨てつつ監査ログへ流す（詰まると子が止まるため）。
public final class UpstreamConnection: @unchecked Sendable {
    public let client: Client
    private let process: Process
    private let toUpstream: Pipe
    private let fromUpstream: Pipe
    private let stderrPipe: Pipe
    private var stderrTask: Task<Void, Never>?

    private init(client: Client, process: Process, toUpstream: Pipe, fromUpstream: Pipe, stderrPipe: Pipe) {
        self.client = client
        self.process = process
        self.toUpstream = toUpstream
        self.fromUpstream = fromUpstream
        self.stderrPipe = stderrPipe
    }

    /// 環境変数で素通しするキー（対象Xcodeの指定・安定セッションID）。
    static let passthroughEnvironmentKeys = ["MCP_XCODE_PID", "MCP_XCODE_SESSION_ID"]

    public static func connect(config: BridgeConfig, audit: AuditLog) async throws -> UpstreamConnection {
        let command = config.upstreamCommand
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())

        var environment = ProcessInfo.processInfo.environment
        for key in passthroughEnvironmentKeys {
            // 親プロセスの値をそのまま引き継ぐ（environment に既に含まれる）。
            _ = key
        }
        for (key, value) in config.upstreamEnvironment {
            environment[key] = value
        }
        process.environment = environment

        let toUpstream = Pipe()
        let fromUpstream = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = toUpstream
        process.standardOutput = fromUpstream
        process.standardError = stderrPipe

        try process.run()

        // mcpbridge相手に server/discover プローブを送らないよう handshake 固定にする。
        let client = Client(
            name: "xcode-mcp-http-bridge",
            version: "0.1.0",
            configuration: Client.Configuration(protocolMode: .handshake)
        )
        let transport = StdioTransport(
            input: FileDescriptor(rawValue: fromUpstream.fileHandleForReading.fileDescriptor),
            output: FileDescriptor(rawValue: toUpstream.fileHandleForWriting.fileDescriptor)
        )

        let connection = UpstreamConnection(
            client: client, process: process,
            toUpstream: toUpstream, fromUpstream: fromUpstream, stderrPipe: stderrPipe
        )
        connection.startDrainingStderr(audit: audit)

        do {
            _ = try await client.connect(transport: transport)
        } catch {
            await connection.close()
            throw error
        }
        return connection
    }

    private func startDrainingStderr(audit: AuditLog) {
        let handle = stderrPipe.fileHandleForReading
        stderrTask = Task.detached {
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                if let text = String(data: data, encoding: .utf8) {
                    for line in text.split(separator: "\n") where !line.isEmpty {
                        await audit.log(event: "upstream_stderr", fields: ["line": String(line)])
                    }
                }
            }
        }
    }

    public var isRunning: Bool { process.isRunning }

    public func close() async {
        await client.disconnect()
        try? toUpstream.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
        }
        stderrTask?.cancel()
    }
}
