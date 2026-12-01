#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

print_help() {
    cat <<'HELP'
Usage: bmc-flash-and-wait.sh [OPTIONS] <firmware.bin>

End-to-end BMC firmware flash and serial (SOL) login workflow. This is the
BMC transport analog of raspi-flash-and-wait.sh for D3000 DUTs.

Execution flow:
  1. Upload firmware to the BMC (SCP to ~/fw-test/files).
  2. Safe DUT shutdown via SOL-over-SSH, with obmcutil chassisoff fallback
     only after repeated SOL no-response probes.
  3. Run the configured flash command on the BMC.
  4. Power on the DUT (obmcutil chassison).
  5. Wait for SOL serial login prompt and confirm login success.

Target board selection:
  BOARD_FARM_PLACE=<place>  Resolve config from the built-in board farm inventory.
  RUNTIME_CONFIG_FILE=<path> Point to a specific runtime config JSON file.
  BOARD_FARM_PLACE_FILE=<path> Run-scoped Board Farm place file.

Options:
  --help, -h   Show this help message and exit.

Arguments:
  firmware.bin   Path to the local firmware image file (required).

Config keys used (from resolved config):
  BMC_HOST_REF, BMC_SSH_PORT, BMC_SERIAL_OVER_SSH_PORT, BMC_CREDENTIAL_REF —
  BMC SSH/SOL connection (resolved refs; real host/creds injected at runtime).
  BMC_TYPE — e2000 or ast2500 (flash script selection).
  BMC_FLASH_SCRIPT_REF — flash script ref (default: bmc-flash-script:<type>).
  BMC_FIRMWARE_UPLOAD_DIR_REF — upload dir ref on BMC (unused for the fixed /tmp upload dir).
  BMC_BOOT_SUCCESS_PATTERN_REF, BMC_LOGIN_READY_PATTERN_REF — readiness markers.
  BMC_POWER_ON_COMMAND_REF / BMC_POWER_OFF_COMMAND_REF / BMC_POWER_STATUS_COMMAND_REF —
  power command refs.
  BMC_SAFE_SHUTDOWN_POLICY_REF — safe shutdown policy.
  BMC_LOG_OUTPUT_REF — log output root.

Exit codes:
  0   Flash completed and serial login confirmed.
  *   Failed — check stderr for the exact failing step.

Examples:
  BOARD_FARM_PLACE=d3000-bmc-01 bash scripts/bmc-flash-and-wait.sh firmware/d3000.bin
  bash scripts/bmc-flash-and-wait.sh --help
HELP
}

if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

# shellcheck source=scripts/bmc-common.sh
source "$SCRIPT_DIR/bmc-common.sh"

FIRMWARE="${1:-}"
if [[ -z "$FIRMWARE" || ! -f "$FIRMWARE" ]]; then
    echo "用法: $0 <firmware.bin>" >&2
    echo "试试: $0 --help" >&2
    exit 1
fi

CONFIG_FILE=$(resolve_config_path "$SCRIPT_DIR")

# Connection values are resolved refs from the flat runtime config; the real
# host/user/password are injected by the runtime resolver at execution time.
BMC_TYPE=$(bmc_load_config_value "$CONFIG_FILE" "BMC_TYPE" "")
BMC_HOST_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_HOST_REF" "")
BMC_SSH_PORT=$(bmc_load_config_value "$CONFIG_FILE" "BMC_SSH_PORT" "")
BMC_SERIAL_OVER_SSH_PORT=$(bmc_load_config_value "$CONFIG_FILE" "BMC_SERIAL_OVER_SSH_PORT" "")
BMC_CREDENTIAL_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_CREDENTIAL_REF" "")
BMC_FIRMWARE_UPLOAD_DIR_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_FIRMWARE_UPLOAD_DIR_REF" "")
BMC_FLASH_SCRIPT_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_FLASH_SCRIPT_REF" "bmc-flash-script:${BMC_TYPE:-unknown}")
BMC_POWER_ON_COMMAND_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_POWER_ON_COMMAND_REF" "")
BMC_POWER_OFF_COMMAND_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_POWER_OFF_COMMAND_REF" "")
BMC_POWER_STATUS_COMMAND_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_POWER_STATUS_COMMAND_REF" "")
BMC_SAFE_SHUTDOWN_POLICY_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_SAFE_SHUTDOWN_POLICY_REF" "")
BMC_BOOT_SUCCESS_PATTERN_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_BOOT_SUCCESS_PATTERN_REF" "")
BMC_LOGIN_READY_PATTERN_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_LOGIN_READY_PATTERN_REF" "")
BMC_LOG_OUTPUT_REF=$(bmc_load_config_value "$CONFIG_FILE" "BMC_LOG_OUTPUT_REF" "")

if [[ -z "$BMC_HOST_REF" || -z "$BMC_SSH_PORT" ]]; then
    echo "错误: BMC 流程要求显式 BMC_HOST_REF 和 BMC_SSH_PORT；缺失时 fail closed" >&2
    exit 1
fi
if [[ "$BMC_TYPE" != "e2000" && "$BMC_TYPE" != "ast2500" ]]; then
    echo "错误: BMC_TYPE 仅支持 e2000/ast2500，当前值: '${BMC_TYPE}'" >&2
    exit 1
fi

# Resolution of host/user/password/upload-dir comes from the runtime resolver
# that consumes the *_ref values. Defaults here must never guess credentials.
# When refs are present but the real resolver output is unavailable, execution
# is blocked (real hardware verification is deferred to a later stage).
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

FIRMWARE_BASENAME=$(basename "$FIRMWARE")
# BMC 根文件系统是只读 squashfs + 8MB cow overlay，装不下固件；固件和烧录
# 脚本固定上传到 tmpfs 挂载的 /tmp（865MB）。不要使用 reserve 返回的
# firmware_upload_dir（如 ~/fw-test/files），它落在根 overlay 上会因空间不足
# 导致 SCP 失败。
REMOTE_UPLOAD_DIR="/tmp"

# Resolve the flash script ref to the repo flash script asset. e2000 and
# ast2500 share the same flash script.
case "$BMC_FLASH_SCRIPT_REF" in
    "bmc-flash-script:e2000"|"bmc-flash-script:ast2500")
        FLASH_SCRIPT_NAME="e2k-flash-bios.sh"
        ;;
    *)
        echo "错误: 不支持的 flash_script_ref: '$BMC_FLASH_SCRIPT_REF'；仅支持 e2k-flash-bios.sh" >&2
        exit 1
        ;;
esac
LOCAL_FLASH_SCRIPT="$SCRIPT_DIR/$FLASH_SCRIPT_NAME"
if [[ ! -f "$LOCAL_FLASH_SCRIPT" ]]; then
    echo "错误: 本地烧录脚本缺失: $LOCAL_FLASH_SCRIPT" >&2
    exit 1
fi

# Ensure the remote upload directory exists before SCP (mirrors the Raspberry
# Pi path which runs `mkdir -p` before uploading the firmware).
run_bmc_ssh "$BMC_HOST" "$BMC_SSH_PORT" "$BMC_USERNAME" "$BMC_PASSWD" "mkdir -p $REMOTE_UPLOAD_DIR"
# Upload the flash script and firmware, then run the flash script on the BMC.
run_bmc_scp "$LOCAL_FLASH_SCRIPT" "$BMC_HOST" "$BMC_SSH_PORT" "$BMC_USERNAME" "$BMC_PASSWD" "$REMOTE_UPLOAD_DIR/"
run_bmc_scp "$FIRMWARE" "$BMC_HOST" "$BMC_SSH_PORT" "$BMC_USERNAME" "$BMC_PASSWD" "$REMOTE_UPLOAD_DIR/"
FLASH_REMOTE_COMMAND="cd $REMOTE_UPLOAD_DIR && bash $FLASH_SCRIPT_NAME $FIRMWARE_BASENAME"
# e2k-flash-bios.sh runs with `set -e` commented out and ignores
# start_flash_BIOS's return code, so a flashcp failure still ends with exit 0.
# The SSH exit code alone therefore cannot prove flash success; we must parse
# the flash output markers (mirrors the wrapper success/failure marker model).
FLASH_LOG="$(mktemp)"
FLASH_RC=0
if run_bmc_ssh "$BMC_HOST" "$BMC_SSH_PORT" "$BMC_USERNAME" "$BMC_PASSWD" "$FLASH_REMOTE_COMMAND" > "$FLASH_LOG" 2>&1; then
    FLASH_RC=0
else
    FLASH_RC=$?
fi
cat "$FLASH_LOG"
if [[ "$FLASH_RC" -ne 0 ]]; then
    echo "错误: BMC 烧录脚本执行失败 (exit=$FLASH_RC)" >&2
    rm -f "$FLASH_LOG"
    exit "$FLASH_RC"
fi
if grep -q "bios flashcp updated Failed" "$FLASH_LOG"; then
    echo "错误: 检测到烧录失败标记 'bios flashcp updated Failed'" >&2
    rm -f "$FLASH_LOG"
    exit 1
fi
if ! grep -q "bios flashcp updated successfully" "$FLASH_LOG"; then
    echo "错误: 未检测到烧录成功标记 'bios flashcp updated successfully'" >&2
    rm -f "$FLASH_LOG"
    exit 1
fi
rm -f "$FLASH_LOG"

if [[ -n "${DUT_CONTROL_PRE_READY_INTERACTIONS_FILE:-}" ]]; then
    [[ -f "$DUT_CONTROL_PRE_READY_INTERACTIONS_FILE" ]] || {
        echo "错误: 登录前串口步骤文件不存在: $DUT_CONTROL_PRE_READY_INTERACTIONS_FILE" >&2
        exit 2
    }
    # 登录前串口交互存在时，先建立 SOL 会话再触发上电，避免错过启动早期提示符。
    power_on_ssh="$(build_bmc_power_on_ssh_command \
        "$BMC_HOST" "$BMC_SSH_PORT" "$BMC_USERNAME" "$BMC_PASSWD" \
        "${BMC_POWER_ON_COMMAND_REF:-obmcutil chassison}")"
    SSH_CONFIG_FILE="$CONFIG_FILE" bmc_sol_interact \
        "$BMC_SERIAL_OVER_SSH_PORT" "$BMC_HOST" "$BMC_USERNAME" "$BMC_PASSWD" \
        "$DUT_CONTROL_PRE_READY_INTERACTIONS_FILE" "${DUT_SERIAL_INTERACTION_TIMEOUT:-60}" \
        "" "$power_on_ssh"
else
    run_bmc_ssh "$BMC_HOST" "$BMC_SSH_PORT" "$BMC_USERNAME" "$BMC_PASSWD" "${BMC_POWER_ON_COMMAND_REF:-obmcutil chassison}"
fi

READINESS_MARKER="BMC_FLASH_READY_$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \\n')"
LOGIN_PROMPT="$(bmc_load_config_value "$CONFIG_FILE" "LOGIN_PROMPT" "")"
LOGIN_SUCCESS_KEYWORD="$(bmc_load_config_value "$CONFIG_FILE" "LOGIN_SUCCESS_KEYWORD" "")"
bmc_sol_run \
    "$BMC_SERIAL_OVER_SSH_PORT" "$BMC_HOST" "$BMC_USERNAME" "$BMC_PASSWD" \
    "$DUT_USERNAME" "$DUT_PASSWD" "true" "${DUT_POWER_ON_MAX_WAIT:-600}" \
    "$READINESS_MARKER" "$LOGIN_PROMPT" "$LOGIN_SUCCESS_KEYWORD"

echo "BMC flash completed and DUT SOL login is ready." >&2
