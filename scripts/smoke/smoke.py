#!/usr/bin/env python3
"""スモークテスト（scripts/xcode-mcp-smoke.sh）のPython部分。

シェルに埋め込むとLinuxで単体検証できないため、ここへ分離した。
テストは同ディレクトリの test_smoke.py（`python3 -m unittest discover -s scripts/smoke`）。

サブコマンド:
  build-tool-call ID NAME ARGS_JSON   tools/call のJSON-RPCリクエストを出す
  extract-response FILE --request-id ID
                                      SSE応答からID一致の最終レスポンスJSONを出す
  list-tools FILE                     tools/list結果（JSON）のツール一覧を出す
  pick-readonly-tool FILE             安全な読み取り系ツール名を出す（無ければ空）
  plan-tool-call FILE CANDIDATES PATH IDVALUE
                                      候補ツールとinputSchemaに合わせた引数を
                                      "名前<TAB>arguments JSON" で出す
  extract-identifier FILE             応答から tabIdentifier 等を拾う（無ければ空）
  check-result FILE --request-id ID --curl-exit N --http-code N [--expected-http N]
                                      成功条件（curl正常終了・HTTPステータス・
                                      ID一致の最終レスポンス・errorなし・resultあり・
                                      isErrorでない）を満たさなければ終了コード1
  pending-ids                         stdinの mcp-server status JSON から
                                      保留中の承認idを1行1件で出す（開始前スナップショット用）
  error-kind FILE --request-id ID     最終レスポンスのエラー種別を出す
                                      （none / approval / timeout / other）
  approvable --baseline FILE --agent-name NAME [--agent-path PATH]
             --real-workspace PATH
                                      stdinの status JSON から、このスモークが
                                      承認してよい保留だけを "種別<TAB>id" で出す。
                                      対象外・識別できないものは理由をstderrに出して除く
"""

import json
import os
import re
import sys


def read_text(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def parse_payloads(text):
    """SSE（または素のJSON行）応答からJSONペイロード一覧を取り出す。

    戻り値は (dictの一覧, パースできなかったペイロードの一覧)。
    keep-aliveコメントや空のdata:は無視する。途中で切れたJSONは
    パースエラーとして返す（成功扱いにしないため）。
    """
    payloads, errors = [], []
    data_lines = []

    def flush():
        if not data_lines:
            return
        payload = "\n".join(data_lines).strip()
        data_lines.clear()
        if not payload:
            return
        try:
            parsed = json.loads(payload)
        except Exception:
            errors.append(payload)
            return
        if isinstance(parsed, dict):
            payloads.append(parsed)
        else:
            errors.append(payload)

    for line in text.splitlines():
        if line.startswith("data:"):
            value = line[5:]
            if value.startswith(" "):
                value = value[1:]
            data_lines.append(value)
        elif line == "":
            flush()
        elif line.startswith(":"):
            continue  # keep-aliveコメント
        elif line.startswith("{"):
            flush()
            data_lines.append(line)
            flush()
        # event: / id: / retry: などは無視する
    flush()
    return payloads, errors


def final_response(payloads, request_id):
    """リクエストIDに一致する最終レスポンス（resultかerrorを持つもの）。

    進捗通知（notifications/progress等、methodを持つ）は対象にしない。
    """
    matches = [
        payload
        for payload in payloads
        if "method" not in payload
        and str(payload.get("id")) == str(request_id)
        and ("result" in payload or "error" in payload)
    ]
    return matches[-1] if matches else None


def check_result(text, request_id, curl_exit, http_code, expected_http=200):
    """成功条件を満たさない理由の一覧を返す。空なら成功。

    条件: curl正常終了、HTTPステータスが期待値、リクエストID一致の
    最終レスポンスが存在、errorなし、result存在、isErrorでないこと。
    進捗通知だけの応答や途中切断は成功にならない。
    """
    reasons = []
    if curl_exit != 0:
        reasons.append(f"curl exited with code {curl_exit} (timeout or truncated transfer?)")
    if http_code != expected_http:
        reasons.append(f"HTTP status {http_code}, expected {expected_http}")
    payloads, errors = parse_payloads(text)
    if errors:
        reasons.append(f"{len(errors)} unparseable payload(s) in response (truncated?): {errors[0][:200]!r}")
    response = final_response(payloads, request_id)
    if response is None:
        seen = [
            payload.get("method") or f"id={payload.get('id')!r}"
            for payload in payloads
        ]
        reasons.append(
            f"no final response for request id {request_id} (saw: {seen or 'nothing'})"
        )
        return reasons
    if "error" in response:
        reasons.append(f"JSON-RPC error: {json.dumps(response['error'])[:500]}")
    result = response.get("result")
    if not isinstance(result, dict):
        reasons.append("final response has no result object")
    elif result.get("isError"):
        reasons.append(f"tool returned isError: {json.dumps(result)[:800]}")
    return reasons


APPROVAL_PHRASE = "waiting for the user to approve this request"
TIMEOUT_PHRASES = (
    "hasResolvedInitialRunDestination",
    "operation timed out",
    "timed out waiting",
)


def error_kind(text, request_id):
    """最終レスポンスのエラー種別: none / approval / timeout / other。

    ワークスペースを開く際、Swiftパッケージのディレクトリは認識されるが
    実行先解決（hasResolvedInitialRunDestination）で30秒タイムアウトする
    ことがある（2026-12-26のActions実行）。その場合はリトライで開ける
    可能性があるため、他のエラーと区別する。
    """
    payloads, _errors = parse_payloads(text)
    response = final_response(payloads, request_id)
    if response is None:
        return "other"
    if "error" in response:
        return "other"
    result = response.get("result")
    if not isinstance(result, dict) or not result.get("isError"):
        return "none"
    content = result.get("content")
    texts = []
    if isinstance(content, list):
        for item in content:
            if isinstance(item, dict) and isinstance(item.get("text"), str):
                texts.append(item["text"])
    body = "\n".join(texts) or json.dumps(result)
    if APPROVAL_PHRASE in body:
        return "approval"
    if any(phrase in body for phrase in TIMEOUT_PHRASES):
        return "timeout"
    return "other"


def cmd_error_kind(args):
    positional, options = _parse_options(args, ["--request-id"])
    if positional is None or len(positional) != 1 or not options["--request-id"]:
        print("usage: error-kind FILE --request-id ID", file=sys.stderr)
        return 2
    print(error_kind(read_text(positional[0]), options["--request-id"]))
    return 0


def _parse_options(args, known):
    options = dict.fromkeys(known, "")
    positional = []
    it = iter(args)
    for arg in it:
        if arg in known:
            options[arg] = next(it, "")
        elif arg.startswith("--"):
            return None, None
        else:
            positional.append(arg)
    return positional, options


def cmd_extract_response(args):
    positional, options = _parse_options(args, ["--request-id"])
    if positional is None or len(positional) != 1 or not options["--request-id"]:
        print("usage: extract-response FILE --request-id ID", file=sys.stderr)
        return 2
    payloads, _errors = parse_payloads(read_text(positional[0]))
    response = final_response(payloads, options["--request-id"])
    if response is None:
        print(f"[smoke] no final response for request id {options['--request-id']}", file=sys.stderr)
        return 1
    print(json.dumps(response))
    return 0


def cmd_check_result(args):
    positional, options = _parse_options(
        args, ["--request-id", "--curl-exit", "--http-code", "--expected-http"]
    )
    if (
        positional is None
        or len(positional) != 1
        or not options["--request-id"]
        or not options["--curl-exit"]
        or not options["--http-code"]
    ):
        print(
            "usage: check-result FILE --request-id ID --curl-exit N --http-code N [--expected-http N]",
            file=sys.stderr,
        )
        return 2
    reasons = check_result(
        read_text(positional[0]),
        options["--request-id"],
        int(options["--curl-exit"]),
        int(options["--http-code"]),
        int(options["--expected-http"] or 200),
    )
    for reason in reasons:
        print(f"[smoke] check failed: {reason}", file=sys.stderr)
    return 1 if reasons else 0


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


def _pending_items(data):
    """既知の2配列から (種別, item) を列挙する。未知の形式は拾わない。

    実形式（2026-12-26のActions実行で確認）:
      permission.pendingAgentApprovals[].subject.agent._0.{name, trust.unsigned.path}
      permission.pendingFolderApprovals[].subject.folder._0.{projectName, subtreeRoot}
      permission.permittedFolders[{id, subtreeRoot}]  <- 許可済み。承認対象ではない
    以前は形が変わった場合に pending/request系キー配下のUUIDを無条件に
    拾っていたが、無関係な承認要求まで承認しかねないため廃止した。
    """
    if not isinstance(data, dict):
        return
    permission = data.get("permission")
    if not isinstance(permission, dict):
        return
    for key, label in (("pendingAgentApprovals", "agent"), ("pendingFolderApprovals", "folder")):
        items = permission.get(key)
        if not isinstance(items, list):
            continue
        for item in items:
            if isinstance(item, dict):
                yield label, item


def pending_ids(data):
    """保留中（status == "pending"）の承認id一覧。開始前スナップショット用。"""
    ids = []
    for _label, item in _pending_items(data):
        if item.get("status") == "pending" and isinstance(item.get("id"), str):
            ids.append(item["id"])
    return ids


def _normalize_path(path):
    return os.path.normpath(path) if isinstance(path, str) and path else ""


def _is_within(path, root):
    """path が root 自身かその配下か（パス要素単位）。どちらも絶対パス前提。"""
    path, root = _normalize_path(path), _normalize_path(root)
    if not path.startswith("/") or not root.startswith("/"):
        return False
    return path == root or path.startswith(root.rstrip("/") + "/")


def _agent_rejection(item, agent_name, agent_path, real_workspace):
    """対象エージェントでなければ理由を、対象なら None を返す。"""
    subject = item.get("subject")
    agent = subject.get("agent") if isinstance(subject, dict) else None
    detail = agent.get("_0") if isinstance(agent, dict) else None
    if not isinstance(detail, dict):
        return "unrecognized agent subject shape"
    if detail.get("name") != agent_name:
        return f"agent name {detail.get('name')!r} != {agent_name!r}"
    trust = detail.get("trust")
    unsigned = trust.get("unsigned") if isinstance(trust, dict) else None
    path = unsigned.get("path") if isinstance(unsigned, dict) else None
    if not isinstance(path, str) or not path:
        # 署名済み等でパスを確認できない形は識別できないものとして承認しない。
        return "agent path not present in trust.unsigned.path"
    if os.path.basename(path) != agent_name:
        return f"agent path basename {os.path.basename(path)!r} != {agent_name!r}"
    if agent_path:
        if _normalize_path(path) != _normalize_path(agent_path):
            return f"agent path {path!r} != expected {agent_path!r}"
    elif real_workspace and not _is_within(path, real_workspace):
        # 既定ではワークスペース配下でビルドされたブリッジだけを対象にする。
        # 別の場所に置いたブリッジは --agent-path で明示すること。
        return f"agent path {path!r} is outside the workspace {real_workspace!r}"
    return None


def _folder_rejection(item, real_workspace):
    """対象フォルダでなければ理由を、対象なら None を返す。"""
    if not real_workspace:
        return "real workspace not given; cannot identify folder request"
    subject = item.get("subject")
    folder = subject.get("folder") if isinstance(subject, dict) else None
    detail = folder.get("_0") if isinstance(folder, dict) else None
    if not isinstance(detail, dict):
        return "unrecognized folder subject shape"
    subtree_root = detail.get("subtreeRoot")
    project_name = detail.get("projectName")
    if not isinstance(subtree_root, str) or not subtree_root.startswith("/"):
        return "subtreeRoot missing or not absolute"
    # "/" や単一要素のルートは広すぎるため対象にしない。
    if len([c for c in _normalize_path(subtree_root).split("/") if c]) < 2:
        return f"subtreeRoot {subtree_root!r} is too broad"
    if not _is_within(real_workspace, subtree_root):
        return f"subtreeRoot {subtree_root!r} does not contain workspace {real_workspace!r}"
    if project_name != os.path.basename(_normalize_path(real_workspace)):
        return f"projectName {project_name!r} != workspace name"
    return None


def approvable_requests(data, baseline_ids, agent_name, agent_path, real_workspace):
    """承認してよい保留 [(種別, id), ...] と、除いたもの [(種別, id, 理由), ...]。

    テスト開始前から存在した要求（baseline_ids）、対象エージェント／
    対象フォルダと確認できない要求、未知の形式の要求は承認しない。
    """
    approved, skipped = [], []
    seen = set()
    for label, item in _pending_items(data):
        request_id = item.get("id")
        if not isinstance(request_id, str) or not request_id:
            skipped.append((label, repr(request_id), "id missing"))
            continue
        if request_id in seen:
            continue
        seen.add(request_id)
        if item.get("status") != "pending":
            skipped.append((label, request_id, f"status is {item.get('status')!r}, not pending"))
            continue
        if request_id in baseline_ids:
            skipped.append((label, request_id, "already pending before the smoke test started"))
            continue
        if label == "agent":
            reason = _agent_rejection(item, agent_name, agent_path, real_workspace)
        else:
            reason = _folder_rejection(item, real_workspace)
        if reason:
            skipped.append((label, request_id, reason))
        else:
            approved.append((label, request_id))
    return approved, skipped


def _load_status_stdin():
    try:
        return json.load(sys.stdin)
    except Exception:
        return None


def cmd_pending_ids():
    data = _load_status_stdin()
    if data is None:
        print("[smoke] mcp-server status was not parseable JSON", file=sys.stderr)
        return 1
    for request_id in pending_ids(data):
        print(request_id)
    return 0


def cmd_approvable(args):
    options = {"--baseline": "", "--agent-name": "", "--agent-path": "", "--real-workspace": ""}
    it = iter(args)
    for arg in it:
        if arg not in options:
            print(f"unknown option: {arg}", file=sys.stderr)
            return 2
        options[arg] = next(it, "")
    if not options["--agent-name"]:
        print("--agent-name is required", file=sys.stderr)
        return 2
    baseline_ids = set()
    if options["--baseline"]:
        try:
            with open(options["--baseline"], encoding="utf-8") as f:
                baseline_ids = {line.strip() for line in f if line.strip()}
        except OSError as e:
            print(f"[smoke] cannot read baseline file: {e}", file=sys.stderr)
            return 1
    data = _load_status_stdin()
    if data is None:
        print("[smoke] mcp-server status was not parseable JSON; approving nothing", file=sys.stderr)
        return 1
    approved, skipped = approvable_requests(
        data,
        baseline_ids,
        options["--agent-name"],
        options["--agent-path"],
        options["--real-workspace"],
    )
    for label, request_id, reason in skipped:
        print(f"[smoke] not approving {label} request {request_id}: {reason}", file=sys.stderr)
    for label, request_id in approved:
        print(label + "\t" + request_id)
    return 0


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    command, args = argv[1], argv[2:]
    if command == "build-tool-call" and len(args) == 3:
        return cmd_build_tool_call(*args)
    if command == "extract-response":
        return cmd_extract_response(args)
    if command == "list-tools" and len(args) == 1:
        return cmd_list_tools(*args)
    if command == "pick-readonly-tool" and len(args) == 1:
        return cmd_pick_readonly_tool(*args)
    if command == "plan-tool-call" and len(args) == 4:
        return cmd_plan_tool_call(*args)
    if command == "extract-identifier" and len(args) == 1:
        return cmd_extract_identifier(*args)
    if command == "check-result":
        return cmd_check_result(args)
    if command == "error-kind":
        return cmd_error_kind(args)
    if command == "pending-ids" and not args:
        return cmd_pending_ids()
    if command == "approvable":
        return cmd_approvable(args)
    print(f"unknown command or bad arguments: {argv[1:]}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
