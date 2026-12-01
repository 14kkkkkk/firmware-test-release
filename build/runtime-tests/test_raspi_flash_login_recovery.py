from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path


FAKE_RASPI_COMMON = r'''
# Minimal stub of scripts/raspi-common.sh for the flash/login recovery test.
PI_HOST=pi-host
PI_PORT=22
PI_USERNAME=pi
PI_PASSWD=pw
SERIAL_PORT=/dev/ttyFAKE
SERIAL_BAUD=115200

resolve_config_path() { printf '%s\n' "${FAKE_CONFIG:-}"; }

load_config_value() {
    case "$2" in
        PI_HOST) printf '%s\n' pi-host ;;
        REMOTE_FIRMWARE_DIR) printf '%s\n' /tmp/fw ;;
        FLASH_COMMAND) printf '%s\n' 'flash {firmware_basename}' ;;
        SERIAL_PORT) printf '%s\n' /dev/ttyFAKE ;;
        SERIAL_MAX_WAIT) printf '%s\n' 20 ;;
        pre_login_serial_interactions) printf '%s\n' '[]' ;;
        LOGIN_PROMPT) printf '%s\n' 'ft login:' ;;
        LOGIN_SUCCESS_KEYWORD) printf '%s\n' 'Welcome' ;;
        POWER_ON_COMMAND) printf '%s\n' 'bon' ;;
        POWER_CYCLE_COMMAND) printf '%s\n' '' ;;
        SERIAL_NO_RESPONSE_ROUNDS) printf '%s\n' 5 ;;
        *) printf '%s\n' "${3:-}" ;;
    esac
}

load_first_config_value() {
    case "$2 $3" in
        PI_PORT*|"PI_PORT TEST_BOARD_SSH_PORT") printf '%s\n' 22 ;;
        "PI_USERNAME TEST_BOARD_USERNAME") printf '%s\n' pi ;;
        "PI_PASSWD TEST_BOARD_PASSWD") printf '%s\n' pw ;;
        "SERIAL_BAUD BAUD_RATE") printf '%s\n' 115200 ;;
        "TEST_BOARD_IP SERVER_IP") printf '%s\n' 1.2.3.4 ;;
        "TEST_BOARD_USERNAME SERVER_USERNAME") printf '%s\n' root ;;
        "TEST_BOARD_PASSWD SERVER_PASSWD") printf '%s\n' pw ;;
        "POWER_OFF_SERIAL_COMMAND POWER_OFF_COMMAND") printf '%s\n' 'sudo poweroff' ;;
        "FORCE_POWER_OFF_COMMAND POWER_OFF_FORCE_COMMAND") printf '%s\n' 'boff' ;;
        *) printf '%s\n' "${4:-}" ;;
    esac
}

run_ssh_with_password() {
    if [[ "$*" == *"raspi-usb-vbus-cycle"* ]]; then echo "vbus_cycle" >> "$FAKE_LOG"; fi
    return 0
}
run_scp_with_password() { echo "scp" >> "$FAKE_LOG"; return 0; }
raspi_usb_vbus_cycle_em100pro() { echo "vbus_cycle" >> "$FAKE_LOG"; return 0; }
run_ssh_with_password_stdin() {
    local count=0
    if [[ -f "$FLASH_COUNT_FILE" ]]; then count=$(cat "$FLASH_COUNT_FILE"); fi
    count=$((count + 1))
    printf '%s' "$count" > "$FLASH_COUNT_FILE"
    echo "flash" >> "$FAKE_LOG"
    cat >/dev/null 2>&1 || true
    if [[ "$count" -le "${FLASH_FAIL_COUNT:-0}" ]]; then
        printf '%s\n' 'Verify: FAIL'
        return 0
    fi
    printf '%s\n' 'Verify: PASS'
    return 0
}
run_remote_serial_poweroff_with_force_fallback() { return 0; }
remote_pyserial_python_prelude() { printf '%s\n' ''; }
shell_single_quote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
build_remote_firmware_command() { printf 'flash %s\n' "$2"; }

run_remote_pre_login_serial_interactions() {
    echo "pre_login" >> "$FAKE_LOG"
    return 0
}

run_remote_serial_login_sequence() {
    local count=0
    if [[ -f "$COUNT_FILE" ]]; then count=$(cat "$COUNT_FILE"); fi
    count=$((count + 1))
    printf '%s' "$count" > "$COUNT_FILE"
    echo "login$count" >> "$FAKE_LOG"
    if [[ "${FAIL_ALL_LOGINS:-0}" == "1" ]]; then return 20; fi
    if [[ "${LOGIN_SUCCEED_FIRST:-0}" == "1" ]]; then return 0; fi
    if [[ "$count" -eq 1 ]]; then return 20; fi
    return 0
}
'''


class RaspiFlashLoginRecoveryTests(unittest.TestCase):
    root = Path(__file__).resolve().parents[1]

    def run_prepare(
        self,
        *,
        allow: bool,
        report_recovered: bool,
        fail_all_logins: bool = False,
        flash_fail_count: int = 0,
        login_succeed_first: bool = False,
        vbus_cycle: bool | None = None,
    ):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        temp_root = Path(temp.name)

        script = temp_root / "raspi-flash-and-wait.sh"
        script.write_text(
            (self.root / "scripts/raspi-flash-and-wait.sh").read_text(encoding="utf-8"),
            encoding="utf-8",
        )
        (temp_root / "raspi-usb-vbus-cycle.sh").write_text(
            (self.root / "scripts/raspi-usb-vbus-cycle.sh").read_text(encoding="utf-8"),
            encoding="utf-8",
        )
        (temp_root / "raspi-common.sh").write_text(FAKE_RASPI_COMMON, encoding="utf-8")

        hard = temp_root / "raspi-hard-power-off.sh"
        hard.write_text("#!/usr/bin/env bash\necho hard >> \"$FAKE_LOG\"\nexit 0\n", encoding="utf-8")
        hard.chmod(0o700)

        config = temp_root / "config.json"
        config.write_text('{"transport_type":"raspberry_pi"}', encoding="utf-8")
        firmware = temp_root / "fw.bin"
        firmware.write_bytes(b"x")
        log = temp_root / "calls.log"
        counter = temp_root / "login.count"
        flash_counter = temp_root / "flash.count"

        environment = os.environ.copy()
        environment.update(
            {
                "FAKE_CONFIG": str(config),
                "FAKE_LOG": str(log),
                "COUNT_FILE": str(counter),
                "FLASH_COUNT_FILE": str(flash_counter),
                "FLASH_FAIL_COUNT": str(flash_fail_count),
                "DUT_CONTROL_FLASH_RETRY_DELAY": "0",
                "DUT_SSH_READINESS_REQUIRED": "0",
            }
        )
        environment.pop("DUT_CONTROL_FLASH_VBUS_CYCLE", None)
        if vbus_cycle is not None:
            environment["DUT_CONTROL_FLASH_VBUS_CYCLE"] = "1" if vbus_cycle else "0"
        if allow:
            environment["ALLOW_BOFF_POWER_CYCLE"] = "1"
        if report_recovered:
            environment["DUT_CONTROL_REPORT_RECOVERED_BOOT_FAILURE"] = "1"
        if fail_all_logins:
            environment["FAIL_ALL_LOGINS"] = "1"
        if login_succeed_first:
            environment["LOGIN_SUCCEED_FIRST"] = "1"

        completed = subprocess.run(
            ["bash", str(script), str(firmware)],
            cwd=temp_root,
            env=environment,
            capture_output=True,
            text=True,
            timeout=60,
        )
        calls = log.read_text(encoding="utf-8").split() if log.exists() else []
        return completed, calls

    def test_login_idle_timeout_after_injection_triggers_boff_bon_recovery(self):
        completed, calls = self.run_prepare(allow=True, report_recovered=True)
        self.assertEqual(completed.returncode, 75, completed.stderr)
        self.assertEqual(calls.count("hard"), 1, calls)
        self.assertEqual(calls.count("login1"), 1, calls)
        self.assertEqual(calls.count("login2"), 1, calls)
        self.assertEqual(calls.count("pre_login"), 2, calls)

    def test_recovered_login_without_report_flag_continues_as_success(self):
        completed, calls = self.run_prepare(allow=True, report_recovered=False)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(calls.count("hard"), 1, calls)

    def test_login_timeout_without_authorization_does_not_toggle_power(self):
        completed, calls = self.run_prepare(allow=False, report_recovered=False)
        self.assertNotEqual(completed.returncode, 0)
        self.assertEqual(calls.count("hard"), 0, calls)

    def test_flash_retries_until_success(self):
        completed, calls = self.run_prepare(
            allow=True,
            report_recovered=True,
            login_succeed_first=True,
            flash_fail_count=2,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(calls.count("flash"), 3, calls)

    def test_flash_stops_and_fails_after_three_attempts(self):
        completed, calls = self.run_prepare(
            allow=True,
            report_recovered=True,
            login_succeed_first=True,
            flash_fail_count=99,
        )
        self.assertEqual(completed.returncode, 1, completed.stderr)
        self.assertEqual(calls.count("flash"), 3, calls)
        self.assertEqual(calls.count("hard"), 0, calls)
        self.assertNotIn("login1", calls)

    def test_flash_failure_resets_em100pro_vbus_only_when_enabled(self):
        completed, calls = self.run_prepare(
            allow=True,
            report_recovered=True,
            login_succeed_first=True,
            flash_fail_count=2,
            vbus_cycle=True,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(calls.count("flash"), 3, calls)
        self.assertEqual(calls.count("vbus_cycle"), 2, calls)

    def test_flash_vbus_cycle_is_disabled_by_default(self):
        completed, calls = self.run_prepare(
            allow=True,
            report_recovered=True,
            login_succeed_first=True,
            flash_fail_count=2,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertEqual(calls.count("flash"), 3, calls)
        self.assertEqual(calls.count("vbus_cycle"), 0, calls)

    def test_unrecoverable_login_hang_leaves_dut_powered_off(self):
        # 首次与 boff+bon 重试都无法登录：应记失败，并在返回前再 boff 一次，
        # 把 DUT 留在断电状态，避免下一轮带电挂起烧录触发 Verify FAIL 中止。
        completed, calls = self.run_prepare(
            allow=True, report_recovered=True, fail_all_logins=True
        )
        self.assertEqual(completed.returncode, 1, completed.stderr)
        self.assertEqual(calls.count("hard"), 2, calls)
        self.assertEqual(calls.count("login1"), 1, calls)
        self.assertEqual(calls.count("login2"), 1, calls)


if __name__ == "__main__":
    unittest.main()
