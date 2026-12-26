#!/usr/bin/env bash
# 実Xcode MCP（ヘッドレス）相手のスモークテスト。
# ブリッジが 127.0.0.1:8765 で起動済みである前提で、
# initialize -> notifications/initialized -> tools/list -> tools/call（読み取り系1つ）
# -> ワークスペースを開く -> ビルド、をcurlで実行する。
# ワークスペースはコンテナ側パス（SMOKE_CONTAINER_WORKSPACE）で開き、
# ブリッジのパスマッピングで実パスへ変換されることを確認する。
# 承認待ちが出たら mcp-server status から保留を拾って承認し、リトライする。
# permittedFolders にワークスペースが入っていても、エージェント承認
# （pendingAgentApprovals）とフォルダ承認（pendingFolderApprovals、
# subtreeRoot が親ディレクトリの場合がある）は別途必要なことがある。
# SMOKE_SKIP_BUILD=1 で開く/ビルドを省略する（モック上流でのローカル確認用）。
set -u

BASE="${BRIDGE_URL:-http://127.0.0.1:8765}"
WORKDIR="${SMOKE_WORKDIR:-$PWD}"
CONTAINER_WORKSPACE="${SMOKE_CONTAINER_WORKSPACE:-/workspaces/xcode-mcp-http-bridge}"
REAL_WORKSPACE="${SMOKE_REAL_WORKSPACE:-}"
BUILD_TIMEOUT="${SMOKE_BUILD_TIMEOUT:-1200}"
# 承認待ち時のツール呼び出しの最大試行回数（初回を含む）。
APPROVAL_ATTEMPTS="${SMOKE_APPROVAL_ATTEMPTS:-5}"
mkdir -p "$WORKDIR"

log() { echo "[smoke] $*" >&2; }

# 直近の approve_pending で承認を試みた件数。
APPROVED_COUNT=0

# 保留中の承認リクエストをすべて承認する。未署名では --always が通らない
# 可能性があるため、失敗したら --for-24-hours にフォールバックする。
# 承認を1件以上試みたら終了コード0、保留が無ければ1。
approve_pending() {
  local status_json ids kind id
  APPROVED_COUNT=0
  status_json="$(xcrun mcp-server status --format json 2>/dev/null || true)"
  [ -n "$status_json" ] || return 1
  echo "$status_json" > "$WORKDIR/mcp-server-status.json"
  # status JSONの実形式（2026-12-26のActions実行で確認）:
  #   permission.pendingAgentApprovals[{id, status:"pending", subject:{agent:...}}]
  #   permission.pendingFolderApprovals[{id, status:"pending", subject:{folder:{_0:{subtreeRoot}}}}]
  #   permission.permittedFolders[{id, subtreeRoot}]  <- 許可済み。承認対象ではない
  # permittedFolders にワークスペースがあっても、エージェント承認と
  # フォルダ承認（subtreeRootが親ディレクトリ）が別途保留になる。
  # まずこの2配列のidだけを拾い、形が変わって拾えなければ
  # pending/request系キー配下のUUIDへフォールバックする
  # （permitted* 配下はどちらでも拾わない）。
  ids="$(printf '%s' "$status_json" | python3 -c '
import json, re, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
found = []
permission = data.get("permission") or {}
for key, label in (("pendingAgentApprovals", "agent"), ("pendingFolderApprovals", "folder")):
    for item in permission.get(key) or []:
        if isinstance(item, dict) and item.get("id") and item.get("status", "pending") == "pending":
            found.append((label, item["id"]))
if not found:
    def walk(node, in_pending=False):
        if isinstance(node, dict):
            for k, v in node.items():
                lk = k.lower()
                if lk.startswith("permitted"):
                    continue
                walk(v, in_pending or "pending" in lk or "request" in lk)
        elif isinstance(node, list):
            for v in node:
                walk(v, in_pending)
        elif isinstance(node, str) and in_pending:
            if re.fullmatch(r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}", node):
                found.append(("pending", node))
    walk(data)
seen = set()
for label, request_id in found:
    if request_id not in seen:
        seen.add(request_id)
        print(label + "\t" + request_id)
' 2>/dev/null || true)"
  while IFS="$(printf '\t')" read -r kind id; do
    [ -n "$id" ] || continue
    APPROVED_COUNT=$((APPROVED_COUNT + 1))
    log "approving pending $kind request: $id"
    if ! sudo xcrun mcp-server approve "$id" --always; then
      log "--always failed (unsigned bridge?), falling back to --for-24-hours"
      sudo xcrun mcp-server approve "$id" --for-24-hours || log "approve failed for $id"
    fi
  done <<EOF
$ids
EOF
  [ "$APPROVED_COUNT" -gt 0 ]
}

# ツール呼び出し応答が承認待ちエラーかどうか。
# 実形式: result.isError=true、本文に
# "Xcode is waiting for the user to approve this request; ..."。
is_approval_pending() {
  grep -aqF "waiting for the user to approve this request" "$1"
}

# initializeを試み、成功したらセッションIDを標準出力へ出す。
# 承認待ちで失敗する間は承認＋リトライを繰り返す。
initialize() {
  local attempt headers body code session
  for attempt in 1 2 3 4 5; do
    headers="$WORKDIR/init-headers.txt"
    body="$WORKDIR/init-body.txt"
    code="$(curl -s -o "$body" -D "$headers" -w '%{http_code}' --max-time 90 \
      -X POST "$BASE/mcp" \
      -H 'Content-Type: application/json' \
      -H 'Accept: application/json, text/event-stream' \
      -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"actions-smoke","version":"1"}}}' \
      || echo 000)"
    log "initialize attempt $attempt: HTTP $code"
    cat "$body" >&2 || true
    if [ "$code" = "200" ]; then
      session="$(tr -d '\r' < "$headers" | awk 'tolower($0) ~ /^mcp-session-id:/ { sub(/^[^:]*:[[:space:]]*/, ""); print; exit }')"
      if [ -n "$session" ]; then
        printf '%s' "$session"
        return 0
      fi
      log "initialize returned 200 but no Mcp-Session-Id header"
    fi
    approve_pending >&2 || true
    sleep 5
  done
  return 1
}

post() {
  # $1: session id, $2: JSON body, $3: 出力ファイル, $4: タイムアウト秒（省略時120）
  curl -s -o "$3" -w '%{http_code}' --max-time "${4:-120}" \
    -X POST "$BASE/mcp" \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -H "Mcp-Session-Id: $1" \
    -d "$2" || echo 000
}

# SSE応答（data: {...}）から最後のJSONを取り出す
extract_json() {
  python3 -c '
import sys
last = ""
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    line = line.strip()
    if line.startswith("data:"):
        payload = line[5:].strip()
        if payload:
            last = payload
    elif line.startswith("{"):
        last = line
print(last)
' "$1"
}


# tools/callをSSEストリームで実行し、進捗通知をログに出しながら応答を保存する。
# $1: session, $2: id, $3: tool name, $4: arguments JSON, $5: 出力ファイル, $6: タイムアウト秒
call_tool_stream() {
  local body
  body="$(python3 -c '
import json, sys
print(json.dumps({"jsonrpc":"2.0","id":int(sys.argv[1]),"method":"tools/call",
                  "params":{"name":sys.argv[2],"arguments":json.loads(sys.argv[3])}}))
' "$2" "$3" "$4")"
  log "tools/call $3 arguments=$4"
  curl -sN --max-time "$6" -o "$5" -w '%{http_code}' \
    -X POST "$BASE/mcp" \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -H "Mcp-Session-Id: $1" \
    -d "$body" || echo 000
  # 進捗通知（notifications/progress等）をログへ
  grep -a '"method":"notifications/' "$5" | head -20 >&2 || true
}

# tools/callを実行し、承認待ちエラーなら保留を承認してリトライする。
# 承認はエージェント／フォルダで複数件あり得るため、承認待ちが
# 解消するまで最大 APPROVAL_ATTEMPTS 回試行する。引数は
# call_tool_stream と同じ。標準出力は最終試行のHTTPステータス。
call_tool_with_approval_retry() {
  local attempt code
  for attempt in $(seq 1 "$APPROVAL_ATTEMPTS"); do
    code="$(call_tool_stream "$@")"
    if ! is_approval_pending "$5"; then
      printf '%s' "$code"
      return 0
    fi
    log "tools/call $3 is waiting for approval (attempt $attempt/$APPROVAL_ATTEMPTS): HTTP $code"
    cat "$5" >&2; echo >&2
    if [ "$attempt" -ge "$APPROVAL_ATTEMPTS" ]; then
      log "approval still pending after $APPROVAL_ATTEMPTS attempts"
      printf '%s' "$code"
      return 0
    fi
    if approve_pending >&2; then
      log "approved $APPROVED_COUNT pending request(s); retrying tools/call $3"
    else
      log "no pending approval found in mcp-server status; retrying anyway"
    fi
    sleep 5
  done
}

# tools/listから候補ツールを探し、inputSchemaに合わせて引数を組み立てる。
# $1: 候補名（カンマ区切り）, $2: パスとして渡す値, $3: 識別子として渡す値（空可）
# 標準出力: "ツール名<TAB>arguments JSON"。見つからなければ終了コード1。
plan_tool_call() {
  python3 - "$WORKDIR/tools-list.json" "$1" "$2" "$3" <<'PYEOF'
import json, sys
data = json.load(open(sys.argv[1]))
tools = {t.get("name"): t for t in data.get("result", {}).get("tools", [])}
candidates = [c for c in sys.argv[2].split(",") if c]
path_value, id_value = sys.argv[3], sys.argv[4]
name = next((c for c in candidates if c in tools), None)
if name is None:
    # 部分一致でも探す（例: BuildProject / XcodeBuildProject）
    for c in candidates:
        hit = [n for n in tools if n and c.lower() in n.lower()]
        if hit:
            name = sorted(hit, key=len)[0]
            break
if name is None:
    print("available tools:", ", ".join(sorted(n for n in tools if n)), file=sys.stderr)
    sys.exit(1)
schema = tools[name].get("inputSchema") or {}
props = schema.get("properties") or {}
required = set(schema.get("required") or [])
print(f"[smoke] tool {name} inputSchema: {json.dumps(schema)[:800]}", file=sys.stderr)
args = {}
for key, spec in props.items():
    lk = key.lower()
    if "path" in lk or lk in ("workspace", "project", "file", "directory", "folder"):
        args[key] = path_value
    elif id_value and ("tab" in lk or "identifier" in lk or lk.endswith("id")):
        args[key] = id_value
    elif key in required and isinstance(spec, dict) and spec.get("type") == "boolean":
        args[key] = True
    elif key in required and isinstance(spec, dict) and spec.get("enum"):
        args[key] = spec["enum"][0]
missing = required - set(args)
if missing:
    print(f"[smoke] WARNING: required args not filled for {name}: {sorted(missing)}", file=sys.stderr)
print(name + "\t" + json.dumps(args))
PYEOF
}

# tools/call応答から識別子らしき値（tabIdentifier等）を拾う。無ければ空。
extract_identifier() {
  python3 - "$1" <<'PYEOF'
import json, re, sys
text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
m = re.search(r'"(?:tabIdentifier|workspaceIdentifier|identifier)"\s*:\s*"([^"]+)"', text)
if not m:
    m = re.search(r'tabIdentifier:\s*([0-9A-Fa-f-]{36})', text)
print(m.group(1) if m else "")
PYEOF
}

# tools/call応答がエラーかどうか。エラーなら終了コード1。
check_tool_result() {
  python3 - "$1" <<'PYEOF'
import json, sys
last = ""
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    line = line.strip()
    if line.startswith("data:") and line[5:].strip():
        last = line[5:].strip()
    elif line.startswith("{"):
        last = line
try:
    data = json.loads(last)
except Exception:
    print("[smoke] response not parseable", file=sys.stderr); sys.exit(1)
if "error" in data:
    print("[smoke] JSON-RPC error:", json.dumps(data["error"])[:500], file=sys.stderr); sys.exit(1)
result = data.get("result") or {}
if result.get("isError"):
    print("[smoke] tool returned isError:", json.dumps(result)[:800], file=sys.stderr); sys.exit(1)
PYEOF
}

main() {
  log "waiting for bridge health"
  for _ in $(seq 1 30); do
    if curl -sf --max-time 2 "$BASE/health" >/dev/null 2>&1; then
      break
    fi
    sleep 2
  done
  curl -sf --max-time 2 "$BASE/health" >/dev/null || { log "bridge did not come up"; return 1; }

  local session
  session="$(initialize)" || { log "initialize failed"; return 1; }
  log "session: $session"

  local code
  code="$(post "$session" '{"jsonrpc":"2.0","method":"notifications/initialized"}' "$WORKDIR/initialized-body.txt")"
  log "notifications/initialized: HTTP $code"

  code="$(post "$session" '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' "$WORKDIR/tools-list.txt")"
  log "tools/list: HTTP $code"
  extract_json "$WORKDIR/tools-list.txt" > "$WORKDIR/tools-list.json"
  python3 -c '
import json, sys
data = json.load(open(sys.argv[1]))
tools = data.get("result", {}).get("tools", [])
print(f"[smoke] tools: {len(tools)}")
for t in tools:
    print(" -", t.get("name"))
' "$WORKDIR/tools-list.json" || { log "tools/list response was not parseable"; cat "$WORKDIR/tools-list.txt"; return 1; }

  # 安全な読み取り系ツールを1つ呼ぶ。無ければ警告のみでスキップ。
  local tool
  tool="$(python3 -c '
import json, sys
data = json.load(open(sys.argv[1]))
names = [t.get("name") for t in data.get("result", {}).get("tools", [])]
for candidate in ("XcodeListWindows", "XcodeListWorkspaces"):
    if candidate in names:
        print(candidate)
        break
' "$WORKDIR/tools-list.json")"
  if [ -n "$tool" ]; then
    code="$(call_tool_with_approval_retry "$session" 3 "$tool" '{}' "$WORKDIR/tools-call.txt" 120)"
    log "tools/call $tool: HTTP $code"
    cat "$WORKDIR/tools-call.txt"
    echo
    # ここでの失敗では止めない（後段の開く/ビルドで表面化する）が、
    # エラー内容はログに残す。
    check_tool_result "$WORKDIR/tools-call.txt" || log "WARNING: read-only tools/call $tool failed (see above); continuing"
  else
    log "WARNING: no known read-only tool (XcodeListWindows etc.) in tools/list; skipping tools/call"
  fi

  if [ "${SMOKE_SKIP_BUILD:-0}" != "1" ]; then
    # ワークスペースを開く（コンテナ側パスで指定し、パスマッピングを確認する）
    local plan open_tool open_args identifier=""
    plan="$(plan_tool_call "XcodeOpenWorkspace,OpenWorkspace,XcodeOpenProject,OpenProject" "$CONTAINER_WORKSPACE" "")" \
      || { log "no workspace-open tool found"; return 1; }
    open_tool="$(printf '%s' "$plan" | cut -f1)"
    open_args="$(printf '%s' "$plan" | cut -f2)"
    # XcodeOpenWorkspace の path は .xcworkspace か .xcodeproj を期待する。
    # ディレクトリや Package.swift を開けるかは承認後に判明するため、
    # 承認リトライを通したうえで、開けなかった場合はエラー内容を
    # ログに残して失敗させる（check_tool_result が isError 本文を出す）。
    code="$(call_tool_with_approval_retry "$session" 4 "$open_tool" "$open_args" "$WORKDIR/open-workspace.txt" 300)"
    log "tools/call $open_tool: HTTP $code"
    cat "$WORKDIR/open-workspace.txt"; echo
    if ! check_tool_result "$WORKDIR/open-workspace.txt"; then
      if is_approval_pending "$WORKDIR/open-workspace.txt"; then
        log "open workspace failed: approval still pending after retries (see error above)"
        return 1
      fi
      # ディレクトリで開けなければ Package.swift を直接開く。
      # 最初の失敗応答は上書きせず残す。
      cp "$WORKDIR/open-workspace.txt" "$WORKDIR/open-workspace-directory.txt"
      log "retrying open with $CONTAINER_WORKSPACE/Package.swift"
      plan="$(plan_tool_call "XcodeOpenWorkspace,OpenWorkspace,XcodeOpenProject,OpenProject" "$CONTAINER_WORKSPACE/Package.swift" "")" || return 1
      open_args="$(printf '%s' "$plan" | cut -f2)"
      code="$(call_tool_with_approval_retry "$session" 5 "$open_tool" "$open_args" "$WORKDIR/open-workspace.txt" 300)"
      log "tools/call $open_tool (Package.swift): HTTP $code"
      cat "$WORKDIR/open-workspace.txt"; echo
      check_tool_result "$WORKDIR/open-workspace.txt" || { log "open workspace failed for both directory and Package.swift (errors above; directory response in open-workspace-directory.txt)"; return 1; }
    fi
    identifier="$(extract_identifier "$WORKDIR/open-workspace.txt")"
    log "workspace identifier: ${identifier:-<none>}"

    # パスマッピング確認: 応答に実パスが漏れていないこと
    if [ -n "$REAL_WORKSPACE" ] && grep -aqF "$REAL_WORKSPACE" "$WORKDIR/open-workspace.txt"; then
      log "WARNING: real path leaked in open response (path mapping reverse conversion may be incomplete)"
    fi

    # ビルド
    local build_tool build_args
    plan="$(plan_tool_call "BuildProject,XcodeBuildProject,Build,XcodeBuild" "$CONTAINER_WORKSPACE" "$identifier")" \
      || { log "no build tool found"; return 1; }
    build_tool="$(printf '%s' "$plan" | cut -f1)"
    build_args="$(printf '%s' "$plan" | cut -f2)"
    code="$(call_tool_with_approval_retry "$session" 6 "$build_tool" "$build_args" "$WORKDIR/build.txt" "$BUILD_TIMEOUT")"
    log "tools/call $build_tool: HTTP $code"
    tail -c 4000 "$WORKDIR/build.txt"; echo
    if ! check_tool_result "$WORKDIR/build.txt"; then
      log "build failed; fetching build log if available"
      plan="$(plan_tool_call "GetBuildLog,XcodeGetBuildLog,BuildLog" "$CONTAINER_WORKSPACE" "$identifier" || true)"
      if [ -n "$plan" ]; then
        code="$(call_tool_with_approval_retry "$session" 7 "$(printf '%s' "$plan" | cut -f1)" "$(printf '%s' "$plan" | cut -f2)" "$WORKDIR/build-log.txt" 300)"
        log "build log: HTTP $code"
        tail -c 8000 "$WORKDIR/build-log.txt"; echo
      fi
      return 1
    fi
    log "build succeeded"
  fi

  curl -s -o /dev/null -w '[smoke] DELETE session: HTTP %{http_code}\n' \
    -X DELETE "$BASE/mcp" -H "Mcp-Session-Id: $session" || true
  log "smoke test finished"
}

main "$@"
