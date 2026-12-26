# Xcode MCP HTTPブリッジ設計メモ

作成日: 2026-12-26
状態: 実装済み（2026-12-26）。モックstdioサーバー相手に統合テスト通過。
Xcode実機接続はGitHub Actions（xcode-27イメージ、Xcode 27.3）上のスモークテストで
確認済み（2026-12-26）: ヘッドレス有効化、initialize、tools/list（51ツール）、
`XcodeListWorkspaces`、`XcodeOpenWorkspace`（承認待ち→エージェント・フォルダ承認
`--for-24-hours`→リトライで承認通過。実行先解決の30秒タイムアウトが2回、3回目で
開けてidentifier取得）、`BuildProject` 成功（約2分半）、パスマッピングも実地で動作。
確認範囲はActions上のXcode 27.3であり、自分のMacでの動作は未確認。

## 目的

XcodeのMCP（`xcrun mcpbridge`、stdio方式）をHTTP（Streamable HTTP）で呼べるようにする。
Xcode MCPはヘッドレスモード（Xcode 27系 `xcrun mcp-server`）を前提とする。Xcodeのウィンドウは開かない。
当面はローカル利用のみ。dev container内のエージェントからも呼び出せるよう、待ち受けホストを設定可能にした（2026-12-26追記参照）。

## 方針

- Swiftで自作する
- 公式Swift SDK for MCP 1.0を使う
  - Xcode側: SDKの `Client` ＋ stdioトランスポートで `xcrun mcpbridge` に接続
    - `StdioTransport()` 引数なしは自プロセスのstdin/stdout用。子プロセス相手では `Process` で `xcrun mcpbridge` を起動し、そのパイプを `StdioTransport(input:output:)` に `FileDescriptor` で渡す（SDK READMEのクライアント例どおり）
    - mcpbridgeのstderrはstdoutパイプに混ぜず、別に読み捨て／ログへ流す（詰まると子プロセスが止まる）
    - `MCP_XCODE_PID`（対象Xcodeの指定）と `MCP_XCODE_SESSION_ID`（再接続時の安定したセッションID）は環境変数で素通しできるようにする
    - SDK 1.0の `Client` は既定で新仕様（2026-07-28）の `server/discover` を先に試し、旧仕様サーバーには `initialize` へフォールバックする。mcpbridge相手にこのプローブが無害かは未確認のため、実装時にhandshake固定の可否を確認する
  - HTTP側: SDKのHTTPサーバートランスポートでStreamable HTTPを受ける
    - トランスポートは2種ある。`StatelessHTTPServerTransport` は新仕様（2026-07-28）クライアント専用でセッションもSSEもない。既存エージェント（handshake世代）を受けるには `StatefulHTTPServerTransport` が要る
    - セッション管理はSDK任せにできない。`initialize` で `Server` ＋ `StatefulHTTPServerTransport` を作り、以降は `Mcp-Session-Id` で振り分け、`DELETE` とアイドルタイムアウトで閉じるルーターを自前で書く（公式のSwiftNIO製HTTPサンプルがこの形で、両世代を1エンドポイントで受ける）
  - SDKはソケットを開かないため、HTTPサーバー（Hummingbird想定）で受けたリクエストをSDKへ渡す配線を自前で書く。SSEストリーム応答（`HTTPResponse.body` の `.stream`）をそのまま流せることが配線側の要件になる
- JSON-RPC素通しではなく、プロトコルを解釈して再公開する
  - `tools/list` で取得したツール一覧をHTTP側サーバーへ動的に登録し、呼び出しを中継する
  - ツール一覧の変更通知（list_changed）も中継する

## 構成

```
クライアント（将来: dev container内のエージェント）
  │ Streamable HTTP
  ▼
ブリッジ常駐プロセス（Mac上、既定は127.0.0.1バインド）
  │ stdio（セッションごとに xcrun mcpbridge を1つ起動）
  ▼
Xcode
```

## 決定事項

- 認証なし（所有者決定。dev container到達時も認証は追加しない）
- バインドは既定で `127.0.0.1` のみ。dev containerから到達させる場合は設定 `listenHost` で広げる（`0.0.0.0` 等）。その場合は認証なしでLANに開くため、起動ログと監査ログに警告を出す
- 認証なしでもHost／Origin検証とContent-Type検証は入れる。`127.0.0.1` バインドだけでは、ブラウザで開いたWebページからlocalhostへPOSTされてXcodeツールを実行される経路（DNSリバインディング等）が残る。公式HTTPサンプルも「認証なし・127.0.0.1のみ」でありながらこの検証を入れている。SDKの `OriginValidator` は許可リスト完全一致でIPアドレスのHostをまとめて許可できないため、自前検証に置き換えた: Originがある場合はループバックのOriginのみ許可、Originがない非ブラウザクライアントはHostがループバック／`host.containers.internal`／`host.docker.internal`／IPアドレスリテラル／設定した待ち受けホスト名の場合に通し、それ以外のDNS名は弾く
- アイドルタイムアウトは処理中リクエストの有無と最終リクエスト時刻で判定する。GETの通知待ちSSE接続は処理中リクエストに数えず、接続維持だけではセッションを延命しない。上流死亡時も通知接続が残っていればセッションを終了する
- 同時セッションは設定 `maxSessions`（既定4）まで。セッションごとに上流を1つ起動し、上限到達時の新規 `initialize` は503で拒否する。同じワークスペースを複数セッションで同時操作すると競合しうるが、ブリッジでは防げず利用側の責任とする
- 要件: Swift 6.4以降、macOS 27（Package.swift の tools-version 6.4 / .macOS(.v27)）

## 未決定・将来検討

- サーバーからクライアントへの逆方向リクエスト（elicitation等）の扱い
- ツール定義と結果の素通し精度。mcpbridgeは `outputSchema` を宣言しながら `structuredContent` を省略するなど仕様から外れる応答を返すことが報告されている。`tools/list` で得た定義をSDKの `Tool` 型へ詰め替えて再登録すると、未知フィールドの欠落やスキーマと結果の不整合で厳格なクライアントが弾く可能性がある。`addTool` の再登録方式と、`setHandler` で `tools/list`／`tools/call` をそのまま中継する方式のどちらが素通しに近いか、実装時に比べる
- 長時間ツール（ビルド・テスト）のキャンセルの中継。進捗通知は中継実装済み（上流用トークンを発行して引き当てる）。HTTP側クライアントのキャンセルがmcpbridge側の実行停止まで届くかは、実Xcode相手では未確認
- ~~Xcode 27系のヘッドレスモード（`xcrun mcp-server enable`）の利用可否~~: Actions上のXcode 27.3で利用できることを確認済み（2026-12-26）。未署名ブリッジでは承認は `--for-24-hours` のみ通った。署名のみ（公証なし）で `--always` が通るかは未確認
- Podman Desktop実機でコンテナから到達できるか、launchd常駐時の終了挙動は未確認

## 障害時の振る舞い

- Xcodeが閉じている／プロジェクト未オープン: mcpbridgeの応答をそのまま返し、ブリッジは落とさない
- mcpbridgeが終了したら: セッションを切断し、次回接続で再起動する
- 長時間ツール（ビルド・テスト）: HTTP側タイムアウトを長めに取り、SSEで進捗通知を流す

## 進め方

1. 最小構成（単一セッション、認証なし、ツール中継、監査ログ）を実装
2. ~~MacローカルからHTTPクライアントで `XcodeListWindows` とビルドが通ることを確認~~: Actions上のXcode 27.3で、ワークスペースを開いて `BuildProject` まで通ることを確認済み（2026-12-26）。自分のMacでの確認は残る
3. dev containerからの到達方法と同時セッションの扱い（いずれも実装済み）

## 裏取り（2026-12-26）

- [Swift.org: The Official Swift SDK for MCP Reaches 1.0](https://www.swift.org/blog/swift-sdk-for-mcp-reaches-1.0/) — Swift 6.2.3以降・macOS 15以降、HTTPトランスポートはソケットを開かず自前HTTPサーバーと配線すること、`StatelessHTTPServerTransport` は2026-07-28クライアント用であること、`addTool` の動的登録で `list_changed` が送られること
- [公式HTTPサンプル（Examples/http-server）](https://github.com/modelcontextprotocol/swift-sdk/blob/main/Examples/http-server/main.swift) — handshake世代はセッションごとに `Server` ＋ `StatefulHTTPServerTransport` を作るルーターが要ること、認証なし・127.0.0.1のみでも `OriginValidator.localhost` 等の検証を入れること、アイドルセッションの回収が自前であること

## 追記（2026-12-26）

- ブリッジはコード署名する（yaslab決定）。コマンドラインツールはDeveloper ID Application証明書で `codesign --force --options runtime --timestamp --sign "Developer ID Application: ..."` と署名する。ヘッドレスモードの恒常許可（--always）は署名済みエージェントが条件のため。公証（notarytool）は配布時のみ必要で、ローカル利用では不要な見込み（未確認）。
- ワークスペースのパス問題: dev container側はMac側の絶対パスを知らない。解決法の候補:
  1. コンテナにホストと同じ絶対パスでマウントする（パスが一致し、変換不要）
  2. ブリッジ設定にパスマッピング（コンテナ側プレフィックス→Mac側プレフィックス）を持ち、ツール引数のパスを書き換える
  3. ブリッジ設定にワークスペースを名前→Mac側パスで登録し、クライアントは名前で開く（開ける範囲も限定できる）
  4. ブリッジ設定で対象ワークスペースを固定し、起動時に開いておく
- ワークスペースのパス解決は方式2（ブリッジ側パスマッピング）で始める（2026-12-26 yaslab決定）。

- ツール許可リスト（2026-12-26実装）: 設定 `allowedTools`（省略時は全許可、空配列は全拒否）と `deniedTools`（denied優先）。パターンは完全一致と末尾 `*` の前方一致。許可されていないツールは `tools/list` に出さず、`tools/call` はエラーで弾いて監査ログ（`tool_denied`）に記録する。list_changed再同期でも同じ判定を適用する。認証なしでLANに開く場合は読み取り系だけ許可する運用を想定する。
- dev container到達（2026-12-26 yaslab決定）: Podman Desktop想定。コンテナからは `host.containers.internal` でMacに届くが、既定の `127.0.0.1` 待ち受けでは届かないため、設定 `listenHost`（既定 `127.0.0.1`、旧キー `host` も読める）で `0.0.0.0` 等に広げられるようにした。認証は追加しない決定のため、LAN内の他端末からも到達できる。非ループバック起動時は起動ログと監査ログに警告を出す。macOSファイアウォールが受信許可を確認する場合がある。Podman Desktop実機での到達は未確認。
