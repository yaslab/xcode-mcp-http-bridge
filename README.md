# xcode-mcp-http-bridge

XcodeのMCP（`xcrun mcpbridge`、stdio方式）を、Streamable HTTPで呼べるようにするブリッジ。
Xcode MCPはヘッドレスモード（Xcode 27系 `xcrun mcp-server`）を前提とし、Xcodeのウィンドウは開かない。
dev container（Podman Desktop想定）内のエージェントからも呼び出せる（後述）。設計の詳細は [docs/design.md](docs/design.md) を参照。

## 構成

```
クライアント（dev container内のエージェント等）
  │ Streamable HTTP（既定は127.0.0.1、認証なし、Origin/Host・Content-Type検証あり）
  ▼
xcode-mcp-http-bridge（Mac上）
  │ stdio（セッションごとに xcrun mcpbridge を1つ起動）
  ▼
Xcode（ヘッドレスモード）
```

- 公式Swift SDK for MCP 1.0 を使用。HTTP側は `StatefulHTTPServerTransport` ＋セッション振り分けルーター、Xcode側はSDKの `Client` ＋ stdio。
- 上流の `tools/list` をHTTP側へ動的登録し、`tools/call` を中継する。`list_changed` 通知で再同期する。
- 同時セッションは設定 `maxSessions`（既定4）まで。セッションごとに上流を1つ起動し、`Mcp-Session-Id` で振り分ける。上限到達時の新規 `initialize` は 503 で拒否する。
- パスマッピング: 設定ファイルの対応表で、ツール引数中のコンテナ側パスをMac側パスへ書き換え、結果中のパスは逆変換する。
- ツール呼び出しは監査ログ（1行1JSON）に記録する。

## 要件

- Swift 6.2.3以降、macOS 15以降（SDK要件）。Linuxでもビルド・テストできる（Xcode実機接続はmacOSのみ）。

## 起動方法

```sh
swift build -c release
.build/release/xcode-mcp-http-bridge --config config.json
```

設定ファイルなしでも既定値（`127.0.0.1:8765`、上流は `/usr/bin/xcrun mcpbridge`）で起動する。
`--port <port>` でポートだけ上書きできる。引数パースは swift-argument-parser で、`--help` で使い方を表示する。

エンドポイントは `http://127.0.0.1:8765/mcp`。MCPクライアントには Streamable HTTP のURLとして登録する。

## 設定例

```json
{
  "listenHost": "127.0.0.1",
  "port": 8765,
  "upstreamCommand": ["/usr/bin/xcrun", "mcpbridge"],
  "upstreamEnvironment": {},
  "pathMappings": [
    { "from": "/workspaces/my-app", "to": "/Users/me/Developer/my-app" }
  ],
  "auditLogPath": "/Users/me/Library/Logs/xcode-mcp-http-bridge.log",
  "idleTimeoutSeconds": 600,
  "maxSessions": 4,
  "allowedTools": ["XcodeList*", "XcodeGet*", "BuildProject"],
  "deniedTools": []
}
```

- `listenHost` は待ち受けホスト。既定は `127.0.0.1`（このMacからのみ到達可能）。
  `--listen-host` でも上書きできる。旧キー `host` も読める。
- 認証はない。`listenHost` を広げる場合は、下記「dev containerからの到達」の注意を読むこと。
- `maxSessions` は同時セッション数の上限（既定4、正の整数のみ）。
  セッションごとに `mcpbridge` を1つ起動する。同じワークスペースを
  複数セッションで同時に操作すると、ビルドや編集が競合しうる。
  ブリッジでは防げないので、利用側で避けること。別ワークスペース同士なら問題ない。
- `auditLogPath` を省略すると監査ログは標準エラーへ出る。
- `allowedTools` / `deniedTools` はツール許可リスト。パターンは完全一致と
  末尾 `*` の前方一致（例 `Xcode*`）。`allowedTools` を省略すると全許可、
  空配列は全拒否。`deniedTools` が優先する。許可されていないツールは
  `tools/list` に出ず、`tools/call` もエラーで弾かれ、監査ログに記録される。
  認証なしでLANに開く場合は、読み取り系だけ許可する設定を推奨する
  （例: `"allowedTools": ["XcodeList*", "XcodeGet*"]`）。
- `MCP_XCODE_PID`（対象Xcodeの指定）と `MCP_XCODE_SESSION_ID`（再接続時の安定セッションID）は、ブリッジの環境変数から上流へそのまま引き継がれる。

## dev containerからの到達（Podman Desktop）

Podman Desktop（macOS）のコンテナからは、`host.containers.internal` でMacに届く。
ただし既定の `127.0.0.1` 待ち受けでは届かないため、設定で待ち受けを広げる。

```json
{
  "listenHost": "0.0.0.0",
  "port": 8765,
  "pathMappings": [
    { "from": "/workspaces/my-app", "to": "/Users/me/Developer/my-app" }
  ]
}
```

コンテナ側のMCPクライアントには `http://host.containers.internal:8765/mcp` を登録する。

注意:

- **認証はない。** `0.0.0.0` で待ち受けると、LAN内の他端末からも到達でき、
  Xcodeツールを実行できてしまう。信頼できるネットワークでのみ使うこと。
  非ループバックで起動すると、起動ログと監査ログに警告が出る。
  `allowedTools` で読み取り系だけに絞ると、到達されても被害を限定できる。
- 初回起動時にmacOSのファイアウォールが受信接続の許可を確認する場合がある。
  許可しないとコンテナから届かない。
- ブラウザ経由の攻撃対策としてOrigin検証は維持している。`Origin` ヘッダーのある
  リクエストはループバックのOriginのみ許可し、Originのない非ブラウザクライアントは
  Hostが `host.containers.internal` / `host.docker.internal` / IPアドレス等の場合に通す。

## Xcode側の前提（ヘッドレスモード）

```sh
sudo xcrun mcp-server enable
sudo xcrun mcp-server allow-folder /Users/me/Developer --always
xcrun mcp-server status
```

初回接続時にエージェント（ブリッジ）の許可が要る。`status` で保留中のリクエストIDを確認し、`sudo xcrun mcp-server approve <id> --always` で許可する。
恒常許可（`--always`）は署名済みエージェントが条件のため、ブリッジはコード署名する（下記）。

## 署名手順の概要

コマンドラインツールはDeveloper ID Application証明書で `codesign` する。
証明書は Xcode の Settings → Accounts → Manage Certificates から作成できる。

```sh
security find-identity -v -p codesigning   # 証明書があるか確認
swift build -c release
codesign --force --options runtime --timestamp \
  --sign "Developer ID Application: 名前 (TeamID)" \
  .build/release/xcode-mcp-http-bridge
codesign --verify --verbose .build/release/xcode-mcp-http-bridge
```

- ビルドのたびに署名し直す必要がある。
- 公証（`notarytool`）は配布時のGatekeeper対策で、自分のMacで動かすだけなら不要な見込み（未確認）。

## テスト

```sh
swift build   # モックサーバー（MockMCPServer）を先にビルドしておく
swift test
```

統合テストはモックstdio MCPサーバーを上流にして、HTTP側の initialize → tools/list → tools/call、
パスマッピングの往復、複数セッションの同時接続と上限超過時の拒否、上流死亡時の解放、Origin検証を確認する。
Xcode実機（mcpbridge）との接続はmacOS上で別途確認が要る。

## Mac実機確認・常駐・署名

- 実機確認手順: [docs/mac-verification.md](docs/mac-verification.md)
- 署名スクリプト: `scripts/sign.sh "<Developer ID Application証明書名>"`
- launchd常駐テンプレート: [launchd/com.example.xcode-mcp-http-bridge.plist](launchd/com.example.xcode-mcp-http-bridge.plist)
- CI: GitHub Actions（macOSランナーで build / test / release build）
- 実Xcode MCP動作確認: [.github/workflows/xcode-mcp-smoke.yml](.github/workflows/xcode-mcp-smoke.yml)。
  xcode-27イメージ上でヘッドレスモードを有効化し、ブリッジ経由で
  initialize → tools/list → 読み取り系tools/call を実行する。重いため手動実行
  （workflow_dispatch）のみ。結果はActionsのログで、ツール名一覧と
  失敗時の `mcp-server status`・ブリッジ／監査ログを確認する。
