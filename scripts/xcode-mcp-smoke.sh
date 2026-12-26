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
# Python部分は scripts/smoke/smoke.py に分離してある。単体テストは
#   python3 -m unittest discover -s scripts/smoke
# でLinuxでも実行できる。
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SMOKE_PY="$SCRIPT_DIR/smoke/smoke.py"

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
  # 保留の拾い方は scripts/smoke/smoke.py の pending_approvals を参照。
  ids="$(printf '%s' "$status_json" | python3 "$SMOKE_PY" pending-approvals 2>/dev/null || true)"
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
  python3 "$SMOKE_PY" extract-json "$1"
}


# tools/callをSSEストリームで実行し、進捗通知をログに出しながら応答を保存する。
# $1: session, $2: id, $3: tool name, $4: arguments JSON, $5: 出力ファイル, $6: タイムアウト秒
call_tool_stream() {
  local body
  body="$(python3 "$SMOKE_PY" build-tool-call "$2" "$3" "$4")"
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
  python3 "$SMOKE_PY" plan-tool-call "$WORKDIR/tools-list.json" "$1" "$2" "$3"
}

# tools/call応答から識別子らしき値（tabIdentifier等）を拾う。無ければ空。
extract_identifier() {
  python3 "$SMOKE_PY" extract-identifier "$1"
}

# tools/call応答がエラーかどうか。エラーなら終了コード1。
check_tool_result() {
  python3 "$SMOKE_PY" check-result "$1"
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
  python3 "$SMOKE_PY" list-tools "$WORKDIR/tools-list.json" || { log "tools/list response was not parseable"; cat "$WORKDIR/tools-list.txt"; return 1; }

  # 安全な読み取り系ツールを1つ呼ぶ。無ければ警告のみでスキップ。
  local tool
  tool="$(python3 "$SMOKE_PY" pick-readonly-tool "$WORKDIR/tools-list.json")"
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
