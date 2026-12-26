#!/usr/bin/env bash
# 実Xcode MCP（ヘッドレス）相手のスモークテスト。
# ブリッジが 127.0.0.1:8765 で起動済みである前提で、
# initialize -> notifications/initialized -> tools/list -> tools/call（読み取り系1つ）
# -> ワークスペースを開く -> ビルド、をcurlで実行する。
# ワークスペースはコンテナ側パス（SMOKE_CONTAINER_WORKSPACE）で開き、
# ブリッジのパスマッピングで実パスへ変換されることを確認する。
# 承認待ちが出たら mcp-server status から保留を拾って承認し、リトライする。
# ただし自動承認は既定で無効。SMOKE_AUTO_APPROVE=1 のときは
# SMOKE_AGENT_PATH か SMOKE_REAL_WORKSPACE のどちらかが必須（名前だけでは
# 承認しない）。テスト開始前からあった要求を除き、対象エージェント
# （SMOKE_AGENT_NAME、既定 xcode-mcp-http-bridge。パスは
# SMOKE_REAL_WORKSPACE 配下か SMOKE_AGENT_PATH と一致するもの）と
# 対象フォルダ（subtreeRoot が SMOKE_REAL_WORKSPACE 自体か、
# SMOKE_ALLOWED_FOLDER_ROOTS で明示した許容ルートで、projectName が
# 一致するもの。ホーム等の広範囲ルートは明示されても拒否）と確認できた
# 要求だけを --for-24-hours で承認する。
# 識別できない要求や未知の形式の要求は承認しない。永続承認（--always）は使わない。
# mcp-server status の終了コードとJSON構造（permission等）を確認し、
# 取得失敗は保留0件と区別して扱う（自動承認時は開始前に失敗させる）。
# permittedFolders にワークスペースが入っていても、エージェント承認
# （pendingAgentApprovals）とフォルダ承認（pendingFolderApprovals、
# subtreeRoot が親ディレクトリの場合がある）は別途必要なことがある。
# SMOKE_SKIP_BUILD=1 で開く/ビルドを省略する（モック上流でのローカル確認用）。
# initialize 成功後は、失敗経路でも EXIT トラップでセッションを DELETE して
# 解放する（initialize 自体が失敗した場合は DELETE しない）。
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
# ワークスペースを開く試行回数（初回を含む）とリトライ間隔（秒）。
# ディレクトリを開くと実行先解決で30秒タイムアウトすることがあり、
# その場合だけリトライする（下記 main のコメント参照）。
OPEN_ATTEMPTS="${SMOKE_OPEN_ATTEMPTS:-4}"
OPEN_RETRY_DELAY="${SMOKE_OPEN_RETRY_DELAY:-15}"
AUTO_APPROVE="${SMOKE_AUTO_APPROVE:-0}"
AGENT_NAME="${SMOKE_AGENT_NAME:-xcode-mcp-http-bridge}"
AGENT_PATH="${SMOKE_AGENT_PATH:-}"
# フォルダ承認でワークスペース自体以外に許す subtreeRoot（コロン区切り）。
# 実ログでは subtreeRoot がワークスペースの親になることがあったため、
# 必要な場合だけその親を明示する。ホーム等は smoke.py 側で拒否される。
ALLOWED_FOLDER_ROOTS="${SMOKE_ALLOWED_FOLDER_ROOTS:-}"
# テスト開始前に保留中だった承認idのスナップショット。取得できなければ
# 自動承認はしない（開始前からあった無関係な要求と区別できないため）。
BASELINE_FILE="$WORKDIR/pending-baseline.txt"
BASELINE_CAPTURED=0
mkdir -p "$WORKDIR"

log() { echo "[smoke] $*" >&2; }

# 直近のcurl実行のHTTPステータスと終了コード。コマンド置換で関数を呼ぶと
# サブシェルになって値が戻らないため、post / call_tool_stream は標準出力へ
# 出さずこのグローバルへ入れる。check_tool_result が両方を判定に使う。
LAST_HTTP_CODE=000
LAST_CURL_EXIT=0

# 直近の approve_pending で承認に成功した件数。
APPROVED_COUNT=0

# initialize 成功後のセッションIDと、DELETE 済みかどうか。
# 失敗経路でもセッションを解放するため EXIT トラップから使う。
# initialize 失敗時は空のままなので DELETE しない。
SESSION_ID=""
SESSION_DELETED=0

# セッションを DELETE して解放する（1回だけ）。DELETE 自体が失敗しても
# 元の終了コードは変えない（呼び出し側・トラップ側で維持する）。
cleanup_session() {
  if [ -n "$SESSION_ID" ] && [ "$SESSION_DELETED" != "1" ]; then
    SESSION_DELETED=1
    curl -s -o /dev/null -w '[smoke] DELETE session: HTTP %{http_code}\n' \
      --max-time 30 \
      -X DELETE "$BASE/mcp" -H "Mcp-Session-Id: $SESSION_ID" || true
  fi
}

# EXIT トラップ: 元の終了コードを保存し、セッション解放後も維持する。
cleanup_on_exit() {
  local status=$?
  cleanup_session
  exit "$status"
}
trap cleanup_on_exit EXIT
# 中断時も EXIT トラップ経由でセッションを解放する。
trap 'exit 130' INT
trap 'exit 143' TERM

# 自動承認の設定が対象を特定できる形になっているか確認する。
# SMOKE_AUTO_APPROVE=1 で対象エージェントパスもワークスペースも未設定なら、
# 名前だけで承認することになるため開始前に失敗させる。
validate_auto_approve_config() {
  if [ "$AUTO_APPROVE" = "1" ] && [ -z "$AGENT_PATH" ] && [ -z "$REAL_WORKSPACE" ]; then
    log "SMOKE_AUTO_APPROVE=1 requires SMOKE_AGENT_PATH or SMOKE_REAL_WORKSPACE; refusing to auto-approve by agent name alone"
    return 1
  fi
  return 0
}

# mcp-server status を読み、終了コードを確認して STATUS_JSON に入れる。
# $1: JSONの保存先, $2: stderrの保存先。異常終了・空出力は失敗として
# 返し、保留0件とは区別する（構造の検証は smoke.py 側で行う）。
STATUS_JSON=""
read_mcp_status() {
  local status_exit
  STATUS_JSON="$(xcrun mcp-server status --format json 2>"$2")"
  status_exit=$?
  if [ "$status_exit" != "0" ]; then
    log "xcrun mcp-server status exited with code $status_exit"
    cat "$2" >&2 || true
    STATUS_JSON=""
    return 1
  fi
  if [ -z "$STATUS_JSON" ]; then
    log "xcrun mcp-server status produced no output"
    cat "$2" >&2 || true
    return 1
  fi
  printf '%s\n' "$STATUS_JSON" > "$1"
  return 0
}

# テスト開始前に保留中だった承認idを記録する。承認待ちが起きる前に
# 呼ぶこと。取得に失敗したら BASELINE_CAPTURED=0 のままにし、
# approve_pending は何も承認しない。構造が不正なJSONも取得失敗として
# 扱い、保留0件（空のスナップショットで成功）とは区別する。
capture_pending_baseline() {
  BASELINE_CAPTURED=0
  if ! read_mcp_status "$WORKDIR/mcp-server-status-baseline.json" "$WORKDIR/mcp-server-status-baseline.err"; then
    log "could not read mcp-server status for the approval baseline"
    return 1
  fi
  if printf '%s' "$STATUS_JSON" | python3 "$SMOKE_PY" pending-ids > "$BASELINE_FILE"; then
    BASELINE_CAPTURED=1
    log "approval baseline: $(grep -c . "$BASELINE_FILE" || true) request(s) already pending before the smoke test"
  else
    log "mcp-server status for the approval baseline was not valid (see above); not treating it as zero pending requests"
    return 1
  fi
}

# 保留中の承認のうち、このスモークの対象と確認できたものだけを承認する。
# 自動承認は SMOKE_AUTO_APPROVE=1 のときだけ行う（ローカル実行では既定無効）。
# 永続承認を避けるため --for-24-hours のみ使い、--always へは
# フォールバックしない。1件以上承認できたら終了コード0、それ以外は1。
approve_pending() {
  local ids ids_exit kind id
  APPROVED_COUNT=0
  if [ "$AUTO_APPROVE" != "1" ]; then
    log "auto-approve is disabled (set SMOKE_AUTO_APPROVE=1 to enable); approve the pending request manually via Xcode or 'xcrun mcp-server approve <id> --for-24-hours'"
    return 1
  fi
  if ! validate_auto_approve_config; then
    return 1
  fi
  if [ "$BASELINE_CAPTURED" != "1" ]; then
    log "approval baseline was not captured; refusing to auto-approve (cannot tell pre-existing requests apart)"
    return 1
  fi
  if ! read_mcp_status "$WORKDIR/mcp-server-status.json" "$WORKDIR/mcp-server-status.err"; then
    log "could not read mcp-server status; approving nothing"
    return 1
  fi
  # 対象の判定は scripts/smoke/smoke.py の approvable_requests を参照。
  # 対象外・識別できない要求は理由付きでstderr（ログ）に出て、承認されない。
  # status の構造が不正な場合もここで失敗し、何も承認しない。
  ids="$(printf '%s' "$STATUS_JSON" | python3 "$SMOKE_PY" approvable \
    --baseline "$BASELINE_FILE" \
    --agent-name "$AGENT_NAME" \
    --agent-path "$AGENT_PATH" \
    --real-workspace "$REAL_WORKSPACE" \
    --allowed-folder-roots "$ALLOWED_FOLDER_ROOTS")"
  ids_exit=$?
  if [ "$ids_exit" != "0" ]; then
    log "could not determine approvable requests from mcp-server status (exit $ids_exit); approving nothing"
    return 1
  fi
  while IFS="$(printf '\t')" read -r kind id; do
    [ -n "$id" ] || continue
    log "approving pending $kind request: $id (--for-24-hours)"
    if sudo xcrun mcp-server approve "$id" --for-24-hours; then
      APPROVED_COUNT=$((APPROVED_COUNT + 1))
    else
      log "approve failed for $id (not falling back to --always)"
    fi
  done <<EOF
$ids
EOF
  [ "$APPROVED_COUNT" -gt 0 ]
}

# ツール呼び出し応答が承認待ちエラーかどうか。
# $1: 応答ファイル, $2: リクエストID。
# 実形式: result.isError=true、本文に
# "Xcode is waiting for the user to approve this request; ..."。
# 応答全体の grep ではなく smoke.py の error_kind() で判定する。
# ID一致の最終レスポンスが isError で、かつ承認待ちメッセージを含む
# 場合だけ承認待ちとし、進捗通知・別リクエスト・正常結果中の
# 同じ文字列では誤検出して再実行しない。
is_approval_pending() {
  [ "$(python3 "$SMOKE_PY" error-kind "$1" --request-id "$2")" = "approval" ]
}

# initializeを試み、成功したらセッションIDを標準出力へ出す。
# 承認待ちで失敗する間は承認＋リトライを繰り返す。
# 注意: 標準出力はセッションID専用なので、ログはすべてstderrへ出す。
# LAST_HTTP_CODE / LAST_CURL_EXIT はコマンド置換のサブシェル内でのみ
# 使う（initialize 自体がコマンド置換で呼ばれるため外へは伝わらない）。
initialize() {
  local attempt headers body session
  for attempt in 1 2 3 4 5; do
    headers="$WORKDIR/init-headers.txt"
    body="$WORKDIR/init-body.txt"
    LAST_HTTP_CODE="$(curl -s -o "$body" -D "$headers" -w '%{http_code}' --max-time 90 \
      -X POST "$BASE/mcp" \
      -H 'Content-Type: application/json' \
      -H 'Accept: application/json, text/event-stream' \
      -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"actions-smoke","version":"1"}}}')"
    LAST_CURL_EXIT=$?
    log "initialize attempt $attempt: HTTP $LAST_HTTP_CODE (curl exit $LAST_CURL_EXIT)"
    cat "$body" >&2 || true
    if check_tool_result "$body" 1; then
      session="$(tr -d '\r' < "$headers" | awk 'tolower($0) ~ /^mcp-session-id:/ { sub(/^[^:]*:[[:space:]]*/, ""); print; exit }')"
      if [ -n "$session" ]; then
        printf '%s' "$session"
        return 0
      fi
      log "initialize succeeded but no Mcp-Session-Id header"
    fi
    approve_pending >&2 || true
    sleep 5
  done
  return 1
}

post() {
  # $1: session id, $2: JSON body, $3: 出力ファイル, $4: タイムアウト秒（省略時120）
  # 結果は LAST_HTTP_CODE / LAST_CURL_EXIT に入る。
  LAST_HTTP_CODE="$(curl -s -o "$3" -w '%{http_code}' --max-time "${4:-120}" \
    -X POST "$BASE/mcp" \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -H "Mcp-Session-Id: $1" \
    -d "$2")"
  LAST_CURL_EXIT=$?
}

# tools/callをSSEストリームで実行し、進捗通知をログに出しながら応答を保存する。
# $1: session, $2: id, $3: tool name, $4: arguments JSON, $5: 出力ファイル, $6: タイムアウト秒
# 結果は LAST_HTTP_CODE / LAST_CURL_EXIT に入る。
call_tool_stream() {
  local body
  body="$(python3 "$SMOKE_PY" build-tool-call "$2" "$3" "$4")"
  log "tools/call $3 arguments=$4"
  LAST_HTTP_CODE="$(curl -sN --max-time "$6" -o "$5" -w '%{http_code}' \
    -X POST "$BASE/mcp" \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -H "Mcp-Session-Id: $1" \
    -d "$body")"
  LAST_CURL_EXIT=$?
  # 進捗通知（notifications/progress等）をログへ
  grep -a '"method":"notifications/' "$5" | head -20 >&2 || true
}

# tools/callを実行し、承認待ちエラーなら保留を承認してリトライする。
# 承認はエージェント／フォルダで複数件あり得るため、承認待ちが
# 解消するまで最大 APPROVAL_ATTEMPTS 回試行する。引数は
# call_tool_stream と同じ。最終試行の結果は LAST_HTTP_CODE /
# LAST_CURL_EXIT に入る。
call_tool_with_approval_retry() {
  local attempt
  for attempt in $(seq 1 "$APPROVAL_ATTEMPTS"); do
    call_tool_stream "$@"
    if [ "$LAST_CURL_EXIT" != "0" ] || [ "$LAST_HTTP_CODE" != "200" ] || ! is_approval_pending "$5" "$2"; then
      return 0
    fi
    log "tools/call $3 is waiting for approval (attempt $attempt/$APPROVAL_ATTEMPTS): HTTP $LAST_HTTP_CODE"
    cat "$5" >&2; echo >&2
    if [ "$attempt" -ge "$APPROVAL_ATTEMPTS" ]; then
      log "approval still pending after $APPROVAL_ATTEMPTS attempts"
      return 0
    fi
    if approve_pending >&2; then
      log "approved $APPROVED_COUNT pending request(s); retrying tools/call $3"
    else
      log "no approvable pending request was approved; retrying anyway"
    fi
    sleep 5
  done
}

# tools/listから候補ツールを完全一致で探し、inputSchemaに合わせて引数を
# 組み立てる。部分一致はしない（GetBuildLog 等のビルドを実行しない
# ツールを拾わないため）。
# $1: 候補名（カンマ区切り）, $2: パスとして渡す値, $3: 識別子として渡す値（空可）
# 標準出力: "ツール名<TAB>arguments JSON"。完全一致が無ければ終了コード1、
# 必須引数（識別子等）を埋められなければ呼び出し前エラーとして終了コード3。
plan_tool_call() {
  python3 "$SMOKE_PY" plan-tool-call "$WORKDIR/tools-list.json" "$1" "$2" "$3"
}

# tools/callの最終レスポンスから識別子（tabIdentifier等）を拾う。無ければ空。
# $1: 応答ファイル, $2: リクエストID。進捗通知中の識別子は拾わない。
extract_identifier() {
  python3 "$SMOKE_PY" extract-identifier "$1" --request-id "$2"
}

# 直近のcurl実行が成功条件を満たすか。満たさなければ終了コード1。
# $1: 応答ファイル, $2: リクエストID。条件は curl正常終了・HTTP 200・
# ID一致の最終レスポンス存在・errorなし・result存在・isErrorでないこと
# （scripts/smoke/smoke.py の check_result）。進捗通知だけの応答や
# curlのタイムアウト／途中切断は成功にならない。
check_tool_result() {
  python3 "$SMOKE_PY" check-result "$1" \
    --request-id "$2" \
    --curl-exit "$LAST_CURL_EXIT" \
    --http-code "$LAST_HTTP_CODE"
}

# ビルド結果の判定。check_tool_result の条件に加え、buildResult 等の
# 要約フィールドの文章・短い要約テキスト・構造化データで失敗が示される
# 場合と、成功と確定できない場合に失敗にする（smoke.py の
# check_build_result）。
check_build_result() {
  python3 "$SMOKE_PY" check-build-result "$1" \
    --request-id "$2" \
    --curl-exit "$LAST_CURL_EXIT" \
    --http-code "$LAST_HTTP_CODE"
}

main() {
  validate_auto_approve_config || return 1
  # 承認待ちが起きる前に、開始前から保留中だった要求を記録しておく。
  # 自動承認時はスナップショット取得失敗（status異常終了・構造不正）を
  # 保留0件と区別し、開始前に失敗させる。自動承認でなければ警告のみ。
  if ! capture_pending_baseline; then
    if [ "$AUTO_APPROVE" = "1" ]; then
      log "approval baseline could not be captured; refusing to run with SMOKE_AUTO_APPROVE=1"
      return 1
    fi
    log "WARNING: approval baseline was not captured; continuing without auto-approve"
  fi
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
  # 以降の失敗経路でも EXIT トラップで解放できるよう記録する。
  SESSION_ID="$session"
  log "session: $session"

  post "$session" '{"jsonrpc":"2.0","method":"notifications/initialized"}' "$WORKDIR/initialized-body.txt"
  log "notifications/initialized: HTTP $LAST_HTTP_CODE (curl exit $LAST_CURL_EXIT)"
  if [ "$LAST_CURL_EXIT" != "0" ]; then
    log "notifications/initialized failed: curl exit $LAST_CURL_EXIT"
    return 1
  fi
  case "$LAST_HTTP_CODE" in
    200|202|204) ;;
    *) log "notifications/initialized failed: HTTP $LAST_HTTP_CODE"; cat "$WORKDIR/initialized-body.txt"; return 1 ;;
  esac

  post "$session" '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' "$WORKDIR/tools-list.txt"
  log "tools/list: HTTP $LAST_HTTP_CODE (curl exit $LAST_CURL_EXIT)"
  if ! check_tool_result "$WORKDIR/tools-list.txt" 2; then
    log "tools/list failed (see above)"
    cat "$WORKDIR/tools-list.txt"
    return 1
  fi
  python3 "$SMOKE_PY" extract-response "$WORKDIR/tools-list.txt" --request-id 2 > "$WORKDIR/tools-list.json" \
    || { log "tools/list response had no final response"; cat "$WORKDIR/tools-list.txt"; return 1; }
  python3 "$SMOKE_PY" list-tools "$WORKDIR/tools-list.json" || { log "tools/list response was not parseable"; cat "$WORKDIR/tools-list.txt"; return 1; }

  # 安全な読み取り系ツールを1つ呼ぶ。無ければ警告のみでスキップ。
  local tool
  tool="$(python3 "$SMOKE_PY" pick-readonly-tool "$WORKDIR/tools-list.json")"
  if [ -n "$tool" ]; then
    call_tool_with_approval_retry "$session" 3 "$tool" '{}' "$WORKDIR/tools-call.txt" 120
    log "tools/call $tool: HTTP $LAST_HTTP_CODE (curl exit $LAST_CURL_EXIT)"
    cat "$WORKDIR/tools-call.txt"
    echo
    # ここでの失敗では止めない（後段の開く/ビルドで表面化する）が、
    # エラー内容はログに残す。
    check_tool_result "$WORKDIR/tools-call.txt" 3 || log "WARNING: read-only tools/call $tool failed (see above); continuing"
  else
    log "WARNING: no known read-only tool (XcodeListWindows etc.) in tools/list; skipping tools/call"
  fi

  if [ "${SMOKE_SKIP_BUILD:-0}" != "1" ]; then
    # ワークスペースを開く（コンテナ側パスで指定し、パスマッピングを確認する）
    local plan plan_exit open_tool open_args identifier=""
    plan="$(plan_tool_call "XcodeOpenWorkspace,OpenWorkspace,XcodeOpenProject,OpenProject" "$CONTAINER_WORKSPACE" "")"
    plan_exit=$?
    if [ "$plan_exit" != "0" ]; then
      log "no usable workspace-open tool (exact match / required arguments; see above); workspace was not opened"
      return 1
    fi
    open_tool="$(printf '%s' "$plan" | cut -f1)"
    open_args="$(printf '%s' "$plan" | cut -f2)"
    # XcodeOpenWorkspace の path は .xcworkspace か .xcodeproj を期待するが、
    # Swiftパッケージのディレクトリも認識される。ただし実行先解決
    # （hasResolvedInitialRunDestination）で30秒タイムアウトして isError に
    # なることがある（2026-12-26のActions実行）。Xcode側の状態が進めば
    # 開ける可能性があるため、タイムアウト系エラーのときだけ数回リトライする。
    # Package.swift の直接指定は「Files of type 'Swift Source' cannot be
    # opened outside of a workspace」で開けないことが分かっているため行わない。
    # リトライでも開けない場合は、サンプル用の .xcworkspace / .xcodeproj を
    # リポジトリに用意して開く形を検討すること（ビルド対象が変わるため未導入）。
    local open_attempt open_id open_kind opened=0 next_id
    for open_attempt in $(seq 1 "$OPEN_ATTEMPTS"); do
      open_id=$((3 + open_attempt))
      call_tool_with_approval_retry "$session" "$open_id" "$open_tool" "$open_args" "$WORKDIR/open-workspace.txt" 300
      log "tools/call $open_tool (attempt $open_attempt/$OPEN_ATTEMPTS): HTTP $LAST_HTTP_CODE (curl exit $LAST_CURL_EXIT)"
      cat "$WORKDIR/open-workspace.txt"; echo
      cp "$WORKDIR/open-workspace.txt" "$WORKDIR/open-workspace-attempt$open_attempt.txt"
      if check_tool_result "$WORKDIR/open-workspace.txt" "$open_id"; then
        opened=1
        break
      fi
      open_kind="$(python3 "$SMOKE_PY" error-kind "$WORKDIR/open-workspace.txt" --request-id "$open_id")"
      if [ "$open_kind" = "approval" ]; then
        log "open workspace failed: approval still pending after retries (see error above)"
        return 1
      fi
      if [ "$open_kind" = "timeout" ] && [ "$open_attempt" -lt "$OPEN_ATTEMPTS" ]; then
        log "open workspace timed out resolving the run destination; retrying in ${OPEN_RETRY_DELAY}s"
        sleep "$OPEN_RETRY_DELAY"
        continue
      fi
      log "open workspace failed (error kind: $open_kind; attempt responses in open-workspace-attempt*.txt)"
      return 1
    done
    [ "$opened" = "1" ] || { log "open workspace failed after $OPEN_ATTEMPTS attempts"; return 1; }
    next_id=$((open_id + 1))
    identifier="$(extract_identifier "$WORKDIR/open-workspace.txt" "$open_id")"
    log "workspace identifier: ${identifier:-<none>}"
    if [ -z "$identifier" ]; then
      log "no identifier found in the open-workspace final response; if the build tool requires one, it will fail before being called"
    fi

    # パスマッピング確認: 応答に実パスが漏れていないこと
    if [ -n "$REAL_WORKSPACE" ] && grep -aqF "$REAL_WORKSPACE" "$WORKDIR/open-workspace.txt"; then
      log "WARNING: real path leaked in open response (path mapping reverse conversion may be incomplete)"
    fi

    # ビルド。候補は完全一致のみで、GetBuildLog / BuildSettings のような
    # ビルドを実行しないツールは選ばない。見つからない・必須識別子が
    # 無い場合はビルド未実行として失敗させる。
    local build_tool build_args
    plan="$(plan_tool_call "BuildProject,XcodeBuildProject,Build,XcodeBuild" "$CONTAINER_WORKSPACE" "$identifier")"
    plan_exit=$?
    if [ "$plan_exit" != "0" ]; then
      log "no usable build tool (exact match / required arguments; see above); build was not executed"
      return 1
    fi
    build_tool="$(printf '%s' "$plan" | cut -f1)"
    build_args="$(printf '%s' "$plan" | cut -f2)"
    call_tool_with_approval_retry "$session" "$next_id" "$build_tool" "$build_args" "$WORKDIR/build.txt" "$BUILD_TIMEOUT"
    log "tools/call $build_tool: HTTP $LAST_HTTP_CODE (curl exit $LAST_CURL_EXIT)"
    tail -c 4000 "$WORKDIR/build.txt"; echo
    if ! check_build_result "$WORKDIR/build.txt" "$next_id"; then
      log "build failed; fetching build log if available"
      plan="$(plan_tool_call "GetBuildLog,XcodeGetBuildLog,BuildLog" "$CONTAINER_WORKSPACE" "$identifier" || true)"
      if [ -n "$plan" ]; then
        call_tool_with_approval_retry "$session" $((next_id + 1)) "$(printf '%s' "$plan" | cut -f1)" "$(printf '%s' "$plan" | cut -f2)" "$WORKDIR/build-log.txt" 300
        log "build log: HTTP $LAST_HTTP_CODE (curl exit $LAST_CURL_EXIT)"
        tail -c 8000 "$WORKDIR/build-log.txt"; echo
      fi
      return 1
    fi
    log "build succeeded"
  fi

  # 正常終了でもここで解放する。EXIT トラップと二重には実行されない。
  cleanup_session
  log "smoke test finished"
}

main "$@"
