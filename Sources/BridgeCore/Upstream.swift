import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif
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
    private let lock = NSLock()
    private var closed = false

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

        // 親プロセスの環境変数を引き継ぐため、passthroughEnvironmentKeys は
        // そのまま上流へ渡る。設定側の upstreamEnvironment が優先される。
        var environment = ProcessInfo.processInfo.environment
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
        let handle = stderrPipe.fileHandleForReading
        let buffer = StderrBuffer()
        handle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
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

    public var isRunning: Bool { process.isRunning }

    /// 冪等。disconnect → stdinを閉じる → SIGTERM → 猶予後にSIGKILL、の順で
    /// 子プロセスを確実に終わらせ、ゾンビを残さない。
    public func close() async {
        let firstClose = lock.withLock {
            if closed { return false }
            closed = true
            return true
        }
        guard firstClose else { return }

        await client.disconnect()
        try? toUpstream.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            for _ in 0..<50 where process.isRunning {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        try? fromUpstream.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()
    }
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
