#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

print_help() {
    cat <<'HELP'
Usage: poweron-pre-login-test.sh [OPTIONS]

Power on a DUT through its Raspberry Pi proxy, complete pre-login serial
interactions, and wait for login + SSH readiness. Does NOT flash firmware
unless --firmware is provided.

Options:
  --help, -h    Show this help message and exit.
  --config <config.json>  Path to runtime config (default: resolved from env).
  --firmware <firmware.bin>  Only for first-boot: flash firmware then power-cycle.

Environment:
  BOARD_FARM_PLACE_FILE=<path>
  RUNTIME_CONFIG_FILE=<path>

Config keys used:
  PI_HOST, PI_PORT, PI_USERNAME, PI_PASSWD
  SERIAL_PORT, SERIAL_BAUD, SERIAL_MAX_WAIT
  pre_login_serial_interactions (JSON array)
  LOGIN_PROMPT, LOGIN_SUCCESS_KEYWORD
  TEST_BOARD_USERNAME, TEST_BOARD_PASSWD
  POWER_ON_COMMAND
  REMOTE_FIRMWARE_DIR, FLASH_COMMAND (when --firmware is set)
  FORCE_POWER_OFF_COMMAND, POWER_OFF_SERIAL_COMMAND, SERIAL_NO_RESPONSE_ROUNDS
HELP
}

CONFIG_FILE_INPUT=""
FIRMWARE_FILE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --help|-h)
            print_help
            exit 0
            ;;
        --config)
            CONFIG_FILE_INPUT="${2:-}"
            shift 2
            ;;
        --firmware)
            FIRMWARE_FILE="${2:-}"
            shift 2
            ;;
        *)
            echo "错误: 未知参数: $1" >&2
            print_help >&2
            exit 2
            ;;
    esac
done

source "$SCRIPT_DIR/raspi-common.sh"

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
TEST_BOARD_USERNAME=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_USERNAME" "SERVER_USERNAME")
TEST_BOARD_USERNAME="${TEST_BOARD_USERNAME:-ft}"
TEST_BOARD_PASSWD=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_PASSWD" "SERVER_PASSWD")
TEST_BOARD_PASSWD="${TEST_BOARD_PASSWD:-}"
POWER_ON_COMMAND=$(load_config_value "$CONFIG_FILE" "POWER_ON_COMMAND" "source /etc/bash.bashrc && bon")
TEST_BOARD_IP=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_IP" "SERVER_IP")

if [[ -z "$PI_HOST" || -z "$PI_USERNAME" ]]; then
    echo "错误: 缺少 PI_HOST / PI_USERNAME" >&2
    exit 1
fi
if [[ -z "$SERIAL_PORT" ]]; then
    echo "错误: SERIAL_PORT 为空" >&2
    exit 1
fi

_ensure_serial_cleanup() {
    local context_label="${1:-unknown}"
    run_remote_serial_cleanup_probe "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$SERIAL_PORT" || {
        echo "错误: 串口清理探测失败 ($context_label)" >&2
        return 1
    }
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

flash_firmware() {
    local firmware="$1"
    if [[ ! -f "$firmware" ]]; then
        echo "错误: 固件文件不存在: $firmware" >&2
        exit 1
    fi

    local remote_firmware_dir firmware_basename flash_command flash_remote_command
    local force_power_off_command power_off_serial_command serial_no_response_rounds

    remote_firmware_dir=$(load_config_value "$CONFIG_FILE" "REMOTE_FIRMWARE_DIR" "/home/pi/firmware")
    firmware_basename=$(basename "$firmware")
    flash_command=$(load_config_value "$CONFIG_FILE" "FLASH_COMMAND" "flash {firmware_basename}")
    flash_remote_command=$(build_remote_firmware_command "$remote_firmware_dir" "$firmware_basename" "$flash_command")

    force_power_off_command=$(load_first_config_value "$CONFIG_FILE" "FORCE_POWER_OFF_COMMAND" "POWER_OFF_FORCE_COMMAND")
    if [[ -z "$force_power_off_command" ]]; then
        force_power_off_command="bash -ic 'source /etc/bash.bashrc && boff'"
    fi
    power_off_serial_command=$(load_first_config_value "$CONFIG_FILE" "POWER_OFF_SERIAL_COMMAND" "POWER_OFF_COMMAND")
    power_off_serial_command="${power_off_serial_command:-sudo poweroff}"
    serial_no_response_rounds=$(load_config_value "$CONFIG_FILE" "SERIAL_NO_RESPONSE_ROUNDS" "5")

    echo "[Flash] 上传固件到 Pi..."
    run_ssh_with_password "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "mkdir -p '$remote_firmware_dir'"
    run_scp_with_password "$firmware" "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$remote_firmware_dir/"

    echo "[Flash] DUT 安全下电..."
    _ensure_serial_cleanup "预烧录安全关机" || exit 1
    run_remote_serial_poweroff_with_force_fallback \
        "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" \
        "$SERIAL_PORT" "${SERIAL_BAUD:-115200}" \
        "$TEST_BOARD_USERNAME" "$TEST_BOARD_PASSWD" \
        "${SERIAL_MAX_WAIT:-60}" "$power_off_serial_command" \
        "$LOGIN_PROMPT" "$force_power_off_command" \
        "${serial_no_response_rounds:-5}"

    local max_attempts="${DUT_CONTROL_FLASH_ATTEMPTS:-3}"
    local retry_delay="${DUT_CONTROL_FLASH_RETRY_DELAY:-5}"
    local vbus_cycle="${DUT_CONTROL_FLASH_VBUS_CYCLE:-0}"
    local attempt flash_log success=0
    for ((attempt = 1; attempt <= max_attempts; attempt++)); do
        flash_log="$(mktemp)"
        echo "[Flash] 烧录尝试 $attempt/$max_attempts ..."
        if run_ssh_with_password "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$flash_remote_command" >"$flash_log" 2>&1; then
            if grep -q "Verify: PASS" "$flash_log"; then
                echo "[Flash] Verify: PASS"
                echo "[Flash] 固件烧录成功（Verify: PASS，第 $attempt 次尝试）"
                success=1
                rm -f "$flash_log"
                break
            fi
            echo "错误: 第 $attempt/$max_attempts 次烧录未检测到 'Verify: PASS'" >&2
            cat "$flash_log" >&2
        else
            echo "错误: 第 $attempt/$max_attempts 次固件烧录命令执行失败" >&2
            cat "$flash_log" >&2
        fi
        rm -f "$flash_log"
        if [[ "$attempt" -lt "$max_attempts" ]]; then
            if [[ "$vbus_cycle" == "1" ]]; then
                raspi_usb_vbus_cycle_em100pro \
                    "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$remote_firmware_dir" \
                    || echo "[Flash] EM100PRO VBUS 复位失败，仍继续重试" >&2
            fi
            echo "[Flash] 烧录失败，${retry_delay}s 后重试（$attempt/$max_attempts）..." >&2
            sleep "$retry_delay"
        fi
    done
    if [[ "$success" != "1" ]]; then
        echo "错误: 连续 $max_attempts 次烧录失败，停止并等待人工介入" >&2
        exit 1
    fi
}

if [[ -n "$FIRMWARE_FILE" ]]; then
    flash_firmware "$FIRMWARE_FILE"
fi

echo "[PowerOn] 上电..."
if [[ -n "$PRE_LOGIN_SERIAL_INTERACTIONS" && "$PRE_LOGIN_SERIAL_INTERACTIONS" != "[]" ]]; then
    # 登录前串口交互存在时，先建立串口监听再触发上电，避免错过启动早期提示符。
    echo "[PowerOn] 串口监听先于上电建立（pre-trigger）..."
else
    run_ssh_with_password "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" "$POWER_ON_COMMAND"
fi

echo "[PreLogin] 执行上电后串口交云..."
_ensure_serial_cleanup "上电后串口登录等待" || exit 1

LOGIN_POWER_ON_RETRIES="${SERIAL_POWER_ON_RETRIES:-1}"
if [[ -n "$PRE_LOGIN_SERIAL_INTERACTIONS" && "$PRE_LOGIN_SERIAL_INTERACTIONS" != "[]" ]]; then
    run_remote_pre_login_serial_interactions \
        "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" \
        "$SERIAL_PORT" "${SERIAL_BAUD:-115200}" \
        "$PRE_LOGIN_SERIAL_INTERACTIONS" "${SERIAL_MAX_WAIT:-60}" \
        "$POWER_ON_COMMAND"
    # 登录前交互已经完成，说明 DUT 已上电；登录等待阶段禁止再补发 bon，
    # 否则会在正常启动静默期切换电源，制造假的启动/登录失败。
    LOGIN_POWER_ON_RETRIES=0
fi

echo "[Login] DUT 串口登录..."
run_remote_serial_login_sequence \
    "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" \
    "$SERIAL_PORT" "${SERIAL_BAUD:-115200}" \
    "$TEST_BOARD_USERNAME" "$TEST_BOARD_PASSWD" \
    "${SERIAL_MAX_WAIT:-60}" "$LOGIN_PROMPT" "$LOGIN_SUCCESS_KEYWORD" \
    "$POWER_ON_COMMAND" "$LOGIN_POWER_ON_RETRIES"

if [[ "${DUT_SSH_READINESS_REQUIRED:-1}" == "1" ]]; then
    echo "[Ready] 等待 DUT SSH 就绪..."
    require_dut_ssh_readiness "$TEST_BOARD_IP"
else
    echo "[DUT SSH readiness] skipped: serial-only procedure with pyserial exec"
fi

echo "[Ready] DUT 就绪，可以开始测试。"
