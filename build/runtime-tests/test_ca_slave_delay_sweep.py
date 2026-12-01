from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


FAKE_DUT_CONTROL = r"""#!/usr/bin/env bash
set -u

config="$2"
action="$3"
shift 3
printf '%s\n' "$action" >> "$FAKE_CALLS"

if [[ "$action" == "push" ]]; then
    exit 0
fi

if [[ "$action" == "prepare" ]]; then
    interactions=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --pre-ready-interactions) interactions="$2"; shift 2 ;;
            --firmware) shift 2 ;;
            *) shift ;;
        esac
    done
    value=""
    if [[ -n "$interactions" ]]; then
        value="$(grep -o '"send": "[^"]*"' "$interactions" | head -1 | sed 's/.*"send": "//; s/"$//')"
    fi
    printf 'prepare:%s\n' "$value" >> "$FAKE_CALLS"
    printf '%s\n' "$value" >> "$FAKE_REBOOTS"
    if [[ -n "${FAKE_FLASH_FAIL_VALUE:-}" && "$value" == "$FAKE_FLASH_FAIL_VALUE" ]]; then
        echo "错误: 未检测到烧录成功标记 'Verify: PASS'"
        exit 1
    fi
    echo "[Flash] Verify: PASS"
    echo "[Flash] 固件烧录成功（Verify: PASS）"
    if [[ -n "${FAKE_PREPARE_BOOT_FAIL_VALUE:-}" && "$value" == "$FAKE_PREPARE_BOOT_FAIL_VALUE" ]]; then
        echo "错误: 登录前串口交互失败"
        exit 1
    fi
    exit 0
fi

if [[ "$action" == "reboot" ]]; then
    interactions=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --pre-ready-interactions) interactions="$2"; shift 2 ;;
            *) shift ;;
        esac
    done
    value="$(grep -o '"send": "[^"]*"' "$interactions" | head -1 | sed 's/.*"send": "//; s/"$//')"
    printf 'force=%s\n' "${DUT_CONTROL_FORCE_HARD_POWER_CYCLE:-0}" >> "$FAKE_CALLS"
    printf 'allow=%s\n' "${ALLOW_BOFF_POWER_CYCLE:-0}" >> "$FAKE_CALLS"
    printf '%s\n' "$value" >> "$FAKE_REBOOTS"
    if [[ -n "${FAKE_REBOOT_RECOVERED_VALUE:-}" && "$value" == "$FAKE_REBOOT_RECOVERED_VALUE" ]]; then
        exit 75
    fi
    if [[ -n "${FAKE_REBOOT_FAIL_VALUE:-}" && "$value" == "$FAKE_REBOOT_FAIL_VALUE" ]]; then
        exit 1
    fi
    exit 0
fi

if [[ "$action" == "exec" ]]; then
    command="${2:-}"
    if [[ "$command" == "rm -f "* ]]; then
        exit 0
    fi
    value="$(printf '%s\n' "$command" | grep -o 'memtester-0x[0-9A-Fa-f]*' | head -1 | sed 's/memtester-//')"
    printf 'exec_mode=%s\n' "${DUT_CONTROL_EXEC_MODE:-}" >> "$FAKE_ENV"
    printf 'probe_interval=%s\n' "${DUT_CONTROL_SERIAL_IDLE_PROBE_SECONDS:-}" >> "$FAKE_ENV"
    printf 'probe_response=%s\n' "${DUT_CONTROL_SERIAL_IDLE_PROBE_RESPONSE_SECONDS:-}" >> "$FAKE_ENV"
    echo "=== monitor start ==="
    if [[ -n "${FAKE_PS_HEARTBEAT_HANG_VALUE:-}" && "$value" == "$FAKE_PS_HEARTBEAT_HANG_VALUE" ]]; then
        sleep 20
        echo "AFTER_SLEEP"
        exit 0
    fi
    echo "=== ps elapsed=0s ==="
    if [[ -n "${FAKE_HARNESS_VALUE:-}" && "$value" == "$FAKE_HARNESS_VALUE" ]]; then
        echo "error: DUT control harness failure"
        exit 64
    fi
    if [[ -n "${FAKE_WORKLOAD_RC2_VALUE:-}" && "$value" == "$FAKE_WORKLOAD_RC2_VALUE" ]]; then
        echo "[  164.0] EXT4-fs error (device sda2): simulated read-only transition"
        echo "sh: 1: cannot create /tmp/x.log.rc: Read-only file system"
        echo "DUT_CONTROL_DONE_deadbeefcafe:2"
        exit 2
    fi
    if [[ -n "${FAKE_FAILURE_VALUE:-}" && "$value" == "$FAKE_FAILURE_VALUE" ]]; then
        echo "FAILURE: pattern mismatch"
        exit 0
    fi
    if [[ -n "${FAKE_ERROR_VALUE:-}" && "$value" == "$FAKE_ERROR_VALUE" ]]; then
        echo "error: connection lost after reboot"
        exit 1
    fi
    if [[ -n "${FAKE_PROBE_VALUE:-}" && "$value" == "$FAKE_PROBE_VALUE" ]]; then
        # 串口会回显下发的命令行，其中含字面量 DUT_CONTROL_DONE_<hash>:%s；
        # 这不是真实完成标记，必须不被误判。
        echo "root@dut:~# sh -c '...; printf DUT_CONTROL_DONE_deadbeefcafe:%s \\"\$rc\\" ...'"
        echo "[serial-idle-probe] sending Enter probe #1 after 900s"
        echo "[serial-idle-probe] no serial response within 10s after Enter probe #1; treating DUT as hung" >&2
        exit 124
    fi
    if [[ -n "${FAKE_ALIVE_VALUE:-}" && "$value" == "$FAKE_ALIVE_VALUE" ]]; then
        for _ in 1 2 3 4 5; do
            echo "=== ps elapsed=1s run.sh alive ==="
            sleep 1
        done
        exit 0
    fi
    echo "all patterns passed"
    exit 0
fi

exit 0
"""


class CaSlaveDelaySweepTests(unittest.TestCase):
    root = Path(__file__).resolve().parents[1]

    def run_sweep(self, *, extra_env=None, monitor_interval=900, probe_response_timeout=10,
                  ps_heartbeat_grace=120, rounds_per_value=1, extra_args=None):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        temp_root = Path(temp.name)
        fake = temp_root / "fake-dut-control.sh"
        fake.write_text(FAKE_DUT_CONTROL, encoding="utf-8")
        fake.chmod(0o700)
        config = temp_root / "place.json"
        config.write_text("{}", encoding="utf-8")
        firmware = temp_root / "firmware.bin"
        firmware.write_bytes(b"fake firmware")
        calls = temp_root / "calls.log"
        reboots = temp_root / "reboots.log"
        results = temp_root / "results"
        env_log = results / "env.log"

        environment = os.environ.copy()
        environment.update(
            {
                "FIRMWARE_TEST_LIFECYCLE_OWNED": "1",
                "FIRMWARE_DUT_CONTROL_SCRIPT": str(fake),
                "FIRMWARE_TEST_RUN_ID": "testrun",
                "FIRMWARE_TEST_FIRMWARE": str(firmware),
                "FAKE_CALLS": str(calls),
                "FAKE_REBOOTS": str(reboots),
                "FAKE_ENV": str(env_log),
            }
        )
        environment.update(extra_env or {})
        args = [
            "bash",
            str(self.root / "scripts/ca-slave-delay-sweep.sh"),
            "--config",
            str(config),
            "--start",
            "0x100",
            "--end",
            "0x140",
            "--step",
            "0x10",
            "--test-command",
            "cd /opt/pttp/memtester-4.3.0 && ./run.sh 8 900",
            "--monitor-interval",
            str(monitor_interval),
            "--probe-response-timeout",
            str(probe_response_timeout),
            "--ps-heartbeat-grace",
            str(ps_heartbeat_grace),
            "--rounds-per-value",
            str(rounds_per_value),
            "--exec-timeout",
            "60",
            "--reboot-before-first",
        ]
        args.extend(extra_args or [])
        args.extend(["--results-parent", str(results)])
        completed = subprocess.run(
            args,
            cwd=str(self.root),
            env=environment,
            capture_output=True,
            text=True,
        )
        run_dir = results / "ca-slave-delay-testrun"
        return completed, run_dir, reboots, calls

    def test_sweep_records_pass_fail_and_continues(self):
        completed, run_dir, reboots, calls = self.run_sweep(
            extra_env={
                "FAKE_FAILURE_VALUE": "0x110",
                "FAKE_ERROR_VALUE": "0x120",
            }
        )
        self.assertEqual(completed.returncode, 1, completed.stderr)
        summary = json.loads((run_dir / "summary.json").read_text(encoding="utf-8"))
        self.assertEqual(summary["status"], "completed_with_failures")
        self.assertEqual(summary["total"], 5)
        self.assertEqual(summary["executed"], 5)
        self.assertEqual(summary["pass_count"], 3)
        self.assertEqual(summary["fail_count"], 2)
        self.assertEqual(summary["values"]["0x110"], "fail")
        self.assertEqual(summary["values"]["0x120"], "fail")
        self.assertEqual(summary["values"]["0x130"], "pass")
        reboot_values = reboots.read_text(encoding="utf-8").split()
        self.assertEqual(reboot_values, ["0x100", "0x110", "0x120", "0x130", "0x140"])
        for value in ("0x100", "0x110", "0x120", "0x130", "0x140"):
            log = (run_dir / f"value-{value}-r1.log").read_text(encoding="utf-8")
            self.assertIn("=== ps elapsed=0s ===", log)
            serial = (run_dir / f"value-{value}-serial.log").read_text(encoding="utf-8")
            self.assertIn("power-on / boot phase serial", serial)
            self.assertIn("post-login workload phase serial", serial)
            self.assertIn(f"ca_slave_delay value: {value}", serial)
        interactions = json.loads(
            (run_dir / "value-0x100-r1-interactions.json").read_text(encoding="utf-8")
        )
        self.assertEqual([item["send"] for item in interactions], ["0x100"])
        self.assertIn("exec", calls.read_text(encoding="utf-8"))

    def test_harness_error_aborts_sweep(self):
        completed, run_dir, _, _ = self.run_sweep(
            extra_env={"FAKE_HARNESS_VALUE": "0x120"}
        )
        self.assertEqual(completed.returncode, 2, completed.stderr)
        summary = json.loads((run_dir / "summary.json").read_text(encoding="utf-8"))
        self.assertEqual(summary["status"], "aborted")
        self.assertEqual(summary["executed"], 3)
        self.assertEqual(summary["error_count"], 1)
        self.assertEqual(summary["values"]["0x120"], "error")

    def test_workload_rc2_with_done_marker_is_fail_and_continues(self):
        # 远端命令已完成（有 DUT_CONTROL_DONE 标记）但负载返回 2（如 DUT 根文件
        # 系统转只读）：应记该轮 fail 并继续，而不是当成 dut-control 错误中止。
        completed, run_dir, _, _ = self.run_sweep(
            extra_env={"FAKE_WORKLOAD_RC2_VALUE": "0x120"}
        )
        self.assertEqual(completed.returncode, 1, completed.stderr)
        summary = json.loads((run_dir / "summary.json").read_text(encoding="utf-8"))
        self.assertEqual(summary["status"], "completed_with_failures")
        self.assertEqual(summary["executed"], 5)
        self.assertEqual(summary["error_count"], 0)
        self.assertEqual(summary["values"]["0x120"], "fail")

    def test_boot_failure_is_recorded_and_next_value_runs(self):
        completed, run_dir, reboots, _ = self.run_sweep(
            extra_env={"FAKE_REBOOT_FAIL_VALUE": "0x120"}
        )
        self.assertEqual(completed.returncode, 1, completed.stderr)
        summary = json.loads((run_dir / "summary.json").read_text(encoding="utf-8"))
        self.assertEqual(summary["values"]["0x120"], "fail")
        self.assertEqual(summary["values"]["0x130"], "pass")
        reboot_values = reboots.read_text(encoding="utf-8").split()
        self.assertEqual(reboot_values, ["0x100", "0x110", "0x120", "0x130", "0x140"])
        serial = (run_dir / "value-0x120-serial.log").read_text(encoding="utf-8")
        self.assertIn("power-on / boot phase serial", serial)
        self.assertNotIn("post-login workload phase serial", serial)

    def test_recovered_boot_hang_is_fail_and_skips_workload(self):
        completed, run_dir, reboots, calls = self.run_sweep(
            extra_env={"FAKE_REBOOT_RECOVERED_VALUE": "0x120"}
        )
        self.assertEqual(completed.returncode, 1, completed.stderr)
        summary = json.loads((run_dir / "summary.json").read_text(encoding="utf-8"))
        self.assertEqual(summary["values"]["0x120"], "fail")
        self.assertEqual(summary["values"]["0x130"], "pass")
        self.assertEqual(summary["executed"], 5)
        self.assertTrue((run_dir / "value-0x120-r1-boot.log").is_file())
        serial = (run_dir / "value-0x120-serial.log").read_text(encoding="utf-8")
        self.assertIn("power-on / boot phase serial", serial)
        self.assertNotIn("post-login workload phase serial", serial)
        actions = calls.read_text(encoding="utf-8").split()
        self.assertEqual(actions.count("exec"), 4)
        reboot_values = reboots.read_text(encoding="utf-8").split()
        self.assertEqual(reboot_values, ["0x100", "0x110", "0x120", "0x130", "0x140"])

    def test_serial_probe_failure_marks_fail_and_continues(self):
        completed, run_dir, reboots, _ = self.run_sweep(
            extra_env={"FAKE_PROBE_VALUE": "0x110"},
            monitor_interval=2,
            probe_response_timeout=1,
        )
        self.assertEqual(completed.returncode, 1, completed.stderr)
        summary = json.loads((run_dir / "summary.json").read_text(encoding="utf-8"))
        self.assertEqual(summary["values"]["0x110"], "fail")
        self.assertEqual(
            summary["value_details"]["0x110"]["reason"],
            "serial_idle_probe_no_response",
        )
        self.assertEqual(summary["values"]["0x120"], "pass")
        reboot_values = reboots.read_text(encoding="utf-8").split()
        self.assertEqual(reboot_values, ["0x100", "0x110", "0x120", "0x130", "0x140"])

    def test_long_running_exec_with_ps_output_passes(self):
        completed, run_dir, _, _ = self.run_sweep(
            extra_env={"FAKE_ALIVE_VALUE": "0x110"},
            monitor_interval=2,
            probe_response_timeout=1,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        summary = json.loads((run_dir / "summary.json").read_text(encoding="utf-8"))
        self.assertEqual(summary["values"]["0x110"], "pass")
        self.assertEqual(summary["value_details"]["0x110"]["reason"], "completed")
        self.assertGreaterEqual(
            summary["value_details"]["0x110"]["workload_duration_seconds"], 4
        )

    def test_exec_uses_serial_probe_environment(self):
        completed, run_dir, _, _ = self.run_sweep(
            monitor_interval=2,
            probe_response_timeout=1,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        lines = (run_dir.parent / "env.log").read_text(encoding="utf-8").splitlines()
        self.assertEqual(
            [line for line in lines if line.startswith("exec_mode=")],
            ["exec_mode=pyserial"] * 5,
        )
        self.assertEqual(
            [line for line in lines if line.startswith("probe_interval=")],
            ["probe_interval=2"] * 5,
        )
        self.assertEqual(
            [line for line in lines if line.startswith("probe_response=")],
            ["probe_response=1"] * 5,
        )

    def test_probe_response_timeout_must_be_less_than_monitor_interval(self):
        completed, _, _, _ = self.run_sweep(
            monitor_interval=900,
            probe_response_timeout=900,
        )
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertIn("--probe-response-timeout", completed.stderr)

    def test_sweep_does_not_force_hard_power_cycle_for_normal_reboot(self):
        completed, _, _, calls = self.run_sweep(
            extra_env={"ALLOW_BOFF_POWER_CYCLE": "1"}
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        lines = calls.read_text(encoding="utf-8").splitlines()
        force_lines = [line for line in lines if line.startswith("force=")]
        self.assertEqual(force_lines, ["force=0"] * 5)
        allow_lines = [line for line in lines if line.startswith("allow=")]
        self.assertEqual(allow_lines, ["allow=1"] * 5)

    def test_reflash_before_each_prepares_every_value(self):
        completed, run_dir, reboots, calls = self.run_sweep(
            extra_args=["--reflash-before-each", "1"],
            extra_env={"ALLOW_BOFF_POWER_CYCLE": "1"},
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        values = reboots.read_text(encoding="utf-8").split()
        self.assertEqual(values, ["0x100", "0x110", "0x120", "0x130", "0x140"])
        lines = calls.read_text(encoding="utf-8").splitlines()
        self.assertEqual(lines.count("prepare"), 5)
        self.assertEqual(lines.count("reboot"), 0)
        self.assertEqual(lines.count("exec"), 5)
        boot_log = (run_dir / "value-0x100-r1-boot.log").read_text(encoding="utf-8")
        self.assertIn("Verify: PASS", boot_log)
        serial = (run_dir / "value-0x100-serial.log").read_text(encoding="utf-8")
        self.assertIn("power-on / boot phase serial", serial)
        self.assertIn("post-login workload phase serial", serial)

    def test_reflash_flash_failure_aborts_sweep(self):
        completed, run_dir, _, _ = self.run_sweep(
            extra_args=["--reflash-before-each", "1"],
            extra_env={"FAKE_FLASH_FAIL_VALUE": "0x120"},
        )
        self.assertEqual(completed.returncode, 2, completed.stderr)
        summary = json.loads((run_dir / "summary.json").read_text(encoding="utf-8"))
        self.assertEqual(summary["status"], "aborted")
        self.assertEqual(summary["executed"], 3)
        self.assertEqual(summary["error_count"], 1)
        self.assertEqual(summary["values"]["0x120"], "error")
        self.assertEqual(
            summary["value_details"]["0x120"]["reason"], "firmware_flash_failed"
        )

    def test_reflash_boot_failure_marks_fail_and_continues(self):
        completed, run_dir, reboots, calls = self.run_sweep(
            extra_args=["--reflash-before-each", "1"],
            extra_env={"FAKE_PREPARE_BOOT_FAIL_VALUE": "0x120"},
        )
        self.assertEqual(completed.returncode, 1, completed.stderr)
        summary = json.loads((run_dir / "summary.json").read_text(encoding="utf-8"))
        self.assertEqual(summary["values"]["0x120"], "fail")
        self.assertEqual(summary["values"]["0x130"], "pass")
        self.assertEqual(
            summary["value_details"]["0x120"]["reason"], "boot_failed"
        )
        values = reboots.read_text(encoding="utf-8").split()
        self.assertEqual(values, ["0x100", "0x110", "0x120", "0x130", "0x140"])
        lines = calls.read_text(encoding="utf-8").splitlines()
        self.assertEqual(lines.count("prepare"), 5)
        self.assertEqual(lines.count("exec"), 4)

    def test_reflash_before_each_rejects_invalid_value(self):
        completed, _, _, _ = self.run_sweep(
            extra_args=["--reflash-before-each", "2"],
        )
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertIn("--reflash-before-each", completed.stderr)

    def test_ps_heartbeat_hang_is_fail_and_continues(self):
        completed, run_dir, reboots, _ = self.run_sweep(
            extra_env={"FAKE_PS_HEARTBEAT_HANG_VALUE": "0x110"},
            monitor_interval=5,
            probe_response_timeout=1,
            ps_heartbeat_grace=2,
        )
        self.assertEqual(completed.returncode, 1, completed.stderr)
        summary = json.loads((run_dir / "summary.json").read_text(encoding="utf-8"))
        self.assertEqual(summary["values"]["0x110"], "fail")
        self.assertEqual(
            summary["value_details"]["0x110"]["reason"], "ps_heartbeat_timeout"
        )
        self.assertEqual(summary["values"]["0x120"], "pass")
        reboot_values = reboots.read_text(encoding="utf-8").split()
        self.assertEqual(reboot_values, ["0x100", "0x110", "0x120", "0x130", "0x140"])
        self.assertIn("[ps-heartbeat-watchdog]", completed.stdout + completed.stderr)
        log = (run_dir / "value-0x110-r1.log").read_text(encoding="utf-8")
        self.assertNotIn("AFTER_SLEEP", log)

    def test_serial_logs_are_timestamped(self):
        import re

        stamp = re.compile(r"^\[\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}\]: ")
        completed, run_dir, _, _ = self.run_sweep(
            extra_args=["--reflash-before-each", "1"],
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        workload = (run_dir / "value-0x100-r1.log").read_text(encoding="utf-8")
        wlines = [line for line in workload.splitlines() if line.strip()]
        self.assertTrue(wlines)
        self.assertTrue(all(stamp.match(line) for line in wlines), workload[:600])
        boot = (run_dir / "value-0x100-r1-boot.log").read_text(encoding="utf-8")
        blines = [line for line in boot.splitlines() if line.strip()]
        self.assertTrue(blines)
        self.assertTrue(all(stamp.match(line) for line in blines), boot[:600])

    def test_rounds_per_value_aggregates_three_rounds(self):
        completed, run_dir, reboots, calls = self.run_sweep(
            rounds_per_value=3,
            extra_env={"FAKE_FAILURE_VALUE": "0x110"},
        )
        self.assertEqual(completed.returncode, 1, completed.stderr)
        summary = json.loads((run_dir / "summary.json").read_text(encoding="utf-8"))
        self.assertEqual(summary["rounds_per_value"], 3)
        self.assertEqual(summary["values"]["0x110"], "fail")
        self.assertEqual(summary["value_details"]["0x110"]["pass_count"], 0)
        self.assertEqual(summary["value_details"]["0x110"]["fail_count"], 3)
        self.assertEqual(
            [r["round"] for r in summary["value_details"]["0x110"]["rounds"]],
            [1, 2, 3],
        )
        self.assertEqual(summary["values"]["0x100"], "pass")
        self.assertEqual(summary["value_details"]["0x100"]["pass_count"], 3)
        self.assertEqual(summary["value_details"]["0x100"]["fail_count"], 0)
        reboot_values = reboots.read_text(encoding="utf-8").split()
        self.assertEqual(len(reboot_values), 15)
        self.assertEqual(len([c for c in calls.read_text(encoding="utf-8").splitlines() if c == "exec"]), 15)
        for value in ("0x100", "0x110", "0x120", "0x130", "0x140"):
            for rnd in (1, 2, 3):
                self.assertTrue((run_dir / f"value-{value}-r{rnd}.log").is_file())
                self.assertTrue((run_dir / f"value-{value}-r{rnd}-boot.log").is_file())
        merged = (run_dir / "value-0x110-serial.log").read_text(encoding="utf-8")
        self.assertIn("round 1 / 3", merged)
        self.assertIn("round 3 / 3", merged)


if __name__ == "__main__":
    unittest.main()
