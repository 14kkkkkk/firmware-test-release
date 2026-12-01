from __future__ import annotations

import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/lib"))
import runtime_config_loader as config
from firmware_test_runtime.runner import ProcedureRunner

_BOARD_FARM_MCP = importlib.util.spec_from_file_location(
    "board_farm_mcp", ROOT / "scripts/board-farm-mcp.py"
)
board_farm_mcp = importlib.util.module_from_spec(_BOARD_FARM_MCP)
_BOARD_FARM_MCP.loader.exec_module(board_farm_mcp)


class MigrationSafetyTests(unittest.TestCase):
    def test_board_farm_heartbeat_command_requires_token_and_checks_success(self):
        args = board_farm_mcp.build_parser().parse_args(["heartbeat", "--token", "reservation-1"])
        self.assertEqual(
            board_farm_mcp.command_to_tool_and_args(args),
            ("heartbeat_board_farm_resource", {"token": "reservation-1"}),
        )
        with self.assertRaises(board_farm_mcp.ClientError):
            board_farm_mcp.load_selector("[]")
        with self.assertRaises(SystemExit):
            board_farm_mcp.build_parser().parse_args(["heartbeat"])

        args = type("Args", (), {"command": "heartbeat"})()
        with mock.patch.object(board_farm_mcp, "command_to_tool_and_args", return_value=("heartbeat_board_farm_resource", {})), \
             mock.patch.object(board_farm_mcp, "load_mcp_sse_url", return_value="http://unused.invalid"), \
             mock.patch.object(board_farm_mcp, "SseMcpClient") as client_type:
            client = client_type.return_value.__enter__.return_value
            client.call_tool.return_value = {"content": [{"type": "text", "text": json.dumps({"success": False, "message": "reservation not found"})}]}
            result = board_farm_mcp.main(["heartbeat", "--token", "reservation-1"])
        self.assertEqual(result, 2)

    def test_inventory_does_not_replace_a_run_scoped_place(self):
        with tempfile.TemporaryDirectory() as directory, mock.patch.dict(os.environ, {}, clear=True):
            root = Path(directory)
            lib = root / "scripts/lib"
            lib.mkdir(parents=True)
            inventory = root / "firmware-test-agent/config/board_farm_inventory.json"
            inventory.parent.mkdir(parents=True)
            inventory.write_text("{}")
            with mock.patch.object(config, "__file__", str(lib / "runtime_config_loader.py")):
                with self.assertRaises(config.NoConfigFileFound):
                    config.resolve_config_file_path(root / "scripts", board_farm_place="old-place")
                place = root / "place.json"
                place.write_text("{}")
                os.environ["BOARD_FARM_PLACE_FILE"] = str(place)
                self.assertEqual(config.resolve_config_file_path(root / "scripts"), place)
                explicit = root / "explicit.json"
                explicit.write_text("{}")
                self.assertEqual(config.resolve_config_file_path(root, runtime_config_path=str(explicit)), explicit)
                os.environ["RPI_SKILL_CONFIG"] = str(place)
                self.assertEqual(config.resolve_config_file_path(root, runtime_config_path=str(explicit)), place)

    def test_hard_power_off_rejects_unauthorized_entry_before_loading_config(self):
        env = os.environ.copy()
        env["ALLOW_BOFF_POWER_CYCLE"] = "0"
        completed = subprocess.run(
            ["bash", str(ROOT / "scripts/raspi-hard-power-off.sh")],
            env=env, capture_output=True, text=True, timeout=5,
        )
        self.assertEqual(completed.returncode, 2)
        self.assertIn("requires ALLOW_BOFF_POWER_CYCLE=1", completed.stderr)

    def test_pre_trigger_error_does_not_echo_command_or_secret(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            steps = root / "steps.json"
            steps.write_text(json.dumps([{"wait_for": "prompt", "send": "secret"}]))
            completed = subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "scripts/lib/serial_interaction.py"),
                    "--steps-file", str(steps),
                    "--pre-trigger", "printf secret >&2; exit 7",
                    "command", "--", sys.executable, "-c", "print('prompt')",
                ],
                capture_output=True, text=True, timeout=5,
            )
            self.assertEqual(completed.returncode, 20)
            self.assertIn("rc=7", completed.stderr)
            self.assertNotIn("secret", completed.stderr)

    def test_raspi_safe_poweroff_rejects_unknown_ssh_probe(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            script = root / "raspi-safe-poweroff-dut.sh"
            script.write_text((ROOT / "scripts/raspi-safe-poweroff-dut.sh").read_text())
            (root / "raspi-common.sh").write_text('''
resolve_config_path() { printf '%s' "$FAKE_CONFIG"; }
load_config_value() {
    case "$2" in
        PI_HOST) printf pi ;;
        SERIAL_PORT) printf /dev/fake ;;
        *) printf '%s' "${3:-}" ;;
    esac
}
load_first_config_value() { printf user; }
run_remote_serial_poweroff_with_force_fallback() { return 0; }
''')
            (root / "ssh-server.sh").write_text("#!/bin/sh\nexit ${FAKE_SSH_RC:-1}\n")
            (root / "ssh-server.sh").chmod(0o700)
            config = root / "place.json"
            config.write_text("{}")
            environment = {**os.environ, "FAKE_CONFIG": str(config), "RPI_SKILL_CONFIG": str(config)}
            # SSH 可达 => DUT 仍在线，拒绝按已关机处理；其他未知探测错误 => fail closed。
            for ssh_rc in (0, 1):
                completed = subprocess.run(
                    ["bash", str(script)],
                    env={**environment, "FAKE_SSH_RC": str(ssh_rc)},
                    capture_output=True, text=True, timeout=5,
                )
                self.assertNotEqual(completed.returncode, 0)
            # SSH 不可达（255）或探测超时（124）=> DUT 已断电，必须报告成功，
            # 否则适配器会逐轮强制 boff，触发 DXE IPL 冷启动失败。
            for ssh_rc in (124, 255):
                completed = subprocess.run(
                    ["bash", str(script)],
                    env={**environment, "FAKE_SSH_RC": str(ssh_rc)},
                    capture_output=True, text=True, timeout=5,
                )
                self.assertEqual(completed.returncode, 0, completed.stderr)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            script = root / "poweron-pre-login-test.sh"
            script.write_text((ROOT / "scripts/poweron-pre-login-test.sh").read_text())
            (root / "raspi-common.sh").write_text('''
resolve_config_path() { printf '%s' "$FAKE_CONFIG"; }
load_config_value() {
    case "$2" in
        PI_HOST) printf pi ;;
        SERIAL_PORT) printf /dev/fake ;;
        *) printf '%s' "${3:-}" ;;
    esac
}
load_first_config_value() { printf user; }
run_ssh_with_password() { :; }
run_remote_serial_cleanup_probe() { :; }
run_remote_serial_login_sequence() { :; }
''')
            (root / "ssh-server.sh").write_text('#!/bin/sh\nprintf ssh >> "$FAKE_CALLS"\n')
            (root / "ssh-server.sh").chmod(0o700)
            place = root / "place.json"
            place.write_text("{}")
            calls = root / "calls"
            env = {**os.environ, "FAKE_CONFIG": str(place), "FAKE_CALLS": str(calls),
                   "DUT_SSH_READINESS_REQUIRED": "0"}
            first = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True, timeout=5)
            self.assertEqual(first.returncode, 0, first.stderr)
            self.assertFalse(calls.exists())
            env.pop("DUT_SSH_READINESS_REQUIRED")
            second = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True, timeout=5)
            self.assertEqual(second.returncode, 0, second.stderr)
            self.assertEqual(calls.read_text(), "ssh")

    def test_host_exec_streams_and_kills_child_group_on_timeout(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            marker = root / "orphan-completed"
            child = f"import time; from pathlib import Path; time.sleep(2); Path({str(marker)!r}).touch()"
            parent = f"import subprocess,sys,time; subprocess.Popen([sys.executable,'-c',{child!r}]); print('live',flush=True); time.sleep(30)"
            package = {"id": "host-timeout", "test_name": "Host timeout", "requires": [],
                       "steps": [{"id": "run", "action": "host-exec", "argv": [sys.executable, "-c", parent], "timeout_seconds": 1}]}
            dut = mock.Mock()
            dut.require_capabilities.return_value = {"transport_type": "mock"}
            output = io.StringIO()
            with mock.patch("sys.stderr", output):
                summary = ProcedureRunner(package, dut, root / "run", {}, project_root=ROOT).run()
            self.assertEqual(summary["exit_code"], 124)
            self.assertIn("live", output.getvalue())
            time.sleep(1.2)
            self.assertFalse(marker.exists(), "timed-out host command left its child running")


if __name__ == "__main__":
    unittest.main()
