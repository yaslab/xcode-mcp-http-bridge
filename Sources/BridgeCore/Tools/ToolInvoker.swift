import Foundation
import MCP
import Synchronization

/// ツール実行1回分の処理と、進捗通知の中継を担う。
///
/// 引数のパスマッピング、監査ログ、ProgressTokenの発行・引き当て、
/// 実行中カウンタ、上流呼び出し、エラー・結果の変換をここに集約し、
/// `BridgeSession` はツール登録とセッション管理に集中できるようにする。
///
/// 循環参照を避けるため、登録ハンドラーはセッションではなく本オブジェクト
/// だけを強参照し、上流の通知ハンドラーは本オブジェクトを弱参照する
/// （本オブジェクト → 上流 → クライアント → 通知ハンドラー、と辿れるため）。
final class ToolInvoker: Sendable {
    private let upstream: UpstreamConnection
    private let mapper: PathMapper
    private let audit: AuditLog
    /// 進捗通知の引き当て。上流用トークン → 下流の HandlerContext。
    private let progressContexts = Mutex<[ProgressToken: Server.HandlerContext]>([:])
    /// 実行中ツール数。ルーターの回収判定を await なしで行うためMutexで守る。
    private let runningToolCount = Mutex(0)
    /// 監査ログ用のセッションID（initialize 後にルーターが設定する）。
    private let sessionIDValue = Mutex<String?>(nil)
    /// ツール完了時に lastUsed を更新するためのコールバック（ルーターが設定）。
    private let onToolFinished = Mutex<(@Sendable () async -> Void)?>(nil)

    init(upstream: UpstreamConnection, mapper: PathMapper, audit: AuditLog) {
        self.upstream = upstream
        self.mapper = mapper
        self.audit = audit
    }

    /// 実行中のツールがあるか。切断後も上流で動き続けるビルドを
    /// アイドル回収で殺さないため、ルーターが同期的に参照する。
    var hasRunningToolCalls: Bool { runningToolCount.withLock { $0 } > 0 }

    var sessionID: String? { sessionIDValue.withLock { $0 } }

    func setSessionID(_ id: String) { sessionIDValue.withLock { $0 = id } }

    func setOnToolFinished(_ callback: @escaping @Sendable () async -> Void) {
        onToolFinished.withLock { $0 = callback }
    }

    /// ツールを1回実行し、結果を下流向けに変換して返す。
    func invoke(toolName: String, arguments: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result {
        let mappedArguments = arguments.mapValues { mapper.mapValueToHost($0) }
        // 実行時間は単調時計で測る。壁時計だとNTP補正などで負や跳ねがあり得る。
        // 監査ログの日時（ts）は壁時計のまま変えない。
        let clock = ContinuousClock()
        let started = clock.now
        func durationMs() -> String {
            String(Int(started.duration(to: clock.now) / .milliseconds(1)))
        }
        let callID = UUID().uuidString
        var auditFields: [String: String] = ["tool": toolName, "call": callID, "requestID": String(describing: context.requestID)]
        if let sessionID { auditFields["session"] = sessionID }
        await audit.log(event: "tool_call", fields: auditFields.merging(["arguments": Self.jsonString(mappedArguments)]) { $1 })
        // 進捗通知の中継。下流のトークンをそのまま使わず、呼び出しごとに
        // 上流用トークンを発行して引き当てる（衝突回避）。
        var upstreamToken: ProgressToken?
        if context.meta?.progressToken != nil {
            let token = ProgressToken.string("bridge-\(callID)")
            upstreamToken = token
            progressContexts.withLock { $0[token] = context }
        }
        runningToolCount.withLock { $0 += 1 }
        // 成功・キャンセル・エラー共通の終了処理。順序は従来どおり
        // カウンタ減算 → 進捗引き当て解除 → 完了通知。
        func finish() async {
            runningToolCount.withLock { $0 = max(0, $0 - 1) }
            if let upstreamToken { progressContexts.withLock { _ = $0.removeValue(forKey: upstreamToken) } }
            await onToolFinished.withLock { $0 }?()
        }
        do {
            let result = try await upstream.client.callTool(
                name: toolName, arguments: mappedArguments,
                meta: upstreamToken.map { Metadata(progressToken: $0) }
            )
            await finish()
            await audit.log(
                event: "tool_result",
                fields: auditFields.merging(["isError": String(result.isError), "durationMs": durationMs()]) { $1 }
            )
            return mapper.mapResultToContainer(result, toolName: toolName)
        } catch is CancellationError {
            await finish()
            await audit.log(event: "tool_cancelled", fields: auditFields.merging(["durationMs": durationMs()]) { $1 })
            throw CancellationError()
        } catch {
            await finish()
            await audit.log(
                event: "tool_error",
                fields: auditFields.merging(["error": String(describing: error), "durationMs": durationMs()]) { $1 }
            )
            throw mapper.mapErrorToContainer(error)
        }
    }

    /// 上流の進捗通知を、発行したトークンで引き当てて下流へ送る。
    func observeProgress() async {
        await upstream.client.addNotificationHandler(for: ProgressNotification.self) {
            [weak self] message in
            guard let self else { return }
            await self.forwardProgress(message.params)
        }
    }

    private func forwardProgress(_ params: ProgressNotification.Parameters) async {
        guard let context = progressContexts.withLock({ $0[params.progressToken] }) else { return }
        let message = params.message.map { mapper.mapTextToContainer($0) }
        do {
            try await context.reportProgress(params.progress, total: params.total, message: message)
        } catch {
            // 下流が切断していると進捗は届かない。ツール実行自体は止めず、
            // 届かなかった事実だけ監査ログに残す。
            var fields = ["error": String(describing: error)]
            if let sessionID { fields["session"] = sessionID }
            await audit.log(event: "progress_forward_failed", fields: fields)
        }
    }

    private static func jsonString(_ arguments: [String: Value]) -> String {
        // 非有限の数値など JSON 化できない値が混ざる場合がある。
        // 空オブジェクトでごまかさず、失敗した事実を監査ログに残す。
        do {
            let data = try JSONEncoder().encode(arguments)
            guard let string = String(data: data, encoding: .utf8) else {
                return "<arguments are not valid UTF-8 JSON>"
            }
            return string
        } catch {
            return "<arguments encode failed: \(error)>"
        }
    }
}
