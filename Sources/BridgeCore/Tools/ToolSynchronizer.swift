import Foundation
import MCP

/// 登録済みツールと上流ツール一覧の差分。副作用のない純粋な計算として分離する。
struct ToolChanges: Equatable {
    /// 登録解除するツール名（名前順）。
    let removedNames: [String]
    /// 追加・置換するツール（上流の並び順）。
    let upsertedTools: [Tool]
    /// フィルタ通過後のツール数（監査ログ用）。
    let allowedCount: Int
    /// フィルタで除外されたツール数（監査ログ用）。
    let filteredOutCount: Int

    /// 上流一覧へ許可フィルタを適用し、登録済みとの差分を求める。
    /// 許可されていないツールは登録対象にならないため、登録済みなら削除になる。
    static func compute(current: [String: Tool], upstreamTools: [Tool], filter: ToolFilter) -> ToolChanges {
        let allowed = upstreamTools.filter { filter.isAllowed($0.name) }
        let currentNames = Set(allowed.map(\.name))
        let removedNames = current.keys.filter { !currentNames.contains($0) }.sorted()
        // 同名ツールが重複しても従来どおり順に比較できるよう、登録済みを
        // 更新しながら判定する。
        var simulated = current
        var upsertedTools: [Tool] = []
        for tool in allowed where simulated[tool.name] != tool {
            simulated[tool.name] = tool
            upsertedTools.append(tool)
        }
        return ToolChanges(
            removedNames: removedNames,
            upsertedTools: upsertedTools,
            allowedCount: allowed.count,
            filteredOutCount: upstreamTools.count - allowed.count)
    }
}

/// ツール同期の失敗。初期化時はセッション開始失敗として扱う。
enum ToolSyncError: Error, CustomStringConvertible {
    case timeout
    case repeatedCursor(String)
    case tooManyPages(limit: Int)

    var description: String {
        switch self {
        case .timeout:
            return "tools/list がタイムアウトしました"
        case .repeatedCursor(let cursor):
            return "tools/list の cursor が繰り返されました: \(cursor)"
        case .tooManyPages(let limit):
            return "tools/list のページ数が上限（\(limit)）を超えました"
        }
    }
}

/// 上流の tools/list をHTTP側サーバーのツール登録へ同期する。
///
/// ページネーション、許可フィルタ、差分適用（登録・解除）、同時同期の抑制と
/// 待機者への結果通知を担う。登録ハンドラーは `ToolInvoker` だけを強参照し、
/// 上流の変更通知ハンドラーは本オブジェクトを弱参照する（循環参照回避）。
actor ToolSynchronizer {
    private let server: Server
    private let upstream: UpstreamConnection
    private let invoker: ToolInvoker
    private let toolFilter: ToolFilter
    private let audit: AuditLog
    /// tools/list 同期全体の上限時間。初回は初期化全体の残り時間で短縮される。
    private let toolSyncTimeout: Duration
    private var registrations: [String: Server.ToolRegistration] = [:]
    private var registeredTools: [String: Tool] = [:]
    /// 同期の同時実行抑制・再実行・待機者通知と絶対deadlineの管理。
    private let coordinator = ToolSyncCoordinator()
    /// 実行を開始した最新の同期世代。deadline超過で置き換わった
    /// 旧世代の処理が後から登録を書き換えないよう照合する。
    private var latestSyncGeneration = 0

    init(server: Server, upstream: UpstreamConnection, invoker: ToolInvoker, toolFilter: ToolFilter, audit: AuditLog, toolSyncTimeout: Duration) {
        self.server = server
        self.upstream = upstream
        self.invoker = invoker
        self.toolFilter = toolFilter
        self.audit = audit
        self.toolSyncTimeout = toolSyncTimeout
    }

    /// 上流の tools/list を全ページ取得し、HTTP側の登録を同期する。
    /// 追加・置換はSDKが list_changed 通知を送る。消えたツールは登録解除する。
    ///
    /// 実行中に届いた再同期要求は再実行としてまとめられ、再実行を
    /// 含めた全体が世代開始時の絶対deadline内に収まる（list_changed が
    /// 連続しても初期化の制限時間を超えない）。失敗は待機者にも伝える
    /// （初回同期が失敗したのにツール空のセッションが始まるのを防ぐ）。
    func sync(timeout: Duration? = nil) async throws {
        let timeout = timeout ?? toolSyncTimeout
        try await coordinator.sync(timeout: timeout) { [self] remaining, generation in
            try await self.syncOnce(timeout: remaining, generation: generation)
        }
    }

    /// 待機者を解放し、以後の同期を拒否する。セッション終了時に呼ぶ。
    func shutdown() async {
        await coordinator.shutdown()
    }

    /// tools/list の最大ページ数。cursor が進まない上流で無限に回るのを防ぐ。
    static let maxToolListPages = 100

    private func syncOnce(timeout: Duration, generation: Int) async throws {
        latestSyncGeneration = max(latestSyncGeneration, generation)
        var tools: [Tool] = []
        var cursor: String? = nil
        var seenCursors: Set<String> = []
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        for _ in 0..<Self.maxToolListPages {
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { throw ToolSyncError.timeout }
            // ページごとに残り時間を上限として渡す。SDKがタイムアウト時に
            // 待機中リクエストをキャンセルする（tools/call には付けない）。
            let page: ListTools.Result
            do {
                page = try await upstream.client.send(ListTools.request(.init(cursor: cursor))).value(timeout: remaining)
            } catch is RequestTimeoutError {
                throw ToolSyncError.timeout
            }
            tools.append(contentsOf: page.tools)
            guard let nextCursor = page.nextCursor else {
                cursor = nil
                break
            }
            guard seenCursors.insert(nextCursor).inserted else {
                throw ToolSyncError.repeatedCursor(nextCursor)
            }
            cursor = nextCursor
        }
        if cursor != nil {
            throw ToolSyncError.tooManyPages(limit: Self.maxToolListPages)
        }

        try checkCurrentGeneration(generation)

        // 許可されていないツールは登録しない（tools/list に出さない）。
        // list_changed での再同期でも同じ判定を適用する。
        let changes = ToolChanges.compute(current: registeredTools, upstreamTools: tools, filter: toolFilter)
        for name in changes.removedNames {
            if let registration = registrations[name] {
                await registration.remove()
                registrations.removeValue(forKey: name)
            }
            registeredTools.removeValue(forKey: name)
            try checkCurrentGeneration(generation)
        }

        for tool in changes.upsertedTools {
            let invoker = self.invoker
            let toolName = tool.name
            let registration = await server.addTool(tool) { arguments, context in
                try await invoker.invoke(toolName: toolName, arguments: arguments, context: context)
            }
            // await の間に新世代へ置き換わっていたら、この登録は
            // 取り消して新世代の差分計算に委ねる。
            guard generation == latestSyncGeneration else {
                await registration.remove()
                throw CancellationError()
            }
            registeredTools[toolName] = tool
            registrations[toolName] = registration
        }
        try checkCurrentGeneration(generation)
        await audit.log(event: "tools_synced", fields: ["count": String(changes.allowedCount), "filteredOut": String(changes.filteredOutCount)])
    }

    private func checkCurrentGeneration(_ generation: Int) throws {
        guard generation == latestSyncGeneration else { throw CancellationError() }
    }

    func observeToolListChanges() async {
        await upstream.client.addNotificationHandler(for: ToolListChangedNotification.self) {
            [weak self] _ in
            guard let self else { return }
            do {
                try await self.sync()
            } catch is CancellationError {
                // セッション終了に伴う打ち切りは失敗として記録しない。
            } catch {
                await self.audit.log(
                    event: "tools_sync_failed", fields: ["error": String(describing: error)])
            }
        }
    }
}
