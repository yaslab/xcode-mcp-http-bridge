import ArgumentParser
import BridgeCore
import Foundation
import HTTPTypes
import Hummingbird
import MCP
import ServiceLifecycle
import Synchronization

// xcode-mcp-http-bridge
//
// Xcode MCP（stdio の xcrun mcpbridge）を Streamable HTTP で公開するブリッジ。
// 設定ファイルが無い場合は既定値（127.0.0.1:8765、上流は xcrun mcpbridge）で起動する。

@main
struct XcodeMCPHTTPBridge: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: BridgeInfo.name, abstract: "Xcode MCP（xcrun mcpbridge）をStreamable HTTPで公開するブリッジ。")

    @Option(name: .long, help: "設定ファイル（JSON）のパス。省略時は既定値で起動する。")
    var config: String?

    @Option(name: .long, help: "待ち受けポート。設定ファイルの値を上書きする。")
    var port: Int?

    @Option(name: .long, help: "待ち受けホスト。設定ファイルの値を上書きする。既定は 127.0.0.1。0.0.0.0 にすると認証なしで LAN に開く。")
    var listenHost: String?

    func run() async throws {
        var bridgeConfig = BridgeConfig()
        if let config {
            do {
                bridgeConfig = try BridgeConfig.load(from: URL(fileURLWithPath: config))
            } catch {
                FileHandle.standardError.write(Data("設定ファイルを読めません: \(error)\n".utf8))
                throw ExitCode(2)
            }
        }
        if let port {
            bridgeConfig.port = port
        }
        if let listenHost {
            bridgeConfig.listenHost = listenHost
        }
        do {
            try bridgeConfig.validate()
        } catch {
            FileHandle.standardError.write(Data("設定エラー: \(error)\n".utf8))
            throw ExitCode(2)
        }
        try await runBridge(config: bridgeConfig)
    }
}

func runBridge(config: BridgeConfig) async throws {
    let audit = AuditLog(path: config.auditLogPath)
    let bridgeRouter = BridgeRouter(config: config, audit: audit)
    await bridgeRouter.start()

    let router = Router()

    @Sendable
    func handleMCP(request: Request) async throws -> Response {
        let body = try await request.body.collect(upTo: 4 << 20)
        var headerFields: [(name: String, value: String)] = request.headers.map {
            (name: $0.name.canonicalName, value: $0.value)
        }
        // HTTPTypes は Host を authority へ移すため、Host ヘッダーとして戻す
        // （戻さないと Host 検証が素通りする）。
        if let authority = request.head.authority,
            !headerFields.contains(where: { $0.name.lowercased() == "host" })
        {
            headerFields.append((name: "Host", value: authority))
        }
        let mcpRequest = MCP.HTTPRequest(method: request.method.rawValue, headerFields: headerFields, body: Data(body.readableBytesView), path: request.uri.path)
        let mcpResponse = await bridgeRouter.handle(mcpRequest)

        var headers = HTTPFields()
        for (name, value) in mcpResponse.headers {
            if let fieldName = HTTPField.Name(name) {
                headers[fieldName] = value
            }
        }
        let status = HTTPResponse.Status(code: mcpResponse.statusCode)
        switch mcpResponse.body {
        case .empty:
            return Response(status: status, headers: headers)
        case .data(let data):
            return Response(
                status: status, headers: headers, body: .init(byteBuffer: ByteBuffer(data: data))
            )
        case .stream(let events):
            let buffers = events.map { ByteBuffer(data: $0) }
            return Response(status: status, headers: headers, body: .init(asyncSequence: buffers))
        }
    }

    router.post("/mcp") { request, _ in try await handleMCP(request: request) }
    router.get("/mcp") { request, _ in try await handleMCP(request: request) }
    router.delete("/mcp") { request, _ in try await handleMCP(request: request) }
    router.get("/health") { _, _ in "ok" }

    let app = Application(router: router, configuration: .init(address: .hostname(config.listenHost, port: config.port)))
    if !config.isLoopbackListenHost {
        var warning =
            "警告: listenHost \(config.listenHost) はループバック以外です。"
            + "認証はないため、LAN 内の他端末からも Xcode ツールを実行できます。"
        if config.allowedTools == nil {
            warning += " allowedTools が未指定のため全ツールが許可されています。"
        }
        FileHandle.standardError.write(Data((warning + "\n").utf8))
        await audit.log(event: "non_loopback_listen_warning", fields: ["listenHost": config.listenHost, "port": String(config.port), "message": warning])
    }
    await audit.log(event: "bridge_started", fields: ["listenHost": config.listenHost, "port": String(config.port)])
    // GETの通知用SSEはセッションを閉じるまで終わらないため、runService の
    // graceful shutdown だけでは互いに待ち合って終了しない。shutdown 開始時に
    // セッションを閉じ、SSEを終わらせる。最大時間も付けて打ち切れるようにする。
    let service = BridgeService(app: app, router: bridgeRouter)
    var groupConfiguration = ServiceGroupConfiguration(services: [service], gracefulShutdownSignals: [.sigterm, .sigint], logger: app.logger)
    groupConfiguration.maximumGracefulShutdownDuration = .seconds(15)
    let group = ServiceGroup(configuration: groupConfiguration)
    do {
        try await group.run()
    } catch {
        await shutdownAndFlush(bridgeRouter, audit: audit)
        throw error
    }
    await shutdownAndFlush(bridgeRouter, audit: audit)
}

/// セッションを閉じ、溜まった監査ログを書き終えてから戻る。
func shutdownAndFlush(_ router: BridgeRouter, audit: AuditLog) async {
    await router.shutdown()
    // 時間内に書き終えられないのは出力先が詰まっている場合で、通知先の
    // 標準エラーも詰まっている可能性がある。終了を優先し、結果は使わない。
    _ = await audit.flush(timeout: .seconds(2))
}

/// graceful shutdown の開始時にセッションを閉じるためのラッパー。
struct BridgeService<App: ApplicationProtocol>: Service {
    let app: App
    let router: BridgeRouter

    func run() async throws {
        // セッション終了（上流の後始末・監査ログ）まで待ってから戻る。
        let shutdownTask = ShutdownTaskBox()
        try await withGracefulShutdownHandler {
            try await app.run()
        } onGracefulShutdown: {
            shutdownTask.set(Task { await router.shutdown() })
        }
        await shutdownTask.get()?.value
    }
}

/// graceful shutdown で開始した後始末タスクの受け渡し。
final class ShutdownTaskBox: Sendable {
    private let task = Mutex<Task<Void, Never>?>(nil)

    func set(_ task: Task<Void, Never>) { self.task.withLock { $0 = task } }
    func get() -> Task<Void, Never>? { task.withLock { $0 } }
}
