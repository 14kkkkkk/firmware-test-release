from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path


class RaspiColdRebootFallbackTests(unittest.TestCase):
    root = Path(__file__).resolve().parents[1]

    def run_reboot(
        self,
        *,
        allow: bool,
        soft_rc: int = 1,
        poweron_fail_once: bool = False,
        report_recovered: bool = False,
        force_hard_cycle: bool = False,
    ):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        temp_root = Path(temp.name)
        config = temp_root / "config.json"
        config.write_text('{"transport_type":"raspberry_pi"}', encoding="utf-8")
        log = temp_root / "calls.log"
        counter = temp_root / "poweron.count"

        soft = temp_root / "soft.sh"
        soft.write_text(
            f"#!/usr/bin/env bash\necho soft >> \"$FAKE_LOG\"\nexit {soft_rc}\n",
            encoding="utf-8",
        )
        hard = temp_root / "hard.sh"
        hard.write_text(
            "#!/usr/bin/env bash\necho hard >> \"$FAKE_LOG\"\nexit 0\n",
            encoding="utf-8",
        )
        poweron = temp_root / "poweron.sh"
        poweron.write_text(
            """#!/usr/bin/env bash
count=0
if [[ -f "$COUNT_FILE" ]]; then count=$(cat "$COUNT_FILE"); fi
count=$((count + 1))
printf '%s' "$count" > "$COUNT_FILE"
echo "poweron$count" >> "$FAKE_LOG"
if [[ "$count" -eq 1 && "${FAIL_FIRST:-0}" == "1" ]]; then exit 1; fi
exit 0
""",
            encoding="utf-8",
        )
        for script in (soft, hard, poweron):
            script.chmod(0o700)

        environment = os.environ.copy()
        environment.update(
            {
                "FAKE_LOG": str(log),
                "COUNT_FILE": str(counter),
                "FAIL_FIRST": "1" if poweron_fail_once else "0",
                "DUT_CONTROL_SAFE_POWEROFF_SCRIPT": str(soft),
                "DUT_CONTROL_HARD_POWER_OFF_SCRIPT": str(hard),
                "DUT_CONTROL_POWER_ON_SCRIPT": str(poweron),
            }
        )
        if allow:
            environment["ALLOW_BOFF_POWER_CYCLE"] = "1"
        if force_hard_cycle:
            environment["DUT_CONTROL_FORCE_HARD_POWER_CYCLE"] = "1"
        if report_recovered:
            environment["DUT_CONTROL_REPORT_RECOVERED_BOOT_FAILURE"] = "1"
        completed = subprocess.run(
            [
                "bash",
                str(self.root / "scripts/dut-control-raspberry-pi.sh"),
                "--config",
                str(config),
                "reboot",
                "--mode",
                "cold",
            ],
            cwd=str(self.root),
            env=environment,
            capture_output=True,
            text=True,
        )
        calls = log.read_text(encoding="utf-8").split() if log.is_file() else []
        return completed, calls

    def test_reboot_blocks_when_hard_power_cycle_is_not_authorized(self):
        completed, calls = self.run_reboot(allow=False)
        self.assertNotEqual(completed.returncode, 0)
        self.assertEqual(calls, ["soft"])

    def test_authorized_reboot_runs_boff_then_power_on_when_safe_poweroff_fails(self):
        completed, calls = self.run_reboot(allow=True)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(calls, ["soft", "hard", "poweron1"])

    def test_authorized_reboot_retries_power_on_after_boff(self):
        completed, calls = self.run_reboot(
            allow=True, soft_rc=0, poweron_fail_once=True
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(calls, ["soft", "poweron1", "hard", "poweron2"])

    def test_recovered_boot_failure_is_reported_when_requested(self):
        completed, calls = self.run_reboot(
            allow=True,
            soft_rc=0,
            poweron_fail_once=True,
            report_recovered=True,
        )
        self.assertEqual(completed.returncode, 75, completed.stderr)
        self.assertIn("recovered boot failure", completed.stderr)
        self.assertEqual(calls, ["soft", "poweron1", "hard", "poweron2"])

    def test_recovered_boot_failure_is_not_reported_by_default(self):
        completed, calls = self.run_reboot(
            allow=True, soft_rc=0, poweron_fail_once=True
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(calls, ["soft", "poweron1", "hard", "poweron2"])

    def test_power_on_failure_blocks_without_authorization(self):
        completed, calls = self.run_reboot(
            allow=False, soft_rc=0, poweron_fail_once=True
        )
        self.assertNotEqual(completed.returncode, 0)
        self.assertEqual(calls, ["soft", "poweron1"])

    def test_forced_hard_power_cycle_boffs_even_after_safe_poweroff(self):
        completed, calls = self.run_reboot(
            allow=True, soft_rc=0, force_hard_cycle=True
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(calls, ["soft", "hard", "poweron1"])

    def test_forced_hard_power_cycle_requires_authorization(self):
        completed, calls = self.run_reboot(
            allow=False, soft_rc=0, force_hard_cycle=True
        )
        self.assertNotEqual(completed.returncode, 0)
        self.assertEqual(calls, ["soft"])

    def run_safe_poweroff(self, *, allow: bool, soft_rc: int = 0):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        temp_root = Path(temp.name)
        config = temp_root / "config.json"
        config.write_text('{"transport_type":"raspberry_pi"}', encoding="utf-8")
        log = temp_root / "calls.log"

        soft = temp_root / "soft.sh"
        soft.write_text(
            f"#!/usr/bin/env bash\necho soft >> \"$FAKE_LOG\"\nexit {soft_rc}\n",
            encoding="utf-8",
        )
        hard = temp_root / "hard.sh"
        hard.write_text(
            "#!/usr/bin/env bash\necho hard >> \"$FAKE_LOG\"\nexit 0\n",
            encoding="utf-8",
        )
        for script in (soft, hard):
            script.chmod(0o700)

        environment = os.environ.copy()
        environment.update(
            {
                "FAKE_LOG": str(log),
                "DUT_CONTROL_SAFE_POWEROFF_SCRIPT": str(soft),
                "DUT_CONTROL_HARD_POWER_OFF_SCRIPT": str(hard),
            }
        )
        if allow:
            environment["ALLOW_BOFF_POWER_CYCLE"] = "1"
        completed = subprocess.run(
            [
                "bash",
                str(self.root / "scripts/dut-control-raspberry-pi.sh"),
                "--config",
                str(config),
                "safe-poweroff",
            ],
            cwd=str(self.root),
            env=environment,
            capture_output=True,
            text=True,
        )
        calls = log.read_text(encoding="utf-8").split() if log.is_file() else []
        return completed, calls

    def test_safe_poweroff_uses_serial_shutdown_without_boff(self):
        completed, calls = self.run_safe_poweroff(allow=False, soft_rc=0)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(calls, ["soft"])

    def test_authorized_safe_poweroff_falls_back_to_boff(self):
        completed, calls = self.run_safe_poweroff(allow=True, soft_rc=1)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(calls, ["soft", "hard"])

    def test_safe_poweroff_failure_blocks_without_authorization(self):
        completed, calls = self.run_safe_poweroff(allow=False, soft_rc=1)
        self.assertNotEqual(completed.returncode, 0)
        self.assertEqual(calls, ["soft"])


class RaspiSerialPoweroffFallbackTests(unittest.TestCase):
    root = Path(__file__).resolve().parents[1]

    def run_fallback(self, *, allow, soft_rc):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        temp_root = Path(temp.name)
        force_log = temp_root / "force.log"

        environment = os.environ.copy()
        environment["FORCE_LOG"] = str(force_log)
        environment["FAKE_SOFT_RC"] = str(soft_rc)
        if allow:
            environment["ALLOW_BOFF_POWER_CYCLE"] = "1"
        else:
            environment.pop("ALLOW_BOFF_POWER_CYCLE", None)

        script = r"""
set -euo pipefail
source scripts/raspi-common.sh
run_remote_serial_poweroff_sequence() { return "${FAKE_SOFT_RC:-1}"; }
run_ssh_with_password() { printf '%s\n' "$5" >> "$FORCE_LOG"; return 0; }
run_remote_serial_poweroff_with_force_fallback \
  pi 22 piuser pipass /dev/ttyUSB0 115200 root rootpw 20 \
  "sudo poweroff" "ft login:" "bash -ic 'source /etc/bash.bashrc && boff'" 5
"""
        completed = subprocess.run(
            ["bash", "-c", script],
            cwd=str(self.root),
            env=environment,
            capture_output=True,
            text=True,
        )
        lines = (
            force_log.read_text(encoding="utf-8").splitlines()
            if force_log.is_file()
            else []
        )
        return completed, lines

    def test_timeout_uses_authorized_force_fallback(self):
        completed, lines = self.run_fallback(allow=True, soft_rc=1)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(lines, ["bash -ic 'source /etc/bash.bashrc && boff'"])

    def test_timeout_blocks_without_authorization(self):
        completed, lines = self.run_fallback(allow=False, soft_rc=1)
        self.assertEqual(completed.returncode, 1, completed.stderr)
        self.assertEqual(lines, [])

    def test_silent_serial_does_not_force_power_off(self):
        completed, lines = self.run_fallback(allow=True, soft_rc=20)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(lines, [])


if __name__ == "__main__":
    unittest.main()
