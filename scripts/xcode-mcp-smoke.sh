#!/usr/bin/env bash
# 実Xcode MCP（ヘッドレス）相手のスモークテスト。
# ブリッジが 127.0.0.1:8765 で起動済みである前提で、
# initialize -> notifications/initialized -> tools/list -> tools/call（読み取り系1つ）
# をcurlで実行する。承認待ちが出たら mcp-server status から保留を拾って承認し、リトライする。
set -u

BASE="${BRIDGE_URL:-http://127.0.0.1:8765}"
WORKDIR="${SMOKE_WORKDIR:-$PWD}"
mkdir -p "$WORKDIR"

log() { echo "[smoke] $*" >&2; }

# 保留中の承認リクエストをすべて承認する。未署名では --always が通らない
# 可能性があるため、失敗したら --for-24-hours にフォールバックする。
approve_pending() {
  local status_json ids id
  status_json="$(xcrun mcp-server status --format json 2>/dev/null || true)"
  [ -n "$status_json" ] || return 0
  echo "$status_json" > "$WORKDIR/mcp-server-status.json"
  # status JSONの実形式: permission.permittedFolders[{id, subtreeRoot}] 等。
  # 許可済み（permitted*）配下のidは保留ではないので拾わない。
  # 保留リクエストの正確な形は未確認のため、pending/request系キー配下の
  # UUIDだけを拾う。拾えなくてもスモークは続行する。
  ids="$(printf '%s' "$status_json" | python3 -c '
import json, re, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
found = []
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
            found.append(node)
walk(data)
print("\n".join(dict.fromkeys(found)))
' 2>/dev/null || true)"
  for id in $ids; do
    log "approving pending request: $id"
    if ! sudo xcrun mcp-server approve "$id" --always; then
      log "--always failed (unsigned bridge?), falling back to --for-24-hours"
      sudo xcrun mcp-server approve "$id" --for-24-hours || log "approve failed for $id"
    fi
  done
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
    approve_pending
    sleep 5
  done
  return 1
}

post() {
  # $1: session id, $2: JSON body, $3: 出力ファイル
  curl -s -o "$3" -w '%{http_code}' --max-time 120 \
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
    code="$(post "$session" "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"$tool\",\"arguments\":{}}}" "$WORKDIR/tools-call.txt")"
    log "tools/call $tool: HTTP $code"
    cat "$WORKDIR/tools-call.txt"
    echo
  else
    log "WARNING: no known read-only tool (XcodeListWindows etc.) in tools/list; skipping tools/call"
  fi

  curl -s -o /dev/null -w '[smoke] DELETE session: HTTP %{http_code}\n' \
    -X DELETE "$BASE/mcp" -H "Mcp-Session-Id: $session" || true
  log "smoke test finished"
}

main "$@"
