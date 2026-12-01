#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

print_help() {
    cat <<'HELP'
Usage: ssh-server.sh [OPTIONS] [server_ip] <command>

Execute a shell command on the DDR test board (DUT) via SSH. Credentials
are read from the runtime config.

Two forms:
  ssh-server.sh <command>
      Resolve SERVER_IP from config and run the command.

  ssh-server.sh <server_ip> <command>
      Use the explicit server_ip and run the command.

Options:
  --help, -h   Show this help message and exit.

Arguments:
  server_ip    (optional) Target server IP. If omitted, read from config.
  command      Shell command to execute on the server (required).

Config resolution:
  BOARD_FARM_PLACE=<place> or RPI_SKILL_CONFIG=<path> select the target.
  Credentials come from SERVER_USERNAME / SERVER_PASSWD in the config,
  with username defaulting to ft. Password must come from config unless
  key-based SSH is configured.

Examples:
  bash scripts/ssh-server.sh "uname -a"
  bash scripts/ssh-server.sh 10.31.31.42 "cat /proc/cpuinfo"
  bash scripts/ssh-server.sh --help
HELP
}

if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

CONFIG_FILE=$(resolve_config_path "$SCRIPT_DIR")

if [[ $# -eq 1 ]]; then
    SERVER_IP=$(resolve_server_ip "$SCRIPT_DIR" "$CONFIG_FILE")
    REMOTE_COMMAND="$1"
elif [[ $# -ge 2 ]]; then
    SERVER_IP="$1"
    shift
    REMOTE_COMMAND="$*"
else
    echo "用法: $0 [server_ip] <command>" >&2
    echo "试试: $0 --help" >&2
    exit 2
fi

SERVER_USERNAME=$(load_first_config_value "$CONFIG_FILE" "SERVER_USERNAME" "TEST_BOARD_USERNAME")
SERVER_PASSWD=$(load_first_config_value "$CONFIG_FILE" "SERVER_PASSWD" "TEST_BOARD_PASSWD")
SERVER_PORT=$(load_first_config_value "$CONFIG_FILE" "SERVER_SSH_PORT" "TEST_BOARD_SSH_PORT")

SERVER_USERNAME="${SERVER_USERNAME:-ft}"
SERVER_PASSWD="${SERVER_PASSWD:-}"
SERVER_PORT="${SERVER_PORT:-22}"

CONFIG_FILE="$CONFIG_FILE" run_ssh_with_password "$SERVER_IP" "$SERVER_PORT" "$SERVER_USERNAME" "$SERVER_PASSWD" "$REMOTE_COMMAND"
