#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

print_help() {
    cat <<'HELP'
Usage: raspi-warm-reboot.sh --config <config.json> --boot-timeout SEC [--boot-log <path>]

Warm-reboot the DUT through the Raspberry Pi serial proxy and wait for the DUT
to reach the login prompt again within --boot-timeout seconds. The full serial
boot transcript is streamed to --boot-log (default: stdout only).

Exit code:
  0   DUT rebooted and reached the login prompt within the timeout
  1   reboot or boot observation failed / timed out
  2   invalid invocation or missing config values
  64  required capability or dependency unavailable

Environment:
  BOARD_FARM_PLACE_FILE=<path>
  RUNTIME_CONFIG_FILE=<path>

Config keys used:
  PI_HOST, PI_PORT, PI_USERNAME, PI_PASSWD
  SERIAL_PORT, SERIAL_BAUD, SERIAL_MAX_WAIT
  LOGIN_PROMPT, LOGIN_SUCCESS_KEYWORD
  TEST_BOARD_USERNAME, TEST_BOARD_PASSWD
  REBOOT_COMMAND (default: sudo reboot)
  AUTO_REBOOT_POST_LOGIN_TIMEOUT (default: SERIAL_MAX_WAIT or 60)
HELP
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

source "$SCRIPT_DIR/raspi-common.sh"

CONFIG_FILE_INPUT=""
BOOT_TIMEOUT=""
BOOT_LOG=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --config)
            CONFIG_FILE_INPUT="${2:-}"
            shift 2
            ;;
        --boot-timeout)
            BOOT_TIMEOUT="${2:-}"
            shift 2
            ;;
        --boot-log)
            BOOT_LOG="${2:-}"
            shift 2
            ;;
        *)
            echo "错误: 未知参数: $1" >&2
            print_help >&2
            exit 2
            ;;
    esac
done

if [[ -z "$BOOT_TIMEOUT" || ! "$BOOT_TIMEOUT" =~ ^[0-9]+$ || "$BOOT_TIMEOUT" -lt 1 ]]; then
    echo "错误: --boot-timeout 必须是 >= 1 的整数秒" >&2
    exit 2
fi
if [[ -n "$BOOT_LOG" && ! -d "$(dirname "$BOOT_LOG")" ]]; then
    echo "错误: --boot-log 目录不存在: $(dirname "$BOOT_LOG")" >&2
    exit 2
fi

if [[ -n "$CONFIG_FILE_INPUT" && -f "$CONFIG_FILE_INPUT" ]]; then
    export BOARD_FARM_PLACE_FILE="$CONFIG_FILE_INPUT"
fi

CONFIG_FILE=$(resolve_config_path "$SCRIPT_DIR")

PI_HOST=$(load_config_value "$CONFIG_FILE" "PI_HOST" "")
PI_PORT=$(load_first_config_value "$CONFIG_FILE" "PI_PORT" "TEST_BOARD_SSH_PORT")
PI_USERNAME=$(load_first_config_value "$CONFIG_FILE" "PI_USERNAME" "TEST_BOARD_USERNAME")
PI_PASSWD=$(load_first_config_value "$CONFIG_FILE" "PI_PASSWD" "TEST_BOARD_PASSWD")
SERIAL_PORT=$(load_config_value "$CONFIG_FILE" "SERIAL_PORT" "")
SERIAL_BAUD=$(load_first_config_value "$CONFIG_FILE" "SERIAL_BAUD" "BAUD_RATE")
SERIAL_MAX_WAIT=$(load_config_value "$CONFIG_FILE" "SERIAL_MAX_WAIT" "60")
LOGIN_PROMPT=$(load_config_value "$CONFIG_FILE" "LOGIN_PROMPT" "ft login:")
LOGIN_SUCCESS_KEYWORD=$(load_config_value "$CONFIG_FILE" "LOGIN_SUCCESS_KEYWORD" "Welcome")
TEST_BOARD_USERNAME=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_USERNAME" "SERVER_USERNAME")
TEST_BOARD_USERNAME="${TEST_BOARD_USERNAME:-ft}"
TEST_BOARD_PASSWD=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_PASSWD" "SERVER_PASSWD")
TEST_BOARD_PASSWD="${TEST_BOARD_PASSWD:-}"
REBOOT_COMMAND=$(load_config_value "$CONFIG_FILE" "REBOOT_COMMAND" "sudo reboot")
POST_LOGIN_TIMEOUT=$(load_config_value "$CONFIG_FILE" "AUTO_REBOOT_POST_LOGIN_TIMEOUT" "")
POST_LOGIN_TIMEOUT="${POST_LOGIN_TIMEOUT:-$SERIAL_MAX_WAIT}"

if [[ -z "$PI_HOST" || -z "$PI_USERNAME" ]]; then
    echo "错误: 缺少 PI_HOST / PI_USERNAME" >&2
    exit 1
fi
if [[ -z "$SERIAL_PORT" ]]; then
    echo "错误: SERIAL_PORT 为空，无法采集启动日志或执行串口重启" >&2
    exit 1
fi

require_remote_serial_cleanup_probe \
    "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$SERIAL_PORT" \
    "warm reboot boot observation" || exit 1

AUTO_REBOOT_HELPER="$SCRIPT_DIR/lib/auto_reboot_serial.py"
AUTO_REBOOT_HELPER_B64="$("$PYTHON_BIN" - "$AUTO_REBOOT_HELPER" <<'PY'
import base64
import sys
from pathlib import Path

print(base64.b64encode(Path(sys.argv[1]).read_bytes()).decode("ascii"))
PY
)"

remote_command=$(cat <<EOF
$(remote_pyserial_python_prelude)
"\$REMOTE_PYSERIAL_PYTHON" - \
  $(shell_single_quote "$AUTO_REBOOT_HELPER_B64") \
  $(shell_single_quote "$SERIAL_PORT") \
  $(shell_single_quote "${SERIAL_BAUD:-115200}") \
  $(shell_single_quote "$BOOT_TIMEOUT") \
  $(shell_single_quote "$POST_LOGIN_TIMEOUT") \
  $(shell_single_quote "$LOGIN_PROMPT") \
  $(shell_single_quote "$TEST_BOARD_USERNAME") \
  $(shell_single_quote "$TEST_BOARD_PASSWD") \
  $(shell_single_quote "$LOGIN_SUCCESS_KEYWORD") \
  $(shell_single_quote "$REBOOT_COMMAND") <<'PY'
import base64
import subprocess
import sys
import tempfile
from pathlib import Path

helper_b64, serial_port, serial_baud, boot_timeout_seconds, post_login_timeout_seconds, login_prompt, username, password, success_keyword, reboot_command = sys.argv[1:11]

with tempfile.TemporaryDirectory(prefix="auto-reboot-") as tmpdir:
    helper_path = Path(tmpdir) / "auto_reboot_serial.py"
    helper_path.write_bytes(base64.b64decode(helper_b64))
    helper_path.chmod(0o755)
    cmd = [
        sys.executable,
        str(helper_path),
        "--serial-port",
        serial_port,
        "--serial-baud",
        serial_baud,
        "--boot-timeout-seconds",
        boot_timeout_seconds,
        "--post-login-timeout-seconds",
        post_login_timeout_seconds,
        "--login-prompt",
        login_prompt,
        "--username",
        username,
        "--password",
        password,
        "--success-keyword",
        success_keyword,
    ]
    if reboot_command:
        cmd.extend(["--reboot-command", reboot_command])
    raise SystemExit(subprocess.call(cmd))
PY
EOF
)

echo "[WarmReboot] 发送 warm reboot 并等待登录就绪 (超时 ${BOOT_TIMEOUT}s)..."
if [[ -n "$BOOT_LOG" ]]; then
    : > "$BOOT_LOG"
    CONFIG_FILE="$CONFIG_FILE" run_ssh_with_password \
        "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$remote_command" \
        "$((BOOT_TIMEOUT + 120))" | tee "$BOOT_LOG"
else
    CONFIG_FILE="$CONFIG_FILE" run_ssh_with_password \
        "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$remote_command" \
        "$((BOOT_TIMEOUT + 120))"
fi

echo "[WarmReboot] DUT 已到达登录界面。"
