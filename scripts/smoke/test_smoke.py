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


class PendingApprovalsTest(unittest.TestCase):
    def test_known_arrays(self):
        data = {
            "permission": {
                "pendingAgentApprovals": [{"id": "A-1", "status": "pending"}],
                "pendingFolderApprovals": [{"id": "F-1", "status": "pending"}],
                "permittedFolders": [{"id": "P-1", "subtreeRoot": "/repo"}],
            }
        }
        self.assertEqual(
            smoke.pending_approvals(data), [("agent", "A-1"), ("folder", "F-1")]
        )


if __name__ == "__main__":
    unittest.main()
