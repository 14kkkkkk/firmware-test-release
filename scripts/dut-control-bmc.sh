#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

unsupported() {
    echo "error: unsupported capability for bmc adapter: $1" >&2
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

# shellcheck source=scripts/bmc-common.sh
source "$SCRIPT_DIR/bmc-common.sh"

PREPARE_SCRIPT="${DUT_CONTROL_PREPARE_SCRIPT:-${FIRMWARE_FLASH_AND_WAIT_SCRIPT:-$SCRIPT_DIR/bmc-flash-and-wait.sh}}"
POWER_ON_SCRIPT="${DUT_CONTROL_POWER_ON_SCRIPT:-}"
SAFE_POWEROFF_SCRIPT="${DUT_CONTROL_SAFE_POWEROFF_SCRIPT:-${FIRMWARE_SAFE_POWEROFF_SCRIPT:-$SCRIPT_DIR/bmc-safe-poweroff-dut.sh}}"
WARM_REBOOT_SCRIPT="${DUT_CONTROL_WARM_REBOOT_SCRIPT:-}"

run_with_config() {
    BOARD_FARM_PLACE_FILE="$CONFIG_FILE" RUNTIME_CONFIG_FILE="$CONFIG_FILE" bash "$@"
}

require_option() {
    [[ -n "${2:-}" ]] || { echo "error: $1 requires a non-empty value" >&2; exit 2; }
}

load_runtime_value() {
    local env_value="$1"
    shift
    if [[ -n "$env_value" ]]; then
        printf '%s\n' "$env_value"
        return
    fi
    bmc_load_first_config_value "$CONFIG_FILE" "$@"
}

load_bmc_session() {
    BMC_HOST_VALUE="$(load_runtime_value "${BMC_HOST:-}" BMC_HOST)"
    BMC_SSH_PORT_VALUE="$(load_runtime_value "${BMC_SSH_PORT:-}" BMC_SSH_PORT)"
    SOL_PORT_VALUE="$(load_runtime_value "${BMC_SERIAL_OVER_SSH_PORT:-}" BMC_SERIAL_OVER_SSH_PORT)"
    BMC_USER_VALUE="$(load_runtime_value "${BMC_USERNAME:-}" BMC_USERNAME)"
    BMC_PASS_VALUE="$(load_runtime_value "${BMC_PASSWD:-}" BMC_PASSWD)"
    DUT_HOST_VALUE="$(load_runtime_value "${DUT_HOST:-}" DUT_HOST TEST_BOARD_IP SERVER_IP)"
    DUT_SSH_PORT_VALUE="$(load_runtime_value "${DUT_SSH_PORT:-}" DUT_SSH_PORT TEST_BOARD_SSH_PORT SERVER_SSH_PORT)"
    DUT_USER_VALUE="$(load_runtime_value "${DUT_USERNAME:-}" DUT_USERNAME TEST_BOARD_USERNAME SERVER_USERNAME)"
    DUT_PASS_VALUE="$(load_runtime_value "${DUT_PASSWD:-}" DUT_PASSWD TEST_BOARD_PASSWD SERVER_PASSWD)"
}

run_lifecycle_script() {
    load_bmc_session
    BMC_HOST="$BMC_HOST_VALUE" BMC_SSH_PORT="$BMC_SSH_PORT_VALUE" \
    BMC_SERIAL_OVER_SSH_PORT="$SOL_PORT_VALUE" \
    BMC_USERNAME="$BMC_USER_VALUE" BMC_PASSWD="$BMC_PASS_VALUE" \
    DUT_HOST="$DUT_HOST_VALUE" DUT_SSH_PORT="$DUT_SSH_PORT_VALUE" \
    DUT_USERNAME="$DUT_USER_VALUE" DUT_PASSWD="$DUT_PASS_VALUE" \
        run_with_config "$@"
}

require_bmc_session() {
    local capability="$1"
    if [[ -z "$BMC_HOST_VALUE" || -z "$SOL_PORT_VALUE" || -z "$BMC_USER_VALUE" || -z "$BMC_PASS_VALUE" || -z "$DUT_USER_VALUE" || -z "$DUT_PASS_VALUE" ]]; then
        unsupported "$capability (missing resolved BMC/SOL or DUT credentials)"
    fi
}

require_sol_session() {
    local capability="$1"
    if [[ -z "$BMC_HOST_VALUE" || -z "$SOL_PORT_VALUE" || -z "$BMC_USER_VALUE" ]]; then
        unsupported "$capability (missing resolved BMC/SOL endpoint)"
    fi
}

run_sol_command() {
    local command_text="$1" max_wait="$2" done_marker="$3"
    local login_prompt success_keyword helper
    login_prompt="$(bmc_load_config_value "$CONFIG_FILE" "LOGIN_PROMPT" "")"
    success_keyword="$(bmc_load_config_value "$CONFIG_FILE" "LOGIN_SUCCESS_KEYWORD" "")"
    helper="${DUT_CONTROL_EXEC_SCRIPT:-}"
    if [[ -n "$helper" ]]; then
        BMC_PASSWD="$BMC_PASS_VALUE" DUT_PASSWD="$DUT_PASS_VALUE" run_with_config "$helper" \
            "$SOL_PORT_VALUE" "$BMC_HOST_VALUE" "$BMC_USER_VALUE" "$DUT_USER_VALUE" \
            "$command_text" "$max_wait" "$done_marker" "$login_prompt" "$success_keyword"
    else
        bmc_sol_run "$SOL_PORT_VALUE" "$BMC_HOST_VALUE" "$BMC_USER_VALUE" "$BMC_PASS_VALUE" \
            "$DUT_USER_VALUE" "$DUT_PASS_VALUE" "$command_text" \
            "$max_wait" "$done_marker" "$login_prompt" "$success_keyword"
    fi
}

run_management_command() {
    local command_text="$1" helper="${DUT_CONTROL_BMC_MANAGEMENT_SCRIPT:-}"
    if [[ -z "$BMC_HOST_VALUE" || -z "$BMC_SSH_PORT_VALUE" || -z "$BMC_USER_VALUE" || -z "$BMC_PASS_VALUE" ]]; then
        unsupported "BMC management (missing resolved endpoint or credentials)"
    fi
    if [[ -n "$helper" ]]; then
        BMC_PASSWD="$BMC_PASS_VALUE" run_with_config "$helper" \
            "$BMC_HOST_VALUE" "$BMC_SSH_PORT_VALUE" "$BMC_USER_VALUE" "$command_text"
    else
        run_bmc_ssh "$BMC_HOST_VALUE" "$BMC_SSH_PORT_VALUE" \
            "$BMC_USER_VALUE" "$BMC_PASS_VALUE" "$command_text"
    fi
}

shell_quote_arg() {
    printf "'%s'" "${1//\'/\'\\\'\'}"
}

case "$ACTION" in
    capabilities)
        [[ $# -eq 0 ]] || { echo "error: capabilities accepts no extra arguments" >&2; exit 2; }
        cat <<'JSON'
{"schema_version":1,"transport_type":"bmc","capabilities":["firmware.flash","firmware.prepare","power.on_ready","power.safe_off","power.reboot.cold","os.exec","dut.exec","file.push","file.pull","serial.interact"]}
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
        if [[ "$POWEROFF_COMPLETE" -ne 1 ]]; then
            run_lifecycle_script "$SAFE_POWEROFF_SCRIPT"
        fi
        DUT_CONTROL_PRE_FLASH_POWEROFF_DONE="$POWEROFF_COMPLETE" \
        DUT_CONTROL_PRE_READY_INTERACTIONS_FILE="$PRE_READY_INTERACTIONS" \
            run_lifecycle_script "$PREPARE_SCRIPT" "$FIRMWARE_PATH"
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
        if [[ -n "$POWER_ON_SCRIPT" ]]; then
            DUT_CONTROL_PRE_READY_INTERACTIONS_FILE="$PRE_READY_INTERACTIONS" \
                run_lifecycle_script "$POWER_ON_SCRIPT" --config "$CONFIG_FILE"
        else
            load_bmc_session
            require_bmc_session "power-on readiness"
            if [[ -n "$PRE_READY_INTERACTIONS" ]]; then
                # 登录前串口交互存在时，先建立 SOL 会话再触发上电，避免错过启动早期提示符。
                power_on_ssh="$(build_bmc_power_on_ssh_command \
                    "$BMC_HOST_VALUE" "$BMC_SSH_PORT_VALUE" "$BMC_USER_VALUE" "$BMC_PASS_VALUE" \
                    "$(bmc_load_config_value "$CONFIG_FILE" "BMC_POWER_ON_COMMAND_REF" "obmcutil chassison")")"
                SSH_CONFIG_FILE="$CONFIG_FILE" bmc_sol_interact \
                    "$SOL_PORT_VALUE" "$BMC_HOST_VALUE" "$BMC_USER_VALUE" "$BMC_PASS_VALUE" \
                    "$PRE_READY_INTERACTIONS" "${DUT_SERIAL_INTERACTION_TIMEOUT:-60}" \
                    "" "$power_on_ssh"
            else
                run_management_command "$(bmc_load_config_value "$CONFIG_FILE" "BMC_POWER_ON_COMMAND_REF" "obmcutil chassison")"
            fi
            POWER_ON_MARKER="DUT_CONTROL_READY_$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \\n')"
            [[ "$POWER_ON_MARKER" != "DUT_CONTROL_READY_" ]] || { echo "error: unable to create readiness marker" >&2; exit 1; }
            run_sol_command "true" "${DUT_POWER_ON_MAX_WAIT:-600}" "$POWER_ON_MARKER"
        fi
        ;;
    safe-poweroff)
        [[ $# -eq 0 ]] || { echo "error: safe-poweroff accepts no extra arguments" >&2; exit 2; }
        run_lifecycle_script "$SAFE_POWEROFF_SCRIPT"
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
        if [[ "$EXEC_PRIVILEGED" == "1" ]]; then
            QUOTED_COMMAND="$(shell_quote_arg "$EXEC_COMMAND")"
            EXEC_COMMAND="if [ \"\$(id -u)\" -eq 0 ]; then sh -c $QUOTED_COMMAND; else sudo -n -- sh -c $QUOTED_COMMAND; fi"
        fi
        load_bmc_session
        require_bmc_session "exec"
        EXEC_MAX_WAIT="${DUT_EXEC_MAX_WAIT:-$(bmc_load_config_value "$CONFIG_FILE" "DUT_EXEC_MAX_WAIT" "3600")}"
        DONE_MARKER="DUT_CONTROL_DONE_$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \\n')"
        [[ "$DONE_MARKER" != "DUT_CONTROL_DONE_" ]] || { echo "error: unable to create unique exec marker" >&2; exit 1; }
        run_sol_command "$EXEC_COMMAND" "$EXEC_MAX_WAIT" "$DONE_MARKER"
        ;;
    push|pull)
        [[ "${1:-}" == "--source" && "${3:-}" == "--target" && $# -eq 4 ]] || {
            echo "error: $ACTION requires --source <path> --target <path>" >&2
            exit 2
        }
        require_option "$ACTION --source" "$2"
        require_option "$ACTION --target" "$4"
        if [[ "$ACTION" == "push" && ! -e "$2" ]]; then
            echo "error: source does not exist: $2" >&2
            exit 2
        fi
        DUT_HOST_VALUE="$(load_runtime_value "${DUT_HOST:-}" DUT_HOST TEST_BOARD_IP SERVER_IP)"
        DUT_SSH_PORT_VALUE="$(load_runtime_value "${DUT_SSH_PORT:-}" DUT_SSH_PORT TEST_BOARD_SSH_PORT SERVER_SSH_PORT)"
        DUT_USER_VALUE="$(load_runtime_value "${DUT_USERNAME:-}" DUT_USERNAME TEST_BOARD_USERNAME SERVER_USERNAME)"
        DUT_PASS_VALUE="$(load_runtime_value "${DUT_PASSWD:-}" DUT_PASSWD TEST_BOARD_PASSWD SERVER_PASSWD)"
        if [[ -z "$DUT_HOST_VALUE" || -z "$DUT_SSH_PORT_VALUE" || -z "$DUT_USER_VALUE" || -z "$DUT_PASS_VALUE" ]]; then
            unsupported "$ACTION (missing resolved DUT network endpoint or credentials)"
        fi
        TRANSFER_HELPER=""
        [[ "$ACTION" == "push" ]] && TRANSFER_HELPER="${DUT_CONTROL_PUSH_SCRIPT:-}"
        [[ "$ACTION" == "pull" ]] && TRANSFER_HELPER="${DUT_CONTROL_PULL_SCRIPT:-}"
        if [[ -n "$TRANSFER_HELPER" ]]; then
            DUT_PASSWD="$DUT_PASS_VALUE" run_with_config "$TRANSFER_HELPER" \
                "$DUT_HOST_VALUE" "$DUT_SSH_PORT_VALUE" "$DUT_USER_VALUE" "$2" "$4"
        elif [[ "$ACTION" == "push" ]]; then
            RECURSIVE=0
            [[ -d "$2" ]] && RECURSIVE=1
            SSH_CONFIG_FILE="$CONFIG_FILE" run_scp_with_password \
                "$2" "$DUT_HOST_VALUE" "$DUT_SSH_PORT_VALUE" "$DUT_USER_VALUE" "$DUT_PASS_VALUE" "$4" "$RECURSIVE"
        else
            SSH_CONFIG_FILE="$CONFIG_FILE" run_scp_from_remote_with_password \
                "$DUT_HOST_VALUE" "$DUT_SSH_PORT_VALUE" "$DUT_USER_VALUE" "$DUT_PASS_VALUE" "$2" "$4" 1
        fi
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
        load_bmc_session
        require_sol_session "serial.interact"
        SSH_CONFIG_FILE="$CONFIG_FILE" bmc_sol_interact \
            "$SOL_PORT_VALUE" "$BMC_HOST_VALUE" "$BMC_USER_VALUE" "$BMC_PASS_VALUE" \
            "$STEPS_FILE" "$DEFAULT_TIMEOUT" "$TRANSCRIPT"
        ;;
    reboot)
        if [[ "${1:-}" != "--mode" || -z "${2:-}" ]]; then
            echo "error: reboot requires --mode <warm|cold> [--pre-ready-interactions <path>]" >&2
            exit 2
        fi
        REBOOT_MODE="$2"
        shift 2
        PRE_READY_INTERACTIONS=""
        if [[ $# -gt 0 ]]; then
            [[ "${1:-}" == "--pre-ready-interactions" && -f "${2:-}" && $# -eq 2 ]] || {
                echo "error: invalid reboot pre-ready interaction arguments" >&2
                exit 2
            }
            PRE_READY_INTERACTIONS="$2"
        fi
        case "$REBOOT_MODE" in
            cold)
                load_bmc_session
                if [[ -z "$POWER_ON_SCRIPT" ]]; then
                    require_bmc_session "reboot --mode cold"
                fi
                run_lifecycle_script "$SAFE_POWEROFF_SCRIPT"
                if [[ -n "$POWER_ON_SCRIPT" ]]; then
                    DUT_CONTROL_PRE_READY_INTERACTIONS_FILE="$PRE_READY_INTERACTIONS" \
                        run_lifecycle_script "$POWER_ON_SCRIPT" --config "$CONFIG_FILE"
                else
                    if [[ -n "$PRE_READY_INTERACTIONS" ]]; then
                        # 登录前串口交互存在时，先建立 SOL 会话再触发上电，避免错过启动早期提示符。
                        power_on_ssh="$(build_bmc_power_on_ssh_command \
                            "$BMC_HOST_VALUE" "$BMC_SSH_PORT_VALUE" "$BMC_USER_VALUE" "$BMC_PASS_VALUE" \
                            "$(bmc_load_config_value "$CONFIG_FILE" "BMC_POWER_ON_COMMAND_REF" "obmcutil chassison")")"
                        SSH_CONFIG_FILE="$CONFIG_FILE" bmc_sol_interact \
                            "$SOL_PORT_VALUE" "$BMC_HOST_VALUE" "$BMC_USER_VALUE" "$BMC_PASS_VALUE" \
                            "$PRE_READY_INTERACTIONS" "${DUT_SERIAL_INTERACTION_TIMEOUT:-60}" \
                            "" "$power_on_ssh"
                    else
                        run_management_command "$(bmc_load_config_value "$CONFIG_FILE" "BMC_POWER_ON_COMMAND_REF" "obmcutil chassison")"
                    fi
                    REBOOT_MARKER="DUT_CONTROL_READY_$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \\n')"
                    run_sol_command "true" "${DUT_POWER_ON_MAX_WAIT:-600}" "$REBOOT_MARKER"
                fi
                ;;
            warm)
                [[ -z "$PRE_READY_INTERACTIONS" ]] || unsupported "warm reboot pre-ready interactions"
                [[ -n "$WARM_REBOOT_SCRIPT" ]] || unsupported "reboot --mode warm"
                run_lifecycle_script "$WARM_REBOOT_SCRIPT" --config "$CONFIG_FILE"
                ;;
            *) echo "error: invalid reboot mode: $REBOOT_MODE" >&2; exit 2 ;;
        esac
        ;;
    *) echo "error: invalid DUT control action: $ACTION" >&2; exit 2 ;;
esac
