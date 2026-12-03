#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

print_help() {
    cat <<'HELP'
Usage: bmc-safe-poweroff-dut.sh [OPTIONS]

Safely power off a DUT (Device Under Test) controlled through a BMC via
SOL-over-SSH serial console.

The script follows a two-stage safety protocol (mirrors the BMC decision
record safe shutdown semantics):
  1. PRIMARY: send POWER_OFF_SERIAL_COMMAND to the DUT through the SOL serial
     console, wait for serial "System Off" evidence, then confirm final
     power-status is off via ipmitool.
  2. FALLBACK: only if SOL probes return repeated no-response, run
     FORCE_POWER_OFF_COMMAND (obmcutil chassisoff) through the BMC management
     SSH channel and confirm power-status is off. If both paths fail, exit
     non-zero.

NEVER run "obmcutil chassisoff" as a first resort. The SOL safe shutdown must
always be attempted first.

Options:
  --help     Show this help message and exit.

Target board selection:
  The script reads configuration from a config file resolved by common.sh.
  Use one of these environment variables to select which board to target:

  BOARD_FARM_PLACE=<place>
      Resolve config from the built-in board farm inventory by matching the
      place name.

  RUNTIME_CONFIG_FILE=<path>
      Point directly to a specific JSON runtime config file.

Config keys used:
  BMC_HOST_REF / BMC_SSH_PORT / BMC_SERIAL_OVER_SSH_PORT / BMC_CREDENTIAL_REF
  BMC_POWER_STATUS_COMMAND_REF, BMC_POWER_OFF_COMMAND_REF,
  BMC_SAFE_SHUTDOWN_POLICY_REF, BMC_LOG_OUTPUT_REF

Exit codes:
  0   DUT powered off successfully (via SOL serial or force fallback).
  20  SOL unresponsive and force command missing or failed.
  *   Other errors (missing config, SSH failure, etc.).

Examples:
  BOARD_FARM_PLACE=d3000-bmc-01 bash scripts/bmc-safe-poweroff-dut.sh
  bash scripts/bmc-safe-poweroff-dut.sh --help

Important:
  - This script is for STANDALONE DUT shutdown. Do NOT translate a "close DUT"
    request directly to "obmcutil chassisoff" — always attempt the SOL serial
    safe shutdown first.
  - The script exits immediately after power-off. It does NOT wait for the DUT
    to boot again.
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

# shellcheck source=scripts/bmc-common.sh
source "$SCRIPT_DIR/bmc-common.sh"
CONFIG_FILE=$(resolve_config_path "$SCRIPT_DIR")

BMC_TYPE=$(bmc_load_config_value "$CONFIG_FILE" "BMC_TYPE" "")
BMC_HOST_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_HOST_REF" "")
BMC_SSH_PORT=$(bmc_load_config_value "$CONFIG_FILE" "BMC_SSH_PORT" "")
BMC_SERIAL_OVER_SSH_PORT=$(bmc_load_config_value "$CONFIG_FILE" "BMC_SERIAL_OVER_SSH_PORT" "")
BMC_CREDENTIAL_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_CREDENTIAL_REF" "")
BMC_POWER_STATUS_COMMAND_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_POWER_STATUS_COMMAND_REF" "")
BMC_POWER_OFF_COMMAND_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_POWER_OFF_COMMAND_REF" "")
BMC_SAFE_SHUTDOWN_POLICY_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_SAFE_SHUTDOWN_POLICY_REF" "")
BMC_LOG_OUTPUT_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_LOG_OUTPUT_REF" "")

if [[ -z "$BMC_HOST_REF" || -z "$BMC_SSH_PORT" ]]; then
    echo "错误: BMC 流程要求显式 BMC_HOST_REF 和 BMC_SSH_PORT；缺失时 fail closed" >&2
    exit 1
fi

# Real host/user/password are injected by the runtime resolver. Without them the
# script must fail closed (no real hardware execution before injection).
BMC_HOST="${BMC_HOST:-$(bmc_load_config_value "$CONFIG_FILE" "BMC_HOST" "")}"
BMC_USERNAME="${BMC_USERNAME:-$(bmc_load_config_value "$CONFIG_FILE" "BMC_USERNAME" "")}"
BMC_PASSWD="${BMC_PASSWD:-$(bmc_load_config_value "$CONFIG_FILE" "BMC_PASSWD" "")}"
DUT_USERNAME="${DUT_USERNAME:-$(bmc_load_config_value "$CONFIG_FILE" "DUT_USERNAME" "")}"
DUT_PASSWD="${DUT_PASSWD:-$(bmc_load_config_value "$CONFIG_FILE" "DUT_PASSWD" "")}"
if [[ -z "$BMC_HOST" || -z "$BMC_USERNAME" || -z "$BMC_PASSWD" || \
      -z "$BMC_SERIAL_OVER_SSH_PORT" || -z "$DUT_USERNAME" || -z "$DUT_PASSWD" ]]; then
    echo "错误: BMC 管理、SOL 和 DUT 登录信息必须由 reserve 结果解析，当前缺失，拒绝真实执行" >&2
    exit 1
fi

DUT_SAFE_POWEROFF_COMMAND="${DUT_SAFE_POWEROFF_COMMAND:-$(bmc_load_config_value "$CONFIG_FILE" "DUT_SAFE_POWEROFF_COMMAND" "")}"
POWER_OFF_SERIAL_COMMAND="${DUT_SAFE_POWEROFF_COMMAND:-poweroff}"
FORCE_POWER_OFF_COMMAND="${BMC_POWER_OFF_COMMAND_REF:-obmcutil chassisoff}"
SERIAL_NO_RESPONSE_ROUNDS=$(bmc_load_config_value "$CONFIG_FILE" "SERIAL_NO_RESPONSE_ROUNDS" "5")
if [[ ! "$SERIAL_NO_RESPONSE_ROUNDS" =~ ^[1-9][0-9]*$ ]]; then
    echo "错误: SERIAL_NO_RESPONSE_ROUNDS 必须为正整数" >&2
    exit 1
fi

run_bmc_sol_run() {
    bmc_sol_run "$@"
}

# Stage 1: SOL serial safe shutdown. The SOL driver logs in, sends the poweroff
# command, and waits for serial power-off confirmation. Exit 20 means the serial
# channel was unresponsive across probe rounds.
SOL_STATUS=20
for ((round = 1; round <= SERIAL_NO_RESPONSE_ROUNDS; round++)); do
    SOL_MARKER="BMC_SOL_POWEROFF_$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \\n')"
    if run_bmc_sol_run \
        "$BMC_SERIAL_OVER_SSH_PORT" \
        "$BMC_HOST" \
        "$BMC_USERNAME" \
        "$BMC_PASSWD" \
        "$DUT_USERNAME" "$DUT_PASSWD" \
        "$POWER_OFF_SERIAL_COMMAND" \
        "60" \
        "$SOL_MARKER" \
        "" ""; then
        POWER_STATUS="$(bmc_power_status "$BMC_HOST" "$BMC_SSH_PORT" "$BMC_USERNAME" "$BMC_PASSWD" "${BMC_POWER_STATUS_COMMAND_REF:-obmcutil state}" | tr -d '\r\n')"
        if [[ "$POWER_STATUS" == "off" ]]; then
            exit 0
        fi
        echo "错误: SOL 关机证据后 power-status 为 '$POWER_STATUS'，拒绝报告已关机" >&2
        SOL_STATUS=1
    else
        SOL_STATUS=$?
    fi
    if [[ "$SOL_STATUS" != "20" ]]; then
        exit "$SOL_STATUS"
    fi
    POWER_STATUS="$(bmc_power_status "$BMC_HOST" "$BMC_SSH_PORT" "$BMC_USERNAME" "$BMC_PASSWD" "${BMC_POWER_STATUS_COMMAND_REF:-obmcutil state}" | tr -d '\r\n')"
    [[ "$POWER_STATUS" == "off" ]] && exit 0
done

# Stage 2: serial unresponsive — force power off only as a documented fallback.
if [[ -z "$FORCE_POWER_OFF_COMMAND" ]]; then
    echo "错误: FORCE_POWER_OFF_COMMAND 缺失；SOL 无响应时无法强制下电" >&2
    exit 20
fi
run_bmc_ssh "$BMC_HOST" "$BMC_SSH_PORT" "$BMC_USERNAME" "$BMC_PASSWD" "$FORCE_POWER_OFF_COMMAND"

POWER_STATUS=$(bmc_power_status "$BMC_HOST" "$BMC_SSH_PORT" "$BMC_USERNAME" "$BMC_PASSWD" "${BMC_POWER_STATUS_COMMAND_REF:-obmcutil state}")
if [[ "$POWER_STATUS" != "off" ]]; then
    echo "错误: 强制下电后 power-status 仍为 '$POWER_STATUS'，拒绝报告成功释放" >&2
    exit 1
fi
exit 0
