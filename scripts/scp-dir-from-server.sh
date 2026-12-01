#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

print_help() {
    cat <<'HELP'
Usage: scp-dir-from-server.sh [OPTIONS] <remote_path> <server_ip> <local_parent_or_path>

Copy a file or directory from the DDR test board (DUT) to the local
machine via SCP. Credentials are read from the runtime config.

Options:
  --help, -h   Show this help message and exit.

Arguments:
  remote_path            Path on the server to copy from.
  server_ip              Target server IP address.
  local_parent_or_path   Local destination path (directory is created if needed).

Config resolution:
  BOARD_FARM_PLACE=<place> or RPI_SKILL_CONFIG=<path> select the target.
  Credentials from SERVER_USERNAME / SERVER_PASSWD. Username defaults to ft;
  password must come from config unless key-based SSH is configured.
  Port from SERVER_SSH_PORT, defaulting to 22.

Examples:
  bash scripts/scp-dir-from-server.sh /home/tester/ddr-test/results 192.0.2.42 ./results
  bash scripts/scp-dir-from-server.sh --help
HELP
}

if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

REMOTE_PATH="${1:-}"
SERVER_IP="${2:-}"
LOCAL_PATH="${3:-}"

if [[ -z "$REMOTE_PATH" || -z "$SERVER_IP" || -z "$LOCAL_PATH" ]]; then
    echo "用法: $0 <remote_path> <server_ip> <local_parent_or_path>" >&2
    echo "试试: $0 --help" >&2
    exit 2
fi

mkdir -p "$LOCAL_PATH"

CONFIG_FILE=$(resolve_config_path "$SCRIPT_DIR")
SERVER_USERNAME=$(load_first_config_value "$CONFIG_FILE" "SERVER_USERNAME" "TEST_BOARD_USERNAME")
SERVER_PASSWD=$(load_first_config_value "$CONFIG_FILE" "SERVER_PASSWD" "TEST_BOARD_PASSWD")
SERVER_PORT=$(load_first_config_value "$CONFIG_FILE" "SERVER_SSH_PORT" "TEST_BOARD_SSH_PORT")

SERVER_USERNAME="${SERVER_USERNAME:-ft}"
SERVER_PASSWD="${SERVER_PASSWD:-}"
SERVER_PORT="${SERVER_PORT:-22}"

CONFIG_FILE="$CONFIG_FILE" run_scp_from_remote_with_password "$SERVER_IP" "$SERVER_PORT" "$SERVER_USERNAME" "$SERVER_PASSWD" "$REMOTE_PATH" "$LOCAL_PATH" 1
