#!/usr/bin/env python3
"""scripts/smoke/smoke.py の単体テスト。Linuxでも実行できる。

  python3 -m unittest discover -s scripts/smoke
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import smoke  # noqa: E402


TOOLS = [
    {"name": "XcodeListWindows", "inputSchema": {"type": "object", "properties": {}}},
    {
        "name": "XcodeOpenWorkspace",
        "inputSchema": {
            "type": "object",
            "properties": {"path": {"type": "string"}},
            "required": ["path"],
        },
    },
    {
        "name": "BuildProject",
        "inputSchema": {
            "type": "object",
            "properties": {
                "tabIdentifier": {"type": "string"},
                "buildForTesting": {"type": "boolean"},
                "configuration": {"type": "string", "enum": ["Debug", "Release"]},
            },
            "required": ["tabIdentifier", "buildForTesting", "configuration"],
        },
    },
]


class BuildToolCallTest(unittest.TestCase):
    def test_builds_json_rpc_request(self):
        import contextlib
        import io

        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = smoke.cmd_build_tool_call("7", "BuildProject", '{"tabIdentifier": "t1"}')
        self.assertEqual(code, 0)
        self.assertEqual(
            json.loads(out.getvalue()),
            {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "BuildProject", "arguments": {"tabIdentifier": "t1"}}},
        )


class PlanToolCallTest(unittest.TestCase):
    def test_exact_name_and_path_arg(self):
        name, args = smoke.plan_tool_call(
            TOOLS, ["XcodeOpenWorkspace", "OpenWorkspace"], "/workspaces/repo", ""
        )
        self.assertEqual(name, "XcodeOpenWorkspace")
        self.assertEqual(args, {"path": "/workspaces/repo"})

    def test_partial_match_is_not_used(self):
        # 完全一致のみ。候補 "OpenWorkspace" は XcodeOpenWorkspace を拾わない。
        self.assertIsNone(
            smoke.plan_tool_call(TOOLS, ["OpenWorkspace"], "/workspaces/repo", "")
        )

    def test_build_candidates_do_not_pick_get_build_log_only(self):
        tools = [{"name": "GetBuildLog", "inputSchema": {"type": "object", "properties": {}}}]
        self.assertIsNone(
            smoke.plan_tool_call(
                tools,
                ["BuildProject", "XcodeBuildProject", "Build", "XcodeBuild"],
                "/workspaces/repo",
                "TAB-1",
            )
        )

    def test_build_candidates_do_not_pick_build_settings_only(self):
        tools = [{"name": "BuildSettings", "inputSchema": {"type": "object", "properties": {}}}]
        self.assertIsNone(
            smoke.plan_tool_call(
                tools,
                ["BuildProject", "XcodeBuildProject", "Build", "XcodeBuild"],
                "/workspaces/repo",
                "TAB-1",
            )
        )

    def test_build_project_is_picked_over_get_build_log(self):
        tools = TOOLS + [
            {"name": "GetBuildLog", "inputSchema": {"type": "object", "properties": {}}}
        ]
        name, _ = smoke.plan_tool_call(
            tools,
            ["BuildProject", "XcodeBuildProject", "Build", "XcodeBuild"],
            "/workspaces/repo",
            "TAB-1",
        )
        self.assertEqual(name, "BuildProject")

    def test_missing_required_identifier_is_a_pre_call_error(self):
        # 識別子が無いまま BuildProject を呼ばない。呼び出し前に明確に失敗する。
        with self.assertRaises(smoke.PlanError) as ctx:
            smoke.plan_tool_call(TOOLS, ["BuildProject"], "/workspaces/repo", "")
        self.assertIn("tabIdentifier", str(ctx.exception))

    def test_identifier_and_required_defaults(self):
        name, args = smoke.plan_tool_call(TOOLS, ["BuildProject"], "/workspaces/repo", "TAB-1")
        self.assertEqual(name, "BuildProject")
        self.assertEqual(
            args,
            {"tabIdentifier": "TAB-1", "buildForTesting": True, "configuration": "Debug"},
        )

    def test_no_candidate(self):
        self.assertIsNone(smoke.plan_tool_call(TOOLS, ["NoSuchTool"], "/p", ""))

    def test_unknown_tools_only_means_build_not_executed(self):
        # ビルド候補に完全一致するツールが無ければ None になり、
        # シェル側は「build was not executed」で失敗させる。
        tools = [{"name": "SomethingElse", "inputSchema": {"type": "object", "properties": {}}}]
        self.assertIsNone(
            smoke.plan_tool_call(
                tools,
                ["BuildProject", "XcodeBuildProject", "Build", "XcodeBuild"],
                "/workspaces/repo",
                "TAB-1",
            )
        )


PROGRESS = (
    "id: n4_1\n"
    "event: message\n"
    'data: {"jsonrpc":"2.0","method":"notifications/progress",'
    '"params":{"progressToken":4,"progress":1}}\n'
    "\n"
    ": keep-alive\n"
)
OK_RESULT = 'data: {"jsonrpc":"2.0","id":4,"result":{"content":[{"type":"text","text":"ok"}]}}\n'


class ExtractTest(unittest.TestCase):
    def test_parse_payloads_from_sse(self):
        payloads, errors = smoke.parse_payloads(PROGRESS + OK_RESULT)
        self.assertEqual(errors, [])
        self.assertEqual(len(payloads), 2)
        self.assertEqual(smoke.final_response(payloads, 4)["id"], 4)

    def test_parse_payloads_plain_json(self):
        payloads, errors = smoke.parse_payloads('{"jsonrpc":"2.0","id":2,"result":{}}\n')
        self.assertEqual(errors, [])
        self.assertEqual(payloads[0]["id"], 2)

    def test_extract_identifier_from_structured_content(self):
        text = (
            'data: {"jsonrpc":"2.0","id":4,"result":{'
            '"structuredContent":{"window":{"tabIdentifier":"TAB-STRUCTURED"}},'
            '"content":[{"type":"text","text":"tabIdentifier: TAB-TEXT"}]}}\n'
        )
        self.assertEqual(smoke.extract_identifier(text, 4), "TAB-STRUCTURED")

    def test_extract_identifier_from_content_text_json(self):
        inner = json.dumps({"data": {"workspaceIdentifier": "WS-JSON"}})
        payload = {
            "jsonrpc": "2.0",
            "id": 4,
            "result": {"content": [{"type": "text", "text": inner}]},
        }
        text = "data: " + json.dumps(payload) + "\n"
        self.assertEqual(smoke.extract_identifier(text, 4), "WS-JSON")

    def test_extract_identifier_from_plain_text(self):
        text = (
            'data: {"jsonrpc":"2.0","id":4,"result":{"content":'
            '[{"type":"text","text":"opened workspace, tabIdentifier: TAB-PLAIN"}]}}\n'
        )
        self.assertEqual(smoke.extract_identifier(text, 4), "TAB-PLAIN")

    def test_extract_identifier_ignores_progress_notifications(self):
        progress_with_id = (
            'data: {"jsonrpc":"2.0","method":"notifications/progress",'
            '"params":{"tabIdentifier":"TAB-PROGRESS"}}\n\n'
        )
        final = (
            'data: {"jsonrpc":"2.0","id":4,"result":'
            '{"structuredContent":{"tabIdentifier":"TAB-FINAL"}}}\n'
        )
        self.assertEqual(
            smoke.extract_identifier(progress_with_id + final, 4), "TAB-FINAL"
        )
        # 最終レスポンスに識別子が無ければ、進捗通知のものを拾わない。
        final_without_id = (
            'data: {"jsonrpc":"2.0","id":4,"result":'
            '{"content":[{"type":"text","text":"opened"}]}}\n'
        )
        self.assertEqual(
            smoke.extract_identifier(progress_with_id + final_without_id, 4), ""
        )

    def test_extract_identifier_missing(self):
        self.assertEqual(smoke.extract_identifier(OK_RESULT, 4), "")
        self.assertEqual(smoke.extract_identifier("no identifier here", 4), "")
        self.assertEqual(smoke.extract_identifier(PROGRESS, 4), "")


class CheckResultTest(unittest.TestCase):
    def reasons(self, text, request_id=4, curl_exit=0, http_code=200):
        return smoke.check_result(text, request_id, curl_exit, http_code)

    def test_ok(self):
        self.assertEqual(self.reasons(OK_RESULT), [])

    def test_progress_only_is_not_success(self):
        self.assertNotEqual(self.reasons(PROGRESS), [])

    def test_progress_then_ok(self):
        self.assertEqual(self.reasons(PROGRESS + OK_RESULT), [])

    def test_different_id_is_not_success(self):
        other = OK_RESULT.replace('"id":4', '"id":99')
        self.assertNotEqual(self.reasons(PROGRESS + other), [])

    def test_jsonrpc_error(self):
        text = 'data: {"jsonrpc":"2.0","id":4,"error":{"code":-32603,"message":"boom"}}\n'
        self.assertNotEqual(self.reasons(text), [])

    def test_is_error(self):
        text = (
            'data: {"jsonrpc":"2.0","id":4,"result":{"isError":true,'
            '"content":[{"type":"text","text":"failed"}]}}\n'
        )
        self.assertNotEqual(self.reasons(text), [])

    def test_curl_timeout_is_not_success(self):
        # curl --max-time 超過は終了コード28。最終レスポンスがあっても失敗。
        self.assertNotEqual(self.reasons(OK_RESULT, curl_exit=28), [])
        self.assertNotEqual(self.reasons(PROGRESS, curl_exit=28, http_code=200), [])

    def test_truncated_response_is_not_success(self):
        # 途中切断: 最終レスポンスのJSONが途中で終わっている。
        truncated = PROGRESS + 'data: {"jsonrpc":"2.0","id":4,"result":{"content":[{"type":"te'
        self.assertNotEqual(self.reasons(truncated, curl_exit=18), [])
        self.assertNotEqual(self.reasons(truncated), [])

    def test_http_status_mismatch(self):
        self.assertNotEqual(self.reasons(OK_RESULT, http_code=500), [])
        self.assertNotEqual(self.reasons("", http_code=404), [])

    def test_missing_result(self):
        self.assertNotEqual(self.reasons('data: {"jsonrpc":"2.0","id":4}\n'), [])

    def test_empty_response(self):
        self.assertNotEqual(self.reasons(""), [])


class CheckBuildResultTest(unittest.TestCase):
    def reasons(self, result):
        payload = {"jsonrpc": "2.0", "id": 4, "result": result}
        return smoke.check_build_result("data: " + json.dumps(payload) + "\n", 4, 0, 200)

    def test_structured_success_false_is_failure_without_is_error(self):
        self.assertNotEqual(
            self.reasons({"structuredContent": {"success": False}}), []
        )

    def test_structured_success_true_is_ok(self):
        self.assertEqual(self.reasons({"structuredContent": {"success": True}}), [])

    def test_content_text_json_status_failed_is_failure(self):
        result = {"content": [{"type": "text", "text": json.dumps({"status": "failed"})}]}
        self.assertNotEqual(self.reasons(result), [])

    def test_structured_error_count_is_failure(self):
        self.assertNotEqual(
            self.reasons({"structuredContent": {"build": {"errorCount": 2}}}), []
        )

    def test_no_structured_data_uses_plain_check(self):
        self.assertEqual(
            self.reasons({"content": [{"type": "text", "text": "build finished"}]}),
            [],
        )


class ErrorKindTest(unittest.TestCase):
    def kind(self, text, request_id=4):
        return smoke.error_kind(text, request_id)

    def test_none_on_success(self):
        self.assertEqual(self.kind(OK_RESULT), "none")

    def test_approval(self):
        text = (
            'data: {"jsonrpc":"2.0","id":4,"result":{"isError":true,"content":'
            '[{"type":"text","text":"Xcode is waiting for the user to approve '
            'this request; approve it, then retry."}]}}\n'
        )
        self.assertEqual(self.kind(text), "approval")

    def test_run_destination_timeout(self):
        # 2026-12-26のActions実行で実際に返った形。
        text = (
            'data: {"jsonrpc":"2.0","id":4,"result":{"isError":true,"content":'
            '[{"type":"text","text":"{\\"data\\":\\"The operation timed out '
            'waiting for hasResolvedInitialRunDestination for /repo after '
            '30.0s.\\",\\"type\\":\\"error\\"}"}]}}\n'
        )
        self.assertEqual(self.kind(text), "timeout")

    def test_other_error(self):
        text = (
            'data: {"jsonrpc":"2.0","id":4,"result":{"isError":true,"content":'
            "[{\"type\":\"text\",\"text\":\"Files of type 'Swift Source' cannot be "
            'opened outside of a workspace"}]}}\n'
        )
        self.assertEqual(self.kind(text), "other")

    def test_no_final_response_is_other(self):
        self.assertEqual(self.kind(PROGRESS), "other")


REAL_WORKSPACE = "/Users/runner/work/xcode-mcp-http-bridge/xcode-mcp-http-bridge"
AGENT_PATH = REAL_WORKSPACE + "/.build/out/Products/Release/xcode-mcp-http-bridge"


def agent_item(request_id, name="xcode-mcp-http-bridge", path=AGENT_PATH, status="pending"):
    return {
        "id": request_id,
        "status": status,
        "subject": {
            "agent": {
                "_0": {
                    "name": name,
                    "trust": {"unsigned": {"expiration": 819974916.06613, "path": path}},
                }
            }
        },
    }


WORKSPACE_PARENT = "/Users/runner/work/xcode-mcp-http-bridge"


def folder_item(
    request_id,
    project_name="xcode-mcp-http-bridge",
    subtree_root=REAL_WORKSPACE,
    status="pending",
):
    return {
        "id": request_id,
        "status": status,
        "subject": {
            "folder": {"_0": {"projectName": project_name, "subtreeRoot": subtree_root}}
        },
    }


def status(agent_items=(), folder_items=(), **extra_permission):
    permission = {
        "enabled": True,
        "pendingAgentApprovals": list(agent_items),
        "pendingFolderApprovals": list(folder_items),
        "permittedFolders": [{"id": "P-1", "subtreeRoot": REAL_WORKSPACE}],
    }
    permission.update(extra_permission)
    return {"permission": permission}


def approvable(
    data, baseline=(), agent_path="", real_workspace=REAL_WORKSPACE, allowed_folder_roots=()
):
    approved, skipped = smoke.approvable_requests(
        data,
        set(baseline),
        "xcode-mcp-http-bridge",
        agent_path,
        real_workspace,
        allowed_folder_roots,
    )
    return approved, skipped


class ApprovableRequestsTest(unittest.TestCase):
    def test_target_agent_and_folder_are_approved(self):
        approved, skipped = approvable(status([agent_item("A-1")], [folder_item("F-1")]))
        self.assertEqual(approved, [("agent", "A-1"), ("folder", "F-1")])
        self.assertEqual(skipped, [])

    def test_pre_existing_requests_are_excluded(self):
        approved, skipped = approvable(
            status([agent_item("A-1")], [folder_item("F-1")]), baseline=["A-1", "F-1"]
        )
        self.assertEqual(approved, [])
        self.assertEqual(len(skipped), 2)

    def test_unrelated_agent_is_not_approved(self):
        approved, _ = approvable(status([agent_item("A-1", name="some-other-agent",
                                                      path="/tmp/some-other-agent")]))
        self.assertEqual(approved, [])

    def test_agent_outside_workspace_is_not_approved(self):
        approved, _ = approvable(
            status([agent_item("A-1", path="/tmp/xcode-mcp-http-bridge")])
        )
        self.assertEqual(approved, [])

    def test_agent_path_override_allows_installed_bridge(self):
        approved, _ = approvable(
            status([agent_item("A-1", path="/opt/bridge/xcode-mcp-http-bridge")]),
            agent_path="/opt/bridge/xcode-mcp-http-bridge",
        )
        self.assertEqual(approved, [("agent", "A-1")])

    def test_agent_path_mismatch_is_not_approved(self):
        approved, _ = approvable(
            status([agent_item("A-1")]), agent_path="/opt/bridge/xcode-mcp-http-bridge"
        )
        self.assertEqual(approved, [])

    def test_unrelated_folder_is_not_approved(self):
        approved, _ = approvable(
            status(folder_items=[folder_item("F-1", subtree_root="/Users/runner/other")])
        )
        self.assertEqual(approved, [])

    def test_folder_with_other_project_name_is_not_approved(self):
        approved, _ = approvable(
            status(folder_items=[folder_item("F-1", project_name="other-project")])
        )
        self.assertEqual(approved, [])

    def test_too_broad_folder_is_not_approved(self):
        approved, _ = approvable(
            status(folder_items=[folder_item("F-1", subtree_root="/")])
        )
        self.assertEqual(approved, [])

    def test_folder_without_real_workspace_is_not_approved(self):
        approved, _ = approvable(status(folder_items=[folder_item("F-1")]), real_workspace="")
        self.assertEqual(approved, [])

    def test_agent_without_path_and_workspace_is_not_approved_by_name(self):
        # 両方未設定では、名前とパス末尾が一致しても承認しない。
        approved, skipped = approvable(
            status([agent_item("A-1")]), agent_path="", real_workspace=""
        )
        self.assertEqual(approved, [])
        self.assertIn("name alone", skipped[0][2])

    def test_same_name_agent_outside_target_is_not_approved(self):
        # 同名でもワークスペース外（対象外）のバイナリは承認しない。
        approved, _ = approvable(
            status([agent_item("A-1", path="/Users/runner/other/xcode-mcp-http-bridge")])
        )
        self.assertEqual(approved, [])

    def test_parent_folder_without_explicit_allowance_is_not_approved(self):
        # 実ログの親 subtreeRoot も、明示指定が無ければ承認しない。
        approved, _ = approvable(
            status(folder_items=[folder_item("F-1", subtree_root=WORKSPACE_PARENT)])
        )
        self.assertEqual(approved, [])

    def test_explicitly_allowed_parent_folder_is_approved(self):
        approved, skipped = approvable(
            status(folder_items=[folder_item("F-1", subtree_root=WORKSPACE_PARENT)]),
            allowed_folder_roots=[WORKSPACE_PARENT],
        )
        self.assertEqual(approved, [("folder", "F-1")])
        self.assertEqual(skipped, [])

    def test_home_folder_is_not_approved_even_if_allowed(self):
        for home in ("/Users/runner", "/Users", "/"):
            approved, _ = approvable(
                status(folder_items=[folder_item("F-1", subtree_root=home)]),
                allowed_folder_roots=[home],
            )
            self.assertEqual(approved, [], home)

    def test_allowed_root_not_containing_workspace_is_not_approved(self):
        other = "/Users/runner/work/other-project"
        approved, _ = approvable(
            status(folder_items=[folder_item("F-1", subtree_root=other)]),
            allowed_folder_roots=[other],
        )
        self.assertEqual(approved, [])

    def test_error_only_status_is_invalid_not_zero_pending(self):
        with self.assertRaises(ValueError):
            smoke.pending_ids({"error": "something went wrong"})
        with self.assertRaises(ValueError):
            approvable({"error": "something went wrong"})

    def test_status_without_permission_is_invalid(self):
        with self.assertRaises(ValueError):
            smoke.pending_ids({"enabled": True})
        with self.assertRaises(ValueError):
            smoke.pending_ids({"permission": None})

    def test_valid_empty_status_is_zero_pending(self):
        self.assertEqual(smoke.pending_ids(status()), [])

    def test_status_without_pending_keys_is_zero_pending(self):
        # 保留要求が無いときの実形式。pending キー自体が現れない。
        data = {
            "openWorkspaces": [],
            "permission": {
                "enabled": True,
                "permittedFolders": [
                    {"id": "P-1", "subtreeRoot": REAL_WORKSPACE, "expiration": 819974916.0}
                ],
                "unsafeAlwaysAllowAllAgents": False,
            },
            "running": False,
        }
        self.assertEqual(smoke.pending_ids(data), [])
        approved, skipped = approvable(data)
        self.assertEqual(approved, [])
        self.assertEqual(skipped, [])

    def test_status_with_non_list_pending_key_is_invalid(self):
        for key in ("pendingAgentApprovals", "pendingFolderApprovals"):
            data = status()
            data["permission"][key] = {"id": "A-1"}
            with self.assertRaises(ValueError, msg=key):
                smoke.pending_ids(data)

    def test_unknown_shape_is_not_approved(self):
        # 旧実装は pending/request 系キー配下のUUIDを拾っていたが、今は拾わない。
        data = status(
            agent_items=[{"id": "A-1", "status": "pending", "subject": {"mystery": {}}}],
            pendingRequests=[{"id": "11111111-2222-3333-4444-555555555555"}],
        )
        approved, skipped = approvable(data)
        self.assertEqual(approved, [])
        self.assertEqual([item_id for _label, item_id, _reason in skipped], ["A-1"])

    def test_non_pending_status_is_not_approved(self):
        approved, _ = approvable(status([agent_item("A-1", status="approved")]))
        self.assertEqual(approved, [])

    def test_missing_status_is_invalid_structure(self):
        # status の無い項目は構造不正として全体を無効にし、何も承認しない。
        item = agent_item("A-1")
        del item["status"]
        with self.assertRaises(ValueError):
            approvable(status([item]))

    def test_pending_ids_for_baseline(self):
        data = status([agent_item("A-1"), agent_item("A-2", status="approved")],
                      [folder_item("F-1")])
        self.assertEqual(smoke.pending_ids(data), ["A-1", "F-1"])


SMOKE_PY = os.path.join(os.path.dirname(os.path.abspath(__file__)), "smoke.py")
SMOKE_SH = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "..", "xcode-mcp-smoke.sh"
)


def run_smoke_py(args, stdin_text):
    return subprocess.run(
        [sys.executable, SMOKE_PY] + args,
        input=stdin_text,
        capture_output=True,
        text=True,
    )


class StatusCliTest(unittest.TestCase):
    def test_pending_ids_error_only_json_fails(self):
        result = run_smoke_py(["pending-ids"], json.dumps({"error": "boom"}))
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")

    def test_pending_ids_without_permission_fails(self):
        result = run_smoke_py(["pending-ids"], json.dumps({"enabled": True}))
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")

    def test_pending_ids_valid_empty_is_zero(self):
        # 取得失敗（終了コード1）と保留0件（空出力・終了コード0）を区別する。
        result = run_smoke_py(["pending-ids"], json.dumps(status()))
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")

    def test_approvable_requires_agent_path_or_workspace(self):
        result = run_smoke_py(
            ["approvable", "--agent-name", "xcode-mcp-http-bridge"],
            json.dumps(status([agent_item("A-1")])),
        )
        self.assertEqual(result.returncode, 2)
        self.assertEqual(result.stdout, "")
        self.assertIn("name alone", result.stderr)


class SmokeShellTest(unittest.TestCase):
    def run_shell(self, env_overrides, stub_xcrun_exit=None):
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ)
            for key in list(env):
                if key.startswith("SMOKE_"):
                    del env[key]
            env["SMOKE_WORKDIR"] = os.path.join(tmp, "work")
            if stub_xcrun_exit is not None:
                stub_dir = os.path.join(tmp, "bin")
                os.makedirs(stub_dir)
                stub = os.path.join(stub_dir, "xcrun")
                with open(stub, "w", encoding="utf-8") as f:
                    f.write(
                        "#!/bin/sh\n"
                        "echo 'stub xcrun failure' >&2\n"
                        f"exit {stub_xcrun_exit}\n"
                    )
                os.chmod(stub, 0o755)
                env["PATH"] = stub_dir + os.pathsep + env.get("PATH", "")
            env.update(env_overrides)
            return subprocess.run(
                ["bash", SMOKE_SH], capture_output=True, text=True, env=env, timeout=60
            )

    def test_auto_approve_requires_agent_path_or_workspace(self):
        result = self.run_shell({"SMOKE_AUTO_APPROVE": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SMOKE_AGENT_PATH or SMOKE_REAL_WORKSPACE", result.stderr)

    def test_status_nonzero_exit_fails_before_running(self):
        # status の異常終了は保留0件ではなく取得失敗として開始前に止める。
        result = self.run_shell(
            {
                "SMOKE_AUTO_APPROVE": "1",
                "SMOKE_REAL_WORKSPACE": REAL_WORKSPACE,
            },
            stub_xcrun_exit=3,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("exited with code 3", result.stderr)
        self.assertIn("approval baseline could not be captured", result.stderr)


if __name__ == "__main__":
    unittest.main()
