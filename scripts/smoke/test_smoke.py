#!/usr/bin/env python3
"""scripts/smoke/smoke.py の単体テスト。Linuxでも実行できる。

  python3 -m unittest discover -s scripts/smoke
"""

import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import smoke  # noqa: E402


def write_temp(testcase, content):
    fd, path = tempfile.mkstemp()
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(content)
    testcase.addCleanup(os.unlink, path)
    return path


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


class PlanToolCallTest(unittest.TestCase):
    def test_exact_name_and_path_arg(self):
        name, args = smoke.plan_tool_call(
            TOOLS, ["XcodeOpenWorkspace", "OpenWorkspace"], "/workspaces/repo", ""
        )
        self.assertEqual(name, "XcodeOpenWorkspace")
        self.assertEqual(args, {"path": "/workspaces/repo"})

    def test_partial_match(self):
        name, _ = smoke.plan_tool_call(TOOLS, ["OpenWorkspace"], "/workspaces/repo", "")
        self.assertEqual(name, "XcodeOpenWorkspace")

    def test_identifier_and_required_defaults(self):
        name, args = smoke.plan_tool_call(TOOLS, ["BuildProject"], "/workspaces/repo", "TAB-1")
        self.assertEqual(name, "BuildProject")
        self.assertEqual(
            args,
            {"tabIdentifier": "TAB-1", "buildForTesting": True, "configuration": "Debug"},
        )

    def test_no_candidate(self):
        self.assertIsNone(smoke.plan_tool_call(TOOLS, ["NoSuchTool"], "/p", ""))


class ExtractTest(unittest.TestCase):
    def test_last_json_payload_from_sse(self):
        text = (
            "id: n1_1\n"
            "event: message\n"
            'data: {"jsonrpc":"2.0","method":"notifications/progress","params":{}}\n'
            "\n"
            ": keep-alive\n"
            "data: \n"
            'data: {"jsonrpc":"2.0","id":4,"result":{"content":[]}}\n'
        )
        self.assertEqual(
            json.loads(smoke.last_json_payload(text))["id"], 4
        )

    def test_last_json_payload_plain_json(self):
        self.assertEqual(
            smoke.last_json_payload('{"jsonrpc":"2.0","id":2,"result":{}}\n'),
            '{"jsonrpc":"2.0","id":2,"result":{}}',
        )

    def test_extract_identifier(self):
        self.assertEqual(
            smoke.extract_identifier('{"tabIdentifier":"ABC-123"}'), "ABC-123"
        )
        self.assertEqual(smoke.extract_identifier("no identifier here"), "")


class CheckResultTest(unittest.TestCase):
    def check(self, content):
        return smoke.cmd_check_result(write_temp(self, content))

    def test_ok(self):
        self.assertEqual(
            self.check('data: {"jsonrpc":"2.0","id":4,"result":{"content":[]}}\n'), 0
        )

    def test_is_error(self):
        self.assertEqual(
            self.check(
                'data: {"jsonrpc":"2.0","id":4,"result":{"isError":true,"content":[]}}\n'
            ),
            1,
        )

    def test_jsonrpc_error(self):
        self.assertEqual(
            self.check('data: {"jsonrpc":"2.0","id":4,"error":{"code":-1}}\n'), 1
        )

    def test_unparseable(self):
        self.assertEqual(self.check("not json\n"), 1)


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


def folder_item(
    request_id,
    project_name="xcode-mcp-http-bridge",
    subtree_root="/Users/runner/work/xcode-mcp-http-bridge",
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


def approvable(data, baseline=(), agent_path="", real_workspace=REAL_WORKSPACE):
    approved, skipped = smoke.approvable_requests(
        data, set(baseline), "xcode-mcp-http-bridge", agent_path, real_workspace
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

    def test_missing_status_is_not_approved(self):
        item = agent_item("A-1")
        del item["status"]
        approved, _ = approvable(status([item]))
        self.assertEqual(approved, [])

    def test_pending_ids_for_baseline(self):
        data = status([agent_item("A-1"), agent_item("A-2", status="approved")],
                      [folder_item("F-1")])
        self.assertEqual(smoke.pending_ids(data), ["A-1", "F-1"])


if __name__ == "__main__":
    unittest.main()
