#!/usr/bin/env python3
"""スモークテスト（scripts/xcode-mcp-smoke.sh）のPython部分。

シェルに埋め込むとLinuxで単体検証できないため、ここへ分離した。
テストは同ディレクトリの test_smoke.py（`python3 -m unittest discover -s scripts/smoke`）。

サブコマンド:
  build-tool-call ID NAME ARGS_JSON   tools/call のJSON-RPCリクエストを出す
  extract-json FILE                   SSE応答から最後のJSONペイロードを出す
  list-tools FILE                     tools/list結果（JSON）のツール一覧を出す
  pick-readonly-tool FILE             安全な読み取り系ツール名を出す（無ければ空）
  plan-tool-call FILE CANDIDATES PATH IDVALUE
                                      候補ツールとinputSchemaに合わせた引数を
                                      "名前<TAB>arguments JSON" で出す
  extract-identifier FILE             応答から tabIdentifier 等を拾う（無ければ空）
  check-result FILE                   tools/call応答がエラーなら終了コード1
  pending-approvals                   stdinの mcp-server status JSON から
                                      保留中の承認を "種別<TAB>id" で出す
"""

import json
import re
import sys


def read_text(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def last_json_payload(text):
    last = ""
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("data:"):
            payload = line[5:].strip()
            if payload:
                last = payload
        elif line.startswith("{"):
            last = line
    return last


def cmd_build_tool_call(request_id, name, args_json):
    print(json.dumps({
        "jsonrpc": "2.0",
        "id": int(request_id),
        "method": "tools/call",
        "params": {"name": name, "arguments": json.loads(args_json)},
    }))
    return 0


def cmd_extract_json(path):
    print(last_json_payload(read_text(path)))
    return 0


def load_tools(path):
    data = json.loads(read_text(path))
    return data.get("result", {}).get("tools", [])


def cmd_list_tools(path):
    tools = load_tools(path)
    print(f"[smoke] tools: {len(tools)}")
    for tool in tools:
        print(" -", tool.get("name"))
    return 0


def cmd_pick_readonly_tool(path):
    names = [t.get("name") for t in load_tools(path)]
    for candidate in ("XcodeListWindows", "XcodeListWorkspaces"):
        if candidate in names:
            print(candidate)
            break
    return 0


def plan_tool_call(tools_list, candidates, path_value, id_value):
    """(ツール名, arguments dict) を返す。候補が無ければ None。"""
    tools = {t.get("name"): t for t in tools_list}
    name = next((c for c in candidates if c in tools), None)
    if name is None:
        # 部分一致でも探す（例: BuildProject / XcodeBuildProject）
        for candidate in candidates:
            hit = [n for n in tools if n and candidate.lower() in n.lower()]
            if hit:
                name = sorted(hit, key=len)[0]
                break
    if name is None:
        return None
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
    return name, args


def cmd_plan_tool_call(path, candidates_csv, path_value, id_value):
    tools_list = load_tools(path)
    candidates = [c for c in candidates_csv.split(",") if c]
    planned = plan_tool_call(tools_list, candidates, path_value, id_value)
    if planned is None:
        names = sorted(t.get("name") for t in tools_list if t.get("name"))
        print("available tools:", ", ".join(names), file=sys.stderr)
        return 1
    name, args = planned
    print(name + "\t" + json.dumps(args))
    return 0


def extract_identifier(text):
    m = re.search(r'"(?:tabIdentifier|workspaceIdentifier|identifier)"\s*:\s*"([^"]+)"', text)
    if not m:
        m = re.search(r"tabIdentifier:\s*([0-9A-Fa-f-]{36})", text)
    return m.group(1) if m else ""


def cmd_extract_identifier(path):
    print(extract_identifier(read_text(path)))
    return 0


def cmd_check_result(path):
    try:
        data = json.loads(last_json_payload(read_text(path)))
    except Exception:
        print("[smoke] response not parseable", file=sys.stderr)
        return 1
    if "error" in data:
        print("[smoke] JSON-RPC error:", json.dumps(data["error"])[:500], file=sys.stderr)
        return 1
    result = data.get("result") or {}
    if result.get("isError"):
        print("[smoke] tool returned isError:", json.dumps(result)[:800], file=sys.stderr)
        return 1
    return 0


UUID_RE = re.compile(
    r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
)


def pending_approvals(data):
    """status JSONから保留中の承認 [(種別, id), ...] を拾う。

    実形式（2026-12-26のActions実行で確認）:
      permission.pendingAgentApprovals[{id, status:"pending", subject:{agent:...}}]
      permission.pendingFolderApprovals[{id, status:"pending", subject:{folder:{_0:{subtreeRoot}}}}]
      permission.permittedFolders[{id, subtreeRoot}]  <- 許可済み。承認対象ではない
    permittedFolders にワークスペースがあっても、エージェント承認と
    フォルダ承認（subtreeRootが親ディレクトリ）が別途保留になる。
    まずこの2配列のidだけを拾い、形が変わって拾えなければ
    pending/request系キー配下のUUIDへフォールバックする
    （permitted* 配下はどちらでも拾わない）。
    """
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
                if UUID_RE.fullmatch(node):
                    found.append(("pending", node))

        walk(data)
    seen = set()
    result = []
    for label, request_id in found:
        if request_id not in seen:
            seen.add(request_id)
            result.append((label, request_id))
    return result


def cmd_pending_approvals():
    try:
        data = json.load(sys.stdin)
    except Exception:
        return 0
    for label, request_id in pending_approvals(data):
        print(label + "\t" + request_id)
    return 0


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    command, args = argv[1], argv[2:]
    if command == "build-tool-call" and len(args) == 3:
        return cmd_build_tool_call(*args)
    if command == "extract-json" and len(args) == 1:
        return cmd_extract_json(*args)
    if command == "list-tools" and len(args) == 1:
        return cmd_list_tools(*args)
    if command == "pick-readonly-tool" and len(args) == 1:
        return cmd_pick_readonly_tool(*args)
    if command == "plan-tool-call" and len(args) == 4:
        return cmd_plan_tool_call(*args)
    if command == "extract-identifier" and len(args) == 1:
        return cmd_extract_identifier(*args)
    if command == "check-result" and len(args) == 1:
        return cmd_check_result(*args)
    if command == "pending-approvals" and not args:
        return cmd_pending_approvals()
    print(f"unknown command or bad arguments: {argv[1:]}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
