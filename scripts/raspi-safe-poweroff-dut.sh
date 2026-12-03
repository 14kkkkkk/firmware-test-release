#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

print_help() {
    cat <<'HELP'
Usage: raspi-safe-poweroff-dut.sh [OPTIONS]

Safely power off a DUT (Device Under Test) connected to a Raspberry Pi
via serial/pyserial.

The script follows a two-stage safety protocol:
  1. PRIMARY: SSH to the Raspberry Pi, then send POWER_OFF_SERIAL_COMMAND
     (default: "sudo poweroff") to the DUT through pyserial. It logs in
     via serial if needed, waits for a shell prompt, then issues the
     shutdown command and confirms power-off.
  2. NO GPIO TOGGLE: The force power-off command is deliberately not run.
     This rig wires power-on and power-off to the same toggle GPIO, so running
     it would flip the DUT ON. If the serial line is completely silent
     (SERIAL_NO_RESPONSE_ROUNDS consecutive no-response rounds, default 5) the
     DUT is treated as already off; any serial output means the soft poweroff
     was delivered. Either way no GPIO toggle is performed.

NEVER run "boff" directly as a first resort. The serial safe shutdown
must always be attempted first.

Options:
  --help     Show this help message and exit.

Target board selection:
  The script reads configuration from a config file resolved by
  raspi-common.sh. Use one of these environment variables to select
  which board to target:

  BOARD_FARM_PLACE=<place>
      Resolve config from the built-in board farm inventory by matching
      the place name.
      Example: BOARD_FARM_PLACE=d3000-rpi-01

  RPI_SKILL_CONFIG=<path>
      Point directly to a specific JSON config file.
      Example: RPI_SKILL_CONFIG=/path/to/task-config.json

  If neither explicit config path is set, the script uses the built-in board
  farm inventory only when BOARD_FARM_PLACE is also set; otherwise it falls
  back to scripts/config.json or scripts/config.

Config keys used:
  PI_HOST                  Raspberry Pi IP/hostname (required)
  PI_PORT                  Raspberry Pi SSH port (default: 22)
  PI_USERNAME              Raspberry Pi SSH username (required)
  PI_PASSWD                Raspberry Pi SSH password (required)
  SERIAL_PORT              Serial device on the Pi, e.g. /dev/ttyUSB0 (required)
  SERIAL_BAUD              Serial baud rate (default: 115200)
  SERIAL_MAX_WAIT          Max seconds to wait for serial response (default: 60)
  LOGIN_PROMPT             DUT login prompt string (default: "ft login:")
  TEST_BOARD_USERNAME      DUT login username (default: ft)
  TEST_BOARD_PASSWD        DUT login password (required when serial login needs a password)
  POWER_OFF_SERIAL_COMMAND Command sent to DUT over serial to shut down
                           (default: "sudo poweroff")
  FORCE_POWER_OFF_COMMAND  Command run on the Pi if serial is unresponsive
                           (default: "bash -ic 'source /etc/bash.bashrc && boff'")
  SERIAL_NO_RESPONSE_ROUNDS Max probe rounds with no serial response
                           before falling back to force power-off (default: 5)

Exit codes:
  0   DUT powered off successfully (via serial or force fallback).
  20  Serial unresponsive and force command missing or failed.
  *   Other errors (missing config, SSH failure, etc.).

Examples:
  # Shut down the DUT on d3000-rpi-01 (board farm place)
  BOARD_FARM_PLACE=d3000-rpi-01 bash scripts/raspi-safe-poweroff-dut.sh

  # Shut down using a specific task config
  RPI_SKILL_CONFIG=.omx/ddr-stream/task-runs/run-xxx/task-01/config.json \
    bash scripts/raspi-safe-poweroff-dut.sh

  # Quick help
  bash scripts/raspi-safe-poweroff-dut.sh --help

Multi-board shutdown:
  To shut down multiple DUTs, invoke the script once per board with the
  appropriate BOARD_FARM_PLACE or RPI_SKILL_CONFIG. Invocations for
  different boards can run in parallel (the boards are independent).

Important:
  - This script is for STANDALONE DUT shutdown. Do NOT implement the
    shutdown logic inline or translate a "close DUT" request directly
    to "boff" — always use this script.
  - The script exits immediately after power-off. It does NOT wait for
    the DUT to boot again.
HELP
}

if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

if [[ $# -gt 0 ]]; then
    echo "错误: 未知参数: $*" >&2
    echo "用法: $0 [--help]" >&2
    exit 2
fi

# shellcheck source=scripts/raspi-common.sh
source "$SCRIPT_DIR/raspi-common.sh"
CONFIG_FILE=$(resolve_config_path "$SCRIPT_DIR")

PI_HOST=$(load_config_value "$CONFIG_FILE" "PI_HOST" "")
PI_PORT=$(load_first_config_value "$CONFIG_FILE" "PI_PORT" "TEST_BOARD_SSH_PORT")
PI_USERNAME=$(load_first_config_value "$CONFIG_FILE" "PI_USERNAME" "TEST_BOARD_USERNAME")
PI_PASSWD=$(load_first_config_value "$CONFIG_FILE" "PI_PASSWD" "TEST_BOARD_PASSWD")
SERIAL_PORT=$(load_config_value "$CONFIG_FILE" "SERIAL_PORT" "")
SERIAL_BAUD=$(load_first_config_value "$CONFIG_FILE" "SERIAL_BAUD" "BAUD_RATE")
SERIAL_MAX_WAIT="${DUT_CONTROL_SERIAL_MAX_WAIT:-$(load_config_value "$CONFIG_FILE" "SERIAL_MAX_WAIT" "60")}"
LOGIN_PROMPT=$(load_config_value "$CONFIG_FILE" "LOGIN_PROMPT" "ft login:")
TEST_BOARD_USERNAME=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_USERNAME" "SERVER_USERNAME")
TEST_BOARD_USERNAME="${TEST_BOARD_USERNAME:-ft}"
TEST_BOARD_PASSWD=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_PASSWD" "SERVER_PASSWD")
TEST_BOARD_PASSWD="${TEST_BOARD_PASSWD:-}"
POWER_OFF_SERIAL_COMMAND=$(load_first_config_value "$CONFIG_FILE" "POWER_OFF_SERIAL_COMMAND" "POWER_OFF_COMMAND")
POWER_OFF_SERIAL_COMMAND="${POWER_OFF_SERIAL_COMMAND:-sudo poweroff}"
FORCE_POWER_OFF_COMMAND=$(load_first_config_value "$CONFIG_FILE" "FORCE_POWER_OFF_COMMAND" "POWER_OFF_FORCE_COMMAND")
if [[ -z "$FORCE_POWER_OFF_COMMAND" ]]; then
    FORCE_POWER_OFF_COMMAND="bash -ic 'source /etc/bash.bashrc && boff'"
fi
SERIAL_NO_RESPONSE_ROUNDS=$(load_config_value "$CONFIG_FILE" "SERIAL_NO_RESPONSE_ROUNDS" "5")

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
poweroff_status=$?
if [[ "$poweroff_status" -eq 0 ]]; then
    # Serial silence is not proof that the DUT is off. A wedged USB-serial
    # adapter can make the script report "already off" while the DUT is still
    # running; verify via a read-only SSH probe before reporting success.
    if RPI_SKILL_CONFIG="$CONFIG_FILE" timeout 10 bash "$SCRIPT_DIR/ssh-server.sh" "true" >/dev/null 2>&1; then
        echo "错误: 串口关机报告成功或串口无响应，但 DUT SSH 仍可达；拒绝按已关机处理" >&2
        exit 1
    else
        probe_status=$?
        case "$probe_status" in
            124|255)
                # 124=探测超时，255=SSH 连接失败（主机不可达）。串口关机已成功且
                # DUT SSH 不可达，说明 DUT 已断电。此处若仍报失败，适配器会退化为
                # 授权 boff 硬下电；对部分 DUT，逐轮强制 boff 会让后续冷启动出现
                # DXE IPL 失败，因此“不可达”必须按已断电处理。
                exit 0
                ;;
            *)
                echo "错误: 串口关机后无法确认 DUT 已断电（SSH 探测退出码=$probe_status），拒绝报告成功" >&2
                exit 1
                ;;
        esac
    fi
fi
exit "$poweroff_status"
