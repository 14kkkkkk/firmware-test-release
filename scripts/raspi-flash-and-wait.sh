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

Flash retry / EM100PRO recovery (env):
  DUT_CONTROL_FLASH_ATTEMPTS    flash attempts before abort (default 3)
  DUT_CONTROL_FLASH_RETRY_DELAY seconds between attempts (default 5)
  DUT_CONTROL_FLASH_VBUS_CYCLE  1 = cut/restore EM100PRO USB VBUS to force
                                re-enumeration before each retry (default 0; enable only for verified wiring)
  DUT_CONTROL_VBUS_CYCLE_DELAY / DUT_CONTROL_VBUS_CYCLE_WAIT
                                VBUS off / on settle seconds (default 8 / 8)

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
SERIAL_MAX_WAIT="${DUT_CONTROL_SERIAL_MAX_WAIT:-$(load_config_value "$CONFIG_FILE" "SERIAL_MAX_WAIT" "60")}"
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
FLASH_PRIVILEGED_COMMAND="sudo -S -p '' bash -c $(shell_single_quote "$FLASH_REMOTE_COMMAND")"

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
FLASH_MAX_ATTEMPTS="${DUT_CONTROL_FLASH_ATTEMPTS:-3}"
FLASH_RETRY_DELAY="${DUT_CONTROL_FLASH_RETRY_DELAY:-5}"
FLASH_VBUS_CYCLE="${DUT_CONTROL_FLASH_VBUS_CYCLE:-0}"

# 烧录 Verify 失败多由 EM100PRO 内部状态异常导致（uhubctl 关端口并不真正断电）。
# 重试前调用共享的 raspi_usb_vbus_cycle_em100pro，真正切断/恢复 VBUS 使其重新
# 枚举（delay/wait 默认 8s）。该能力在 raspi-common.sh 中提供，所有 Raspberry Pi
# 烧录场景共用。由 DUT_CONTROL_FLASH_VBUS_CYCLE 显式启用（默认关闭），复位失败仅告警
# 并继续原重试逻辑。
reset_em100pro_vbus() {
    if [[ "$FLASH_VBUS_CYCLE" != "1" ]]; then
        return 0
    fi
    raspi_usb_vbus_cycle_em100pro \
        "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$REMOTE_FIRMWARE_DIR" \
        || echo "[Flash] EM100PRO VBUS 复位失败，仍继续重试烧录" >&2
    return 0
}

FLASH_SUCCESS=0
for ((flash_attempt = 1; flash_attempt <= FLASH_MAX_ATTEMPTS; flash_attempt++)); do
    FLASH_LOG="$(mktemp)"
    echo "[Flash] 烧录尝试 $flash_attempt/$FLASH_MAX_ATTEMPTS ..."
    if printf '%s\n' "$PI_PASSWD" | run_ssh_with_password_stdin "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$FLASH_PRIVILEGED_COMMAND" >"$FLASH_LOG" 2>&1; then
        if grep -q "Verify: PASS" "$FLASH_LOG"; then
            echo "[Flash] Verify: PASS"
            echo "[Flash] 固件烧录成功（Verify: PASS，第 $flash_attempt 次尝试）"
            FLASH_SUCCESS=1
            rm -f "$FLASH_LOG"
            break
        fi
        echo "错误: 第 $flash_attempt/$FLASH_MAX_ATTEMPTS 次烧录未检测到 'Verify: PASS'" >&2
        cat "$FLASH_LOG" >&2
    else
        echo "错误: 第 $flash_attempt/$FLASH_MAX_ATTEMPTS 次固件烧录命令执行失败" >&2
        cat "$FLASH_LOG" >&2
    fi
    rm -f "$FLASH_LOG"
    if [[ "$flash_attempt" -lt "$FLASH_MAX_ATTEMPTS" ]]; then
        reset_em100pro_vbus
        echo "[Flash] 烧录失败，${FLASH_RETRY_DELAY}s 后重试（$flash_attempt/$FLASH_MAX_ATTEMPTS）..." >&2
        sleep "$FLASH_RETRY_DELAY"
    fi
done
if [[ "$FLASH_SUCCESS" != "1" ]]; then
    echo "错误: 连续 $FLASH_MAX_ATTEMPTS 次烧录失败，停止扫描并等待人工介入" >&2
    exit 1
fi
LOGIN_POWER_ON_RETRIES="${SERIAL_POWER_ON_RETRIES:-1}"
if [[ -n "$PRE_LOGIN_SERIAL_INTERACTIONS" && "$PRE_LOGIN_SERIAL_INTERACTIONS" != "[]" ]]; then
    # 首次 bootstrap 前先用授权 boff 确保 DUT 已断电，再由 pre-trigger 上电，
    # 避免 DUT 仍处于上次异常后的挂起/已上电状态而错过启动提示符。
    if [[ "${ALLOW_BOFF_POWER_CYCLE:-0}" == "1" ]]; then
        echo "[Flash] 首次 bootstrap 前执行授权 boff，确保从断电状态上电..." >&2
        if ! RPI_SKILL_CONFIG="$CONFIG_FILE" bash "$SCRIPT_DIR/raspi-hard-power-off.sh"; then
            echo "错误: 首次 bootstrap 前的授权 boff 失败" >&2
            exit 1
        fi
    fi
    # 登录前串口交互存在时，先建立串口监听再触发上电，避免错过启动早期提示符。
    echo "[Flash] 串口监听先于上电建立（pre-trigger）..."
    echo "[Flash] pre-trigger 上电命令: $POWER_ON_COMMAND"
    # 交互阶段已证明 DUT 已上电；登录等待阶段不得再补发 bon，否则会在正常
    # 启动过程中切换电源，制造假启动失败。
    LOGIN_POWER_ON_RETRIES=0
elif [[ -n "$POWER_CYCLE_COMMAND" ]]; then
    run_ssh_with_password "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$POWER_CYCLE_COMMAND"
elif [[ -n "$POWER_ON_COMMAND" ]]; then
    run_ssh_with_password "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$POWER_ON_COMMAND"
fi

run_post_flash_pre_login_interactions() {
    run_remote_pre_login_serial_interactions \
        "$PI_HOST" \
        "${PI_PORT:-22}" \
        "$PI_USERNAME" \
        "$PI_PASSWD" \
        "$SERIAL_PORT" \
        "${SERIAL_BAUD:-115200}" \
        "$PRE_LOGIN_SERIAL_INTERACTIONS" \
        "${SERIAL_MAX_WAIT:-60}" \
        "$POWER_ON_COMMAND"
}

# 启动/登录整体尝试：先完成登录前串口交互（注入启动参数），再等待进入登录。
# 注入参数后卡死、长时间无输出而无法进入登录，同样视为一次可恢复的启动失败。
attempt_boot_and_login() {
    run_post_flash_pre_login_interactions || return 1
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
        "$LOGIN_SUCCESS_KEYWORD" \
        "$POWER_ON_COMMAND" \
        "$LOGIN_POWER_ON_RETRIES" || return 1
    return 0
}

require_remote_serial_available "$SERIAL_PORT" "刷机后串口登录等待" || exit 1
if ! attempt_boot_and_login; then
    if [[ "${ALLOW_BOFF_POWER_CYCLE:-0}" != "1" ]]; then
        echo "错误: 刷机后启动/登录失败（含注入启动参数后卡死），且未授权 boff+bon 恢复" >&2
        exit 1
    fi
    echo "[Flash] 刷机后启动/登录失败（含注入启动参数后卡死）；执行授权 boff+bon 重试..." >&2
    if ! RPI_SKILL_CONFIG="$CONFIG_FILE" bash "$SCRIPT_DIR/raspi-hard-power-off.sh"; then
        echo "错误: 授权 boff 失败，无法重试启动" >&2
        exit 1
    fi
    require_remote_serial_available "$SERIAL_PORT" "boff 后串口登录重试" || exit 1
    echo "[Flash] boff 完成，重试时 pre-trigger 将执行: $POWER_ON_COMMAND" >&2
    if ! attempt_boot_and_login; then
        echo "错误: boff+bon 重试后仍未能完成启动/登录" >&2
        # 重试时已执行 bon 上电，DUT 此刻通常仍处于上电挂起状态。若就此返回，
        # 下一轮预刷机遇到串口静默会判定“已关机”而跳过 boff，随后在带电挂起
        # 状态下烧录会 Verify FAIL 并中止整个扫描。因此这里显式再执行一次授权
        # boff，把 DUT 留在断电状态，保证下一轮可以从干净状态重新烧录。
        echo "[Flash] 不可恢复的启动/登录失败：执行授权 boff 将 DUT 置为断电状态，避免下一次烧录在带电挂起状态下失败" >&2
        if ! RPI_SKILL_CONFIG="$CONFIG_FILE" bash "$SCRIPT_DIR/raspi-hard-power-off.sh"; then
            echo "警告: 失败后的授权 boff 未成功；DUT 可能仍处于上电状态，下一次烧录可能失败" >&2
        fi
        exit 1
    fi
    if [[ "${DUT_CONTROL_REPORT_RECOVERED_BOOT_FAILURE:-0}" == "1" ]]; then
        echo "[Flash] 首次 boot/登录失败、boff+bon 后恢复；按 recovered boot failure 上报" >&2
        exit "${DUT_CONTROL_RECOVERED_BOOT_FAILURE_EXIT_CODE:-75}"
    fi
fi
if [[ "${DUT_SSH_READINESS_REQUIRED:-1}" == "1" ]]; then
    require_dut_ssh_readiness "$TEST_BOARD_IP"
else
    echo "[DUT SSH readiness] skipped: serial-only procedure with pyserial exec"
fi
