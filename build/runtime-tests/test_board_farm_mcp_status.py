from __future__ import annotations

import importlib.util
import io
import json
import os
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("board_farm_mcp_status", ROOT / "scripts/board-farm-mcp.py")
board_farm_mcp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(board_farm_mcp)


class BoardFarmMcpStatusTests(unittest.TestCase):
    def run_cli(self, argv, payload, *, is_error=False):
        result = {"content": [{"type": "text", "text": json.dumps(payload)}], "isError": is_error}
        stdout, stderr = io.StringIO(), io.StringIO()
        with mock.patch.dict(os.environ, {}, clear=True), \
             mock.patch.object(board_farm_mcp, "find_mcp_config", return_value=None), \
             mock.patch.object(board_farm_mcp, "load_mcp_sse_url", return_value="http://unused.invalid/sse"), \
             mock.patch.object(board_farm_mcp, "SseMcpClient") as client_type, \
             mock.patch("sys.stdout", stdout), mock.patch("sys.stderr", stderr), \
             mock.patch.object(board_farm_mcp.urllib.request, "urlopen", side_effect=AssertionError("network forbidden")):
            client = client_type.return_value.__enter__.return_value
            client.call_tool.return_value = result
            exit_code = board_farm_mcp.main(argv)
            client.initialize.assert_called_once_with()
            client.call_tool.assert_called_once()
            self.last_tool_call = client.call_tool.call_args
        return exit_code, stdout.getvalue(), stderr.getvalue()

    def test_unknown_token_failed_status_exits_nonzero(self):
        # The server reports unknown tokens in JSON without success=false or isError=true.
        payload = {"status": "failed", "message": "reservation token not found"}
        code, stdout, stderr = self.run_cli(["status", "--token", "unknown-token"], payload)
        self.assertEqual(code, 2)
        self.assertEqual(stdout, "")
        error = json.loads(stderr)
        self.assertIs(error["ok"], False)
        self.assertIn("reservation token not found", error["reason"])
        self.assertEqual(
            self.last_tool_call.args,
            ("get_board_farm_reservation_status", {"token": "unknown-token"}),
        )

    def test_status_inspection_preserves_live_and_terminal_states(self):
        for status in ("acquired", "queued", "released", "expired", " ACQUIRED "):
            with self.subTest(status=status):
                payload = {"status": status, "token": "reservation-1"}
                code, stdout, stderr = self.run_cli(["status", "--token", "reservation-1"], payload)
                self.assertEqual(code, 0, stderr)
                self.assertEqual(json.loads(stdout), payload)
                self.assertEqual(stderr, "")

    def test_status_failures_are_not_successful_lookups(self):
        for payload in (
            {"status": "failed"},
            {"status": "failed", "success": True},
            {"success": True},
            {"status": " FAILED "},
            {"status": "error"},
            {"status": "unknown"},
            {"status": ""},
            {"status": None},
            {"message": "status missing"},
            {},
            None,
            "reservation not found",
        ):
            with self.subTest(payload=payload):
                code, stdout, stderr = self.run_cli(["status", "--token", "reservation-1"], payload)
                self.assertEqual(code, 2)
                self.assertEqual(stdout, "")
                self.assertIs(json.loads(stderr)["ok"], False)

    def test_explicit_tool_failures_still_fail(self):
        for payload, is_error in (
            ({"status": "acquired", "success": False, "message": "lookup failed"}, False),
            ({"status": "acquired"}, True),
        ):
            with self.subTest(payload=payload, is_error=is_error):
                code, stdout, stderr = self.run_cli(
                    ["status", "--token", "reservation-1"], payload, is_error=is_error,
                )
                self.assertEqual(code, 2)
                self.assertEqual(stdout, "")
                self.assertIs(json.loads(stderr)["ok"], False)

    def test_reserve_still_requires_acquired_not_queued_or_terminal(self):
        argv = ["reserve", "--selector-json", '{"transport_type":"bmc","board":"test-board"}',
                "--requester-id", "offline-test", "--wait-timeout-seconds", "0"]
        for status in ("acquired", "queued", "released", "expired", "failed"):
            with self.subTest(status=status):
                payload = {"status": status}
                code, stdout, stderr = self.run_cli(argv, payload)
                self.assertEqual(code, 0 if status == "acquired" else 2)
                if status == "acquired":
                    self.assertEqual(json.loads(stdout), payload)
                    self.assertEqual(stderr, "")
                else:
                    self.assertEqual(stdout, "")
                    self.assertIs(json.loads(stderr)["ok"], False)

    def test_preview_payload_does_not_require_reservation_status(self):
        payload = {"resources": []}
        code, stdout, stderr = self.run_cli(
            ["preview", "--selector-json", '{"transport_type":"bmc","board":"test-board"}'], payload,
        )
        self.assertEqual(code, 0, stderr)
        self.assertEqual(json.loads(stdout), payload)


if __name__ == "__main__":
    unittest.main()
