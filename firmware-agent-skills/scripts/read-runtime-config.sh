#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

print_help() {
    cat <<'HELP'
Usage: read-runtime-config.sh [OPTIONS] [masked|raw]

Read the current runtime connection config and output structured JSON
to stdout. This is the canonical way to inspect the connection summary
for DDR and firmware workflows.

Target board selection (environment variables):
  BOARD_FARM_PLACE=<place>  Resolve config from the built-in board farm inventory by place name.
  RPI_SKILL_CONFIG=<path>   Point to a specific task-scoped config JSON file.
  RUNTIME_CONFIG_FILE=<path> Point to a specific runtime config JSON file.
  If no explicit config path is set, the built-in board farm inventory is used
  only when BOARD_FARM_PLACE is also set; otherwise falls back to
  scripts/config.json or scripts/config.

Options:
  --help, -h   Show this help message and exit.

Arguments:
  masked       (default) Mask password fields to avoid leaking credentials.
  raw          Output unmasked passwords (use with caution).

Output:
  JSON object written to stdout containing:
    config_file, transport_type, server_ip, server_username,
    server_password (masked/raw), has_server_password,
    pi_host, pi_port, pi_username, pi_password (masked/raw),
    has_pi_password, test_board_ip, test_board_username,
    test_board_password (masked/raw), has_test_board_password,
    board_farm_place, board_farm_reservation_token, board_farm_requester_id,
    login_prompt, login_success_keyword, serial_port, serial_baud, serial_max_wait,
    power_off_serial_command, force_power_off_command,
    serial_no_response_rounds

Exit codes:
  0   Config read successfully.
  2   Invalid mode argument.

Examples:
  bash scripts/read-runtime-config.sh                    # masked output
  bash scripts/read-runtime-config.sh --help
  BOARD_FARM_PLACE=d3000-rpi-01 bash scripts/read-runtime-config.sh
  RPI_SKILL_CONFIG=.omx/ddr-stream/task-runs/run-xxx/task-01/config.json \
    bash scripts/read-runtime-config.sh raw
HELP
}

if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

MODE="${1:-masked}" # masked | raw
if [[ "$MODE" != "masked" && "$MODE" != "raw" ]]; then
    echo "用法: $0 [masked|raw]" >&2
    echo "试试: $0 --help" >&2
    exit 2
fi

CONFIG_FILE=$(resolve_config_path "$SCRIPT_DIR")

TRANSPORT_TYPE=$(load_config_value "$CONFIG_FILE" "TRANSPORT_TYPE" "")
SERVER_IP=$(load_config_value "$CONFIG_FILE" "SERVER_IP" "")
SERVER_USERNAME=$(load_config_value "$CONFIG_FILE" "SERVER_USERNAME" "")
SERVER_PASSWD=$(load_config_value "$CONFIG_FILE" "SERVER_PASSWD" "")
PI_HOST=$(load_config_value "$CONFIG_FILE" "PI_HOST" "")
PI_PORT=$(load_first_config_value "$CONFIG_FILE" "PI_PORT" "TEST_BOARD_SSH_PORT")
PI_USERNAME=$(load_first_config_value "$CONFIG_FILE" "PI_USERNAME" "TEST_BOARD_USERNAME" "SERVER_USERNAME")
PI_PASSWD=$(load_first_config_value "$CONFIG_FILE" "PI_PASSWD" "TEST_BOARD_PASSWD" "SERVER_PASSWD")
TEST_BOARD_IP=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_IP" "SERVER_IP")
TEST_BOARD_USERNAME=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_USERNAME" "SERVER_USERNAME")
TEST_BOARD_USERNAME="${TEST_BOARD_USERNAME:-ft}"
TEST_BOARD_PASSWD=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_PASSWD" "SERVER_PASSWD")
TEST_BOARD_PASSWD="${TEST_BOARD_PASSWD:-}"
BOARD_FARM_PLACE=$(load_config_value "$CONFIG_FILE" "BOARD_FARM_PLACE" "")
BOARD_FARM_RESERVATION_TOKEN=$(load_config_value "$CONFIG_FILE" "BOARD_FARM_RESERVATION_TOKEN" "")
BOARD_FARM_REQUESTER_ID=$(load_config_value "$CONFIG_FILE" "BOARD_FARM_REQUESTER_ID" "")
LOGIN_PROMPT=$(load_config_value "$CONFIG_FILE" "LOGIN_PROMPT" "ft login:")
LOGIN_SUCCESS_KEYWORD=$(load_config_value "$CONFIG_FILE" "LOGIN_SUCCESS_KEYWORD" "Welcome")
SERIAL_PORT=$(load_config_value "$CONFIG_FILE" "SERIAL_PORT" "")
SERIAL_BAUD=$(load_first_config_value "$CONFIG_FILE" "SERIAL_BAUD" "BAUD_RATE")
SERIAL_MAX_WAIT=$(load_config_value "$CONFIG_FILE" "SERIAL_MAX_WAIT" "")
POWER_OFF_SERIAL_COMMAND=$(load_first_config_value "$CONFIG_FILE" "POWER_OFF_SERIAL_COMMAND" "POWER_OFF_COMMAND")
FORCE_POWER_OFF_COMMAND=$(load_first_config_value "$CONFIG_FILE" "FORCE_POWER_OFF_COMMAND" "POWER_OFF_FORCE_COMMAND")
SERIAL_NO_RESPONSE_ROUNDS=$(load_config_value "$CONFIG_FILE" "SERIAL_NO_RESPONSE_ROUNDS" "5")

if [[ -z "$TRANSPORT_TYPE" ]]; then
    TRANSPORT_TYPE="raspberry_pi"
fi

python3 - "$MODE" "$CONFIG_FILE" "$TRANSPORT_TYPE" "$SERVER_IP" "$SERVER_USERNAME" "$SERVER_PASSWD" "$PI_HOST" "$PI_PORT" "$PI_USERNAME" "$PI_PASSWD" "$TEST_BOARD_IP" "$TEST_BOARD_USERNAME" "$TEST_BOARD_PASSWD" "$BOARD_FARM_PLACE" "$BOARD_FARM_RESERVATION_TOKEN" "$BOARD_FARM_REQUESTER_ID" "$LOGIN_PROMPT" "$LOGIN_SUCCESS_KEYWORD" "$SERIAL_PORT" "$SERIAL_BAUD" "$SERIAL_MAX_WAIT" "$POWER_OFF_SERIAL_COMMAND" "$FORCE_POWER_OFF_COMMAND" "$SERIAL_NO_RESPONSE_ROUNDS" <<'PY'
import json
import sys

(
    mode,
    config_file,
    transport_type,
    server_ip,
    server_username,
    server_passwd,
    pi_host,
    pi_port,
    pi_username,
    pi_passwd,
    test_board_ip,
    test_board_username,
    test_board_passwd,
    board_farm_place,
    board_farm_reservation_token,
    board_farm_requester_id,
    login_prompt,
    login_success_keyword,
    serial_port,
    serial_baud,
    serial_max_wait,
    power_off_serial_command,
    force_power_off_command,
    serial_no_response_rounds,
) = sys.argv[1:25]


def mask(secret: str) -> str:
    if not secret:
        return ""
    if len(secret) <= 2:
        return "*" * len(secret)
    return secret[0] + ("*" * (len(secret) - 2)) + secret[-1]


payload = {
    "config_file": config_file,
    "transport_type": transport_type,
    "server_ip": server_ip,
    "server_username": server_username,
    "server_password": server_passwd if mode == "raw" else mask(server_passwd),
    "has_server_password": bool(server_passwd),
    "pi_host": pi_host,
    "pi_port": pi_port,
    "pi_username": pi_username,
    "pi_password": pi_passwd if mode == "raw" else mask(pi_passwd),
    "has_pi_password": bool(pi_passwd),
    "test_board_ip": test_board_ip,
    "test_board_username": test_board_username,
    "test_board_password": test_board_passwd if mode == "raw" else mask(test_board_passwd),
    "has_test_board_password": bool(test_board_passwd),
    "board_farm_place": board_farm_place,
    "board_farm_reservation_token": board_farm_reservation_token,
    "board_farm_requester_id": board_farm_requester_id,
    "login_prompt": login_prompt,
    "login_success_keyword": login_success_keyword,
    "serial_port": serial_port,
    "serial_baud": serial_baud,
    "serial_max_wait": serial_max_wait,
    "power_off_serial_command": power_off_serial_command,
    "force_power_off_command": force_power_off_command,
    "serial_no_response_rounds": serial_no_response_rounds,
}

print(json.dumps(payload, ensure_ascii=False, indent=2))
PY
