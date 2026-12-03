#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

print_help() {
    cat <<'HELP'
Usage:
  firmware-test-task.sh [--firmware <firmware.bin>] [--config <place.json>] [progress options] -- <test-command> [args...]
  firmware-test-task.sh [--firmware <firmware.bin>] [--config <place.json>] \
    --procedure <procedure.json> [--param NAME=VALUE ...]

Run one confirmed firmware hardware test through the common no-harness
lifecycle:

  with firmware: pre-flash safe poweroff -> flash -> power-on/login -> test -> safe poweroff -> release
  without firmware: power-on/login -> test -> safe poweroff -> release

The command after "--" is the test-procedure phase only. New test skills should
put their test-specific logic there instead of reimplementing firmware flashing,
power-on/login readiness, safe shutdown, or Board Farm release.

New procedure packages should use --procedure. The runner validates the package,
checks adapter capabilities, injects declared pre-ready serial interactions, and
executes only the package's test-specific steps.

Pre-login transport interaction (general capability):
  --pre-ready-interactions <file.json>  JSON array of serial interactions to inject
                                        on the first power-on/login readiness, before
                                        the DUT login page. Applies to the flash
                                        prepare (first boot) and the power-on path.
                                        Cannot be combined with --procedure (its
                                        boot_interactions already owns this).

Target config:
  --config <place.json>        Run-scoped Board Farm place/runtime config.
  BOARD_FARM_PLACE_FILE=<path> Also accepted when --config is omitted.
  RUNTIME_CONFIG_FILE=<path>   Also accepted when --config is omitted.

Environment overrides for tests:
  FIRMWARE_DUT_CONTROL_SCRIPT
  FIRMWARE_FLASH_AND_WAIT_SCRIPT
  FIRMWARE_PRE_FLASH_SAFE_POWEROFF_SCRIPT
  FIRMWARE_SAFE_POWEROFF_SCRIPT
  FIRMWARE_BOARD_FARM_MCP_CLIENT

Recovery:
  --allow-boff-power-cycle  After a serial safe-poweroff failure, run the
                            authorized Raspberry Pi boff hard power-off before
                            power-on. Requires explicit user authorization.

Serial readiness:
  --serial-max-wait SEC    Max seconds without serial output before failing
                           login/serial readiness (idle timeout), and the
                           serial poweroff probe wait.

Progress:
  --progress-file <path>   JSONL event stream (default: <workdir>/progress.jsonl)
  --status-file <path>     Latest status snapshot (default: <workdir>/status.json)
  --test-log-file <path>   Test stdout/stderr log (default: <workdir>/test.log)

Procedure package:
  --procedure <path>       Version 2 lifecycle-lightweight procedure package.
  --param NAME=VALUE       Procedure parameter; may be repeated.

The same paths are exported to the test command as
FIRMWARE_TEST_PROGRESS_FILE, FIRMWARE_TEST_STATUS_FILE,
FIRMWARE_TEST_LOG_FILE, FIRMWARE_TEST_WORKDIR, and
FIRMWARE_TEST_PROGRESS_LIB.

Examples:
  bash scripts/firmware-test-task.sh \
    --firmware firmware/d3000.bin \
    --config ret/place.json \
    -- bash scripts/ddr-stream-test.sh ddr_testfile/node-topology.json rounds_spec.json ret/place.json
HELP
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"
# shellcheck source=scripts/lib/task-progress.sh
source "$SCRIPT_DIR/lib/task-progress.sh"
umask 077

FIRMWARE=""
FIRMWARE_REQUESTED=0
CONFIG_FILE_INPUT=""
PROGRESS_FILE_INPUT=""
STATUS_FILE_INPUT=""
TEST_LOG_FILE_INPUT=""
PRE_READY_INTERACTIONS=""
ALLOW_BOFF_POWER_CYCLE=0
SERIAL_MAX_WAIT_OVERRIDE=""
PROCEDURE_PACKAGE=""
PROCEDURE_PARAMETERS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --firmware)
            FIRMWARE="${2:-}"
            FIRMWARE_REQUESTED=1
            shift 2
            ;;
        --config)
            CONFIG_FILE_INPUT="${2:-}"
            shift 2
            ;;
        --progress-file)
            PROGRESS_FILE_INPUT="${2:-}"
            shift 2
            ;;
        --status-file)
            STATUS_FILE_INPUT="${2:-}"
            shift 2
            ;;
        --test-log-file)
            TEST_LOG_FILE_INPUT="${2:-}"
            shift 2
            ;;
        --pre-ready-interactions)
            PRE_READY_INTERACTIONS="${2:-}"
            shift 2
            ;;
        --allow-boff-power-cycle)
            ALLOW_BOFF_POWER_CYCLE=1
            shift
            ;;
        --serial-max-wait)
            SERIAL_MAX_WAIT_OVERRIDE="${2:-}"
            shift 2
            ;;
        --procedure)
            PROCEDURE_PACKAGE="${2:-}"
            shift 2
            ;;
        --param)
            [[ -n "${2:-}" && "$2" == *=* ]] || {
                echo "错误: --param 要求 NAME=VALUE" >&2
                exit 2
            }
            PROCEDURE_PARAMETERS+=("$2")
            shift 2
            ;;
        --)
            shift
            break
            ;;
        *)
            echo "错误: 未知参数或缺少 -- 分隔符: $1" >&2
            print_help >&2
            exit 2
            ;;
    esac
done

if [[ "$FIRMWARE_REQUESTED" -eq 1 && ( -z "$FIRMWARE" || ! -f "$FIRMWARE" ) ]]; then
    echo "错误: --firmware 必须指向存在的固件文件" >&2
    exit 1
fi
if [[ -n "$SERIAL_MAX_WAIT_OVERRIDE" ]]; then
    if ! [[ "$SERIAL_MAX_WAIT_OVERRIDE" =~ ^[0-9]+$ ]] || [[ "$SERIAL_MAX_WAIT_OVERRIDE" -lt 1 ]]; then
        echo "错误: --serial-max-wait 必须是 >= 1 的整数秒" >&2
        exit 2
    fi
    export DUT_CONTROL_SERIAL_MAX_WAIT="$SERIAL_MAX_WAIT_OVERRIDE"
fi
if [[ -n "$PRE_READY_INTERACTIONS" && ( -z "$PRE_READY_INTERACTIONS" || ! -f "$PRE_READY_INTERACTIONS" ) ]]; then
    echo "错误: --pre-ready-interactions 必须指向存在的交互文件" >&2
    exit 1
fi
if [[ -n "$PRE_READY_INTERACTIONS" && -n "$PROCEDURE_PACKAGE" ]]; then
    echo "错误: --pre-ready-interactions 与 --procedure 不能同时使用" >&2
    exit 2
fi
if [[ -n "$PROCEDURE_PACKAGE" && $# -gt 0 ]]; then
    echo "错误: --procedure 与 -- 后面的自定义测试命令不能同时使用" >&2
    exit 2
fi
if [[ -z "$PROCEDURE_PACKAGE" && $# -eq 0 ]]; then
    echo "错误: 缺少 --procedure 或 -- 后面的测试命令" >&2
    exit 2
fi
if [[ -z "$PROCEDURE_PACKAGE" && ${#PROCEDURE_PARAMETERS[@]} -gt 0 ]]; then
    echo "错误: --param 只能与 --procedure 一起使用" >&2
    exit 2
fi
if [[ -n "$PROCEDURE_PACKAGE" && ! -f "$PROCEDURE_PACKAGE" ]]; then
    echo "错误: procedure package 不存在: $PROCEDURE_PACKAGE" >&2
    exit 1
fi

resolve_lifecycle_config() {
    local candidate="$1"
    if [[ -n "$candidate" ]]; then
        printf '%s\n' "$candidate"
        return 0
    fi
    if [[ -n "${BOARD_FARM_PLACE_FILE:-}" ]]; then
        printf '%s\n' "$BOARD_FARM_PLACE_FILE"
        return 0
    fi
    if [[ -n "${RUNTIME_CONFIG_FILE:-}" ]]; then
        printf '%s\n' "$RUNTIME_CONFIG_FILE"
        return 0
    fi
}

write_release_request() {
    local lifecycle_config="$1"
    local release_request="$2"
    "$PYTHON_BIN" - "$lifecycle_config" "$release_request" <<'PY'
import json
import sys
from pathlib import Path

source = Path(sys.argv[1])
target = Path(sys.argv[2])
with source.open("r", encoding="utf-8") as handle:
    payload = json.load(handle)
if not isinstance(payload, dict):
    raise SystemExit("release source must be a JSON object")

token = ""
for key in (
    "reservation_token",
    "token",
    "_reservation_token",
    "BOARD_FARM_RESERVATION_TOKEN",
    "board_farm_reservation_token",
):
    value = str(payload.get(key, "")).strip()
    if value:
        token = value
        break
if not token:
    raise SystemExit(3)

request = {"reservation_token": token}
for key in ("requester_id", "board_farm_tags", "selector_unique"):
    if key in payload:
        request[key] = payload[key]

target.parent.mkdir(parents=True, exist_ok=True)
with target.open("w", encoding="utf-8") as handle:
    json.dump(request, handle, ensure_ascii=False, indent=2)
    handle.write("\n")
PY
}

stream_test_output_with_progress() {
    local stream_name="$1"
    local line round_name marker rendered
    while IFS= read -r line; do
        # Generic, language-agnostic progress marker emitted by any procedure.
        case "$line" in
            *"[FWPROGRESS] "*)
                marker="${line#*\[FWPROGRESS\] }"
                rendered="$(emit_progress_from_json "$marker")"
                if [[ -n "$rendered" ]]; then
                    printf '%s\n' "$rendered"
                    printf '%s\n' "$rendered" >> "$TEST_LOG_FILE"
                fi
                continue
                ;;
        esac
        printf '%s\n' "$line"
        printf '%s\n' "$line" >> "$TEST_LOG_FILE"
        case "$line" in
            *"round start: "*)
                round_name="${line##*round start: }"
                emit_progress_event_kv test_progress running "test round started" \
                    "round=$round_name" \
                    "stream=$stream_name"
                ;;
            *"round done: "*)
                round_name="${line##*round done: }"
                emit_progress_event_kv test_progress success "test round completed" \
                    "round=$round_name" \
                    "stream=$stream_name"
                ;;
            *"DDR stream run complete"*)
                emit_progress_event_kv test_progress success "DDR stream run completed" \
                    "round=ddr-stream" \
                    "stream=$stream_name"
                ;;
        esac
    done
}

RUN_TS="${RUN_TS:-$(date -u +"%Y%m%d-%H%M%S")-$$-$(head -c 3 /dev/urandom | od -An -tx1 | tr -d ' \n')}"
WORKDIR_LOCAL="${WORKDIR_LOCAL:-$PROJECT_ROOT/tmp/firmware-test-task/$RUN_TS}"
mkdir -p "$WORKDIR_LOCAL"
cp -- "$PROJECT_ROOT/skill-version.json" "$WORKDIR_LOCAL/skill-version.json" || exit 1
if [[ -f "$PROJECT_ROOT/run-context.json" ]]; then cp -- "$PROJECT_ROOT/run-context.json" "$WORKDIR_LOCAL/run-context.json" || exit 1; fi
PROGRESS_FILE="${PROGRESS_FILE_INPUT:-$WORKDIR_LOCAL/progress.jsonl}"
STATUS_FILE="${STATUS_FILE_INPUT:-$WORKDIR_LOCAL/status.json}"
TEST_LOG_FILE="${TEST_LOG_FILE_INPUT:-$WORKDIR_LOCAL/test.log}"
mkdir -p "$(dirname "$PROGRESS_FILE")" "$(dirname "$STATUS_FILE")" "$(dirname "$TEST_LOG_FILE")"
: > "$PROGRESS_FILE"
: > "$TEST_LOG_FILE"
export ALLOW_BOFF_POWER_CYCLE
export FIRMWARE_TEST_RUN_ID="$RUN_TS"
export FIRMWARE_TEST_WORKDIR="$WORKDIR_LOCAL"
export FIRMWARE_TEST_PROGRESS_FILE="$PROGRESS_FILE"
export FIRMWARE_TEST_STATUS_FILE="$STATUS_FILE"
export FIRMWARE_TEST_LOG_FILE="$TEST_LOG_FILE"
export FIRMWARE_TEST_PROGRESS_LIB="$SCRIPT_DIR/lib/task-progress.sh"
if [[ "$FIRMWARE_REQUESTED" -eq 1 ]]; then
    FIRMWARE_TEST_FIRMWARE="$(realpath "$FIRMWARE")"
    export FIRMWARE_TEST_FIRMWARE
fi

LIFECYCLE_CONFIG="$(resolve_lifecycle_config "$CONFIG_FILE_INPUT")"
if [[ -z "$LIFECYCLE_CONFIG" || ! -f "$LIFECYCLE_CONFIG" ]]; then
    echo "错误: 硬件测试必须提供 run-scoped place/runtime config (--config 或 BOARD_FARM_PLACE_FILE)" >&2
    exit 1
fi

DUT_CONTROL_SCRIPT="${FIRMWARE_DUT_CONTROL_SCRIPT:-$SCRIPT_DIR/dut-control.sh}"
export FIRMWARE_DUT_CONTROL_SCRIPT="$DUT_CONTROL_SCRIPT"
RELEASE_CLIENT="${FIRMWARE_BOARD_FARM_MCP_CLIENT:-$SCRIPT_DIR/board-farm-mcp.py}"
RELEASE_REQUEST="$WORKDIR_LOCAL/release-request.json"
HEARTBEAT_INTERVAL="${FIRMWARE_BOARD_FARM_HEARTBEAT_INTERVAL_SECONDS:-30}"
PROCEDURE_RUNNER="${FIRMWARE_PROCEDURE_RUNNER:-$SCRIPT_DIR/procedure-runner.py}"
CLEANUP_RUNNING=0
CLEANUP_DONE=0
LIFECYCLE_ATTEMPTED=0
TEST_PID=""
HEARTBEAT_PID=""
HEARTBEAT_FAILURE_FILE="$WORKDIR_LOCAL/reservation-heartbeat-failed"

stop_heartbeat() {
    if [[ -n "$HEARTBEAT_PID" ]]; then
        kill "$HEARTBEAT_PID" 2>/dev/null || true
        wait "$HEARTBEAT_PID" 2>/dev/null || true
        HEARTBEAT_PID=""
    fi
}

start_heartbeat() {
    local runner_pid="$BASHPID"
    [[ "$HEARTBEAT_INTERVAL" =~ ^[1-9][0-9]*$ ]] || {
        echo "错误: FIRMWARE_BOARD_FARM_HEARTBEAT_INTERVAL_SECONDS 必须为正整数" >&2
        return 2
    }
    "$RELEASE_CLIENT" heartbeat --place-file "$LIFECYCLE_CONFIG" >/dev/null || return $?
    "$PYTHON_BIN" - "$LIFECYCLE_CONFIG" <<'PY' >/dev/null
import json, sys
from pathlib import Path
p=json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
if not isinstance(p, dict): raise SystemExit(2)
if not any(str(p.get(k, "")).strip() for k in ("reservation_token", "token", "_reservation_token", "BOARD_FARM_RESERVATION_TOKEN", "board_farm_reservation_token")):
    raise SystemExit(3)
PY
    rm -f "$HEARTBEAT_FAILURE_FILE"
    (
        sleep_pid=""
        trap '[[ -n "$sleep_pid" ]] && kill "$sleep_pid" 2>/dev/null || true; exit 0' TERM INT
        while true; do
            sleep "$HEARTBEAT_INTERVAL" &
            sleep_pid=$!
            wait "$sleep_pid" || exit 0
            sleep_pid=""
            if ! "$RELEASE_CLIENT" heartbeat --place-file "$LIFECYCLE_CONFIG" >/dev/null 2>&1; then
                : > "$HEARTBEAT_FAILURE_FILE"
                kill -TERM "$runner_pid" 2>/dev/null || true
                exit 1
            fi
        done
    ) &
    HEARTBEAT_PID=$!
}

# Run a DUT control action while timestamping all serial/lifecycle output with
# the common `[YYYY/MM/DD HH:MM:SS]:` prefix, preserving the adapter exit code.
run_dut_control_timestamped() {
    local rc
    set +e
    bash "$DUT_CONTROL_SCRIPT" "$@" 2>&1 | "$PYTHON_BIN" "$SCRIPT_DIR/serial-timestamp.py"
    rc=${PIPESTATUS[0]}
    set -e
    return "$rc"
}

emergency_cleanup() {
    local exit_code="${1:-1}" poweroff_rc release_rc write_rc
    if [[ "$CLEANUP_RUNNING" -eq 1 || "$CLEANUP_DONE" -eq 1 ]]; then
        return 0
    fi
    CLEANUP_RUNNING=1
    if [[ -n "$TEST_PID" ]] && kill -0 "$TEST_PID" 2>/dev/null; then
        kill -TERM -- "-$TEST_PID" 2>/dev/null || kill -TERM "$TEST_PID" 2>/dev/null || true
        wait "$TEST_PID" 2>/dev/null || true
    fi
    stop_heartbeat
    if [[ "$LIFECYCLE_ATTEMPTED" -eq 1 ]]; then
        if DUT_CONTROL_SAFE_POWEROFF_SCRIPT="${FIRMWARE_SAFE_POWEROFF_SCRIPT:-}" \
            run_dut_control_timestamped --config "$LIFECYCLE_CONFIG" safe-poweroff; then
            :
        else
            poweroff_rc=$?
            emit_progress_event_kv poweroff failed "emergency safe poweroff failed" \
                "exit_code=$poweroff_rc" || true
        fi
    fi
    if write_release_request "$LIFECYCLE_CONFIG" "$RELEASE_REQUEST"; then
        if "$RELEASE_CLIENT" release "$RELEASE_REQUEST"; then
            :
        else
            release_rc=$?
            emit_progress_event_kv release failed "emergency Board Farm release failed" \
                "exit_code=$release_rc" || true
        fi
    else
        write_rc=$?
        emit_progress_event_kv release failed "emergency release request generation failed" \
            "exit_code=$write_rc" || true
    fi
    emit_progress_event_kv task failed "firmware test task interrupted" "exit_code=$exit_code" || true
    CLEANUP_DONE=1
    CLEANUP_RUNNING=0
}

on_exit() {
    local rc=$?
    trap - EXIT
    emergency_cleanup "$rc"
    return "$rc"
}

trap on_exit EXIT
trap 'trap - EXIT; emergency_cleanup 130; exit 130' INT TERM

PROCEDURE_BOOT_INTERACTIONS=""
TEST_COMMAND=("$@")
CAPABILITY_EXIT=0

if [[ -n "$PROCEDURE_PACKAGE" ]]; then
    PROCEDURE_PACKAGE="$(realpath "$PROCEDURE_PACKAGE")"
    if ! "$PYTHON_BIN" "$PROCEDURE_RUNNER" validate --package "$PROCEDURE_PACKAGE"; then
        echo "错误: procedure package 校验失败: $PROCEDURE_PACKAGE" >&2
        exit 2
    fi
    PROCEDURE_BOOT_INTERACTIONS="$WORKDIR_LOCAL/pre-ready-interactions.json"
    BOOT_INTERACTION_ARGS=(--package "$PROCEDURE_PACKAGE" --output "$PROCEDURE_BOOT_INTERACTIONS")
    for parameter in "${PROCEDURE_PARAMETERS[@]}"; do
        BOOT_INTERACTION_ARGS+=(--param "$parameter")
    done
    "$PYTHON_BIN" "$PROCEDURE_RUNNER" write-boot-interactions \
        "${BOOT_INTERACTION_ARGS[@]}"
    if ! "$PYTHON_BIN" - "$PROCEDURE_BOOT_INTERACTIONS" <<'PY'
import json
import sys
from pathlib import Path

payload = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
raise SystemExit(0 if payload else 1)
PY
    then
        PROCEDURE_BOOT_INTERACTIONS=""
    fi
    TEST_COMMAND=(
        "$PYTHON_BIN" "$PROCEDURE_RUNNER" run
        --package "$PROCEDURE_PACKAGE"
        --config "$LIFECYCLE_CONFIG"
        --dut-control "$DUT_CONTROL_SCRIPT"
    )
    for parameter in "${PROCEDURE_PARAMETERS[@]}"; do
        TEST_COMMAND+=(--param "$parameter")
    done
fi

PRE_FLASH_EXIT=0
FLASH_EXIT=0
TEST_EXIT=0
FINALIZE_EXIT=0

emit_progress_event_kv task started "firmware test task started" \
    "firmware=$FIRMWARE" \
    "config_file=$LIFECYCLE_CONFIG" \
    "procedure_package=$PROCEDURE_PACKAGE"

REQUIRED_CAPABILITIES=(power.safe_off)
if [[ "$FIRMWARE_REQUESTED" -eq 1 ]]; then
    REQUIRED_CAPABILITIES+=(firmware.flash)
else
    REQUIRED_CAPABILITIES+=(power.on_ready)
fi
if [[ -n "$PROCEDURE_PACKAGE" ]]; then
    REQUIREMENT_ARGS=(requirements --package "$PROCEDURE_PACKAGE")
    for parameter in "${PROCEDURE_PARAMETERS[@]}"; do
        REQUIREMENT_ARGS+=(--param "$parameter")
    done
    if PROCEDURE_REQUIREMENTS_OUTPUT="$(
        "$PYTHON_BIN" "$PROCEDURE_RUNNER" "${REQUIREMENT_ARGS[@]}"
    )"; then
        if [[ -n "$PROCEDURE_REQUIREMENTS_OUTPUT" ]]; then
            mapfile -t PROCEDURE_CAPABILITIES <<< "$PROCEDURE_REQUIREMENTS_OUTPUT"
            REQUIRED_CAPABILITIES+=("${PROCEDURE_CAPABILITIES[@]}")
        fi
    else
        CAPABILITY_EXIT=2
        emit_progress_event_kv capability_gate failed "procedure parameter validation failed" \
            "exit_code=$CAPABILITY_EXIT"
    fi
fi
CAPABILITY_GATE_ARGS=()
for capability in "${REQUIRED_CAPABILITIES[@]}"; do
    CAPABILITY_GATE_ARGS+=(--require "$capability")
done
if [[ "$CAPABILITY_EXIT" -eq 0 ]]; then
    emit_progress_event capability_gate started "DUT adapter capability gate started"
    if bash "$DUT_CONTROL_SCRIPT" --config "$LIFECYCLE_CONFIG" \
        capability-gate "${CAPABILITY_GATE_ARGS[@]}"; then
        emit_progress_event capability_gate success "DUT adapter capability gate completed"
    else
        CAPABILITY_EXIT=$?
        emit_progress_event_kv capability_gate failed "DUT adapter capability gate failed" \
            "exit_code=$CAPABILITY_EXIT"
    fi
fi

DUT_SSH_READINESS_REQUIRED=1
if [[ -n "$PROCEDURE_PACKAGE" \
    && "$(load_config_value "$LIFECYCLE_CONFIG" "TRANSPORT_TYPE" "")" == "raspberry_pi" \
    && -n "$(load_config_value "$LIFECYCLE_CONFIG" "SERIAL_PORT" "")" \
    && "${DUT_CONTROL_EXEC_MODE:-${DUT_EXEC_MODE:-$(load_config_value "$LIFECYCLE_CONFIG" "DUT_EXEC_MODE" "pyserial")}}" != "ssh" ]]; then
    needs_remote_files=0
    for capability in "${REQUIRED_CAPABILITIES[@]}"; do
        case "$capability" in
            file.push|file.pull) needs_remote_files=1 ;;
        esac
    done
    if [[ "$needs_remote_files" -eq 0 ]]; then
        DUT_SSH_READINESS_REQUIRED=0
    fi
fi
export DUT_SSH_READINESS_REQUIRED

if [[ "$CAPABILITY_EXIT" -eq 0 && "$FIRMWARE_REQUESTED" -eq 1 ]]; then
    LIFECYCLE_ATTEMPTED=1
    echo "[Lifecycle 1] 烧录前安全关机..."
    emit_progress_event pre_flash_poweroff started "pre-flash safe poweroff started"
    if DUT_CONTROL_SAFE_POWEROFF_SCRIPT="${FIRMWARE_PRE_FLASH_SAFE_POWEROFF_SCRIPT:-${FIRMWARE_SAFE_POWEROFF_SCRIPT:-}}" \
        run_dut_control_timestamped --config "$LIFECYCLE_CONFIG" safe-poweroff; then
        emit_progress_event pre_flash_poweroff success "pre-flash safe poweroff completed"
    else
        PRE_FLASH_EXIT=$?
        emit_progress_event_kv pre_flash_poweroff failed "pre-flash safe poweroff failed" "exit_code=$PRE_FLASH_EXIT"
        echo "[Lifecycle] 烧录前安全关机失败，已阻止烧录。exit=$PRE_FLASH_EXIT" >&2
    fi
fi

if [[ "$CAPABILITY_EXIT" -eq 0 && "$PRE_FLASH_EXIT" -eq 0 ]]; then
    if [[ "$FIRMWARE_REQUESTED" -eq 1 ]]; then
        echo "[Lifecycle 2] 烧录固件、上电并等待登录..."
        emit_progress_event flash started "flash, power-on, and login readiness started"
        PRE_READY_ARGS=()
        [[ -n "$PROCEDURE_BOOT_INTERACTIONS" ]] && \
            PRE_READY_ARGS+=(--pre-ready-interactions "$PROCEDURE_BOOT_INTERACTIONS")
        [[ -z "$PROCEDURE_BOOT_INTERACTIONS" && -n "$PRE_READY_INTERACTIONS" ]] && \
            PRE_READY_ARGS+=(--pre-ready-interactions "$PRE_READY_INTERACTIONS")
        if run_dut_control_timestamped --config "$LIFECYCLE_CONFIG" \
            prepare --firmware "$FIRMWARE" --poweroff-complete "${PRE_READY_ARGS[@]}"; then
            emit_progress_event flash success "firmware flash completed"
            emit_progress_event power_login success "DUT power-on and login readiness completed"
        else
            FLASH_EXIT=$?
            emit_progress_event_kv flash failed "firmware flash or login readiness failed" "exit_code=$FLASH_EXIT"
        fi
    else
        LIFECYCLE_ATTEMPTED=1
        echo "[Lifecycle 1] 上电并等待登录..."
        emit_progress_event power_login started "DUT power-on and login readiness started"
        PRE_READY_ARGS=()
        [[ -n "$PROCEDURE_BOOT_INTERACTIONS" ]] && \
            PRE_READY_ARGS+=(--pre-ready-interactions "$PROCEDURE_BOOT_INTERACTIONS")
        [[ -z "$PROCEDURE_BOOT_INTERACTIONS" && -n "$PRE_READY_INTERACTIONS" ]] && \
            PRE_READY_ARGS+=(--pre-ready-interactions "$PRE_READY_INTERACTIONS")
        if run_dut_control_timestamped --config "$LIFECYCLE_CONFIG" \
            power-on "${PRE_READY_ARGS[@]}"; then
            emit_progress_event power_login success "DUT power-on and login readiness completed"
        else
            FLASH_EXIT=$?
            emit_progress_event_kv power_login failed "DUT power-on or login readiness failed" "exit_code=$FLASH_EXIT"
        fi
    fi
else
    echo "[Lifecycle] 跳过烧录和测试阶段，进入失败收口。" >&2
fi

if [[ "$CAPABILITY_EXIT" -eq 0 && "$PRE_FLASH_EXIT" -eq 0 && "$FLASH_EXIT" -eq 0 ]]; then
    if ! start_heartbeat; then
        echo "错误: 无法启动 Board Farm reservation heartbeat；不执行测试" >&2
        CAPABILITY_EXIT=75
    fi
fi

if [[ "$CAPABILITY_EXIT" -eq 0 && "$PRE_FLASH_EXIT" -eq 0 && "$FLASH_EXIT" -eq 0 ]]; then
    echo ""
    echo "[Lifecycle 3] 执行测试阶段..."
    emit_progress_event test started "test procedure started"
    exec 3>&1 4>&2
    # PYTHONUNBUFFERED=1: 子进程 Python 输出到管道时默认块缓冲，会把
    # multi-x/DDR 的实时 DUT 日志与进度攒到进程结束才 flush；强制无缓冲
    # 使 stream_test_output_with_progress 能逐行实时转发。
    export BOARD_FARM_PLACE_FILE="$LIFECYCLE_CONFIG"
    export RUNTIME_CONFIG_FILE="$LIFECYCLE_CONFIG"
    export FIRMWARE_TEST_LIFECYCLE_OWNED=1
    export PYTHONUNBUFFERED=1
    setsid --wait "${TEST_COMMAND[@]}" \
        > >("$PYTHON_BIN" "$SCRIPT_DIR/serial-timestamp.py" | stream_test_output_with_progress stdout >&3) \
        2> >("$PYTHON_BIN" "$SCRIPT_DIR/serial-timestamp.py" | stream_test_output_with_progress stderr >&4) &
    TEST_PID=$!
    if wait "$TEST_PID"; then
        TEST_PID=""
        emit_progress_event test success "test procedure completed"
    else
        TEST_EXIT=$?
        TEST_PID=""
        emit_progress_event_kv test failed "test procedure failed" "exit_code=$TEST_EXIT"
    fi
    stop_heartbeat
    if [[ -f "$HEARTBEAT_FAILURE_FILE" ]]; then
        TEST_EXIT=75
        emit_progress_event_kv reservation_heartbeat failed "Board Farm reservation heartbeat failed" \
            "exit_code=$TEST_EXIT"
    fi
    exec 3>&- 4>&-
else
    echo "[Lifecycle] 烧录前关机或烧录/上电/登录阶段失败，跳过测试阶段，进入安全收尾。" >&2
fi

if [[ "$LIFECYCLE_ATTEMPTED" -eq 1 ]]; then
    echo ""
    echo "[Lifecycle 4] 关机下电..."
    emit_progress_event poweroff started "safe poweroff started"
    if DUT_CONTROL_SAFE_POWEROFF_SCRIPT="${FIRMWARE_SAFE_POWEROFF_SCRIPT:-}" \
        run_dut_control_timestamped --config "$LIFECYCLE_CONFIG" safe-poweroff; then
        emit_progress_event poweroff success "safe poweroff completed"
        :
    else
        FINALIZE_EXIT=$?
        emit_progress_event_kv poweroff failed "safe poweroff failed" "exit_code=$FINALIZE_EXIT"
        echo "[Lifecycle] 关机下电失败，阻止 Board Farm release。exit=$FINALIZE_EXIT" >&2
    fi
fi

if [[ "$FINALIZE_EXIT" -eq 0 ]]; then
    if write_release_request "$LIFECYCLE_CONFIG" "$RELEASE_REQUEST"; then
        echo ""
        echo "[Lifecycle 5] 释放 Board Farm 资源..."
        emit_progress_event_kv release started "Board Farm release started" "release_request=$RELEASE_REQUEST"
        if "$RELEASE_CLIENT" release "$RELEASE_REQUEST"; then
            emit_progress_event_kv release success "Board Farm release completed" "release_request=$RELEASE_REQUEST"
            :
        else
            FINALIZE_EXIT=$?
            emit_progress_event_kv release failed "Board Farm release failed" \
                "exit_code=$FINALIZE_EXIT" \
                "release_request=$RELEASE_REQUEST"
            echo "[Lifecycle] Board Farm release 失败: $RELEASE_REQUEST exit=$FINALIZE_EXIT" >&2
        fi
    else
        write_rc=$?
        if [[ "$write_rc" == "3" ]]; then
            FINALIZE_EXIT=3
            echo "[Lifecycle] 未发现 reservation token，无法安全释放 Board Farm 资源。" >&2
            emit_progress_event_kv release failed "Board Farm release blocked because reservation token is missing" \
                "exit_code=$FINALIZE_EXIT"
        else
            FINALIZE_EXIT=$write_rc
            emit_progress_event_kv release failed "release request generation failed" "exit_code=$FINALIZE_EXIT"
            echo "[Lifecycle] 生成 release request 失败。exit=$FINALIZE_EXIT" >&2
        fi
    fi
fi

if [[ "$FINALIZE_EXIT" -ne 0 ]]; then
    CLEANUP_DONE=1
    emit_progress_event_kv task failed "firmware test task failed" "exit_code=$FINALIZE_EXIT"
    exit "$FINALIZE_EXIT"
fi
if [[ "$CAPABILITY_EXIT" -ne 0 ]]; then
    CLEANUP_DONE=1
    emit_progress_event_kv task failed "firmware test task failed" "exit_code=$CAPABILITY_EXIT"
    exit "$CAPABILITY_EXIT"
fi
if [[ "$PRE_FLASH_EXIT" -ne 0 ]]; then
    CLEANUP_DONE=1
    emit_progress_event_kv task failed "firmware test task failed" "exit_code=$PRE_FLASH_EXIT"
    exit "$PRE_FLASH_EXIT"
fi
if [[ "$FLASH_EXIT" -ne 0 ]]; then
    CLEANUP_DONE=1
    emit_progress_event_kv task failed "firmware test task failed" "exit_code=$FLASH_EXIT"
    exit "$FLASH_EXIT"
fi
if [[ "$TEST_EXIT" -ne 0 ]]; then
    CLEANUP_DONE=1
    emit_progress_event_kv task failed "firmware test task failed" "exit_code=$TEST_EXIT"
    exit "$TEST_EXIT"
fi
CLEANUP_DONE=1
emit_progress_event_kv task success "firmware test task completed" "exit_code=0"
exit "$TEST_EXIT"
