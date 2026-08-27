#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

print_help() {
    cat <<'HELP'
Usage: raspi-flash-and-wait.sh [OPTIONS] <firmware.bin>

End-to-end Raspberry Pi firmware flash and serial login workflow.
This is the primary flashing entrypoint for D3000 DUTs.

Execution flow:
  1. Upload firmware to the Raspberry Pi (SCP).
  2. Safe DUT shutdown via pyserial (sudo poweroff), with boff fallback
     only after repeated serial no-response probes.
  3. Run the configured flash command on the Raspberry Pi.
  4. Power on the DUT (bon).
  5. Run optional pre-login serial interactions from runtime config.
  6. Wait for serial login prompt and confirm login success (Welcome).

Target board selection:
  BOARD_FARM_PLACE=<place>  Resolve config from the built-in board farm inventory.
  RPI_SKILL_CONFIG=<path>   Point to a specific task-scoped config.
  RUNTIME_CONFIG_FILE=<path> Point to a specific runtime config JSON file.

Options:
  --help, -h   Show this help message and exit.

Arguments:
  firmware.bin   Path to the local firmware image file (required).

Config keys used (from resolved config):
  PI_HOST, PI_PORT, PI_USERNAME, PI_PASSWD — Raspberry Pi SSH
  REMOTE_FIRMWARE_DIR — where firmware lands on the Pi (/home/pi/firmware)
  FLASH_COMMAND — how to flash (default: "flash {firmware_basename}")
  SERIAL_PORT, SERIAL_BAUD, SERIAL_MAX_WAIT — serial settings
  pre_login_serial_interactions — optional JSON array of post-power-on serial prompts/replies
  LOGIN_PROMPT, LOGIN_SUCCESS_KEYWORD — login expectations
  TEST_BOARD_USERNAME, TEST_BOARD_PASSWD — DUT credentials
  POWER_OFF_SERIAL_COMMAND, FORCE_POWER_OFF_COMMAND — shutdown commands
  POWER_ON_COMMAND — power-on command (default: "source /etc/bash.bashrc && bon")
  SERIAL_NO_RESPONSE_ROUNDS — probe rounds before force fallback

Exit codes:
  0   Flash completed and serial login confirmed.
  *   Failed — check stderr for the exact failing step.

Examples:
  BOARD_FARM_PLACE=d3000-rpi-01 bash scripts/raspi-flash-and-wait.sh firmware/d3000.bin
  bash scripts/raspi-flash-and-wait.sh --help
HELP
}

if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

# shellcheck source=scripts/raspi-common.sh
source "$SCRIPT_DIR/raspi-common.sh"

FIRMWARE="${1:-}"
if [[ -z "$FIRMWARE" || ! -f "$FIRMWARE" ]]; then
    echo "用法: $0 <firmware.bin>" >&2
    echo "试试: $0 --help" >&2
    exit 1
fi

CONFIG_FILE=$(resolve_config_path "$SCRIPT_DIR")

PI_HOST=$(load_config_value "$CONFIG_FILE" "PI_HOST" "")
PI_PORT=$(load_first_config_value "$CONFIG_FILE" "PI_PORT" "TEST_BOARD_SSH_PORT")
PI_USERNAME=$(load_first_config_value "$CONFIG_FILE" "PI_USERNAME" "TEST_BOARD_USERNAME")
PI_PASSWD=$(load_first_config_value "$CONFIG_FILE" "PI_PASSWD" "TEST_BOARD_PASSWD")
REMOTE_FIRMWARE_DIR=$(load_config_value "$CONFIG_FILE" "REMOTE_FIRMWARE_DIR" "/home/pi/firmware")
FLASH_COMMAND=$(load_config_value "$CONFIG_FILE" "FLASH_COMMAND" "flash {firmware_basename}")
SERIAL_PORT=$(load_config_value "$CONFIG_FILE" "SERIAL_PORT" "")
SERIAL_BAUD=$(load_first_config_value "$CONFIG_FILE" "SERIAL_BAUD" "BAUD_RATE")
SERIAL_MAX_WAIT=$(load_config_value "$CONFIG_FILE" "SERIAL_MAX_WAIT" "60")
PRE_LOGIN_SERIAL_INTERACTIONS=$(load_config_value "$CONFIG_FILE" "pre_login_serial_interactions" "")
if [[ -n "${DUT_CONTROL_PRE_READY_INTERACTIONS_FILE:-}" ]]; then
    [[ -f "$DUT_CONTROL_PRE_READY_INTERACTIONS_FILE" ]] || {
        echo "错误: 登录前串口步骤文件不存在: $DUT_CONTROL_PRE_READY_INTERACTIONS_FILE" >&2
        exit 2
    }
    PRE_LOGIN_SERIAL_INTERACTIONS="$DUT_CONTROL_PRE_READY_INTERACTIONS_FILE"
fi
LOGIN_PROMPT=$(load_config_value "$CONFIG_FILE" "LOGIN_PROMPT" "ft login:")
LOGIN_SUCCESS_KEYWORD=$(load_config_value "$CONFIG_FILE" "LOGIN_SUCCESS_KEYWORD" "Welcome")
TEST_BOARD_IP=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_IP" "SERVER_IP")
TEST_BOARD_USERNAME=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_USERNAME" "SERVER_USERNAME")
TEST_BOARD_USERNAME="${TEST_BOARD_USERNAME:-ft}"
TEST_BOARD_PASSWD=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_PASSWD" "SERVER_PASSWD")
TEST_BOARD_PASSWD="${TEST_BOARD_PASSWD:-}"
POWER_OFF_SERIAL_COMMAND=$(load_first_config_value "$CONFIG_FILE" "POWER_OFF_SERIAL_COMMAND" "POWER_OFF_COMMAND")
POWER_ON_COMMAND=$(load_config_value "$CONFIG_FILE" "POWER_ON_COMMAND" "source /etc/bash.bashrc && bon")
POWER_CYCLE_COMMAND=$(load_config_value "$CONFIG_FILE" "POWER_CYCLE_COMMAND" "")
FORCE_POWER_OFF_COMMAND=$(load_first_config_value "$CONFIG_FILE" "FORCE_POWER_OFF_COMMAND" "POWER_OFF_FORCE_COMMAND")
SERIAL_NO_RESPONSE_ROUNDS=$(load_config_value "$CONFIG_FILE" "SERIAL_NO_RESPONSE_ROUNDS" "5")
POWER_OFF_SERIAL_COMMAND="${POWER_OFF_SERIAL_COMMAND:-sudo poweroff}"
if [[ -z "$FORCE_POWER_OFF_COMMAND" ]]; then
    FORCE_POWER_OFF_COMMAND="bash -ic 'source /etc/bash.bashrc && boff'"
fi

FIRMWARE_BASENAME=$(basename "$FIRMWARE")
FLASH_REMOTE_COMMAND=$(build_remote_firmware_command "$REMOTE_FIRMWARE_DIR" "$FIRMWARE_BASENAME" "$FLASH_COMMAND")

if [[ -z "$SERIAL_PORT" ]]; then
    echo "错误: D3000 默认流程要求先通过 pyserial 安全关机并完成登录就绪校验，但当前 SERIAL_PORT 为空" >&2
    exit 1
fi

ensure_remote_serial_available() {
    local serial_port="$1"
    local remote_command
    local ssh_rc=0

    remote_command=$(cat <<EOF
$(remote_pyserial_python_prelude)
"\$REMOTE_PYSERIAL_PYTHON" - $(shell_single_quote "$serial_port") <<'PY'
import subprocess
import sys

serial_port = sys.argv[1]
subprocess.run(["fuser", "-k", serial_port], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
PY
EOF
)

    CONFIG_FILE="$CONFIG_FILE" run_ssh_with_password \
        "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$remote_command" \
        >/dev/null 2>&1 || ssh_rc=$?
    if [[ "$ssh_rc" -eq 0 ]]; then
        return 0
    fi
    return "$ssh_rc"
}

require_remote_serial_available() {
    local serial_port="$1"
    local context_label="$2"
    if ensure_remote_serial_available "$serial_port"; then
        return 0
    fi
    echo "错误: ${context_label}前的串口清理探测失败，拒绝继续执行以避免误判串口状态" >&2
    return 1
}

require_dut_ssh_readiness() {
    local target_ip="$1"
    local ssh_command="cat /sys/devices/system/cpu/online"
    local max_attempts=30
    local delay=10

    for ((attempt=1; attempt<=max_attempts; attempt++)); do
        echo "[DUT SSH readiness] attempt $attempt/$max_attempts: probing DUT SSH with: $ssh_command"
        if [[ -n "$target_ip" ]]; then
            if "$SCRIPT_DIR/ssh-server.sh" "$target_ip" "$ssh_command"; then
                return 0
            fi
        elif "$SCRIPT_DIR/ssh-server.sh" "$ssh_command"; then
            return 0
        fi
        if [[ $attempt -lt $max_attempts ]]; then
            echo "[DUT SSH readiness] SSH not ready, retrying in ${delay}s..."
            sleep "$delay"
        fi
    done
    echo "错误: DUT SSH readiness failed after $max_attempts attempts ($((max_attempts * delay))s total)" >&2
    return 1
}

run_ssh_with_password "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "mkdir -p '$REMOTE_FIRMWARE_DIR'"
run_scp_with_password "$FIRMWARE" "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$REMOTE_FIRMWARE_DIR/"
if [[ "${DUT_CONTROL_PRE_FLASH_POWEROFF_DONE:-0}" != "1" ]]; then
    require_remote_serial_available "$SERIAL_PORT" "预刷机安全关机" || exit 1
    run_remote_serial_poweroff_with_force_fallback \
        "$PI_HOST" \
        "${PI_PORT:-22}" \
        "$PI_USERNAME" \
        "$PI_PASSWD" \
        "$SERIAL_PORT" \
        "${SERIAL_BAUD:-115200}" \
        "$TEST_BOARD_USERNAME" \
        "$TEST_BOARD_PASSWD" \
        "${SERIAL_MAX_WAIT:-60}" \
        "$POWER_OFF_SERIAL_COMMAND" \
        "$LOGIN_PROMPT" \
        "$FORCE_POWER_OFF_COMMAND" \
        "${SERIAL_NO_RESPONSE_ROUNDS:-5}"
fi
run_ssh_with_password "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$FLASH_REMOTE_COMMAND"
if [[ -n "$POWER_CYCLE_COMMAND" ]]; then
    run_ssh_with_password "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$POWER_CYCLE_COMMAND"
elif [[ -n "$POWER_ON_COMMAND" ]]; then
    run_ssh_with_password "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$POWER_ON_COMMAND"
fi

require_remote_serial_available "$SERIAL_PORT" "刷机后串口登录等待" || exit 1
run_remote_pre_login_serial_interactions \
    "$PI_HOST" \
    "${PI_PORT:-22}" \
    "$PI_USERNAME" \
    "$PI_PASSWD" \
    "$SERIAL_PORT" \
    "${SERIAL_BAUD:-115200}" \
    "$PRE_LOGIN_SERIAL_INTERACTIONS" \
    "${SERIAL_MAX_WAIT:-60}"
run_remote_serial_login_sequence \
    "$PI_HOST" \
    "${PI_PORT:-22}" \
    "$PI_USERNAME" \
    "$PI_PASSWD" \
    "$SERIAL_PORT" \
    "${SERIAL_BAUD:-115200}" \
    "$TEST_BOARD_USERNAME" \
    "$TEST_BOARD_PASSWD" \
    "${SERIAL_MAX_WAIT:-60}" \
    "$LOGIN_PROMPT" \
    "$LOGIN_SUCCESS_KEYWORD"
require_dut_ssh_readiness "$TEST_BOARD_IP"
