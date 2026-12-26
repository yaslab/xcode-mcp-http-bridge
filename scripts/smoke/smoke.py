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
                                      候補ツール（完全一致のみ）とinputSchemaに
                                      合わせた引数を "名前<TAB>arguments JSON" で出す。
                                      必須引数（識別子等）を埋められなければ
                                      呼び出し前エラーとして終了コード3
  extract-identifier FILE [--request-id ID]
                                      最終レスポンスから tabIdentifier 等を拾う
                                      （structuredContent → content.text内JSON →
                                      通常テキストの順。無ければ空）
  check-result FILE --request-id ID --curl-exit N --http-code N [--expected-http N]
                                      成功条件（curl正常終了・HTTPステータス・
                                      ID一致の最終レスポンス・errorなし・resultあり・
                                      isErrorでない）を満たさなければ終了コード1
  check-build-result FILE --request-id ID --curl-exit N --http-code N
                                      check-resultに加え、ビルド結果の要約
                                      （buildResult等の文章・短い要約テキスト・
                                      構造化データ）で失敗が示される場合と、
                                      成功と確定できない場合に終了コード1
  pending-ids                         stdinの mcp-server status JSON から
                                      保留中の承認idを1行1件で出す（開始前スナップショット用）。
                                      構造が不正なら0件と区別して終了コード1
  error-kind FILE --request-id ID     最終レスポンスのエラー種別を出す
                                      （none / approval / timeout / other）
  approvable --baseline FILE --agent-name NAME [--agent-path PATH]
             [--real-workspace PATH] [--allowed-folder-roots PATH:...]
                                      stdinの status JSON から、このスモークが
                                      承認してよい保留だけを "種別<TAB>id" で出す。
                                      --agent-path か --real-workspace のどちらか必須
                                      （名前だけでは承認しない）。フォルダは
                                      ワークスペース自体か、明示した許容ルートのみ。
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


_BUILD_SUCCESS_KEYS = {"success", "succeeded", "buildsucceeded", "issuccess", "buildsuccess"}
_BUILD_STATUS_KEYS = {"status", "state", "result", "buildstatus", "buildresult", "outcome"}
_BUILD_FAILURE_VALUES = {
    "failed", "failure", "error", "buildfailed", "unsuccessful",
    "cancelled", "canceled", "buildcancelled", "buildcanceled",
    "aborted", "interrupted", "timeout", "timedout",
}
_BUILD_SUCCESS_VALUES = {
    "success", "succeeded", "successful", "buildsucceeded", "buildsuccessful",
    "buildsuccess", "completedsuccessfully", "passed", "ok", "true", "yes",
}
_BUILD_ERROR_COUNT_KEYS = {"errorcount", "errorscount", "numberoferrors", "builderrorcount"}
# 要約テキストとして判定する上限。ビルドログ全文のような長いテキストは
# 全文検索せず、最後の非空行（"** BUILD SUCCEEDED **" 等の要約行）だけを見る。
_BUILD_SUMMARY_MAX_CHARS = 1000
_BUILD_SUMMARY_MAX_LINES = 3
_BUILD_LAST_LINE_MAX_CHARS = 200


def _classify_build_summary(text):
    """要約文が示す成否を "success" / "failure" / None（判定不能）で返す。

    実Xcodeの BuildProject は buildResult に文章を返す
    （成功時 "The project built successfully."、2026-12-26実測。
    失敗時も文章形式で errors が非空になる見込み）。そのため
    "failed" 等の完全一致だけでなく文章中の語で判定する。
    否定された件数（"0 errors"、"no failures"）は失敗として数えない。
    失敗・キャンセルを示す語は成功を示す語より優先する
    （"built successfully with errors" のような矛盾した要約を
    成功扱いにしないため）。
    """
    normalized = " ".join(text.strip().lower().split())
    if not normalized:
        return None
    exact = re.sub(r"[^a-z]", "", normalized)
    if exact in _BUILD_FAILURE_VALUES or exact in ("false", "no"):
        return "failure"
    if exact in _BUILD_SUCCESS_VALUES:
        return "success"
    normalized = re.sub(
        r"\b(?:no|0|zero)\s+(?:failed|failures?|errors?)\b", "", normalized
    )
    if re.search(r"\b(?:cancelled|canceled|aborted|interrupted)\b", normalized):
        return "failure"
    if re.search(
        r"\b(?:failed|failure|failures|unsuccessful)\b"
        r"|\bdid not succeed\b|\bnot (?:successful|succeed|succeeded)\b"
        r"|\btimed out\b|\btimeout\b",
        normalized,
    ):
        return "failure"
    if re.search(r"\berrors?\b", normalized):
        # "Build completed with errors" 等。0件・無しは上で除去済み。
        return "failure"
    if re.search(
        r"\bsuccessfully\b|\bsucceeded\b|\bsuccessful\b|\bsuccess\b"
        r"|\bpassed\b|^ok$",
        normalized,
    ):
        return "success"
    return None


def _structured_values(result):
    """result の構造化データ候補（structuredContent と content.text 内JSON）。"""
    values = []
    structured = result.get("structuredContent")
    if isinstance(structured, (dict, list)):
        values.append(structured)
    content = result.get("content")
    if isinstance(content, list):
        for item in content:
            if isinstance(item, dict) and isinstance(item.get("text"), str):
                try:
                    parsed = json.loads(item["text"].strip())
                except Exception:
                    continue  # 通常テキストは構造化データではない
                if isinstance(parsed, (dict, list)):
                    values.append(parsed)
    return values


def _plain_texts(result):
    """content.text のうちJSON（dict/list）でない通常テキスト一覧。"""
    texts = []
    content = result.get("content")
    if isinstance(content, list):
        for item in content:
            if not (isinstance(item, dict) and isinstance(item.get("text"), str)):
                continue
            try:
                parsed = json.loads(item["text"].strip())
            except Exception:
                texts.append(item["text"])
                continue
            if not isinstance(parsed, (dict, list)):
                texts.append(item["text"])
    return texts


def _build_verdict(value, path="structuredContent", depth=0):
    """構造化データの判定 (失敗理由一覧, 成功の証拠があるか, 判定不能な要約一覧)。

    判定は buildResult 等の要約フィールドと success / errorCount / errors /
    exitCode のような成否フィールドに限定する。fullLogPath や warnings の
    文章など、要約でないフィールド中の "failed" は検索しない。
    未知の形の要約はここでは失敗にせず判定不能として返し、成功の証拠が
    他に無ければ呼び出し側で失敗にする。
    """
    reasons = []
    unknown = []
    succeeded = False
    if isinstance(value, list):
        for index, item in enumerate(value):
            sub_reasons, sub_succeeded, sub_unknown = _build_verdict(
                item, f"{path}[{index}]", depth + 1
            )
            reasons.extend(sub_reasons)
            succeeded = succeeded or sub_succeeded
            unknown.extend(sub_unknown)
        return reasons, succeeded, unknown
    if not isinstance(value, dict):
        return reasons, succeeded, unknown
    for key, item in value.items():
        normalized = re.sub(r"[^a-z]", "", str(key).lower())
        if normalized in _BUILD_SUCCESS_KEYS:
            if item is True or (
                isinstance(item, str) and _classify_build_summary(item) == "success"
            ):
                succeeded = True
            elif item is False or (
                isinstance(item, str) and _classify_build_summary(item) == "failure"
            ):
                reasons.append(f"build result {path}.{key} is {item!r}")
            elif depth <= 2:
                unknown.append(f"{path}.{key} is {item!r}")
        elif normalized in _BUILD_STATUS_KEYS:
            if isinstance(item, str):
                verdict = _classify_build_summary(item)
                if verdict == "failure":
                    reasons.append(f"build result {path}.{key} is {item!r}")
                elif verdict == "success":
                    succeeded = True
                elif depth <= 2:
                    unknown.append(f"{path}.{key} is {item!r}")
            elif item is True:
                succeeded = True
            elif item is False:
                reasons.append(f"build result {path}.{key} is false")
            elif not isinstance(item, (dict, list)) and depth <= 2:
                unknown.append(f"{path}.{key} is {item!r}")
        elif normalized in _BUILD_ERROR_COUNT_KEYS and isinstance(item, (int, float)):
            if not isinstance(item, bool) and item > 0:
                reasons.append(f"build result {path}.{key} is {item}")
        elif normalized in ("exitcode", "exitstatus") and isinstance(item, int):
            if not isinstance(item, bool):
                if item != 0:
                    reasons.append(f"build result {path}.{key} is {item}")
                else:
                    succeeded = True
        elif normalized == "errors" and isinstance(item, list) and item:
            reasons.append(f"build result {path}.{key} has {len(item)} error(s)")
        if isinstance(item, (dict, list)):
            sub_reasons, sub_succeeded, sub_unknown = _build_verdict(
                item, f"{path}.{key}", depth + 1
            )
            reasons.extend(sub_reasons)
            succeeded = succeeded or sub_succeeded
            unknown.extend(sub_unknown)
    return reasons, succeeded, unknown


def _plain_text_verdict(text):
    """通常テキストの判定 (失敗理由一覧, 成功の証拠があるか, 判定不能な要約一覧)。

    短い要約テキスト（"Build failed" 等）は全文を判定する。ビルドログ
    全文のような長いテキストは全文中の "failed" で誤検出しないよう、
    最後の非空行だけを要約行として判定する。判定できない場合は
    判定不能として返し、成功の証拠が他に無ければ失敗になる。
    """
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    if not lines:
        return [], False, []
    if len(lines) <= _BUILD_SUMMARY_MAX_LINES and len(text) <= _BUILD_SUMMARY_MAX_CHARS:
        summary = text.strip()
    elif len(lines[-1]) <= _BUILD_LAST_LINE_MAX_CHARS:
        summary = lines[-1]
    else:
        return [], False, ["build result text is too long to determine the outcome"]
    verdict = _classify_build_summary(summary)
    if verdict == "failure":
        return [f"build summary text indicates failure: {summary[:200]!r}"], False, []
    if verdict == "success":
        return [], True, []
    return [], False, [f"build summary text is {summary[:200]!r}"]


def check_build_result(text, request_id, curl_exit, http_code, expected_http=200):
    """check_result に加え、ビルドの成否そのものを判定する。

    isError が立っていなくても、buildResult 等の要約フィールドの文章
    （"The project failed to build." 等）、短い要約テキスト
    （"Build failed" 等）、構造化データ（success=false、errors 非空等）が
    失敗を示せば成功扱いにしない。逆に成功の証拠（成功を示す要約、
    success=true、exitCode=0 等）が何も無い場合も、成否判定不能として
    失敗にする（空の結果や未知の形式を成功扱いにしないため）。
    進捗通知や要約でないフィールド、ビルドログ全文中の語は検索しない。
    """
    reasons = check_result(text, request_id, curl_exit, http_code, expected_http)
    payloads, _errors = parse_payloads(text)
    response = final_response(payloads, request_id)
    result = response.get("result") if isinstance(response, dict) else None
    if isinstance(result, dict):
        failures = []
        unknown = []
        succeeded = False
        for value in _structured_values(result):
            sub_failures, sub_succeeded, sub_unknown = _build_verdict(value)
            failures.extend(sub_failures)
            succeeded = succeeded or sub_succeeded
            unknown.extend(sub_unknown)
        for plain in _plain_texts(result):
            sub_failures, sub_succeeded, sub_unknown = _plain_text_verdict(plain)
            failures.extend(sub_failures)
            succeeded = succeeded or sub_succeeded
            unknown.extend(sub_unknown)
        reasons.extend(failures)
        if not failures and not succeeded and not reasons:
            detail = f" ({'; '.join(dict.fromkeys(unknown))})" if unknown else ""
            reasons.append(
                "could not determine whether the build succeeded: "
                f"no recognizable build success indication{detail}"
            )
    # structuredContent と content.text 内JSON の重複で理由を二重に出さない。
    return list(dict.fromkeys(reasons))


APPROVAL_PHRASE = "waiting for the user to approve this request"
TIMEOUT_PHRASES = (
    "hasResolvedInitialRunDestination",
    "operation timed out",
    "timed out waiting",
)


def _all_strings(value):
    """dict/list 中の文字列を再帰的に集める。"""
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for item in value.values():
            yield from _all_strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from _all_strings(item)


def error_kind(text, request_id):
    """最終レスポンスのエラー種別: none / approval / timeout / other。

    判定はリクエストIDに一致する最終レスポンスだけを見る。進捗通知や
    別リクエストのレスポンス中の文字列、isError でない正常結果中の
    文字列では承認待ち・タイムアウトと判定しない（承認待ちの誤検出で
    ツール呼び出しを再実行しないため）。最終レスポンスが isError の
    ときだけ、その本文（content / structuredContent 中の文字列）で
    承認待ち・タイムアウトのメッセージを確認する。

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
    body = "\n".join(_all_strings(result))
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


def cmd_check_result(args, checker=check_result, command="check-result"):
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
            f"usage: {command} FILE --request-id ID --curl-exit N --http-code N [--expected-http N]",
            file=sys.stderr,
        )
        return 2
    reasons = checker(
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


class PlanError(Exception):
    """ツールは見つかったが必須引数を埋められない（呼び出し前エラー）。"""


def plan_tool_call(tools_list, candidates, path_value, id_value):
    """(ツール名, arguments dict) を返す。完全一致する候補が無ければ None。

    部分一致はしない。候補 "Build" が GetBuildLog / BuildSettings のような
    ビルドを実行しないツールを拾って成功扱いになるのを防ぐため、候補は
    実際に呼んでよいツール名を完全な形で列挙すること。
    必須引数（tabIdentifier 等の識別子を含む）を埋められない場合は
    PlanError を投げ、呼び出し前に明確に失敗させる。
    """
    tools = {t.get("name"): t for t in tools_list}
    name = next((c for c in candidates if c in tools), None)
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
        identifier_missing = [
            key
            for key in sorted(missing)
            if "tab" in key.lower() or "identifier" in key.lower() or key.lower().endswith("id")
        ]
        detail = (
            f"required identifier(s) {identifier_missing} not available "
            "(not found in the open-workspace response); "
            if identifier_missing
            else ""
        )
        raise PlanError(
            f"{detail}required argument(s) {sorted(missing)} for {name} "
            "could not be filled; refusing to call it"
        )
    return name, args


def cmd_plan_tool_call(path, candidates_csv, path_value, id_value):
    tools_list = load_tools(path)
    candidates = [c for c in candidates_csv.split(",") if c]
    try:
        planned = plan_tool_call(tools_list, candidates, path_value, id_value)
    except PlanError as e:
        print(f"[smoke] {e}", file=sys.stderr)
        return 3
    if planned is None:
        names = sorted(t.get("name") for t in tools_list if t.get("name"))
        print(
            f"[smoke] no exact match for candidate tool(s) {candidates}",
            file=sys.stderr,
        )
        print("available tools:", ", ".join(names), file=sys.stderr)
        return 1
    name, args = planned
    print(name + "\t" + json.dumps(args))
    return 0


IDENTIFIER_KEYS = ("tabIdentifier", "workspaceIdentifier", "identifier")


def _find_identifier(value):
    """dict/list を再帰的に探し、キー優先順位で識別子を返す（無ければ空）。"""
    for key in IDENTIFIER_KEYS:
        found = _find_identifier_for_key(value, key)
        if found:
            return found
    return ""


def _find_identifier_for_key(value, key):
    if isinstance(value, dict):
        item = value.get(key)
        if isinstance(item, str) and item:
            return item
        if isinstance(item, (int, float)) and not isinstance(item, bool):
            return str(item)
        for nested in value.values():
            found = _find_identifier_for_key(nested, key)
            if found:
                return found
    elif isinstance(value, list):
        for nested in value:
            found = _find_identifier_for_key(nested, key)
            if found:
                return found
    return ""


def extract_identifier(text, request_id=None):
    """最終レスポンスから識別子を拾う（無ければ空）。

    優先順位: result.structuredContent → result.content[].text 内JSON →
    通常テキストへの正規表現。進捗通知など最終レスポンス以外は見ない
    （通知中の別識別子を拾わないため）。request_id 省略時は、method を
    持たず result を持つ最後のペイロードを最終レスポンスとみなす。
    """
    payloads, _errors = parse_payloads(text)
    if request_id is not None:
        response = final_response(payloads, request_id)
    else:
        results = [
            payload
            for payload in payloads
            if "method" not in payload and isinstance(payload.get("result"), dict)
        ]
        response = results[-1] if results else None
    if not isinstance(response, dict):
        return ""
    result = response.get("result")
    if not isinstance(result, dict):
        return ""
    structured = result.get("structuredContent")
    if isinstance(structured, (dict, list)):
        found = _find_identifier(structured)
        if found:
            return found
    plain_texts = []
    content = result.get("content")
    if isinstance(content, list):
        for item in content:
            if not (isinstance(item, dict) and isinstance(item.get("text"), str)):
                continue
            try:
                parsed = json.loads(item["text"].strip())
            except Exception:
                plain_texts.append(item["text"])
                continue
            if isinstance(parsed, (dict, list)):
                found = _find_identifier(parsed)
                if found:
                    return found
            else:
                plain_texts.append(item["text"])
    for plain in plain_texts:
        for key in IDENTIFIER_KEYS[:2]:  # 通常テキストでは汎用すぎる identifier は拾わない
            m = re.search(
                rf'"?{key}"?\s*[:=]\s*"?([A-Za-z0-9][A-Za-z0-9_-]*)', plain
            )
            if m:
                return m.group(1)
    return ""


def cmd_extract_identifier(args):
    positional, options = _parse_options(args, ["--request-id"])
    if positional is None or len(positional) != 1:
        print("usage: extract-identifier FILE [--request-id ID]", file=sys.stderr)
        return 2
    print(extract_identifier(read_text(positional[0]), options["--request-id"] or None))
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


def validate_status(data):
    """mcp-server status JSON の構造を検証し、不正なら理由を返す（正常なら None）。

    error だけのJSONや permission の無いJSONを「保留0件」と誤認しないため、
    permission オブジェクトがあることを確認する。保留要求が無いときは
    pendingAgentApprovals / pendingFolderApprovals キー自体が現れない
    （2026-12-26のActions実行で確認）ので、無ければ空リストとして扱い、
    ある場合はリストであることと各要素の id / status を検証する。
    """
    if not isinstance(data, dict):
        return "status JSON is not an object"
    permission = data.get("permission")
    if not isinstance(permission, dict):
        if "error" in data:
            return f"status JSON contains an error and no permission object: {data['error']!r}"
        return "status JSON has no permission object"
    for key in ("pendingAgentApprovals", "pendingFolderApprovals"):
        if key not in permission:
            continue
        items = permission[key]
        if not isinstance(items, list):
            return f"status JSON permission.{key} is not a list"
        for item in items:
            if not isinstance(item, dict):
                return f"status JSON permission.{key} contains a non-object item"
            if not isinstance(item.get("id"), str) or not item["id"]:
                return f"status JSON permission.{key} item has no id"
            if not isinstance(item.get("status"), str) or not item["status"]:
                return f"status JSON permission.{key} item has no status"
    return None


def pending_ids(data):
    """保留中（status == "pending"）の承認id一覧。開始前スナップショット用。

    構造が不正な場合は ValueError（取得失敗を0件と区別するため）。
    """
    problem = validate_status(data)
    if problem:
        raise ValueError(problem)
    ids = []
    for _label, item in _pending_items(data):
        if item.get("status") == "pending":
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
    if not agent_path and not real_workspace:
        # 名前（とパスの末尾）だけでは同名の別バイナリと区別できない。
        return (
            "neither agent path nor workspace was given; "
            "refusing to approve by name alone"
        )
    if agent_path and not agent_path.startswith("/"):
        return f"expected agent path {agent_path!r} is not absolute"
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
    elif not real_workspace.startswith("/"):
        return f"workspace {real_workspace!r} is not absolute"
    elif not _is_within(path, real_workspace):
        # 既定ではワークスペース配下でビルドされたブリッジだけを対象にする。
        # 別の場所に置いたブリッジは --agent-path で明示すること。
        return f"agent path {path!r} is outside the workspace {real_workspace!r}"
    return None


def _is_broad_root(path, real_workspace):
    """ホーム等、広範囲すぎるルートか。ワークスペース自体は除く。"""
    normalized = _normalize_path(path)
    if normalized == _normalize_path(real_workspace):
        # ワークスペース自体がホームや "/" の場合だけは広範囲として扱う。
        return normalized in ("/", "/Users", "/home", _normalize_path(os.path.expanduser("~")))
    if normalized in ("/", "/Users", "/home", _normalize_path(os.path.expanduser("~"))):
        return True
    # /Users/<user> や /home/<user>（ホーム）など、要素2つ以下は広すぎる。
    return len([c for c in normalized.split("/") if c]) < 3


def _folder_rejection(item, real_workspace, allowed_folder_roots=()):
    """対象フォルダでなければ理由を、対象なら None を返す。

    基本はワークスペース自体（subtreeRoot == ワークスペース）だけを承認する。
    実ログでは subtreeRoot がワークスペースの親になることがあったため、
    親などが必要な場合は allowed_folder_roots で明示したルートだけを
    追加で許す。ホーム等の広範囲ルートは明示されても承認しない。
    """
    if not real_workspace:
        return "real workspace not given; cannot identify folder request"
    if not real_workspace.startswith("/"):
        return f"workspace {real_workspace!r} is not absolute"
    subject = item.get("subject")
    folder = subject.get("folder") if isinstance(subject, dict) else None
    detail = folder.get("_0") if isinstance(folder, dict) else None
    if not isinstance(detail, dict):
        return "unrecognized folder subject shape"
    subtree_root = detail.get("subtreeRoot")
    project_name = detail.get("projectName")
    if not isinstance(subtree_root, str) or not subtree_root.startswith("/"):
        return "subtreeRoot missing or not absolute"
    normalized_root = _normalize_path(subtree_root)
    if _is_broad_root(normalized_root, real_workspace):
        return f"subtreeRoot {subtree_root!r} is too broad (home or wider)"
    if normalized_root != _normalize_path(real_workspace):
        allowed = {_normalize_path(root) for root in allowed_folder_roots if root}
        if normalized_root not in allowed:
            return (
                f"subtreeRoot {subtree_root!r} is neither the workspace itself "
                "nor an explicitly allowed folder root"
            )
        if not _is_within(real_workspace, normalized_root):
            return (
                f"allowed subtreeRoot {subtree_root!r} does not contain "
                f"workspace {real_workspace!r}"
            )
    if project_name != os.path.basename(_normalize_path(real_workspace)):
        return f"projectName {project_name!r} != workspace name"
    return None


def approvable_requests(
    data, baseline_ids, agent_name, agent_path, real_workspace, allowed_folder_roots=()
):
    """承認してよい保留 [(種別, id), ...] と、除いたもの [(種別, id, 理由), ...]。

    テスト開始前から存在した要求（baseline_ids）、対象エージェント／
    対象フォルダと確認できない要求、未知の形式の要求は承認しない。
    status の構造が不正な場合は ValueError（取得失敗を0件と区別するため）。
    """
    problem = validate_status(data)
    if problem:
        raise ValueError(problem)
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
            reason = _folder_rejection(item, real_workspace, allowed_folder_roots)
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
    try:
        ids = pending_ids(data)
    except ValueError as e:
        # 取得・構造の失敗。保留0件（空出力・終了コード0）と区別する。
        print(f"[smoke] mcp-server status is invalid: {e}", file=sys.stderr)
        return 1
    for request_id in ids:
        print(request_id)
    return 0


def cmd_approvable(args):
    options = {
        "--baseline": "",
        "--agent-name": "",
        "--agent-path": "",
        "--real-workspace": "",
        "--allowed-folder-roots": "",
    }
    it = iter(args)
    for arg in it:
        if arg not in options:
            print(f"unknown option: {arg}", file=sys.stderr)
            return 2
        options[arg] = next(it, "")
    if not options["--agent-name"]:
        print("--agent-name is required", file=sys.stderr)
        return 2
    if not options["--agent-path"] and not options["--real-workspace"]:
        print(
            "[smoke] --agent-path or --real-workspace is required; "
            "refusing to auto-approve by agent name alone",
            file=sys.stderr,
        )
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
    allowed_folder_roots = [
        root for root in options["--allowed-folder-roots"].split(":") if root
    ]
    try:
        approved, skipped = approvable_requests(
            data,
            baseline_ids,
            options["--agent-name"],
            options["--agent-path"],
            options["--real-workspace"],
            allowed_folder_roots,
        )
    except ValueError as e:
        print(f"[smoke] mcp-server status is invalid: {e}; approving nothing", file=sys.stderr)
        return 1
    for label, request_id, reason in skipped:
        print(f"[smoke] not approving {label} request {request_id}: {reason}", file=sys.stderr)
    for label, request_id in approved:
        print(label + "\t" + request_id)
    return 0


def cmd_build_tool_call(request_id, name, args_json):
    try:
        request_id_value = int(request_id)
    except ValueError:
        request_id_value = request_id
    try:
        arguments = json.loads(args_json) if args_json else {}
    except json.JSONDecodeError as e:
        print(f"[smoke] invalid tool arguments JSON: {e}", file=sys.stderr)
        return 2
    if not isinstance(arguments, dict):
        print("[smoke] tool arguments must be a JSON object", file=sys.stderr)
        return 2
    print(json.dumps({"jsonrpc": "2.0", "id": request_id_value, "method": "tools/call", "params": {"name": name, "arguments": arguments}}))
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
    if command == "extract-identifier":
        return cmd_extract_identifier(args)
    if command == "check-result":
        return cmd_check_result(args)
    if command == "check-build-result":
        return cmd_check_result(args, checker=check_build_result, command="check-build-result")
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
