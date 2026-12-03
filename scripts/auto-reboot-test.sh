#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

print_help() {
    cat <<'HELP'
Usage: auto-reboot-test.sh [--config <place.json>] --rounds N --boot-timeout SEC \
       [--reboot-mode warm|cold] [--results-parent DIR] [--workdir DIR]

自动重启稳定性测试 procedure 驱动。

每轮通过公共 DUT control 执行一次 warm/cold 重启，并在每轮超时内等待 DUT
重新到达登录界面（warm 模式同时留存完整启动日志）。本脚本只执行测试
procedure；烧录、最终下电和 Board Farm release 由 firmware-test-task.sh 统一
负责。失败分析延迟到全部测试结束之后。

必选参数:
  --rounds N                 测试轮数
  --boot-timeout SEC         每轮启动等待超时（秒）

可选参数:
  --config <place.json>      Board Farm place/runtime config（缺省从环境解析）
  --reboot-mode <warm|cold>  每轮重启方式 (默认 warm)
  --results-parent DIR       结果父目录 (默认 $PWD/ret)
  --workdir DIR              工作目录 (默认 tmp/auto-reboot-test)

环境变量:
  BOARD_FARM_PLACE_FILE=<path>
  RUNTIME_CONFIG_FILE=<path>
  FIRMWARE_TEST_LIFECYCLE_OWNED=1  必须由 firmware-test-task.sh 提供

退出码:
  0  全部轮次通过
  1  存在失败轮次（具体失败原因以 failure-index.json 为准，延后分析）
  2  参数或调用错误
HELP
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

source "$SCRIPT_DIR/common.sh"

CONFIG_INPUT=""
ROUNDS=""
BOOT_TIMEOUT=""
REBOOT_MODE="warm"
RESULTS_PARENT=""
WORKDIR_BASE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --config)        CONFIG_INPUT="${2:-}"; shift 2 ;;
        --rounds)        ROUNDS="${2:-}"; shift 2 ;;
        --boot-timeout)  BOOT_TIMEOUT="${2:-}"; shift 2 ;;
        --reboot-mode)   REBOOT_MODE="${2:-}"; shift 2 ;;
        --results-parent) RESULTS_PARENT="${2:-}"; shift 2 ;;
        --workdir)       WORKDIR_BASE="${2:-}"; shift 2 ;;
        *)
            echo "错误: 未知参数: $1" >&2
            print_help >&2
            exit 2
            ;;
    esac
done

if [[ -z "$ROUNDS" || ! "$ROUNDS" =~ ^[0-9]+$ || "$ROUNDS" -lt 1 ]]; then
    echo "错误: --rounds 必须是 >= 1 的整数" >&2
    exit 2
fi
if [[ -z "$BOOT_TIMEOUT" || ! "$BOOT_TIMEOUT" =~ ^[0-9]+$ || "$BOOT_TIMEOUT" -lt 1 ]]; then
    echo "错误: --boot-timeout 必须是 >= 1 的整数秒" >&2
    exit 2
fi
if [[ "$REBOOT_MODE" != "warm" && "$REBOOT_MODE" != "cold" ]]; then
    echo "错误: --reboot-mode 只能是 warm 或 cold" >&2
    exit 2
fi
if [[ "${FIRMWARE_TEST_LIFECYCLE_OWNED:-}" != "1" ]]; then
    echo "错误: auto-reboot 必须通过 scripts/firmware-test-task.sh 运行" >&2
    exit 1
fi

RESOLVED_CONFIG=""
if [[ -n "$CONFIG_INPUT" ]]; then
    if [[ ! -f "$CONFIG_INPUT" ]]; then
        echo "错误: --config 文件不存在: $CONFIG_INPUT" >&2
        exit 1
    fi
    RESOLVED_CONFIG="$(realpath "$CONFIG_INPUT")"
else
    for candidate in "${BOARD_FARM_PLACE_FILE:-}" "${RUNTIME_CONFIG_FILE:-}"; do
        if [[ -n "$candidate" && -f "$candidate" ]]; then
            RESOLVED_CONFIG="$(realpath "$candidate")"
            break
        fi
    done
    if [[ -z "$RESOLVED_CONFIG" ]]; then
        echo "错误: 无法解析 place/runtime config（提供 --config 或 BOARD_FARM_PLACE_FILE）" >&2
        exit 1
    fi
fi
export BOARD_FARM_PLACE_FILE="$RESOLVED_CONFIG"
export RUNTIME_CONFIG_FILE="$RESOLVED_CONFIG"

WORKDIR_BASE="${WORKDIR_BASE:-$PROJECT_ROOT/tmp/auto-reboot-test}"
RUN_TS="${RUN_TS:-$(date -u +"%Y%m%d-%H%M%S")-$$-$(head -c 3 /dev/urandom | od -An -tx1 | tr -d ' \n')}"
WORKDIR="$WORKDIR_BASE/$RUN_TS"
mkdir -p "$WORKDIR"

RESULTS_PARENT="${RESULTS_PARENT:-$PWD/ret}"
RESULTS_DIR="$RESULTS_PARENT/reboot-$RUN_TS"
mkdir -p "$RESULTS_DIR"

ATTEMPTS_JSONL="$RESULTS_DIR/attempts.jsonl"
SUMMARY_PATH="$RESULTS_DIR/summary.json"
FAILURE_INDEX_PATH="$RESULTS_DIR/failure-index.json"
: > "$ATTEMPTS_JSONL"

DUT_CONTROL_SCRIPT="${FIRMWARE_DUT_CONTROL_SCRIPT:-$SCRIPT_DIR/dut-control.sh}"

echo "============================================================"
echo " 自动重启稳定性测试"
echo "============================================================"
echo "  Config:        $RESOLVED_CONFIG"
echo "  轮数:          $ROUNDS"
echo "  单轮超时:      ${BOOT_TIMEOUT}s"
echo "  重启方式:      $REBOOT_MODE"
echo "  工作目录:      $WORKDIR"
echo "  结果目录:      $RESULTS_DIR"
echo "============================================================"

append_attempt_record() {
    local round="$1" status="$2" duration_seconds="$3" boot_log="$4" control_log="$5"
    python3 - "$ATTEMPTS_JSONL" "$round" "$status" "$duration_seconds" "$boot_log" "$control_log" "$REBOOT_MODE" "$BOOT_TIMEOUT" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
payload = {
    "schema_version": 2,
    "round": int(sys.argv[2]),
    "status": sys.argv[3],
    "duration_seconds": float(sys.argv[4]),
    "boot_log": sys.argv[5] or None,
    "control_log": sys.argv[6] or None,
    "reboot_mode": sys.argv[7],
    "boot_timeout_seconds": int(sys.argv[8]),
}
with path.open("a", encoding="utf-8") as handle:
    handle.write(json.dumps(payload, ensure_ascii=False) + "\n")
PY
}

failed_count=0
first_failed_round=""

for ((round_no = 1; round_no <= ROUNDS; round_no++)); do
    round_label="auto-reboot-$(printf '%02d' "$round_no")"
    attempt_dir="$RESULTS_DIR/attempt-$(printf '%03d' "$round_no")"
    mkdir -p "$attempt_dir"
    boot_log="$attempt_dir/boot.log"
    control_log="$attempt_dir/control.log"
    round_failed=0

    echo ""
    echo "round start: $round_label"
    echo "[Round $round_no/$ROUNDS] 执行 ${REBOOT_MODE} 重启并等待登录 (超时 ${BOOT_TIMEOUT}s)..."
    start_ts="$(date +%s)"
    if [[ "$REBOOT_MODE" == "warm" ]]; then
        if bash "$DUT_CONTROL_SCRIPT" --config "$RESOLVED_CONFIG" \
            reboot --mode warm --boot-timeout "$BOOT_TIMEOUT" --boot-log "$boot_log" >"$control_log" 2>&1; then
            end_ts="$(date +%s)"
            append_attempt_record "$round_no" "passed" "$((end_ts - start_ts))" "$boot_log" "$control_log"
            echo "[Round $round_no] 通过：DUT 在超时内重新到达登录界面。"
        else
            round_rc=$?
            round_failed=1
            end_ts="$(date +%s)"
            append_attempt_record "$round_no" "failed" "$((end_ts - start_ts))" "$boot_log" "$control_log"
            failed_count=$((failed_count + 1))
            [[ -z "$first_failed_round" ]] && first_failed_round="$round_no"
            echo "[Round $round_no] 失败：重启或启动观察超时 (rc=$round_rc)。完整启动日志: $boot_log" >&2
        fi
    else
        if bash "$DUT_CONTROL_SCRIPT" --config "$RESOLVED_CONFIG" \
            reboot --mode cold >"$control_log" 2>&1; then
            end_ts="$(date +%s)"
            append_attempt_record "$round_no" "passed" "$((end_ts - start_ts))" "$boot_log" "$control_log"
            echo "[Round $round_no] 通过：冷重启完成并登录就绪。"
        else
            round_rc=$?
            round_failed=1
            end_ts="$(date +%s)"
            append_attempt_record "$round_no" "failed" "$((end_ts - start_ts))" "$boot_log" "$control_log"
            failed_count=$((failed_count + 1))
            [[ -z "$first_failed_round" ]] && first_failed_round="$round_no"
            echo "[Round $round_no] 失败：冷重启或登录就绪失败 (rc=$round_rc)。控制日志: $control_log" >&2
        fi
    fi
    echo "round done: $round_label"

    if [[ "$round_failed" == "1" && "$round_no" -lt "$ROUNDS" ]]; then
        echo "[Round $round_no] 失败后安全下电恢复，并重新上电以继续后续轮次..." >&2
        if ! bash "$DUT_CONTROL_SCRIPT" --config "$RESOLVED_CONFIG" safe-poweroff; then
            echo "[Round $round_no] 失败后的安全下电也失败，停止后续轮次。" >&2
            break
        fi
        if ! bash "$DUT_CONTROL_SCRIPT" --config "$RESOLVED_CONFIG" power-on; then
            echo "[Round $round_no] 失败后的重新上电失败，停止后续轮次。" >&2
            break
        fi
    fi
done

overall_status="succeeded"
if [[ "$failed_count" -gt 0 ]]; then
    overall_status="completed_with_failures"
fi

python3 - "$ATTEMPTS_JSONL" "$SUMMARY_PATH" "$FAILURE_INDEX_PATH" "$overall_status" "$failed_count" "$first_failed_round" <<'PY'
import json
import sys
from pathlib import Path

attempts_path = Path(sys.argv[1])
summary_path = Path(sys.argv[2])
failure_index_path = Path(sys.argv[3])
overall_status = sys.argv[4]
failed_count = int(sys.argv[5])
first_failed_round = int(sys.argv[6]) if sys.argv[6] else None

attempts = []
if attempts_path.is_file():
    with attempts_path.open(encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if line:
                attempts.append(json.loads(line))

payload = {
    "schema_version": 2,
    "status": overall_status,
    "success_count": sum(1 for item in attempts if item.get("status") == "passed"),
    "failure_count": failed_count,
    "failure_attempt": first_failed_round,
    "attempts": attempts,
}
failed_attempts = [item for item in attempts if item.get("status") == "failed"]
if failed_attempts:
    last_failed = failed_attempts[-1]
    payload["failed_attempt_summary"] = {
        "round": last_failed.get("round"),
        "status": last_failed.get("status"),
        "boot_log": last_failed.get("boot_log"),
        "control_log": last_failed.get("control_log"),
    }
summary_path.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

failure_index_path.write_text(
    json.dumps(
        {
            "schema_version": 1,
            "summary_path": str(summary_path),
            "failure_count": len(failed_attempts),
            "failures": failed_attempts,
        },
        indent=2,
        ensure_ascii=False,
    )
    + "\n",
    encoding="utf-8",
)
PY

echo ""
echo "============================================================"
echo " 自动重启稳定性测试完成"
echo "  状态:      $overall_status"
echo "  成功次数:  $((ROUNDS - failed_count)) / $ROUNDS"
echo "  失败次数:  $failed_count"
if [[ "$failed_count" -gt 0 ]]; then
    echo "  首个失败轮: $first_failed_round"
fi
echo "  结果目录:  $RESULTS_DIR"
echo "  摘要文件:  $SUMMARY_PATH"
echo "  失败索引:  $FAILURE_INDEX_PATH"
echo "============================================================"

if [[ "$failed_count" -gt 0 ]]; then
    exit 1
fi
exit 0
