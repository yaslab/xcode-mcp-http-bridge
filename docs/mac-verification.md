# Mac実機確認手順

Xcode実機（ヘッドレスモード）と接続して、ブリッジが実際に動くかを確認する手順。
GitHub Actions（xcode-27イメージ、Xcode 27.3）上では、ヘッドレス有効化から
initialize → tools/list → ワークスペースを開いてビルドまで成功を確認済み
（2026-12-26）。ここでは自分のMacで、署名・恒常許可（`--always`）を含めて確認する。

プレースホルダ:

- `<BRIDGE_DIR>`: このリポジトリを置いた場所（例: `~/Developer/xcode-mcp-http-bridge`）
- `<PROJECTS_DIR>`: Xcodeプロジェクトを置いているフォルダ（例: `~/Developer`）
- `<APP_XCODEPROJ>`: 確認に使う `.xcodeproj` の絶対パス
- `<IDENTITY>`: Developer ID Application 証明書名（例: `Developer ID Application: 名前 (TeamID)`）

## 1. 前提確認

```sh
sw_vers                                   # macOS 27
xcodebuild -version                       # Xcode 27系であること
xcode-select -p                           # /Applications/Xcode.app/Contents/Developer を指すこと
xcrun --find mcpbridge                    # パスが表示されること
xcrun mcp-server --help                   # ヘッドレス管理コマンドがあること
swift --version                           # Swift 6.4以降
```

- `xcode-select -p` が `/Library/Developer/CommandLineTools` の場合は
  `sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer` で切り替える。
- Xcodeを一度起動して初回セットアップを済ませておく。確認中はXcodeのウィンドウは開かなくてよい。

## 2. ヘッドレスモードの有効化

```sh
sudo xcrun mcp-server enable
sudo xcrun mcp-server allow-folder <PROJECTS_DIR> --always
xcrun mcp-server status --format json
```

- `status` で有効化されていること、許可フォルダに `<PROJECTS_DIR>` が入っていることを確認する。
- エージェント（ブリッジ）の許可は初回接続時に保留リクエストとして出るので、手順6で承認する。

補足：`--unsafe-always-allow-all-agents` は全エージェントを無条件許可するものなので使わない。

## 3. ビルドと署名

```sh
cd <BRIDGE_DIR>
security find-identity -v -p codesigning   # <IDENTITY> があるか確認
scripts/sign.sh "<IDENTITY>"
```

- 証明書が無い場合は Xcode の Settings → Accounts → Manage Certificates から
  Developer ID Application 証明書を作成する。
- `scripts/sign.sh` は release ビルド → `codesign --force --options runtime --timestamp` →
  `codesign --verify` まで行う。出力の `TeamIdentifier` が自分のものか確認する。
- 公証（`notarytool`）はしない。署名だけで恒常許可が通るかは手順6で確認する。

## 4. 設定ファイル作成

```sh
mkdir -p ~/.config/xcode-mcp-http-bridge ~/Library/Logs
cat > ~/.config/xcode-mcp-http-bridge/config.json <<'JSON'
{
  "listenHost": "127.0.0.1",
  "port": 8765,
  "upstreamCommand": ["/usr/bin/xcrun", "mcpbridge"],
  "pathMappings": [],
  "auditLogPath": "/Users/USER/Library/Logs/xcode-mcp-http-bridge-audit.log",
  "idleTimeoutSeconds": 600
}
JSON
```

- `auditLogPath` の `USER` は自分のユーザー名に置き換える（`echo $HOME` で確認）。
- パスマッピングは実機確認では空でよい。dev container 対応時に追加する。

## 5. 起動

```sh
cd <BRIDGE_DIR>
.build/release/xcode-mcp-http-bridge --config ~/.config/xcode-mcp-http-bridge/config.json
```

- 別ターミナルで `curl -s http://127.0.0.1:8765/health` が `ok` を返すこと。
- 監査ログに `bridge_started` が記録されること:
  `tail -f ~/Library/Logs/xcode-mcp-http-bridge-audit.log`

## 6. curlでMCPを確認

以降は別ターミナルで実行する。応答はSSE形式（`data: {...}` の行）で返る。

### 6-1. initialize

```sh
curl -si -X POST http://127.0.0.1:8765/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"curl-check","version":"1"}}}'
```

確認すること:

- HTTP 200 で、`Mcp-Session-Id` ヘッダーが返ること。以降 `<SESSION_ID>` として使う。
- `data:` 行のJSONに `serverInfo.name` が `xcode-mcp-http-bridge` とあること。
- ここで上流の `xcrun mcpbridge` が起動し、ツール一覧の取得まで行われる。
  応答が返らない／エラーになる場合は手順7の切り分けへ。

### 6-2. ヘッドレス許可の承認（初回のみ）

initialize が許可待ちで止まる、またはツール呼び出しが許可エラーになる場合は、
保留中のリクエストを承認する。

```sh
xcrun mcp-server status --format json     # 保留リクエストの id を確認
sudo xcrun mcp-server approve <REQUEST_ID> --always
```

確認すること:

- `--always` が署名済みブリッジに対して通ること（通らない場合は `--for-24-hours` で
  切り分け、署名が効いていない理由を調べる）。
- 承認後、6-1 からやり直して initialize が通ること
  （セッションが残っている場合は手順6-5の DELETE で閉じてから）。

### 6-3. notifications/initialized と tools/list

```sh
curl -si -X POST http://127.0.0.1:8765/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -H 'Mcp-Session-Id: <SESSION_ID>' \
  -d '{"jsonrpc":"2.0","method":"notifications/initialized"}'
# HTTP 202 が返ること

curl -s -X POST http://127.0.0.1:8765/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -H 'Mcp-Session-Id: <SESSION_ID>' \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
```

確認すること:

- Xcodeのツール一覧（`XcodeListWindows`、`XcodeOpenWorkspace`、ビルド系など）が返ること。
- ツール定義が欠けていないか（`inputSchema`、`outputSchema` の有無）を目視する。

### 6-4. tools/call

まず副作用の小さいものから呼ぶ。ツール名と引数は 6-3 の一覧に合わせて調整する。

```sh
# ワークスペースを開く
curl -s -X POST http://127.0.0.1:8765/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -H 'Mcp-Session-Id: <SESSION_ID>' \
  -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"XcodeOpenWorkspace","arguments":{"path":"<APP_XCODEPROJ>"}}}'

# 開いているウィンドウ／ワークスペースの一覧
curl -s -X POST http://127.0.0.1:8765/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -H 'Mcp-Session-Id: <SESSION_ID>' \
  -d '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"XcodeListWindows","arguments":{}}}'
```

確認すること:

- 結果が返り、監査ログに `tool_call` / `tool_result` が記録されること。
- 次にビルド系ツール（例: `BuildProject`）を呼び、長時間実行でも応答が返ること、
  進捗通知がSSEで流れるかを確認する。

### 6-5. セッション終了と再接続

```sh
curl -si -X DELETE http://127.0.0.1:8765/mcp -H 'Mcp-Session-Id: <SESSION_ID>'
# HTTP 200 が返ること。mcpbridge 子プロセスが残っていないこと:
pgrep -fl mcpbridge
```

- DELETE後に 6-1 の initialize が再び通ること（2セッション目が503にならないこと）。
- ブリッジは Ctrl-C で止める。停止後に `pgrep -fl mcpbridge` で子が残っていないこと。

## 7. つまずいた場合の切り分け

| 症状 | 確認すること |
|---|---|
| initialize が502 | 監査ログの `session_start_failed` と `upstream_stderr` を見る。`xcrun --find mcpbridge` と `xcode-select -p` を再確認 |
| initialize が返らない | ヘッドレス許可待ちの可能性。`xcrun mcp-server status --format json` で保留リクエストを確認し承認する。ブリッジ側は60秒でタイムアウトする |
| ワークスペースを開くのが30秒でタイムアウトする | 実行先（run destination）解決待ちのタイムアウト。Actions上の確認では2回失敗し3回目で開けたため、そのままリトライする |
| 2つ目の initialize が503 | 前のセッションが残っている。DELETEで閉じるか、アイドルタイムアウト（既定600秒）を待つ。上流が落ちていれば自動で解放される |
| tools/list が空 | Xcode側でMCPが有効か、`allow-folder` の範囲にプロジェクトが入っているか確認 |
| tools/list の件数が少ない（例：51件のはずが7件） | config.json の `allowedTools` / `deniedTools` で絞っていないか確認する。実機確認では `allowedTools` を指定しない（全許可）か、必要なツールをすべて含めること。2026-12-27の実機確認で、`allowedTools` の絞り込みが原因で7件になっていた事例あり |
| `--always` が拒否される | 署名を確認: `codesign -dv .build/release/xcode-mcp-http-bridge` の `TeamIdentifier` と `Authority`。未署名・ad-hoc署名では恒常許可は取れない |
| ポートが開かない | `lsof -nP -iTCP:8765 -sTCP:LISTEN` で占有プロセスを確認。設定の `port` を変えるか占有側を止める |

ログの場所:

- 監査ログ: 設定の `auditLogPath`（手順4では `~/Library/Logs/xcode-mcp-http-bridge-audit.log`）
- 上流stderr: 監査ログに `upstream_stderr` イベントとして記録される
- ヘッドレス側の状態: `xcrun mcp-server status --format json`

## 8. 確認結果の記録

確認できたら、次を docs/design.md の未検証事項から消し込む。
なお、1つ目はActions上のXcode 27.3では確認済み（2026-12-26）で、
ここでは自分のMacで通ることを確認する。

- [ ] ヘッドレスモードで initialize → tools/list → tools/call が通る（自分のMac）
- [ ] 署名のみ（公証なし）で `approve --always` が通る
- [ ] ツール定義・結果の素通し精度（`outputSchema` / `structuredContent`）
- [ ] 長時間ビルドの進捗通知とキャンセル
- [ ] DELETE・ブリッジ停止で子プロセスが残らない
