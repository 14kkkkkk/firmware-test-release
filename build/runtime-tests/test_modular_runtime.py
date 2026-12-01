from __future__ import annotations

import io
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import time
import types
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/lib"))

from firmware_test_runtime.model import (  # noqa: E402
    PackageValidationError,
    load_package,
    required_capabilities,
)
from firmware_test_runtime.runner import ProcedureRunner  # noqa: E402
from firmware_test_runtime.dut import OperationResult  # noqa: E402
from serial_interaction import InteractionError, run_interactions  # noqa: E402


class FakeDut:
    config = "/tmp/place.json"

    def __init__(self):
        self.calls: list[tuple[str, ...]] = []

    def require_capabilities(self, required):
        self.required = required
        return {"transport_type": "mock", "capabilities": required}

    def invoke(self, action, *args, timeout_seconds=None):
        self.calls.append((action, *args))
        return OperationResult(
            action=action,
            exit_code=0,
            stdout="kernel 6.1\n" if action == "exec" else "",
            stderr="",
            duration_seconds=0.001,
        )


class FakeSession:
    def __init__(self):
        self.chunks = [b"BIOS>"]
        self.sent: list[bytes] = []

    def read(self, _timeout):
        return self.chunks.pop(0) if self.chunks else b""

    def write(self, payload):
        self.sent.append(payload)

    def close(self):
        return None


class SlowSession:
    def __init__(self, chunks, delay):
        self.chunks = list(chunks)
        self.delay = delay
        self.sent: list[bytes] = []

    def read(self, _timeout):
        time.sleep(self.delay)
        return self.chunks.pop(0) if self.chunks else b""

    def write(self, payload):
        self.sent.append(payload)

    def close(self):
        return None


class OrderRecordingSession:
    def __init__(self, chunks, order):
        self.chunks = list(chunks)
        self.order = order

    def read(self, _timeout):
        return self.chunks.pop(0) if self.chunks else b""

    def write(self, _payload):
        self.order.append("SEND")

    def close(self):
        return None


class OrderRecordingStream:
    def __init__(self, order):
        self.order = order
        self.data = b""

    def write(self, payload):
        self.order.append("STREAM")
        self.data += payload

    def flush(self):
        return None


class ModularRuntimeTests(unittest.TestCase):
    root = Path(__file__).resolve().parents[1]

    def test_catalog_packages_validate_and_derive_capabilities(self):
        package = load_package(self.root / "procedures/os-command-check/procedure.json")
        capabilities = required_capabilities(package, {"command": "uname", "expected": "kernel"})
        self.assertEqual(capabilities, ["os.exec"])

    def test_runner_references_previous_step_result_without_lifecycle_code(self):
        package = load_package(self.root / "procedures/os-command-check/procedure.json")
        dut = FakeDut()
        with tempfile.TemporaryDirectory() as directory:
            runner = ProcedureRunner.from_raw_parameters(
                package,
                dut,
                directory,
                {"command": "uname -r", "expected": "kernel"},
                project_root=self.root,
            )
            summary = runner.run()
        self.assertEqual(summary["status"], "passed")
        self.assertEqual(summary["exit_code"], 0)
        self.assertEqual(dut.calls[0][0], "exec")

    def test_runner_resolves_iteration_placeholder_inside_repeat(self):
        from firmware_test_runtime.model import validate_package

        package = {
            "schema_version": 2,
            "id": "repeat-iteration",
            "workflow": "auto-reboot",
            "test_name": "Repeat iteration",
            "lifecycle_contract": "external",
            "requires": [],
            "parameters": {"rounds": {"type": "integer", "required": True}},
            "boot_interactions": [],
            "steps": [
                {
                    "id": "rounds",
                    "action": "repeat",
                    "count": "${parameters.rounds}",
                    "continue_on_failure": True,
                    "steps": [
                        {
                            "id": "reboot",
                            "action": "reboot",
                            "mode": "cold",
                            "boot_log": "${workdir}/boot-${iteration}.log",
                            "timeout_seconds": 360,
                        }
                    ],
                }
            ],
        }
        validate_package(package)
        dut = FakeDut()
        with tempfile.TemporaryDirectory() as directory:
            runner = ProcedureRunner.from_raw_parameters(
                package,
                dut,
                directory,
                {"rounds": 3},
                project_root=self.root,
            )
            summary = runner.run()
        self.assertEqual(summary["status"], "passed")
        self.assertEqual(summary["exit_code"], 0)
        reboots = [call for call in dut.calls if call[0] == "reboot"]
        self.assertEqual(len(reboots), 3)

    def test_boot_interactions_resolve_procedure_parameters(self):
        package = self.root / "procedures/ca-slave-delay-sweep/procedure.json"
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "boot.json"
            completed = subprocess.run(
                [
                    sys.executable,
                    str(self.root / "scripts/procedure-runner.py"),
                    "write-boot-interactions",
                    "--package",
                    str(package),
                    "--output",
                    str(output),
                    "--param",
                    "bootstrap_value=0x2a0",
                ],
                cwd=str(self.root),
                capture_output=True,
                text=True,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            interactions = json.loads(output.read_text(encoding="utf-8"))
        self.assertEqual([item["send"] for item in interactions], ["0x2a0"])
        self.assertEqual(
            [item["wait_for"] for item in interactions],
            ["set_ca_slave_delay[0x220]:"],
        )

    def test_serial_interaction_expect_send_contract(self):
        session = FakeSession()
        run_interactions(
            session,
            [{"wait_for": "BIOS>", "send": "F2", "send_enter": False, "timeout_seconds": 1}],
            output=io.BytesIO(),
        )
        self.assertEqual(session.sent, [b"F2"])

    def test_serial_interaction_logs_sent_values_when_requested(self):
        session = FakeSession()
        session.chunks = [b"P1", b"P2"]
        diagnostics = io.StringIO()
        with mock.patch("sys.stderr", diagnostics):
            run_interactions(
                session,
                [
                    {"wait_for": "P1", "send": "0x100", "send_enter": True, "timeout_seconds": 1},
                    {"wait_for": "P2", "send": "0x100", "send_enter": True, "timeout_seconds": 1},
                ],
                output=io.BytesIO(),
                log_sends=True,
            )
        self.assertEqual(session.sent, [b"0x100\r\n", b"0x100\r\n"])
        self.assertIn("send step 0: <redacted length=5>", diagnostics.getvalue())
        self.assertIn("send step 1: <redacted length=5>", diagnostics.getvalue())
        self.assertNotIn("0x100", diagnostics.getvalue())

    def test_serial_interaction_log_sends_redacts_secret_value(self):
        session = FakeSession()
        session.chunks = [b"P"]
        diagnostics = io.StringIO()
        with mock.patch("sys.stderr", diagnostics):
            run_interactions(
                session,
                [{"wait_for": "P", "send": "dut-password", "timeout_seconds": 1}],
                output=io.BytesIO(),
                log_sends=True,
            )
        self.assertNotIn("dut-password", diagnostics.getvalue())
        self.assertIn("redacted length=12", diagnostics.getvalue())

        session = SlowSession([b"a", b"b", b"PROMPT"], delay=0.1)
        run_interactions(
            session,
            [
                {
                    "wait_for": "PROMPT",
                    "send": "x",
                    "send_enter": True,
                    "timeout_seconds": 0.15,
                }
            ],
            output=io.BytesIO(),
        )
        self.assertEqual(session.sent, [b"x\r\n"])

    def test_serial_interaction_idle_timeout_fails_without_output(self):
        session = SlowSession([b"a"], delay=0.03)
        with self.assertRaises(InteractionError):
            run_interactions(
                session,
                [
                    {
                        "wait_for": "PROMPT",
                        "send": "x",
                        "send_enter": True,
                        "timeout_seconds": 0.1,
                    }
                ],
                output=io.BytesIO(),
            )

    def test_serial_interaction_sends_before_streaming_prompt_chunk(self):
        order: list[str] = []
        session = OrderRecordingSession(
            [b"set_ca_slave_delay[0x220]: \r\nPOST CODE\r\n"], order
        )
        stream = OrderRecordingStream(order)
        run_interactions(
            session,
            [
                {
                    "wait_for": "set_ca_slave_delay[0x220]:",
                    "send": "0x100",
                    "send_enter": True,
                    "timeout_seconds": 1,
                }
            ],
            output=stream,
        )
        self.assertEqual(order[:2], ["SEND", "STREAM"])

    def test_sensitive_or_lifecycle_fields_are_rejected(self):
        package = {
            "schema_version": 2,
            "id": "bad-package",
            "workflow": "test",
            "test_name": "Bad",
            "lifecycle_contract": "external",
            "requires": [],
            "parameters": {},
            "boot_interactions": [],
            "steps": [{"id": "run", "action": "exec", "command": "true"}],
            "credentials": {"username": "must-not-be-here"},
        }
        with self.assertRaises(PackageValidationError):
            from firmware_test_runtime.model import validate_package

            validate_package(package)

    def test_common_runner_executes_package_with_fake_transport(self):
        with tempfile.TemporaryDirectory() as directory:
            temp_root = Path(directory)
            config = temp_root / "place.json"
            config.write_text(
                json.dumps({"transport_type": "mock", "reservation_token": "token-1"}),
                encoding="utf-8",
            )
            actions = temp_root / "actions.log"
            fake_control = temp_root / "fake-control.sh"
            fake_control.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
config=$2
action=$3
printf '%s\\n' "$action" >> "${FAKE_ACTIONS_LOG}"
case "$action" in
  capabilities)
    printf '%s\\n' '{"schema_version":1,"transport_type":"mock","capabilities":["firmware.flash","power.on_ready","power.safe_off","os.exec","file.push","file.pull","serial.interact"]}'
    ;;
  capability-gate)
    printf '%s\\n' '{"schema_version":1,"ok":true,"transport_type":"mock","required":[],"missing":[]}'
    ;;
  power-on|safe-poweroff)
    ;;
  exec)
    printf '%s\\n' 'kernel 6.1'
    ;;
  *)
    printf 'unexpected action: %s\\n' "$action" >&2
    exit 2
    ;;
esac
""",
                encoding="utf-8",
            )
            fake_control.chmod(0o700)
            fake_release = temp_root / "fake-release.sh"
            fake_release.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
printf 'release\\n' >> "${FAKE_ACTIONS_LOG}"
""",
                encoding="utf-8",
            )
            fake_release.chmod(0o700)
            workdir = temp_root / "run"
            environment = os.environ.copy()
            environment.update(
                {
                    "FAKE_ACTIONS_LOG": str(actions),
                    "FIRMWARE_DUT_CONTROL_SCRIPT": str(fake_control),
                    "FIRMWARE_BOARD_FARM_MCP_CLIENT": str(fake_release),
                    "WORKDIR_LOCAL": str(workdir),
                }
            )
            completed = subprocess.run(
                [
                    "bash",
                    str(self.root / "scripts/firmware-test-task.sh"),
                    "--config",
                    str(config),
                    "--procedure",
                    str(self.root / "procedures/os-command-check/procedure.json"),
                    "--param",
                    "command=uname -r",
                    "--param",
                    "expected=kernel",
                ],
                check=False,
                capture_output=True,
                text=True,
                env=environment,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            self.assertEqual(
                actions.read_text(encoding="utf-8").splitlines(),
                ["capability-gate", "power-on", "release", "capabilities", "exec", "safe-poweroff", "release"],
            )
            summary = json.loads((workdir / "procedure" / "summary.json").read_text(encoding="utf-8"))
            self.assertEqual(summary["status"], "passed")

    def test_pre_flash_poweroff_failure_still_releases_reservation(self):
        with tempfile.TemporaryDirectory() as directory:
            temp_root = Path(directory)
            config = temp_root / "place.json"
            config.write_text(
                json.dumps({"transport_type": "mock", "reservation_token": "token-2"}),
                encoding="utf-8",
            )
            firmware = temp_root / "fw.bin"
            firmware.write_bytes(b"firmware")
            actions = temp_root / "actions.log"
            counter = temp_root / "poweroff.count"
            fake_control = temp_root / "fake-control.sh"
            fake_control.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
action=$3
printf '%s\\n' "$action" >> "${FAKE_ACTIONS_LOG}"
case "$action" in
  capabilities)
    printf '%s\\n' '{"schema_version":1,"transport_type":"mock","capabilities":["firmware.flash","power.on_ready","power.safe_off","os.exec","file.push","file.pull","serial.interact"]}'
    ;;
  capability-gate)
    printf '%s\\n' '{"schema_version":1,"ok":true,"transport_type":"mock","required":[],"missing":[]}'
    ;;
  safe-poweroff)
    n=$(cat "${FAKE_POWEROFF_COUNT}" 2>/dev/null || echo 0)
    n=$((n + 1))
    printf '%s\\n' "$n" > "${FAKE_POWEROFF_COUNT}"
    if [[ "$n" -eq 1 ]]; then
      printf 'pre-flash poweroff failed\\n' >&2
      exit 1
    fi
    ;;
  prepare|power-on|exec)
    ;;
  *)
    printf 'unexpected action: %s\\n' "$action" >&2
    exit 2
    ;;
esac
""",
                encoding="utf-8",
            )
            fake_control.chmod(0o700)
            fake_release = temp_root / "fake-release.sh"
            fake_release.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
printf 'release\\n' >> "${FAKE_ACTIONS_LOG}"
""",
                encoding="utf-8",
            )
            fake_release.chmod(0o700)
            workdir = temp_root / "run"
            environment = os.environ.copy()
            environment.update(
                {
                    "FAKE_ACTIONS_LOG": str(actions),
                    "FAKE_POWEROFF_COUNT": str(counter),
                    "FIRMWARE_DUT_CONTROL_SCRIPT": str(fake_control),
                    "FIRMWARE_BOARD_FARM_MCP_CLIENT": str(fake_release),
                    "WORKDIR_LOCAL": str(workdir),
                }
            )
            completed = subprocess.run(
                [
                    "bash",
                    str(self.root / "scripts/firmware-test-task.sh"),
                    "--firmware",
                    str(firmware),
                    "--config",
                    str(config),
                    "--procedure",
                    str(self.root / "procedures/os-command-check/procedure.json"),
                    "--param",
                    "command=uname -r",
                    "--param",
                    "expected=kernel",
                ],
                check=False,
                capture_output=True,
                text=True,
                env=environment,
            )
            self.assertNotEqual(completed.returncode, 0)
            recorded = actions.read_text(encoding="utf-8").splitlines()
            self.assertEqual(recorded.count("safe-poweroff"), 2, recorded)
            self.assertNotIn("prepare", recorded)
            self.assertEqual(recorded[-1], "release", recorded)

    def test_sigterm_releases_after_lifecycle_started(self):
        with tempfile.TemporaryDirectory() as directory:
            temp_root = Path(directory)
            config = temp_root / "place.json"
            config.write_text(json.dumps({"transport_type": "mock", "reservation_token": "token-signal"}), encoding="utf-8")
            actions = temp_root / "actions.log"
            fake_control = temp_root / "fake-control.sh"
            fake_control.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
action=$3
printf '%s\\n' "$action" >> "${FAKE_ACTIONS_LOG}"
case "$action" in
  capabilities) printf '%s\\n' '{"schema_version":1,"transport_type":"mock","capabilities":["power.on_ready","power.safe_off"]}' ;;
  capability-gate) printf '%s\\n' '{"schema_version":1,"ok":true,"transport_type":"mock","required":[],"missing":[]}' ;;
  power-on) ;;
  safe-poweroff) ;;
  *) exit 2 ;;
esac
""",
                encoding="utf-8",
            )
            fake_control.chmod(0o700)
            fake_release = temp_root / "fake-release.sh"
            fake_release.write_text("#!/usr/bin/env bash\nprintf 'release\\n' >> \"${FAKE_ACTIONS_LOG}\"\n", encoding="utf-8")
            fake_release.chmod(0o700)
            runner = temp_root / "interrupt.sh"
            runner.write_text("#!/usr/bin/env bash\nsleep 30\n", encoding="utf-8")
            runner.chmod(0o700)
            environment = os.environ.copy()
            environment.update({
                "FAKE_ACTIONS_LOG": str(actions),
                "FIRMWARE_DUT_CONTROL_SCRIPT": str(fake_control),
                "FIRMWARE_BOARD_FARM_MCP_CLIENT": str(fake_release),
                "WORKDIR_LOCAL": str(temp_root / "run"),
            })
            process = subprocess.Popen(
                ["bash", str(self.root / "scripts/firmware-test-task.sh"), "--config", str(config), "--", str(runner)],
                env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            time.sleep(0.5)
            process.terminate()
            completed = process.wait(timeout=10)
            self.assertEqual(completed, 130)
            self.assertEqual(actions.read_text(encoding="utf-8").splitlines(), [
                "capability-gate", "power-on", "release", "safe-poweroff", "release",
            ])

    def test_invalid_procedure_releases_reservation_before_exit(self):
        with tempfile.TemporaryDirectory() as directory:
            temp_root = Path(directory)
            config = temp_root / "place.json"
            config.write_text(json.dumps({"transport_type": "mock", "reservation_token": "token-preflight"}), encoding="utf-8")
            package = temp_root / "invalid-procedure.json"
            package.write_text("{}", encoding="utf-8")
            actions = temp_root / "actions.log"
            fake_control = temp_root / "fake-control.sh"
            fake_control.write_text("#!/usr/bin/env bash\nprintf control >> \"${FAKE_ACTIONS_LOG}\"\n", encoding="utf-8")
            fake_control.chmod(0o700)
            fake_release = temp_root / "fake-release.sh"
            fake_release.write_text(
                "#!/usr/bin/env bash\nprintf 'release\\n' >> \"${FAKE_ACTIONS_LOG}\"\n",
                encoding="utf-8",
            )
            fake_release.chmod(0o700)
            completed = subprocess.run(
                [
                    "bash", str(self.root / "scripts/firmware-test-task.sh"),
                    "--config", str(config), "--procedure", str(package),
                ],
                env={
                    **os.environ,
                    "FAKE_ACTIONS_LOG": str(actions),
                    "FIRMWARE_DUT_CONTROL_SCRIPT": str(fake_control),
                    "FIRMWARE_BOARD_FARM_MCP_CLIENT": str(fake_release),
                    "WORKDIR_LOCAL": str(temp_root / "run"),
                },
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(completed.returncode, 2, completed.stderr)
            self.assertEqual(actions.read_text(encoding="utf-8").splitlines(), ["release"])

    def test_reservation_heartbeat_runs_during_long_test(self):
        with tempfile.TemporaryDirectory() as directory:
            temp_root = Path(directory)
            config = temp_root / "place.json"
            config.write_text(json.dumps({"transport_type": "mock", "reservation_token": "token-heartbeat"}), encoding="utf-8")
            actions = temp_root / "actions.log"
            fake_control = temp_root / "fake-control.sh"
            fake_control.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
action=$3
printf '%s\\n' "$action" >> "${FAKE_ACTIONS_LOG}"
case "$action" in
  capabilities) printf '%s\\n' '{"schema_version":1,"transport_type":"mock","capabilities":["power.on_ready","power.safe_off"]}' ;;
  capability-gate) printf '%s\\n' '{"schema_version":1,"ok":true,"transport_type":"mock","required":[],"missing":[]}' ;;
  power-on|safe-poweroff) ;;
  *) exit 2 ;;
esac
""",
                encoding="utf-8",
            )
            fake_control.chmod(0o700)
            fake_release = temp_root / "fake-release.sh"
            fake_release.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$1" >> "${FAKE_ACTIONS_LOG}"
""",
                encoding="utf-8",
            )
            fake_release.chmod(0o700)
            runner = temp_root / "long-test.sh"
            runner.write_text("#!/usr/bin/env bash\nsleep 2\n", encoding="utf-8")
            runner.chmod(0o700)
            workdir = temp_root / "run"
            environment = {
                **os.environ,
                "FAKE_ACTIONS_LOG": str(actions),
                "FIRMWARE_DUT_CONTROL_SCRIPT": str(fake_control),
                "FIRMWARE_BOARD_FARM_MCP_CLIENT": str(fake_release),
                "FIRMWARE_BOARD_FARM_HEARTBEAT_INTERVAL_SECONDS": "1",
                "WORKDIR_LOCAL": str(workdir),
            }
            completed = subprocess.run(
                ["bash", str(self.root / "scripts/firmware-test-task.sh"), "--config", str(config), "--", str(runner)],
                env=environment, capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            calls = actions.read_text(encoding="utf-8").splitlines()
            self.assertGreaterEqual(calls.count("heartbeat"), 1, calls)
            self.assertEqual(calls[-1], "release", calls)

    def test_reservation_heartbeat_failure_stops_test_and_releases(self):
        with tempfile.TemporaryDirectory() as directory:
            temp_root = Path(directory)
            config = temp_root / "place.json"
            config.write_text(json.dumps({"transport_type": "mock", "reservation_token": "token-heartbeat-fail"}), encoding="utf-8")
            actions = temp_root / "actions.log"
            fake_control = temp_root / "fake-control.sh"
            fake_control.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
action=$3
printf '%s\\n' "$action" >> "${FAKE_ACTIONS_LOG}"
case "$action" in
  capabilities) printf '%s\\n' '{"schema_version":1,"transport_type":"mock","capabilities":["power.on_ready","power.safe_off"]}' ;;
  capability-gate) printf '%s\\n' '{"schema_version":1,"ok":true,"transport_type":"mock","required":[],"missing":[]}' ;;
  power-on|safe-poweroff) ;;
  *) exit 2 ;;
esac
""",
                encoding="utf-8",
            )
            fake_control.chmod(0o700)
            fake_release = temp_root / "fake-release.sh"
            fake_release.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$1" >> "${FAKE_ACTIONS_LOG}"
if [[ "$1" == heartbeat ]]; then
  if [[ -e "${HEARTBEAT_ONCE_FILE}" ]]; then exit 1; fi
  : > "${HEARTBEAT_ONCE_FILE}"
fi
""",
                encoding="utf-8",
            )
            fake_release.chmod(0o700)
            runner = temp_root / "long-test.sh"
            runner.write_text("#!/usr/bin/env bash\nsleep 30\n", encoding="utf-8")
            runner.chmod(0o700)
            environment = {
                **os.environ,
                "FAKE_ACTIONS_LOG": str(actions),
                "FIRMWARE_DUT_CONTROL_SCRIPT": str(fake_control),
                "FIRMWARE_BOARD_FARM_MCP_CLIENT": str(fake_release),
                "FIRMWARE_BOARD_FARM_HEARTBEAT_INTERVAL_SECONDS": "1",
                "WORKDIR_LOCAL": str(temp_root / "run"),
                "HEARTBEAT_ONCE_FILE": str(temp_root / "heartbeat.once"),
            }
            completed = subprocess.run(
                ["bash", str(self.root / "scripts/firmware-test-task.sh"), "--config", str(config), "--", str(runner)],
                env=environment, capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(completed.returncode, 130, completed.stderr)
            calls = actions.read_text(encoding="utf-8").splitlines()
            self.assertIn("heartbeat", calls)
            self.assertEqual(calls[-1], "release", calls)

    def _load_serial_login(self):
        import importlib

        libdir = str(self.root / "scripts/lib")
        if libdir not in sys.path:
            sys.path.insert(0, libdir)
        return importlib.import_module("raspi_serial_login")

    def _install_fake_serial(self, chunks):
        module = types.ModuleType("serial")

        class FakeSerialException(Exception):
            pass

        class FakeSerial:
            def __init__(self, port, baud, timeout=0.3):
                self._chunks = list(chunks)
                self.written: list[bytes] = []
                module._last_serial = self

            def read(self, _size):
                if not self._chunks:
                    return b""
                item = self._chunks.pop(0)
                if isinstance(item, Exception):
                    raise item
                return item

            def write(self, payload):
                self.written.append(payload)

            def flush(self):
                return None

            def close(self):
                return None

        module.Serial = FakeSerial
        module.SerialException = FakeSerialException
        sys.modules["serial"] = module
        return module

    def _serial_login_rc(self, module, chunks, args_extra=None):
        self._install_fake_serial(chunks)
        argv = [
            "--serial-port",
            "/dev/fake",
            "--username",
            "root",
            "--password",
            "secret",
            "--max-wait",
            "10",
            "--login-prompt",
            "ft login:",
            "--success-keyword",
            "Welcome",
        ] + list(args_extra or [])
        with mock.patch.object(module.subprocess, "run") as run:
            run.return_value = types.SimpleNamespace(returncode=0)
            rc = module.main(argv)
            power_calls = [
                call.args[0]
                for call in run.call_args_list
                if call.args and call.args[0] == "pulse-bon"
            ]
        return rc, power_calls

    def test_serial_login_pulses_power_on_only_when_serial_is_silent(self):
        module = self._load_serial_login()
        chunks = [b"", b"", b"Booting...\n", b"localhost login: ", b"Password: ", b"Welcome\n"]
        rc, power_calls = self._serial_login_rc(
            module,
            chunks,
            ["--power-on-command", "pulse-bon", "--power-on-retries", "1", "--probe-seconds", "0"],
        )
        self.assertEqual(rc, 0)
        self.assertEqual(power_calls, ["pulse-bon"])

    def test_serial_login_survives_transient_read_errors(self):
        module = self._load_serial_login()
        chunks = [
            OSError("readable but no data"),
            b"localhost login: ",
            b"Password: ",
            b"Welcome\n",
        ]
        rc, power_calls = self._serial_login_rc(
            module,
            chunks,
            ["--power-on-command", "pulse-bon", "--power-on-retries", "1", "--probe-seconds", "0"],
        )
        self.assertEqual(rc, 0)
        self.assertEqual(power_calls, ["pulse-bon"])

    def test_serial_login_skips_power_on_when_dut_already_responds(self):
        module = self._load_serial_login()
        chunks = [b"localhost login: ", b"Password: ", b"Welcome\n"]
        rc, power_calls = self._serial_login_rc(
            module,
            chunks,
            ["--power-on-command", "pulse-bon", "--power-on-retries", "1", "--probe-seconds", "0"],
        )
        self.assertEqual(rc, 0)
        self.assertEqual(power_calls, [])

    def test_serial_login_supports_localized_password_prompt(self):
        module = self._load_serial_login()
        chunks = [b"localhost login: ", "密码：".encode("utf-8"), b"Welcome\n"]
        rc, power_calls = self._serial_login_rc(
            module,
            chunks,
            ["--power-on-command", "pulse-bon", "--power-on-retries", "1", "--probe-seconds", "0"],
        )
        self.assertEqual(rc, 0)
        self.assertEqual(power_calls, [])

    def test_serial_login_decodes_password_prompt_split_across_reads(self):
        module = self._load_serial_login()
        prompt = "密码：".encode("utf-8")
        chunks = [b"localhost login: ", prompt[:2], prompt[2:], b"Welcome\n"]
        rc, power_calls = self._serial_login_rc(
            module,
            chunks,
            ["--power-on-command", "pulse-bon", "--power-on-retries", "1", "--probe-seconds", "0"],
        )
        self.assertEqual(rc, 0)
        self.assertEqual(power_calls, [])

    def test_serial_login_accepts_shell_prompt_without_welcome_banner(self):
        module = self._load_serial_login()
        chunks = [b"localhost login: ", "密码：".encode("utf-8"), b"root@localhost:~# "]
        rc, power_calls = self._serial_login_rc(
            module,
            chunks,
            ["--power-on-command", "pulse-bon", "--power-on-retries", "1", "--probe-seconds", "0"],
        )
        self.assertEqual(rc, 0)
        self.assertEqual(power_calls, [])

    def test_serial_login_sends_password_verbatim_with_dots(self):
        module = self._load_serial_login()
        chunks = [b"localhost login: ", "密码：".encode("utf-8"), b"Welcome\n"]
        rc, power_calls = self._serial_login_rc(
            module,
            chunks,
            [
                "--password",
                "ft123...",
                "--power-on-command",
                "pulse-bon",
                "--power-on-retries",
                "1",
                "--probe-seconds",
                "0",
            ],
        )
        self.assertEqual(rc, 0)
        self.assertEqual(power_calls, [])
        self.assertIn(b"ft123...\n", sys.modules["serial"]._last_serial.written)

    def test_serial_login_never_sends_empty_password_while_waiting(self):
        module = self._load_serial_login()
        chunks = [b"localhost login: "]
        with mock.patch.object(module, "NUDGE_INTERVAL_SECONDS", 0.01):
            rc, _ = self._serial_login_rc(
                module,
                chunks,
                ["--max-wait", "0.2", "--probe-seconds", "0"],
            )
        self.assertEqual(rc, 20)
        written = sys.modules["serial"]._last_serial.written
        self.assertEqual(written[0], b"\n")
        self.assertEqual(written[-1], b"root\n")

    def test_serial_login_sends_password_when_prompt_is_lost(self):
        module = self._load_serial_login()
        chunks = [b"localhost login: ", b"", b"", b"Welcome\n"]
        with mock.patch.object(module, "PASSWORD_PROMPT_GRACE_SECONDS", -1.0):
            rc, _ = self._serial_login_rc(
                module,
                chunks,
                ["--max-wait", "0.3", "--probe-seconds", "0"],
            )
        self.assertEqual(rc, 0)
        self.assertIn(b"secret\n", sys.modules["serial"]._last_serial.written)

    def test_place_writer_rejects_masked_credentials(self):
        spec = importlib.util.spec_from_file_location(
            "write_board_farm_place_file",
            self.root / "scripts/write-board-farm-place-file.py",
        )
        module = importlib.util.module_from_spec(spec)
        assert spec.loader is not None
        spec.loader.exec_module(module)
        with self.assertRaises(module.PlaceFileError):
            module.reject_masked_secrets(
                {"test_board": {"username": "ft", "password": "[REDACTED]"}}
            )
        # A real credential may legitimately contain dots.
        module.reject_masked_secrets(
            {"test_board": {"username": "ft", "password": "ft123..."}}
        )
        module.reject_masked_secrets(
            {"test_board": {"username": "ft", "password": "ft123123"}}
        )


if __name__ == "__main__":
    unittest.main()
