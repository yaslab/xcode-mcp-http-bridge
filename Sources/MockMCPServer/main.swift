import Foundation
import MCP

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

// テスト用モックstdio MCPサーバー。
// - echo_path: 引数 path をそのままテキストと structuredContent で返す
// - add_dynamic_tool: 新しいツールを登録し list_changed を発生させる

let server = Server(
    name: "mock-mcp-server", version: "0.1.0",
    instructions: "Mock instructions for bridge tests."
)

await server.addTool(
    Tool(
        name: "echo_path",
        description: "Returns the given path",
        inputSchema: ["type": "object", "properties": ["path": ["type": "string", "description": "Path to echo"]], "required": ["path"]],
        outputSchema: ["type": "object", "properties": ["path": ["type": "string"]]]
    )
) { arguments, _ in
    let path = arguments["path"]?.stringValue ?? ""
    return CallTool.Result(content: [.text("path is \(path)")], structuredContent: .object(["path": .string(path)]))
}

await server.addTool(Tool(name: "add_dynamic_tool", description: "Registers a new tool at runtime", inputSchema: ["type": "object", "properties": [:]])) { _, _ in
    await server.addTool(Tool(name: "dynamic_tool", description: "Added at runtime", inputSchema: ["type": "object", "properties": [:]])) { _, _ in
        .text("dynamic")
    }
    return .text("added")
}

await server.addTool(Tool(name: "die", description: "Exits the mock server process", inputSchema: ["type": "object", "properties": [:]])) { _, _ in
    // 上流が突然落ちた場合のブリッジの挙動をテストするため、即座に終了する。
    exit(0)
}

await server.addTool(Tool(name: "close_stderr", description: "Closes stderr but keeps running", inputSchema: ["type": "object", "properties": [:]])) { _, _ in
    // stderr の EOF をプロセス終了と誤認しないことのテスト用。
    close(STDERR_FILENO)
    return .text("stderr closed")
}

await server.addTool(Tool(name: "progress_tool", description: "Reports progress then returns", inputSchema: ["type": "object", "properties": [:]])) { _, context in
    try await context.reportProgress(0.5, total: 1.0, message: "halfway /mock/path")
    try await context.reportProgress(1.0, total: 1.0, message: "done")
    return .text("progress done")
}

await server.addTool(
    Tool(name: "slow_tool", description: "Sleeps for the given seconds", inputSchema: ["type": "object", "properties": ["seconds": ["type": "number"]]])
) { arguments, _ in
    let seconds =
        arguments["seconds"]?.doubleValue
        ?? arguments["seconds"]?.intValue.map(Double.init) ?? 1
    try await Task.sleep(for: .seconds(seconds))
    return .text("slow done")
}

await server.addTool(
    Tool(name: "spam_stderr", description: "Writes many lines to stderr", inputSchema: ["type": "object", "properties": ["lines": ["type": "number"]]])
) { arguments, _ in
    let lines = arguments["lines"]?.intValue ?? 1000
    var text = ""
    for index in 0..<lines {
        text += "spam line \(index)\n"
    }
    FileHandle.standardError.write(Data(text.utf8))
    return .text("spammed \(lines) lines")
}

await server.addTool(
    Tool(name: "spam_stderr_no_newline", description: "Writes bytes without newline to stderr", inputSchema: ["type": "object", "properties": ["bytes": ["type": "number"]]])
) { arguments, _ in
    let bytes = arguments["bytes"]?.intValue ?? 100_000
    FileHandle.standardError.write(Data(repeating: 0x78, count: bytes))
    FileHandle.standardError.write(Data("\n".utf8))
    return .text("spammed \(bytes) bytes")
}

await server.addTool(
    Tool(name: "large_output", description: "Returns text of the given size", inputSchema: ["type": "object", "properties": ["bytes": ["type": "number"]]])
) { arguments, _ in
    // メッセージ長の上限超過で、プロセスが生きたまま接続だけが切れる場合のテスト用。
    .text(String(repeating: "x", count: arguments["bytes"]?.intValue ?? 1))
}

let environment = ProcessInfo.processInfo.environment
let logsOnExit = environment["MOCK_STDERR_ON_EXIT"] == "1"
if logsOnExit {
    // 終了処理に時間がかかる上流の再現。SIGTERM では落ちず、下の後始末まで進む。
    signal(SIGTERM, SIG_IGN)
}
if let pidFile = environment["MOCK_PID_FILE"] {
    do {
        try String(ProcessInfo.processInfo.processIdentifier).write(toFile: pidFile, atomically: true, encoding: .utf8)
    } catch {
        // テスト側が pid を確認できなくなるため、失敗を標準エラーに残す。
        FileHandle.standardError.write(Data("警告: pidファイルを書けません: \(pidFile): \(error)\n".utf8))
    }
}

if environment["MOCK_FAIL_LIST_TOOLS"] == "1"
    || environment["MOCK_REPEAT_CURSOR"] == "1"
    || environment["MOCK_HANG_LIST_TOOLS_ONCE_FILE"] != nil
    || environment["MOCK_DELAY_LIST_TOOLS_SECONDS"] != nil
{
    await server.setHandler(for: ListTools.self) { _, _ in
        if environment["MOCK_FAIL_LIST_TOOLS"] == "1" {
            throw MCPError.internalError("list failed")
        }
        if environment["MOCK_REPEAT_CURSOR"] == "1" {
            return ListTools.Result(tools: [], nextCursor: "same-cursor")
        }
        if let delay = environment["MOCK_DELAY_LIST_TOOLS_SECONDS"].flatMap(Double.init) {
            try await Task.sleep(for: .seconds(delay))
        }
        if let marker = environment["MOCK_HANG_LIST_TOOLS_ONCE_FILE"],
            !FileManager.default.fileExists(atPath: marker)
        {
            _ = FileManager.default.createFile(atPath: marker, contents: nil)
            // 初回だけ応答しない。ブリッジ側のタイムアウトで打ち切られる想定。
            try await Task.sleep(for: .seconds(3600))
        }
        return ListTools.Result(tools: [
            Tool(
                name: "echo_path", description: "Returns the given path",
                inputSchema: ["type": "object", "properties": ["path": ["type": "string"]], "required": ["path"]]
            )
        ])
    }
}

try await server.start(transport: StdioTransport())
do {
    try await server.waitUntilFinished()
} catch {
    FileHandle.standardError.write(Data("mock-mcp-server: \(error)\n".utf8))
    exit(1)
}
if logsOnExit {
    for index in 1...2 {
        try await Task.sleep(for: .milliseconds(700))
        FileHandle.standardError.write(Data("exit log \(index)\n".utf8))
    }
}
