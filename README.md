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

- macOS 27、Xcode 27系（ヘッドレスモード `xcrun mcp-server` を使うため）。
- ビルドにはSwift 6.4以降（`Package.swift` の swift-tools-version 6.4、platforms は `.macOS(.v27)`）。
- Linuxでもビルド・テストできる（Xcode実機接続はmacOSのみ）。

## 起動方法

```sh
swift build -c release
.build/release/xcode-mcp-http-bridge --config config.json
```

設定ファイルなしでも既定値（`127.0.0.1:8765`、上流は `/usr/bin/xcrun mcpbridge`）で起動する。
`--port <port>` でポートだけ上書きできる。引数パースは swift-argument-parser で、`--help` で使い方を表示する。

エンドポイントは `http://127.0.0.1:8765/mcp`。MCPクライアントには Streamable HTTP のURLとして登録する。

## Claude Codeからの接続

ブリッジを起動した状態で、Claude Code側にHTTP MCPとして登録する。

```sh
claude mcp add --transport http xcode http://127.0.0.1:8765/mcp
```

これでClaude CodeからXcodeのツール（ワークスペースを開く、ビルド等）が使える。

初回接続時にはエージェント（ブリッジ）許可の保留リクエストが出る。
`xcrun mcp-server status` でリクエストIDを確認し、承認する。

```sh
sudo xcrun mcp-server approve <REQUEST_ID> --always
```

Mac実機での準備（ヘッドレスモード有効化、署名、設定ファイル作成、起動）から
接続確認までの手順は [docs/mac-verification.md](docs/mac-verification.md) を参照。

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

全項目は省略可能で、省略時は既定値になる。

| 項目 | 既定値 | 説明 |
| --- | --- | --- |
| `listenHost` | `"127.0.0.1"` | 待ち受けホスト。`--listen-host` でも上書きできる。旧キー `host` も読める |
| `port` | `8765` | 待ち受けポート（1〜65535）。`--port` でも上書きできる |
| `upstreamCommand` | `["/usr/bin/xcrun", "mcpbridge"]` | 上流（stdio MCPサーバー）の起動コマンド。先頭は絶対パス |
| `upstreamEnvironment` | `{}` | 上流プロセスへ追加で渡す環境変数 |
| `pathMappings` | `[]` | パスマッピングの対応表。`from`（コンテナ側）→ `to`（Mac側）、どちらも絶対パス、重複不可 |
| `auditLogPath` | なし | 監査ログの出力先ファイル。省略すると標準エラーへ出る |
| `idleTimeoutSeconds` | `600` | セッションのアイドルタイムアウト（秒、正の値）。GETの通知待ちSSE接続だけでは延命しない |
| `maxSessions` | `4` | 同時セッション数の上限（正の整数） |
| `allowedTools` | なし（全許可） | 許可するツールのパターン。空配列は全拒否 |
| `deniedTools` | `[]` | 拒否するツールのパターン。`allowedTools` より優先 |
| `disableResultTextPathMappingTools` | `[]` | 結果テキストのパスマッピングを無効にするツールのパターン。ファイル本文を返すツール向け |

- 認証はない。`listenHost` を広げる場合は、下記「dev containerからの到達」の注意を読むこと。
- `maxSessions` は同時セッション数の上限（既定4、正の整数のみ）。
  セッションごとに `mcpbridge` を1つ起動する。同じワークスペースを
  複数セッションで同時に操作すると、ビルドや編集が競合しうる。
  ブリッジでは防げないので、利用側で避けること。別ワークスペース同士なら問題ない。
- `auditLogPath` を省略すると監査ログは標準エラーへ出る。ファイルは権限0600で作られ、長い値は切り詰められ、10MBで1世代ローテーションする。ファイルを開けない、書き込めない、または自分専用（0600）にできない場合は、警告を出して標準エラーへ代替出力し、30秒以上の間隔で開き直す。
- 監査ログの書き込みは専用スレッドで行う。出力先が詰まってもツール呼び出しやセッションの終了は止まらないが、キュー（4096行または8MB）から溢れた記録は破棄され、復旧後に `audit_dropped` として件数が残る。
- 設定の未知のキーは誤記として起動時エラーになる。
- パスマッピングの `to` にルート `/` は指定できない。空白や括弧などの記号を含むディレクトリ名は文章中では曖昧なため、途中まで変換される場合がある。`structuredContent` の値全体が1つのパスなら厳密に照合するため、`/Users/me/app(old)` のようなパスは文章中と結果が異なる。
- `allowedTools` / `deniedTools` はツール許可リスト。パターンは完全一致と
  末尾 `*` の前方一致（例 `Xcode*`）。それ以外の位置の `*`（例 `*Write*`）や
  前後の空白、`*` の直前の空白（例 `Xcode *`）は起動時エラーになる。
  この検証は `disableResultTextPathMappingTools` にも適用する。
  `allowedTools` を省略すると全許可、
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
Xcode実機（mcpbridge）との接続は、GitHub Actions上のスモークテストで確認済み（下記）。
自分のMacでの確認は [docs/mac-verification.md](docs/mac-verification.md) の手順で行う。

スモークテスト（`scripts/xcode-mcp-smoke.sh`）のPython部分は `scripts/smoke/smoke.py` に
分離してあり、単体テストはLinuxでも実行できる。

```sh
python3 -m unittest discover -s scripts/smoke
```

スモーク実行時の承認待ちは既定では自動承認しない。`SMOKE_AUTO_APPROVE=1` を付けた
場合だけ、テスト開始前からあった要求を除き、対象エージェント
（`SMOKE_AGENT_NAME` と一致し、パスは `SMOKE_REAL_WORKSPACE` 配下か
`SMOKE_AGENT_PATH` と一致するもの）と対象フォルダ（`subtreeRoot` が
`SMOKE_REAL_WORKSPACE` 自体か、`SMOKE_ALLOWED_FOLDER_ROOTS` で明示した
許容ルートで、`projectName` が一致するもの。ホーム等の広範囲ルートは
明示されても拒否）と確認できた要求だけを `--for-24-hours` で承認する。
自動承認時は、名前だけで承認しないよう `SMOKE_AGENT_PATH` または
`SMOKE_REAL_WORKSPACE` のどちらかが必須。ワークスペースを開く際の実行先解決
タイムアウトは `SMOKE_OPEN_ATTEMPTS`（既定4）回までリトライする。

スモークスクリプトの環境変数は次のとおり。Actions側の値は
[.github/workflows/xcode-mcp-smoke.yml](.github/workflows/xcode-mcp-smoke.yml) の設定。

| 環境変数 | 説明 | 既定値 | Actions側 |
|---|---|---|---|
| `BRIDGE_URL` | ブリッジのURL | `http://127.0.0.1:8765` | 既定値 |
| `SMOKE_WORKDIR` | 応答ファイル等の作業ディレクトリ | カレントディレクトリ | `$RUNNER_TEMP/smoke` |
| `SMOKE_CONTAINER_WORKSPACE` | ワークスペースを開くときのコンテナ側パス | `/workspaces/xcode-mcp-http-bridge` | `/workspaces/xcode-mcp-http-bridge` |
| `SMOKE_REAL_WORKSPACE` | Mac側のワークスペース実パス | （未設定） | `$GITHUB_WORKSPACE` |
| `SMOKE_AUTO_APPROVE` | 自動承認を有効にする（`1` で有効） | `0` | `1` |
| `SMOKE_AGENT_NAME` | 自動承認の対象エージェント名 | `xcode-mcp-http-bridge` | 既定値 |
| `SMOKE_AGENT_PATH` | 自動承認の対象エージェントの実行ファイルパス | （未設定） | （未設定） |
| `SMOKE_ALLOWED_FOLDER_ROOTS` | フォルダ承認で追加で許容するルート（コロン区切り） | （未設定） | ワークスペースの親ディレクトリ |
| `SMOKE_APPROVAL_ATTEMPTS` | 承認待ち時のツール呼び出しの最大試行回数（初回を含む） | `5` | 既定値 |
| `SMOKE_OPEN_ATTEMPTS` | ワークスペースを開く最大試行回数（初回を含む） | `4` | 既定値 |
| `SMOKE_OPEN_RETRY_DELAY` | ワークスペースを開くリトライ間隔（秒） | `15` | 既定値 |
| `SMOKE_BUILD_TIMEOUT` | ビルドのタイムアウト（秒） | `1200` | `1500` |
| `SMOKE_SKIP_BUILD` | ワークスペースを開く処理とビルドを省略する（`1` で省略） | `0` | 既定値 |

## Mac実機確認・常駐・署名

- 実機確認手順: [docs/mac-verification.md](docs/mac-verification.md)
- 署名スクリプト: `scripts/sign.sh "<Developer ID Application証明書名>"`
- launchd常駐テンプレート: [launchd/com.example.xcode-mcp-http-bridge.plist](launchd/com.example.xcode-mcp-http-bridge.plist)
- CI: GitHub Actions（macOSランナーで build / test / release build）
- 実Xcode MCP動作確認: [.github/workflows/xcode-mcp-smoke.yml](.github/workflows/xcode-mcp-smoke.yml)。
  xcode-27イメージ（Xcode 27.3固定）上でヘッドレスモードを有効化し、ブリッジ経由で
  initialize → tools/list → ワークスペースを開いてビルドまでを実行する
  （パスマッピング経由）。重いため手動実行（workflow_dispatch）のみ。
  結果はActionsのログで、ツール名一覧と失敗時の `mcp-server status`・
  ブリッジ／監査ログを確認する。
  2026-12-26にActions（xcode-27イメージ、Xcode 27.3）で成功を確認した:
  ヘッドレス有効化、initialize、tools/list（51ツール）、`XcodeListWorkspaces`、
  `XcodeOpenWorkspace`（承認待ち→エージェント・フォルダ承認
  `--for-24-hours`→リトライで承認通過。実行先解決の30秒タイムアウトが2回、
  3回目で開けてidentifier取得）、`BuildProject` 成功（約2分半）。
  パスマッピング（`/workspaces/...` → 実パス）も実地で動作した。
  確認範囲はActions上のXcode 27.3であり、自分のMacでの動作は未確認。

## 未検証事項

- Mac実機での署名・恒常許可（`--always`）と、公証なしで通るか。
- Podman Desktop実機で、コンテナから `host.containers.internal` 経由で到達できるか。
- 長時間ツール（ビルド・テスト）のキャンセルの中継（進捗通知は中継実装済みで、モック相手にテスト済み。実Xcode相手は未確認）。
- ツール定義・結果の素通し精度（`outputSchema` と `structuredContent` の不整合など）。
- launchd常駐時の終了挙動。
- 自分のMacでの動作全般（確認済みなのはActions上のXcode 27.3のみ）。

## 開発

コミット前に `swift format` でフォーマットすること。詳細は [AGENTS.md](AGENTS.md) を参照。

## ライセンス

MIT License。詳細は [LICENSE](LICENSE) を参照。
