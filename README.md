# xcode-mcp-http-bridge

XcodeのMCP（`xcrun mcpbridge`、stdio方式）を、Streamable HTTPで呼べるようにするブリッジ。
Xcode MCPはヘッドレスモード（Xcode 27系 `xcrun mcp-server`）を前提とし、Xcodeのウィンドウは開かない。
将来、dev container内のエージェントから呼び出すことを想定している。設計の詳細は [docs/design.md](docs/design.md) を参照。

## 構成

```
クライアント（将来: dev container内のエージェント）
  │ Streamable HTTP（127.0.0.1、認証なし、Origin/Host・Content-Type検証あり）
  ▼
xcode-mcp-http-bridge（Mac上）
  │ stdio（セッションごとに xcrun mcpbridge を1つ起動）
  ▼
Xcode（ヘッドレスモード）
```

- 公式Swift SDK for MCP 1.0 を使用。HTTP側は `StatefulHTTPServerTransport` ＋セッション振り分けルーター、Xcode側はSDKの `Client` ＋ stdio。
- 上流の `tools/list` をHTTP側へ動的登録し、`tools/call` を中継する。`list_changed` 通知で再同期する。
- 同時セッションは1つまで。2つ目の `initialize` は 503 で拒否する。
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
  "host": "127.0.0.1",
  "port": 8765,
  "upstreamCommand": ["/usr/bin/xcrun", "mcpbridge"],
  "upstreamEnvironment": {},
  "pathMappings": [
    { "from": "/workspaces/my-app", "to": "/Users/me/Developer/my-app" }
  ],
  "auditLogPath": "/Users/me/Library/Logs/xcode-mcp-http-bridge.log",
  "idleTimeoutSeconds": 600
}
```

- `host` は `127.0.0.1` か `localhost` のみ（認証なしのため外部公開しない）。
- `auditLogPath` を省略すると監査ログは標準エラーへ出る。
- `MCP_XCODE_PID`（対象Xcodeの指定）と `MCP_XCODE_SESSION_ID`（再接続時の安定セッションID）は、ブリッジの環境変数から上流へそのまま引き継がれる。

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
パスマッピングの往復、2セッション目の拒否、Origin検証を確認する。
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
