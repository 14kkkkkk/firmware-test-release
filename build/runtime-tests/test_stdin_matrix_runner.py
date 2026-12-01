from __future__ import annotations

import importlib.util
import json
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
MODULE_PATH = ROOT / "scripts/stdin-matrix-runner.py"


def load_module():
    spec = importlib.util.spec_from_file_location("stdin_matrix_runner", MODULE_PATH)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


def elf_header(machine: int, data_encoding: int = 1) -> bytes:
    ident = bytearray(16)
    ident[0:4] = b"\x7fELF"
    ident[4] = 2
    ident[5] = data_encoding
    ident[6] = 1
    endian = "<" if data_encoding == 1 else ">"
    return bytes(ident) + struct.pack(endian + "HH", 2, machine)


class StdinMatrixRunnerTests(unittest.TestCase):
    module = load_module()

    def test_read_elf_arch_for_x86_64_and_aarch64(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "binary"
            path.write_bytes(elf_header(0x3E))
            self.assertEqual(self.module.read_elf_arch(path), "x86_64")
            path.write_bytes(elf_header(0xB7))
            self.assertEqual(self.module.read_elf_arch(path), "aarch64")
            path.write_bytes(b"#!/bin/sh\n")
            self.assertIsNone(self.module.read_elf_arch(path))

    def test_extract_dut_arch_from_pyserial_transcript(self):
        transcript = (
            "[ft@localhost ~]$ sh -c 'uname -m'; __dut_control_rc=$?; "
            "printf '\\ndut_control_done_abc:%s\\n' \"$__dut_control_rc\"\n"
            "aarch64\n\n"
            "dut_control_done_abc:0\n"
            "[ft@localhost ~]$ "
        )
        self.assertEqual(self.module.extract_dut_arch(transcript), "aarch64")
        self.assertEqual(self.module.extract_dut_arch("x86_64\n"), "x86_64")

    def test_build_cases_cartesian_product_and_stdin_order(self):
        payload = {
            "stdin_template": "{hm_cfg}\n{check_mode}\n{ctl_addr}\n{ch}\n{sub_ch}\n",
            "order": ["ctl_addr", "ch"],
            "fixed": {"hm_cfg": "ffff", "check_mode": "1", "sub_ch": "0"},
            "axes": {
                "ctl_addr": ["8", "40", "4000", "8000", "10000", "20000", "40000"],
                "ch": ["0", "1", "2", "3", "4", "5", "6", "7"],
            },
        }
        cases = self.module.build_cases(payload)
        self.assertEqual(len(cases), 56)
        self.assertEqual(cases[0]["stdin"], "ffff\n1\n8\n0\n0\n")
        self.assertEqual(cases[1]["stdin"], "ffff\n1\n8\n1\n0\n")
        self.assertEqual(cases[-1]["stdin"], "ffff\n1\n40000\n7\n0\n")
        self.assertEqual(cases[0]["name"], "ctl_addr=8-ch=0")

    def test_build_cases_supports_explicit_cases(self):
        payload = {
            "cases": [
                {"name": "a", "stdin": "1\n", "args": ["--x"], "values": {"ch": "0"}},
                {"name": "b", "stdin": "2\n"},
            ]
        }
        cases = self.module.build_cases(payload)
        self.assertEqual([case["name"] for case in cases], ["a", "b"])
        self.assertEqual(cases[0]["args"], ["--x"])
        self.assertEqual(cases[1]["stdin"], "2\n")

    def _fake_control(self, root: Path, dut_arch: str = "aarch64") -> Path:
        script = root / "fake-dut-control.sh"
        script.write_text(
            """#!/usr/bin/env bash
set -euo pipefail
log="${FAKE_DUT_LOG:?}"
printf '%s\\n' "$*" >> "$log"
action="$3"
case "$action" in
  exec)
    shift 3
    [[ "$1" == "--command" ]] || { echo "missing --command" >&2; exit 2; }
    cmd="$2"
    if [[ "$cmd" == "uname -m" ]]; then
      printf '%s\\n' "$FAKE_DUT_ARCH"
      exit 0
    fi
    if [[ "$cmd" == mkdir\\ * || "$cmd" == chmod\\ * ]]; then
      exit 0
    fi
    printf 'addr=0x1234\\nnoise\\n'
    ;;
  push)
    ;;
  *)
    echo "unexpected action: $action" >&2
    exit 2
    ;;
esac
""",
            encoding="utf-8",
        )
        script.chmod(0o700)
        return script

    def _run_helper(
        self,
        root: Path,
        binary: Path,
        matrix: Path,
        dut_arch: str,
        extra_matrix: dict | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], Path, list[str]]:
        control = self._fake_control(root, dut_arch=dut_arch)
        config = root / "place.json"
        config.write_text(json.dumps({"transport_type": "raspberry_pi"}), encoding="utf-8")
        log = root / "actions.log"
        workdir = root / "run"
        environment = os.environ.copy()
        environment.update(
            {
                "FAKE_DUT_LOG": str(log),
                "FAKE_DUT_ARCH": dut_arch,
            }
        )
        completed = subprocess.run(
            [
                sys.executable,
                str(MODULE_PATH),
                "--binary",
                str(binary),
                "--matrix",
                str(matrix),
                "--config",
                str(config),
                "--workdir",
                str(workdir),
                "--dut-control",
                str(control),
                "--case-timeout-seconds",
                "10",
                "--timeout-seconds",
                "30",
            ],
            check=False,
            capture_output=True,
            text=True,
            env=environment,
        )
        recorded = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
        return completed, workdir, recorded

    def _write_matrix(self, root: Path, allow_mismatch: bool = False) -> Path:
        matrix = root / "matrix.json"
        matrix.write_text(
            json.dumps(
                {
                    "stdin_template": "{hm_cfg}\n{check_mode}\n{ctl_addr}\n{ch}\n{sub_ch}\n",
                    "order": ["ctl_addr", "ch"],
                    "fixed": {"hm_cfg": "ffff", "check_mode": "1", "sub_ch": "0"},
                    "axes": {"ctl_addr": ["8", "40"], "ch": ["0", "1"]},
                    "extract_regex": "(?m)^addr=.*$",
                    "allow_arch_mismatch": allow_mismatch,
                }
            ),
            encoding="utf-8",
        )
        return matrix

    def test_matching_architecture_runs_all_cases_and_writes_results(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "prog"
            binary.write_bytes(elf_header(0xB7))
            matrix = self._write_matrix(root)
            completed, workdir, recorded = self._run_helper(root, binary, matrix, "aarch64")
            self.assertEqual(completed.returncode, 0, completed.stderr)
            results = json.loads(
                (workdir / "stdin-matrix" / "results.json").read_text(encoding="utf-8")
            )
            self.assertTrue(results["preflight"]["ok"])
            self.assertEqual(
                results["summary"],
                {"status": "passed", "total": 4, "executed": 4, "passed": 4, "failed": 0},
            )
            self.assertEqual(results["cases"][0]["extracted"], ["addr=0x1234"])
            self.assertTrue((workdir / "stdin-matrix" / "results.md").is_file())
            self.assertTrue((workdir / "stdin-matrix" / "results.csv").is_file())
            self.assertTrue(any(" push " in line for line in recorded))
            exec_commands = [
                line for line in recorded if " exec " in line and "printf" in line
            ]
            self.assertEqual(len(exec_commands), 4)

    def test_architecture_mismatch_blocks_before_push(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "prog"
            binary.write_bytes(elf_header(0x3E))
            matrix = self._write_matrix(root)
            completed, workdir, recorded = self._run_helper(root, binary, matrix, "aarch64")
            self.assertEqual(completed.returncode, 2)
            self.assertIn("does not match", completed.stderr)
            self.assertFalse(any(" push " in line for line in recorded))
            results = json.loads(
                (workdir / "stdin-matrix" / "results.json").read_text(encoding="utf-8")
            )
            self.assertFalse(results["preflight"]["ok"])
            self.assertEqual(results["summary"]["status"], "blocked")
            self.assertEqual(results["cases"], [])

    def test_matrix_can_allow_architecture_mismatch(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "prog"
            binary.write_bytes(elf_header(0x3E))
            matrix = self._write_matrix(root, allow_mismatch=True)
            completed, workdir, recorded = self._run_helper(root, binary, matrix, "aarch64")
            self.assertEqual(completed.returncode, 0, completed.stderr)
            self.assertTrue(any(" push " in line for line in recorded))
            results = json.loads(
                (workdir / "stdin-matrix" / "results.json").read_text(encoding="utf-8")
            )
            self.assertTrue(results["preflight"]["ok"])


    def test_common_runner_executes_stdin_matrix_package(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "prog"
            binary.write_bytes(elf_header(0xB7))
            matrix = self._write_matrix(root)
            config = root / "place.json"
            config.write_text(
                json.dumps({"transport_type": "mock", "reservation_token": "token-3"}),
                encoding="utf-8",
            )
            actions = root / "actions.log"
            control = root / "fake-control.sh"
            control.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$*" >> "${FAKE_ACTIONS_LOG}"
action="$3"
case "$action" in
  capabilities)
    printf '%s\\n' '{"schema_version":1,"transport_type":"mock","capabilities":["firmware.flash","power.on_ready","power.safe_off","os.exec","file.push","file.pull","serial.interact"]}'
    ;;
  capability-gate)
    printf '%s\\n' '{"schema_version":1,"ok":true,"transport_type":"mock","required":[],"missing":[]}'
    ;;
  power-on|safe-poweroff|push)
    ;;
  exec)
    shift 3
    [[ "$1" == "--command" ]] || { echo "missing --command" >&2; exit 2; }
    cmd="$2"
    if [[ "$cmd" == "uname -m" ]]; then
      printf '%s\\n' aarch64
      exit 0
    fi
    if [[ "$cmd" == mkdir\\ * || "$cmd" == chmod\\ * ]]; then
      exit 0
    fi
    printf 'addr=0x1234\\nnoise\\n'
    ;;
  *)
    echo "unexpected action: $action" >&2
    exit 2
    ;;
esac
""",
                encoding="utf-8",
            )
            control.chmod(0o700)
            release = root / "fake-release.sh"
            release.write_text(
                """#!/usr/bin/env bash
set -euo pipefail
printf 'release\\n' >> "${FAKE_ACTIONS_LOG}"
""",
                encoding="utf-8",
            )
            release.chmod(0o700)
            workdir = root / "run"
            environment = os.environ.copy()
            environment.update(
                {
                    "FAKE_ACTIONS_LOG": str(actions),
                    "FIRMWARE_DUT_CONTROL_SCRIPT": str(control),
                    "FIRMWARE_BOARD_FARM_MCP_CLIENT": str(release),
                    "WORKDIR_LOCAL": str(workdir),
                }
            )
            completed = subprocess.run(
                [
                    "bash",
                    str(ROOT / "scripts/firmware-test-task.sh"),
                    "--config",
                    str(config),
                    "--procedure",
                    str(ROOT / "procedures/stdin-matrix/procedure.json"),
                    "--param",
                    f"binary={binary}",
                    "--param",
                    f"matrix={matrix}",
                ],
                check=False,
                capture_output=True,
                text=True,
                env=environment,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            results = json.loads(
                (workdir / "procedure" / "stdin-matrix" / "results.json").read_text(
                    encoding="utf-8"
                )
            )
            self.assertTrue(results["preflight"]["ok"])
            self.assertEqual(
                results["summary"],
                {"status": "passed", "total": 4, "executed": 4, "passed": 4, "failed": 0},
            )
            recorded = actions.read_text(encoding="utf-8").splitlines()
            self.assertTrue(any(" push " in line for line in recorded))
            self.assertEqual(recorded[-1], "release")


if __name__ == "__main__":
    unittest.main()
