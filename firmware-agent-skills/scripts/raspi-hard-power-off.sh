#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

print_help() {
    cat <<'HELP'
Usage: raspi-hard-power-off.sh [--help]

Authorized hard power-off fallback for a DUT that no longer accepts serial
login. It runs the configured hard power-off command on the Raspberry Pi,
defaulting to the `boff` GPIO helper.

This script is only used when the caller explicitly authorizes a hard power
cycle (ALLOW_BOFF_POWER_CYCLE=1). Normal shutdown must always try the serial
safe poweroff first.

Config keys:
  PI_HOST / PI_PORT / PI_USERNAME / PI_PASSWD
  HARD_POWER_OFF_COMMAND  default: bash -ic 'source /etc/bash.bashrc && boff'
  TEST_BOARD_IP / SERVER_IP  optional read-only reachability probe
HELP
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi
if [[ $# -gt 0 ]]; then
    echo "错误: 未知参数: $*" >&2
    exit 2
fi

if [[ "${ALLOW_BOFF_POWER_CYCLE:-0}" != "1" ]]; then
    echo "error: hard power-off requires ALLOW_BOFF_POWER_CYCLE=1" >&2
    exit 2
fi

# shellcheck source=scripts/raspi-common.sh
source "$SCRIPT_DIR/raspi-common.sh"
CONFIG_FILE=$(resolve_config_path "$SCRIPT_DIR")

PI_HOST=$(load_config_value "$CONFIG_FILE" "PI_HOST" "")
PI_PORT=$(load_first_config_value "$CONFIG_FILE" "PI_PORT" "TEST_BOARD_SSH_PORT")
PI_USERNAME=$(load_first_config_value "$CONFIG_FILE" "PI_USERNAME" "TEST_BOARD_USERNAME")
PI_PASSWD=$(load_first_config_value "$CONFIG_FILE" "PI_PASSWD" "TEST_BOARD_PASSWD")
TEST_BOARD_IP=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_IP" "SERVER_IP")
HARD_POWER_OFF_COMMAND=$(load_config_value "$CONFIG_FILE" "HARD_POWER_OFF_COMMAND" "")
HARD_POWER_OFF_COMMAND="${HARD_POWER_OFF_COMMAND:-bash -ic 'source /etc/bash.bashrc && boff'}"

if [[ -z "$PI_HOST" || -z "$PI_USERNAME" ]]; then
    echo "错误: 缺少 Raspberry Pi SSH 连接信息" >&2
    exit 1
fi

echo "[hard-power-off] 执行授权硬下电: $HARD_POWER_OFF_COMMAND" >&2
CONFIG_FILE="$CONFIG_FILE" run_ssh_with_password \
    "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" \
    "$HARD_POWER_OFF_COMMAND"

sleep 2

if [[ -n "$TEST_BOARD_IP" ]]; then
    for attempt in 1 2 3 4 5 6; do
        if ! timeout 3 bash -c "exec 3<>/dev/tcp/$TEST_BOARD_IP/22" 2>/dev/null; then
            echo "[hard-power-off] DUT SSH 端口已关闭" >&2
            exit 0
        fi
        sleep 5
    done
    echo "错误: 硬下电后 DUT SSH 端口仍可达，拒绝按已关机处理" >&2
    exit 1
fi

exit 0
