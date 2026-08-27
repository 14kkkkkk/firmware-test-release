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
    local line round_name
    while IFS= read -r line; do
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
export FIRMWARE_TEST_RUN_ID="$RUN_TS"
export FIRMWARE_TEST_WORKDIR="$WORKDIR_LOCAL"
export FIRMWARE_TEST_PROGRESS_FILE="$PROGRESS_FILE"
export FIRMWARE_TEST_STATUS_FILE="$STATUS_FILE"
export FIRMWARE_TEST_LOG_FILE="$TEST_LOG_FILE"
export FIRMWARE_TEST_PROGRESS_LIB="$SCRIPT_DIR/lib/task-progress.sh"

LIFECYCLE_CONFIG="$(resolve_lifecycle_config "$CONFIG_FILE_INPUT")"
if [[ -z "$LIFECYCLE_CONFIG" || ! -f "$LIFECYCLE_CONFIG" ]]; then
    echo "错误: 硬件测试必须提供 run-scoped place/runtime config (--config 或 BOARD_FARM_PLACE_FILE)" >&2
    exit 1
fi

DUT_CONTROL_SCRIPT="${FIRMWARE_DUT_CONTROL_SCRIPT:-$SCRIPT_DIR/dut-control.sh}"
RELEASE_CLIENT="${FIRMWARE_BOARD_FARM_MCP_CLIENT:-$SCRIPT_DIR/board-farm-mcp.py}"
RELEASE_REQUEST="$WORKDIR_LOCAL/release-request.json"
PROCEDURE_RUNNER="${FIRMWARE_PROCEDURE_RUNNER:-$SCRIPT_DIR/procedure-runner.py}"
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
    "$PYTHON_BIN" "$PROCEDURE_RUNNER" write-boot-interactions \
        --package "$PROCEDURE_PACKAGE" --output "$PROCEDURE_BOOT_INTERACTIONS"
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
LIFECYCLE_ATTEMPTED=0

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

if [[ "$CAPABILITY_EXIT" -eq 0 && "$FIRMWARE_REQUESTED" -eq 1 ]]; then
    LIFECYCLE_ATTEMPTED=1
    echo "[Lifecycle 1] 烧录前安全关机..."
    emit_progress_event pre_flash_poweroff started "pre-flash safe poweroff started"
    if DUT_CONTROL_SAFE_POWEROFF_SCRIPT="${FIRMWARE_PRE_FLASH_SAFE_POWEROFF_SCRIPT:-${FIRMWARE_SAFE_POWEROFF_SCRIPT:-}}" \
        bash "$DUT_CONTROL_SCRIPT" --config "$LIFECYCLE_CONFIG" safe-poweroff; then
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
        if bash "$DUT_CONTROL_SCRIPT" --config "$LIFECYCLE_CONFIG" \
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
        if bash "$DUT_CONTROL_SCRIPT" --config "$LIFECYCLE_CONFIG" \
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
    echo ""
    echo "[Lifecycle 3] 执行测试阶段..."
    emit_progress_event test started "test procedure started"
    exec 3>&1 4>&2
    if BOARD_FARM_PLACE_FILE="$LIFECYCLE_CONFIG" \
        RUNTIME_CONFIG_FILE="$LIFECYCLE_CONFIG" \
        FIRMWARE_TEST_LIFECYCLE_OWNED=1 \
        "${TEST_COMMAND[@]}" > >(stream_test_output_with_progress stdout >&3) \
        2> >(stream_test_output_with_progress stderr >&4); then
        emit_progress_event test success "test procedure completed"
        :
    else
        TEST_EXIT=$?
        emit_progress_event_kv test failed "test procedure failed" "exit_code=$TEST_EXIT"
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
        bash "$DUT_CONTROL_SCRIPT" --config "$LIFECYCLE_CONFIG" safe-poweroff; then
        emit_progress_event poweroff success "safe poweroff completed"
        :
    else
        FINALIZE_EXIT=$?
        emit_progress_event_kv poweroff failed "safe poweroff failed" "exit_code=$FINALIZE_EXIT"
        echo "[Lifecycle] 关机下电失败，阻止 Board Farm release。exit=$FINALIZE_EXIT" >&2
    fi
fi

if [[ "$PRE_FLASH_EXIT" -eq 0 && "$FINALIZE_EXIT" -eq 0 ]]; then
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
    emit_progress_event_kv task failed "firmware test task failed" "exit_code=$FINALIZE_EXIT"
    exit "$FINALIZE_EXIT"
fi
if [[ "$CAPABILITY_EXIT" -ne 0 ]]; then
    emit_progress_event_kv task failed "firmware test task failed" "exit_code=$CAPABILITY_EXIT"
    exit "$CAPABILITY_EXIT"
fi
if [[ "$PRE_FLASH_EXIT" -ne 0 ]]; then
    emit_progress_event_kv task failed "firmware test task failed" "exit_code=$PRE_FLASH_EXIT"
    exit "$PRE_FLASH_EXIT"
fi
if [[ "$FLASH_EXIT" -ne 0 ]]; then
    emit_progress_event_kv task failed "firmware test task failed" "exit_code=$FLASH_EXIT"
    exit "$FLASH_EXIT"
fi
if [[ "$TEST_EXIT" -ne 0 ]]; then
    emit_progress_event_kv task failed "firmware test task failed" "exit_code=$TEST_EXIT"
    exit "$TEST_EXIT"
fi
emit_progress_event_kv task success "firmware test task completed" "exit_code=0"
exit "$TEST_EXIT"
