import BridgeCore
import Foundation
import HTTPTypes
import Hummingbird
import MCP

// xcode-mcp-http-bridge
//
// 使い方:
//   xcode-mcp-http-bridge [--config <path>] [--port <port>]
//
// 設定ファイルが無い場合は既定値（127.0.0.1:8765、上流は xcrun mcpbridge）で起動する。

func parseArguments() -> (configPath: String?, portOverride: Int?) {
    var configPath: String?
    var portOverride: Int?
    var arguments = Array(CommandLine.arguments.dropFirst())
    while !arguments.isEmpty {
        let argument = arguments.removeFirst()
        switch argument {
        case "--config":
            configPath = arguments.isEmpty ? nil : arguments.removeFirst()
        case "--port":
            portOverride = arguments.isEmpty ? nil : Int(arguments.removeFirst())
        case "--help", "-h":
            print("usage: xcode-mcp-http-bridge [--config <path>] [--port <port>]")
            exit(0)
        default:
            FileHandle.standardError.write(Data("unknown argument: \(argument)\n".utf8))
            exit(2)
        }
    }
    return (configPath, portOverride)
}

let (configPath, portOverride) = parseArguments()
var config = BridgeConfig()
if let configPath {
    do {
        config = try BridgeConfig.load(from: URL(fileURLWithPath: configPath))
    } catch {
        FileHandle.standardError.write(Data("設定ファイルを読めません: \(error)\n".utf8))
        exit(2)
    }
}
if let portOverride {
    config.port = portOverride
}
do {
    try config.validate()
} catch {
    FileHandle.standardError.write(Data("設定エラー: \(error)\n".utf8))
    exit(2)
}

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
    // （戻さないと OriginValidator の Host 検証が素通りする）。
    if let authority = request.head.authority,
        !headerFields.contains(where: { $0.name.lowercased() == "host" })
    {
        headerFields.append((name: "Host", value: authority))
    }
    let mcpRequest = MCP.HTTPRequest(
        method: request.method.rawValue,
        headerFields: headerFields,
        body: Data(body.readableBytesView),
        path: request.uri.path
    )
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
        return Response(status: status, headers: headers, body: .init(byteBuffer: ByteBuffer(data: data)))
    case .stream(let events):
        let buffers = events.map { ByteBuffer(data: $0) }
        return Response(status: status, headers: headers, body: .init(asyncSequence: buffers))
    }
}

router.post("/mcp") { request, _ in try await handleMCP(request: request) }
router.get("/mcp") { request, _ in try await handleMCP(request: request) }
router.delete("/mcp") { request, _ in try await handleMCP(request: request) }
router.get("/health") { _, _ in "ok" }

let app = Application(
    router: router,
    configuration: .init(address: .hostname(config.host, port: config.port))
)
await audit.log(
    event: "bridge_started",
    fields: ["host": config.host, "port": String(config.port)]
)
do {
    try await app.runService()
} catch {
    await bridgeRouter.shutdown()
    throw error
}
await bridgeRouter.shutdown()
