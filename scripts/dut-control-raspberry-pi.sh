#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/common.sh"

unsupported() {
    echo "error: unsupported capability for raspberry_pi adapter: $1" >&2
    exit 64
}

if [[ "${1:-}" != "--config" || -z "${2:-}" || -z "${3:-}" ]]; then
    echo "usage: $0 --config <place.json> <capabilities|prepare|power-on|safe-poweroff|reboot|exec|push|pull|serial-interact> [options]" >&2
    exit 2
fi
CONFIG_FILE="$2"
ACTION="$3"
shift 3
if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "error: config does not exist: $CONFIG_FILE" >&2
    exit 2
fi

PREPARE_SCRIPT="${DUT_CONTROL_PREPARE_SCRIPT:-${FIRMWARE_FLASH_AND_WAIT_SCRIPT:-$SCRIPT_DIR/raspi-flash-and-wait.sh}}"
POWER_ON_SCRIPT="${DUT_CONTROL_POWER_ON_SCRIPT:-$SCRIPT_DIR/poweron-pre-login-test.sh}"
SAFE_POWEROFF_SCRIPT="${DUT_CONTROL_SAFE_POWEROFF_SCRIPT:-${FIRMWARE_SAFE_POWEROFF_SCRIPT:-$SCRIPT_DIR/raspi-safe-poweroff-dut.sh}}"
HARD_POWER_OFF_SCRIPT="${DUT_CONTROL_HARD_POWER_OFF_SCRIPT:-$SCRIPT_DIR/raspi-hard-power-off.sh}"
WARM_REBOOT_SCRIPT="${DUT_CONTROL_WARM_REBOOT_SCRIPT:-$SCRIPT_DIR/raspi-warm-reboot.sh}"

run_with_config() {
    BOARD_FARM_PLACE_FILE="$CONFIG_FILE" RUNTIME_CONFIG_FILE="$CONFIG_FILE" \
        RPI_SKILL_CONFIG="$CONFIG_FILE" bash "$@"
}

run_power_on_with_interactions() {
    DUT_CONTROL_PRE_READY_INTERACTIONS_FILE="${PRE_READY_INTERACTIONS:-}" \
        run_with_config "$POWER_ON_SCRIPT" --config "$CONFIG_FILE"
}

require_option() {
    [[ -n "${2:-}" ]] || { echo "error: $1 requires a non-empty value" >&2; exit 2; }
}

resolve_helper() {
    local override="$1"
    local default_name="$2"
    if [[ -n "$override" ]]; then
        printf '%s\n' "$override"
        return
    fi
    printf '%s/%s\n' "$SCRIPT_DIR" "$default_name"
}

shell_quote_arg() {
    printf "'%s'" "${1//\'/\'\\\'\'}"
}

case "$ACTION" in
    capabilities)
        [[ $# -eq 0 ]] || { echo "error: capabilities accepts no extra arguments" >&2; exit 2; }
        cat <<'JSON'
{"schema_version":1,"transport_type":"raspberry_pi","capabilities":["firmware.flash","firmware.prepare","power.on_ready","power.safe_off","power.reboot.cold","power.reboot.warm","os.exec","dut.exec","file.push","file.pull","serial.interact"]}
JSON
        ;;
    prepare)
        if [[ "${1:-}" != "--firmware" || -z "${2:-}" ]]; then
            echo "error: prepare requires --firmware <path> [--pre-ready-interactions <path>]" >&2
            exit 2
        fi
        FIRMWARE_PATH="$2"
        shift 2
        PRE_READY_INTERACTIONS=""
        POWEROFF_COMPLETE=0
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --pre-ready-interactions)
                    [[ -f "${2:-}" ]] || { echo "error: --pre-ready-interactions requires a file" >&2; exit 2; }
                    PRE_READY_INTERACTIONS="$2"
                    shift 2
                    ;;
                --poweroff-complete)
                    POWEROFF_COMPLETE=1
                    shift
                    ;;
                *) echo "error: invalid prepare argument: $1" >&2; exit 2 ;;
            esac
        done
        [[ -f "$FIRMWARE_PATH" ]] || { echo "error: firmware does not exist: $FIRMWARE_PATH" >&2; exit 2; }
        DUT_CONTROL_PRE_FLASH_POWEROFF_DONE="$POWEROFF_COMPLETE" \
        DUT_CONTROL_PRE_READY_INTERACTIONS_FILE="$PRE_READY_INTERACTIONS" \
            run_with_config "$PREPARE_SCRIPT" "$FIRMWARE_PATH"
        ;;
    power-on)
        PRE_READY_INTERACTIONS=""
        if [[ $# -gt 0 ]]; then
            [[ "${1:-}" == "--pre-ready-interactions" && -f "${2:-}" && $# -eq 2 ]] || {
                echo "error: power-on accepts only --pre-ready-interactions <path>" >&2
                exit 2
            }
            PRE_READY_INTERACTIONS="$2"
        fi
        DUT_CONTROL_PRE_READY_INTERACTIONS_FILE="$PRE_READY_INTERACTIONS" \
            run_with_config "$POWER_ON_SCRIPT" --config "$CONFIG_FILE"
        ;;
    safe-poweroff)
        [[ $# -eq 0 ]] || { echo "error: safe-poweroff accepts no extra arguments" >&2; exit 2; }
        if run_with_config "$SAFE_POWEROFF_SCRIPT"; then
            exit 0
        fi
        if [[ "${ALLOW_BOFF_POWER_CYCLE:-0}" != "1" ]]; then
            echo "error: safe poweroff failed and hard power cycle is not authorized" >&2
            exit 1
        fi
        echo "[power] safe poweroff failed; authorized hard power-off via boff" >&2
        run_with_config "$HARD_POWER_OFF_SCRIPT"
        ;;
    exec)
        EXEC_PRIVILEGED=0
        if [[ "${1:-}" == "--privileged" ]]; then
            EXEC_PRIVILEGED=1
            shift
        fi
        [[ "${1:-}" == "--command" && $# -eq 2 ]] || { echo "error: exec requires [--privileged] --command <command>" >&2; exit 2; }
        require_option "exec --command" "$2"
        EXEC_COMMAND="$2"
        EXEC_MODE="${DUT_CONTROL_EXEC_MODE:-${DUT_EXEC_MODE:-$(load_config_value "$CONFIG_FILE" "DUT_EXEC_MODE" "")}}"
        if [[ -z "$EXEC_MODE" ]]; then
            if [[ -n "$(load_config_value "$CONFIG_FILE" "SERIAL_PORT" "")" ]]; then
                EXEC_MODE=pyserial
            else
                EXEC_MODE=ssh
            fi
        fi
        EXEC_MAX_WAIT="${DUT_EXEC_MAX_WAIT:-$(load_config_value "$CONFIG_FILE" "DUT_EXEC_MAX_WAIT" "3600")}"
        if [[ "$EXEC_MODE" == "ssh" ]]; then
            SSH_EXEC_COMMAND="$EXEC_COMMAND"
            if [[ "$EXEC_PRIVILEGED" == "1" ]]; then
                QUOTED_COMMAND="$(shell_quote_arg "$SSH_EXEC_COMMAND")"
                # SSH privileged execution remains root/passwordless-sudo only.
                SSH_EXEC_COMMAND="if [ \"\$(id -u)\" -eq 0 ]; then sh -c $QUOTED_COMMAND; else sudo -n -- sh -c $QUOTED_COMMAND; fi"
            fi
            SERVER_IP=$(load_first_config_value "$CONFIG_FILE" "SERVER_IP" "TEST_BOARD_IP")
            run_with_config "$(resolve_helper "${DUT_CONTROL_EXEC_SCRIPT:-}" ssh-server.sh)" "$SERVER_IP" "$SSH_EXEC_COMMAND"
        elif [[ "$EXEC_MODE" == "pyserial" ]]; then
            # The transport-specific console implementation stays in this adapter.
            source "$SCRIPT_DIR/raspi-common.sh"
            PI_HOST=$(load_config_value "$CONFIG_FILE" "PI_HOST" "")
            PI_PORT=$(load_first_config_value "$CONFIG_FILE" "PI_PORT" "TEST_BOARD_SSH_PORT")
            PI_USERNAME=$(load_first_config_value "$CONFIG_FILE" "PI_USERNAME" "TEST_BOARD_USERNAME" "SERVER_USERNAME")
            PI_PASSWD=$(load_first_config_value "$CONFIG_FILE" "PI_PASSWD" "TEST_BOARD_PASSWD" "SERVER_PASSWD")
            SERIAL_PORT=$(load_config_value "$CONFIG_FILE" "SERIAL_PORT" "")
            [[ -n "$SERIAL_PORT" ]] || unsupported "exec (missing SERIAL_PORT)"
            DUT_USERNAME=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_USERNAME" "SERVER_USERNAME")
            DUT_PASSWD=$(load_first_config_value "$CONFIG_FILE" "TEST_BOARD_PASSWD" "SERVER_PASSWD")
            DONE_MARKER="DUT_CONTROL_DONE_$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \\n')"
            [[ "$DONE_MARKER" != "DUT_CONTROL_DONE_" ]] || { echo "error: unable to create unique exec marker" >&2; exit 1; }
            run_raspberry_pi_command_over_pyserial \
                "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" \
                "$SERIAL_PORT" "$(load_first_config_value "$CONFIG_FILE" "SERIAL_BAUD" "BAUD_RATE")" \
                "${DUT_USERNAME:-ft}" "$DUT_PASSWD" "$EXEC_COMMAND" \
                "$EXEC_MAX_WAIT" "$DONE_MARKER" \
                "$(load_config_value "$CONFIG_FILE" "LOGIN_PROMPT" "ft login:")" \
                "$(load_config_value "$CONFIG_FILE" "LOGIN_SUCCESS_KEYWORD" "Welcome")" \
                "$EXEC_PRIVILEGED"
        else
            unsupported "exec mode: $EXEC_MODE"
        fi
        ;;
    push)
        [[ "${1:-}" == "--source" && "${3:-}" == "--target" && $# -eq 4 ]] || { echo "error: push requires --source <path> --target <path>" >&2; exit 2; }
        require_option "push --source" "$2"
        require_option "push --target" "$4"
        [[ -e "$2" ]] || { echo "error: source does not exist: $2" >&2; exit 2; }
        SERVER_IP=$(load_first_config_value "$CONFIG_FILE" "SERVER_IP" "TEST_BOARD_IP")
        run_with_config "$(resolve_helper "${DUT_CONTROL_PUSH_SCRIPT:-}" scp-dir-to-server.sh)" "$2" "$SERVER_IP" "$4"
        ;;
    pull)
        [[ "${1:-}" == "--source" && "${3:-}" == "--target" && $# -eq 4 ]] || { echo "error: pull requires --source <path> --target <path>" >&2; exit 2; }
        require_option "pull --source" "$2"
        require_option "pull --target" "$4"
        SERVER_IP=$(load_first_config_value "$CONFIG_FILE" "SERVER_IP" "TEST_BOARD_IP")
        run_with_config "$(resolve_helper "${DUT_CONTROL_PULL_SCRIPT:-}" scp-dir-from-server.sh)" "$2" "$SERVER_IP" "$4"
        ;;
    serial-interact)
        STEPS_FILE=""
        DEFAULT_TIMEOUT="60"
        TRANSCRIPT=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --steps-file) STEPS_FILE="${2:-}"; shift 2 ;;
                --default-timeout) DEFAULT_TIMEOUT="${2:-}"; shift 2 ;;
                --transcript) TRANSCRIPT="${2:-}"; shift 2 ;;
                *) echo "error: invalid serial-interact argument: $1" >&2; exit 2 ;;
            esac
        done
        [[ -n "$STEPS_FILE" && -f "$STEPS_FILE" ]] || { echo "error: serial-interact requires --steps-file <path>" >&2; exit 2; }
        source "$SCRIPT_DIR/raspi-common.sh"
        PI_HOST=$(load_config_value "$CONFIG_FILE" "PI_HOST" "")
        PI_PORT=$(load_first_config_value "$CONFIG_FILE" "PI_PORT" "TEST_BOARD_SSH_PORT")
        PI_USERNAME=$(load_first_config_value "$CONFIG_FILE" "PI_USERNAME" "TEST_BOARD_USERNAME" "SERVER_USERNAME")
        PI_PASSWD=$(load_first_config_value "$CONFIG_FILE" "PI_PASSWD" "TEST_BOARD_PASSWD" "SERVER_PASSWD")
        SERIAL_PORT=$(load_config_value "$CONFIG_FILE" "SERIAL_PORT" "")
        SERIAL_BAUD=$(load_first_config_value "$CONFIG_FILE" "SERIAL_BAUD" "BAUD_RATE")
        [[ -n "$PI_HOST" && -n "$PI_USERNAME" && -n "$SERIAL_PORT" ]] || unsupported "serial.interact (missing Pi or serial endpoint)"
        if [[ -n "$TRANSCRIPT" ]]; then
            mkdir -p "$(dirname "$TRANSCRIPT")"
            run_remote_pre_login_serial_interactions \
                "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" \
                "$SERIAL_PORT" "${SERIAL_BAUD:-115200}" "$STEPS_FILE" "$DEFAULT_TIMEOUT" | tee "$TRANSCRIPT"
        else
            run_remote_pre_login_serial_interactions \
                "$PI_HOST" "${PI_PORT:-22}" "$PI_USERNAME" "$PI_PASSWD" \
                "$SERIAL_PORT" "${SERIAL_BAUD:-115200}" "$STEPS_FILE" "$DEFAULT_TIMEOUT"
        fi
        ;;
    reboot)
        [[ "${1:-}" == "--mode" && -n "${2:-}" ]] || {
            echo "error: reboot requires --mode <warm|cold>" >&2
            exit 2
        }
        REBOOT_MODE="$2"
        shift 2
        BOOT_TIMEOUT=""
        BOOT_LOG=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --boot-timeout)
                    [[ -n "${2:-}" ]] || { echo "error: --boot-timeout requires a value" >&2; exit 2; }
                    BOOT_TIMEOUT="$2"
                    shift 2
                    ;;
                --boot-log)
                    [[ -n "${2:-}" ]] || { echo "error: --boot-log requires a value" >&2; exit 2; }
                    BOOT_LOG="$2"
                    shift 2
                    ;;
                --pre-ready-interactions)
                    [[ -f "${2:-}" ]] || { echo "error: --pre-ready-interactions requires a file" >&2; exit 2; }
                    PRE_READY_INTERACTIONS="$2"
                    shift 2
                    ;;
                *)
                    echo "error: invalid reboot argument: $1" >&2
                    exit 2
                    ;;
            esac
        done
        case "$REBOOT_MODE" in
            cold)
                if [[ -n "$BOOT_TIMEOUT" || -n "$BOOT_LOG" ]]; then
                    echo "error: cold reboot does not accept --boot-timeout/--boot-log" >&2
                    exit 2
                fi
                if ! run_with_config "$SAFE_POWEROFF_SCRIPT"; then
                    if [[ "${ALLOW_BOFF_POWER_CYCLE:-0}" == "1" ]]; then
                        echo "[power] safe poweroff failed; authorized hard power-off via boff" >&2
                        run_with_config "$HARD_POWER_OFF_SCRIPT"
                    else
                        echo "error: safe poweroff failed and hard power cycle is not authorized" >&2
                        exit 1
                    fi
                fi
                if [[ "${DUT_CONTROL_FORCE_HARD_POWER_CYCLE:-0}" == "1" ]]; then
                    if [[ "${ALLOW_BOFF_POWER_CYCLE:-0}" != "1" ]]; then
                        echo "error: forced hard power cycle requires ALLOW_BOFF_POWER_CYCLE=1" >&2
                        exit 1
                    fi
                    echo "[power] forced hard power cycle: hard power-off via boff before power-on" >&2
                    if ! run_with_config "$HARD_POWER_OFF_SCRIPT"; then
                        echo "error: forced hard power-off failed" >&2
                        exit 1
                    fi
                fi
                if ! run_power_on_with_interactions; then
                    if [[ "${ALLOW_BOFF_POWER_CYCLE:-0}" != "1" ]]; then
                        echo "error: power-on/pre-ready failed and hard power cycle is not authorized" >&2
                        exit 1
                    fi
                    echo "[power] power-on/pre-ready failed; authorized hard power-off via boff and retry" >&2
                    run_with_config "$HARD_POWER_OFF_SCRIPT"
                    if ! run_power_on_with_interactions; then
                        echo "error: power-on/pre-ready failed again after authorized hard power cycle" >&2
                        exit 1
                    fi
                    if [[ "${DUT_CONTROL_REPORT_RECOVERED_BOOT_FAILURE:-0}" == "1" ]]; then
                        echo "[power] first boot attempt failed before retry; reporting recovered boot failure" >&2
                        exit "${DUT_CONTROL_RECOVERED_BOOT_FAILURE_EXIT_CODE:-75}"
                    fi
                fi
                ;;
            warm)
                [[ -z "${PRE_READY_INTERACTIONS:-}" ]] || unsupported "warm reboot pre-ready interactions"
                [[ -n "$WARM_REBOOT_SCRIPT" ]] || unsupported "reboot --mode warm"
                WARM_ARGS=(--config "$CONFIG_FILE")
                [[ -n "$BOOT_TIMEOUT" ]] && WARM_ARGS+=(--boot-timeout "$BOOT_TIMEOUT")
                [[ -n "$BOOT_LOG" ]] && WARM_ARGS+=(--boot-log "$BOOT_LOG")
                run_with_config "$WARM_REBOOT_SCRIPT" "${WARM_ARGS[@]}"
                ;;
            *) echo "error: invalid reboot mode: $REBOOT_MODE" >&2; exit 2 ;;
        esac
        ;;
    *) echo "error: invalid DUT control action: $ACTION" >&2; exit 2 ;;
esac
