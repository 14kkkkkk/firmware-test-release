from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

BMC_COMMON = r'''
resolve_config_path() { printf '%s\n' "$FAKE_CONFIG"; }
bmc_load_config_value() {
    case "$2" in
        BMC_TYPE) printf 'e2000' ;;
        BMC_HOST_REF) printf 'bmc-ref' ;;
        BMC_SSH_PORT) printf '22' ;;
        BMC_SERIAL_OVER_SSH_PORT) printf '2200' ;;
        BMC_FLASH_SCRIPT_REF) printf 'bmc-flash-script:e2000' ;;
        BMC_POWER_ON_COMMAND_REF) printf 'obmcutil chassison' ;;
        LOGIN_PROMPT) printf 'login:' ;;
        LOGIN_SUCCESS_KEYWORD) printf 'Welcome' ;;
        *) printf '%s' "${3:-}" ;;
    esac
}
bmc_load_first_config_value() { return 0; }
build_bmc_power_on_ssh_command() { printf 'power-on:%s' "$5"; }
bmc_sol_interact() { printf 'interact:%s\n' "${*: -1}" >> "$FAKE_CALLS"; }
bmc_sol_run() {
    printf 'readiness\n' >> "$FAKE_CALLS"
    return "${FAKE_SOL_RC:-0}"
}
bmc_power_status() {
    printf '%s\n' "${FAKE_POWER_STATUS:-off}"
}
run_bmc_ssh() {
    if [[ "$5" == mkdir* ]]; then return 0; fi
    printf '%s\n' "${FAKE_FLASH_OUTPUT:-bios flashcp updated successfully}"
    return "${FAKE_FLASH_RC:-0}"
}
run_bmc_scp() { return 0; }
'''


class BmcShellContractTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.scripts = self.root / "scripts"
        self.scripts.mkdir()
        (self.scripts / "bmc-common.sh").write_text(BMC_COMMON, encoding="utf-8")
        self.config = self.root / "place.json"
        self.config.write_text("{}", encoding="utf-8")
        self.calls = self.root / "calls.log"

    def run_script(self, name: str, *args: str, **extra_env: str):
        shutil.copy2(ROOT / "scripts" / name, self.scripts / name)
        env = {
            **os.environ,
            "FAKE_CONFIG": str(self.config),
            "FAKE_CALLS": str(self.calls),
            "BMC_HOST": "bmc-host",
            "BMC_SSH_PORT": "22",
            "BMC_SERIAL_OVER_SSH_PORT": "2200",
            "BMC_USERNAME": "bmc-user",
            "BMC_PASSWD": "bmc-pass",
            "DUT_USERNAME": "dut-user",
            "DUT_PASSWD": "dut-pass",
            "DUT_CONTROL_SAFE_POWEROFF_SCRIPT": str(self.root / "safe-poweroff.sh"),
            **extra_env,
        }
        safe_poweroff = self.root / "safe-poweroff.sh"
        safe_poweroff.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        safe_poweroff.chmod(0o700)
        return subprocess.run(
            ["bash", str(self.scripts / name), *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=10,
        )

    def test_power_on_and_cold_reboot_accept_pre_ready_interactions(self):
        interactions = self.root / "interactions.json"
        interactions.write_text("[]", encoding="utf-8")
        for args in (
            ("--config", str(self.config), "power-on", "--pre-ready-interactions", str(interactions)),
            ("--config", str(self.config), "reboot", "--mode", "cold", "--pre-ready-interactions", str(interactions)),
        ):
            completed = self.run_script("dut-control-bmc.sh", *args)
            self.assertEqual(completed.returncode, 0, completed.stderr)
        calls = self.calls.read_text(encoding="utf-8").splitlines()
        self.assertEqual(calls.count("interact:power-on:obmcutil chassison"), 2)
        self.assertEqual(calls.count("readiness"), 2)

    def test_bmc_sol_success_requires_power_status_off(self):
        for status, expected in (("off", 0), ("on", 1), ("unknown", 1)):
            completed = self.run_script(
                "bmc-safe-poweroff-dut.sh",
                FAKE_POWER_STATUS=status,
                FAKE_SOL_RC="0",
            )
            self.assertEqual(completed.returncode, expected, completed.stderr)

        firmware = self.root / "firmware.bin"
        firmware.write_bytes(b"fixture")
        (self.scripts / "e2k-flash-bios.sh").write_text("#!/bin/sh\n", encoding="utf-8")
        interactions = self.root / "interactions.json"
        interactions.write_text("[]", encoding="utf-8")

        failed = self.run_script(
            "bmc-flash-and-wait.sh", str(firmware),
            DUT_CONTROL_PRE_READY_INTERACTIONS_FILE=str(interactions),
            FAKE_FLASH_RC="7",
        )
        self.assertEqual(failed.returncode, 7, failed.stderr)
        calls = self.calls.read_text(encoding="utf-8") if self.calls.exists() else ""
        self.assertNotIn("interact:", calls)

        succeeded = self.run_script(
            "bmc-flash-and-wait.sh", str(firmware),
            DUT_CONTROL_PRE_READY_INTERACTIONS_FILE=str(interactions),
        )
        self.assertEqual(succeeded.returncode, 0, succeeded.stderr)
        self.assertIn("interact:power-on:obmcutil chassison", self.calls.read_text(encoding="utf-8"))
        self.assertIn("readiness", self.calls.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
