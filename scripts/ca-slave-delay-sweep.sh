#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

print_help() {
    cat <<'HELP'
Usage: ca-slave-delay-sweep.sh --config <place.json> --start 0x100 --end 0x300 --step 0x10 \
       --test-command '<command>' [--monitor-interval SEC] \
       [--probe-response-timeout SEC] [--ps-heartbeat-grace SEC] \
       [--exec-timeout SEC] \
       [--failure-marker TEXT] [--reboot-before-first] [--results-parent DIR] \
       [--firmware <firmware.bin>] [--reflash-before-each <0|1>] [--rounds-per-value N]

逐值扫描 ca_slave_delay 启动参数（默认 0x100..0x300 步进 0x10）。

每个值默认执行 --rounds-per-value 轮（默认 1）独立重启测试：每轮都重新烧录/冷启动、
注入当前值、运行负载并判定 pass/fail；该值 3 轮全 pass 才算该值最终 pass。
每轮：
  1. 冷重启（safe poweroff -> power-on）并在启动时通过 pre-ready 串口交互
     在 "set_ca_slave_delay[0x220]:" 提示符处输入当前值。
     登录前串口连续 SERIAL_MAX_WAIT 秒无任何输出即判定启动卡死
     （由 runner 的 --serial-max-wait 或 place 配置提供）。
  2. 通过公共 DUT control 在 DUT 上运行 --test-command；DUT 侧由两个进程组成：
     一个后台进程真正执行测试命令，另一个独立监控进程每 --monitor-interval
     秒执行一次 ps，并把快照实时写入该值日志。
      登录后每 --monitor-interval 秒还会向串口发送一次回车探活；
      若 --probe-response-timeout 秒内串口无任何响应，则判定异常卡死。
      同时要求 DUT 侧每 --monitor-interval 秒产生一次 ps 心跳；超过
      --monitor-interval + --ps-heartbeat-grace 秒没有新的 ps 心跳也判卡死，
      避免内核持续打印 stall 日志时串口探活被误判为存活。
  3. 判定：输出含 --failure-marker（默认 FAILURE）-> fail；
     退出码 0 且无标记 -> pass；串口回车探活无响应 -> fail；
     断连/其他非零退出码 -> fail；DUT control 自身参数或能力错误（2/64）
     -> error 并中止扫描。
  4. 逐值记录 <results-parent>/ca-slave-delay-<run-id>/value-<val>.log，
     同时写 attempts.jsonl 与 summary.json。

默认首个值（--start）使用烧录启动阶段已就绪的系统，直接执行测试。
使用 --reboot-before-first 时，首个值测试前也会冷重启，使每个目标值都
经过一次由本脚本控制的启动；启动失败会记录为该值 fail 并继续下一个值。
测试完成后由下一轮冷重启下电。

使用 --reflash-before-each 1 时，每个值测试前都先重新烧录一次固件：
safe poweroff（卡死时授权 boff）-> 烧录并校验 Verify: PASS -> boff 冷启动
-> 注入当前值 -> 登录。烧录失败视为流程错误并中止扫描；烧录成功但
启动/登录失败则记录该值 fail 并继续下一个值。固件路径优先取 --firmware，
否则取 firmware-test-task.sh 导出的 FIRMWARE_TEST_FIRMWARE。

本脚本执行测试 procedure（使用 --reflash-before-each 时还执行逐值烧录）；
最终下电和 Board Farm release 由 firmware-test-task.sh 统一负责。

必选参数:
  --config <place.json>      Board Farm place/runtime config
  --start <hex>              起始值 (默认 0x100)
  --end <hex>                结束值 (默认 0x300)
  --step <hex>               步进 (默认 0x10)
  --test-command '<cmd>'     每个值执行的 DUT 命令

可选参数:
  --monitor-interval SEC     测试期间执行 ps 和发送串口回车探活的间隔秒数
                             (默认 900，即 15 分钟)
  --probe-response-timeout SEC
                             登录后发送回车后等待串口响应的秒数 (默认 10；
                             必须小于 --monitor-interval)
  --ps-heartbeat-grace SEC   ps 心跳超过 monitor-interval + 该宽限仍未出现
                             即判卡死 (默认 120)
  --exec-timeout SEC         每值 exec 绝对兜底上限秒 (默认 604800；
                             仅防止无限挂起，不作为卡死判定)
  --failure-marker TEXT      失败标记字符串 (默认 FAILURE)
  --reboot-before-first      首个值测试前也冷重启（仅非重烧模式）
  --results-parent DIR       结果父目录 (默认 <project_root>/ret)
  --firmware <path>          重烧模式使用的固件路径
  --reflash-before-each <0|1>
                             1 = 每个值/每一轮测试前重新烧录固件并冷启动
                             (默认 0，沿用原有仅冷重启模式)
  --rounds-per-value N       每个值执行的独立重启轮数 (默认 1；本测试用 3)

环境变量:
  BOARD_FARM_PLACE_FILE=<path>
  RUNTIME_CONFIG_FILE=<path>
  FIRMWARE_TEST_LIFECYCLE_OWNED=1  必须由 firmware-test-task.sh 提供
  FIRMWARE_TEST_RUN_ID             用于结果目录命名
  FIRMWARE_TEST_FIRMWARE           默认逐值重烧固件路径

退出码:
  0  全部值通过
  1  扫描完成，但存在 fail 值（详见 summary.json）
  2  参数或 DUT control 错误，扫描提前中止
HELP
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

source "$SCRIPT_DIR/common.sh"

# Generic progress API from the common runner (falls back to the repo copy when
# the sweep is executed standalone, e.g. by its own tests).
PROGRESS_LIB="${FIRMWARE_TEST_PROGRESS_LIB:-$SCRIPT_DIR/lib/task-progress.sh}"
if [[ -f "$PROGRESS_LIB" ]]; then
    # shellcheck source=scripts/lib/task-progress.sh
    source "$PROGRESS_LIB"
fi
if ! declare -F fwtest_report >/dev/null 2>&1; then
    fwtest_round_start() { :; }
    fwtest_round_done() { :; }
    fwtest_item_start() { :; }
    fwtest_item_done() { :; }
fi

CONFIG_INPUT=""
START="0x100"
END="0x300"
STEP="0x10"
TEST_COMMAND=""
MONITOR_INTERVAL="900"
PROBE_RESPONSE_TIMEOUT="10"
PS_HEARTBEAT_GRACE="120"
EXEC_TIMEOUT="604800"
FAILURE_MARKER="FAILURE"
REBOOT_BEFORE_FIRST=0
RESULTS_PARENT=""
FIRMWARE_INPUT=""
REFLASH_BEFORE_EACH=0
ROUNDS_PER_VALUE=1

while [[ $# -gt 0 ]]; do
    case "$1" in
        --config)           CONFIG_INPUT="${2:-}"; shift 2 ;;
        --start)            START="${2:-}"; shift 2 ;;
        --end)              END="${2:-}"; shift 2 ;;
        --step)             STEP="${2:-}"; shift 2 ;;
        --test-command)     TEST_COMMAND="${2:-}"; shift 2 ;;
        --monitor-interval) MONITOR_INTERVAL="${2:-}"; shift 2 ;;
        --probe-response-timeout) PROBE_RESPONSE_TIMEOUT="${2:-}"; shift 2 ;;
        --ps-heartbeat-grace) PS_HEARTBEAT_GRACE="${2:-}"; shift 2 ;;
        --exec-timeout)     EXEC_TIMEOUT="${2:-}"; shift 2 ;;
        --failure-marker)   FAILURE_MARKER="${2:-}"; shift 2 ;;
        --reboot-before-first) REBOOT_BEFORE_FIRST=1; shift ;;
        --results-parent)   RESULTS_PARENT="${2:-}"; shift 2 ;;
        --firmware)         FIRMWARE_INPUT="${2:-}"; shift 2 ;;
        --reflash-before-each) REFLASH_BEFORE_EACH="${2:-}"; shift 2 ;;
        --rounds-per-value) ROUNDS_PER_VALUE="${2:-}"; shift 2 ;;
        *)
            echo "错误: 未知参数: $1" >&2
            print_help >&2
            exit 2
            ;;
    esac
done

if [[ -z "$TEST_COMMAND" ]]; then
    echo "错误: --test-command 不能为空" >&2
    exit 2
fi
if [[ -z "$FAILURE_MARKER" ]]; then
    echo "错误: --failure-marker 不能为空" >&2
    exit 2
fi
for hex in "$START" "$END" "$STEP"; do
    if ! [[ "$hex" =~ ^0[xX][0-9a-fA-F]+$ ]]; then
        echo "错误: 值必须是十六进制字面量 (0x 前缀): $hex" >&2
        exit 2
    fi
done
for numeric in "$MONITOR_INTERVAL" "$PROBE_RESPONSE_TIMEOUT" "$PS_HEARTBEAT_GRACE" "$EXEC_TIMEOUT"; do
    if ! [[ "$numeric" =~ ^[0-9]+$ ]] || [[ "$numeric" -lt 1 ]]; then
        echo "错误: 监控间隔、回车探活响应窗口、ps 心跳宽限和 exec 上限必须是 >= 1 的整数秒" >&2
        exit 2
    fi
done
if [[ "$PROBE_RESPONSE_TIMEOUT" -ge "$MONITOR_INTERVAL" ]]; then
    echo "错误: --probe-response-timeout ($PROBE_RESPONSE_TIMEOUT) 必须小于 --monitor-interval ($MONITOR_INTERVAL)，否则下一次探活会与上一次重叠" >&2
    exit 2
fi
if [[ "${FIRMWARE_TEST_LIFECYCLE_OWNED:-}" != "1" ]]; then
    echo "错误: ca-slave-delay-sweep 必须通过 scripts/firmware-test-task.sh 运行" >&2
    exit 1
fi
if [[ "$REFLASH_BEFORE_EACH" != "0" && "$REFLASH_BEFORE_EACH" != "1" ]]; then
    echo "错误: --reflash-before-each 必须是 0 或 1" >&2
    exit 2
fi
if ! [[ "$ROUNDS_PER_VALUE" =~ ^[0-9]+$ ]] || [[ "$ROUNDS_PER_VALUE" -lt 1 ]]; then
    echo "错误: --rounds-per-value 必须是 >= 1 的整数" >&2
    exit 2
fi
FIRMWARE_PATH=""
if [[ "$REFLASH_BEFORE_EACH" == "1" ]]; then
    FIRMWARE_PATH="${FIRMWARE_INPUT:-${FIRMWARE_TEST_FIRMWARE:-}}"
    if [[ -z "$FIRMWARE_PATH" ]]; then
        echo "错误: --reflash-before-each 1 需要 --firmware 或 FIRMWARE_TEST_FIRMWARE" >&2
        exit 2
    fi
    if [[ ! -f "$FIRMWARE_PATH" ]]; then
        echo "错误: 固件文件不存在: $FIRMWARE_PATH" >&2
        exit 2
    fi
    FIRMWARE_PATH="$(realpath "$FIRMWARE_PATH")"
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

RESULTS_PARENT="${RESULTS_PARENT:-$PROJECT_ROOT/ret}"
RUN_TS="${FIRMWARE_TEST_RUN_ID:-${RUN_TS:-$(date -u +"%Y%m%d-%H%M%S")-$$-$(head -c 3 /dev/urandom | od -An -tx1 | tr -d ' \n')}}"
RESULTS_DIR="$RESULTS_PARENT/ca-slave-delay-$RUN_TS"
mkdir -p "$RESULTS_DIR"

DUT_CONTROL_SCRIPT="${FIRMWARE_DUT_CONTROL_SCRIPT:-$SCRIPT_DIR/dut-control.sh}"

start_num=$((START))
end_num=$((END))
step_num=$((STEP))
if [[ "$step_num" -le 0 ]]; then
    echo "错误: --step 必须 > 0" >&2
    exit 2
fi
if [[ "$start_num" -gt "$end_num" ]]; then
    echo "错误: --start 不能大于 --end" >&2
    exit 2
fi

VALUES=()
for ((v = start_num; v <= end_num; v += step_num)); do
    VALUES+=("$(printf '0x%X' "$v")")
done
TOTAL="${#VALUES[@]}"

ATTEMPTS_JSONL="$RESULTS_DIR/attempts.jsonl"
SUMMARY_PATH="$RESULTS_DIR/summary.json"
: > "$ATTEMPTS_JSONL"

echo "============================================================"
echo " ca_slave_delay 参数扫描"
echo "============================================================"
echo "  Config:        $RESOLVED_CONFIG"
echo "  值范围:        $START .. $END (步进 $STEP)"
echo "  值数量:        $TOTAL"
echo "  每值轮数:      $ROUNDS_PER_VALUE (每轮独立重启；该值全部轮次 pass 才算 pass)"
echo "  测试命令:      $TEST_COMMAND"
echo "  ps/探活间隔:   ${MONITOR_INTERVAL}s"
echo "  回车探活窗口:  ${PROBE_RESPONSE_TIMEOUT}s 无任何串口响应判卡死"
echo "  ps 心跳宽限:   ${PS_HEARTBEAT_GRACE}s（超过 ${MONITOR_INTERVAL}+${PS_HEARTBEAT_GRACE}s 无新 ps 判卡死）"
echo "  每值绝对上限:  ${EXEC_TIMEOUT}s (仅兜底)"
echo "  失败标记:      $FAILURE_MARKER"
echo "  结果目录:      $RESULTS_DIR"
echo "============================================================"

append_attempt_record() {
    local value="$1" status="$2" exit_code="$3" out_file="$4"
    local reason="${5:-unknown}" started_at="${6:-}" finished_at="${7:-}"
    local duration_seconds="${8:-0}" workload_duration_seconds="${9:-0}"
    python3 - "$ATTEMPTS_JSONL" "$value" "$status" "$exit_code" "$out_file" \
        "$reason" "$started_at" "$finished_at" "$duration_seconds" \
        "$workload_duration_seconds" "${CURRENT_ROUND:-1}" <<'PY'
import json
import sys
import time

(path, value, status, exit_code, out_file, reason, started_at, finished_at,
 duration_seconds, workload_duration_seconds, round_no) = sys.argv[1:12]
payload = {
    "schema_version": 3,
    "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "value": value,
    "round": int(round_no),
    "status": status,
    "reason": reason,
    "exit_code": int(exit_code),
    "started_at": started_at,
    "finished_at": finished_at,
    "duration_seconds": int(duration_seconds),
    "workload_duration_seconds": int(workload_duration_seconds),
    "log": out_file,
}
with open(path, "a", encoding="utf-8") as handle:
    handle.write(json.dumps(payload, ensure_ascii=False) + "\n")
PY
}

write_interactions_file() {
    local value="$1"
    local target="$2"
    python3 - "$target" "$value" <<'PY'
import json
import sys

target, value = sys.argv[1], sys.argv[2]
steps = [
    {"wait_for": "set_ca_slave_delay[0x220]:", "send": value, "send_enter": True, "timeout_seconds": 20},
]
with open(target, "w", encoding="utf-8") as handle:
    handle.write(json.dumps(steps, ensure_ascii=False, indent=2) + "\n")
PY
}

write_combined_serial_log() {
    local value="$1" boot_log="${2:-}" workload_log="${3:-}"
    local started_at="${4:-unknown}" finished_at="${5:-unknown}" status="${6:-unknown}"
    local target="$RESULTS_DIR/value-$value-r${CURRENT_ROUND}-serial.log"
    {
        echo "============================================================"
        echo " ca_slave_delay value: $value  round: $CURRENT_ROUND"
        echo " status: $status"
        echo " started_at: $started_at"
        echo " finished_at: $finished_at"
        echo "============================================================"
        if [[ -n "$boot_log" && -f "$boot_log" ]]; then
            echo "----- power-on / boot phase serial -----"
            cat "$boot_log"
        fi
        if [[ -n "$workload_log" && -f "$workload_log" ]]; then
            echo "----- post-login workload phase serial -----"
            cat "$workload_log"
        fi
        echo "----- end of value $value round $CURRENT_ROUND serial -----"
    } > "$target"
}

build_value_serial_log() {
    local value="$1"
    local target="$RESULTS_DIR/value-$value-serial.log"
    {
        echo "============================================================"
        echo " ca_slave_delay value: $value  (rounds: $ROUNDS_PER_VALUE)"
        echo " generated_at: $(now_iso_utc)"
        echo "============================================================"
        for ((r = 1; r <= ROUNDS_PER_VALUE; r++)); do
            echo ""
            echo "########## round $r / $ROUNDS_PER_VALUE ##########"
            local rlog="$RESULTS_DIR/value-$value-r$r-serial.log"
            if [[ -f "$rlog" ]]; then
                cat "$rlog"
            else
                echo "(round $r serial log missing)"
            fi
        done
        echo "----- end of value $value (all rounds) -----"
    } > "$target"
}

REMOTE_MONITOR_SCRIPT='test_cmd=$1; log=$2; interval=$3; start=$(date +%s); last=$start; printf "=== monitor start %s ===\n" "$(date "+%Y-%m-%dT%H:%M:%S%z")"; ( eval "$test_cmd" > "$log" 2>&1; rc=$?; printf "%s" "$rc" > "$log.rc"; exit "$rc" ) & child=$!; while kill -0 "$child" 2>/dev/null; do now=$(date +%s); if [ $((now-last)) -ge "$interval" ]; then printf "=== ps %s elapsed=%ss ===\n" "$(date "+%Y-%m-%dT%H:%M:%S%z")" "$((now-start))"; ps -o pid,ppid,stat,etime,args -p "$child" 2>/dev/null || true; ps -ef 2>/dev/null | grep -E "memtester|run\\.sh" | grep -v grep || true; last=$now; fi; sleep 5; done; wait "$child"; rc=$?; printf "=== test output (%s) ===\n" "$log"; cat "$log" 2>/dev/null || true; printf "=== test exit=%s ===\n" "$rc"; exit "$rc"'

HARNESS_ABORT=0
LAST_STATUS=""
LAST_REASON=""
LAST_DURATION=0
CURRENT_ROUND=1
ROUND_START_EPOCH=0
ROUND_STARTED_AT=""

now_iso_utc() {
    date -u +"%Y-%m-%dT%H:%M:%SZ"
}

run_test_for_value() {
    local value="$1"
    local boot_log="${2:-}"
    local out_file="$RESULTS_DIR/value-$value-r${CURRENT_ROUND}.log"
    local remote_log="/tmp/ca-slave-delay-memtester-$value-r${CURRENT_ROUND}-$RUN_TS.log"
    local remote_command
    remote_command="sh -c $(printf '%q' "$REMOTE_MONITOR_SCRIPT") sh $(printf '%q' "$TEST_COMMAND") $(printf '%q' "$remote_log") $(printf '%q' "$MONITOR_INTERVAL")"

    local rc=0
    local exec_pid tail_pid
    local workload_started_at workload_finished_at workload_start_epoch workload_finish_epoch workload_duration
    local finished_at round_duration
    local exec_env=(
        "DUT_CONTROL_EXEC_MODE=pyserial"
        "DUT_CONTROL_SERIAL_IDLE_PROBE_SECONDS=$MONITOR_INTERVAL"
        "DUT_CONTROL_SERIAL_IDLE_PROBE_RESPONSE_SECONDS=$PROBE_RESPONSE_TIMEOUT"
        "DUT_EXEC_MAX_WAIT=$EXEC_TIMEOUT"
    )

    : > "$out_file"
    workload_started_at="$(now_iso_utc)"
    workload_start_epoch="$(date +%s)"

    local use_setsid=0 hung=0
    set +e
    if command -v setsid >/dev/null 2>&1; then
        use_setsid=1
        env "${exec_env[@]}" setsid bash -c '
            "$1" --config "$2" exec --command "$3" 2>&1 | python3 "$4"
            exit ${PIPESTATUS[0]}
        ' _ "$DUT_CONTROL_SCRIPT" "$RESOLVED_CONFIG" "$remote_command" "$SCRIPT_DIR/serial-timestamp.py" \
            >"$out_file" 2>&1 &
    else
        env "${exec_env[@]}" bash -c '
            "$1" --config "$2" exec --command "$3" 2>&1 | python3 "$4"
            exit ${PIPESTATUS[0]}
        ' _ "$DUT_CONTROL_SCRIPT" "$RESOLVED_CONFIG" "$remote_command" "$SCRIPT_DIR/serial-timestamp.py" \
            >"$out_file" 2>&1 &
    fi
    exec_pid=$!
    tail -n +1 -f --pid="$exec_pid" "$out_file" 2>/dev/null &
    tail_pid=$!

    local monitor_seen=0 ps_seen=0 last_ps_epoch poll_interval=1
    last_ps_epoch="$(date +%s)"
    while kill -0 "$exec_pid" 2>/dev/null; do
        if [[ "$monitor_seen" -eq 0 ]] && grep -Fq "=== monitor start" "$out_file" 2>/dev/null; then
            monitor_seen=1
            last_ps_epoch="$(date +%s)"
        fi
        if [[ "$monitor_seen" -eq 1 ]]; then
            local current_ps now_epoch
            current_ps="$(grep -Fc "=== ps " "$out_file" 2>/dev/null || true)"
            if [[ "$current_ps" -gt "$ps_seen" ]]; then
                ps_seen="$current_ps"
                last_ps_epoch="$(date +%s)"
            fi
            now_epoch="$(date +%s)"
            if [[ $((now_epoch - last_ps_epoch)) -ge $((MONITOR_INTERVAL + PS_HEARTBEAT_GRACE)) ]]; then
                echo "[ps-heartbeat-watchdog] no ps heartbeat for $((now_epoch - last_ps_epoch))s (interval=${MONITOR_INTERVAL}s, grace=${PS_HEARTBEAT_GRACE}s); treating DUT as hung" >&2
                hung=1
                if [[ "$use_setsid" -eq 1 ]]; then
                    kill -TERM -- -"$exec_pid" 2>/dev/null || true
                else
                    kill -TERM "$exec_pid" 2>/dev/null || true
                fi
                sleep 2
                if [[ "$use_setsid" -eq 1 ]]; then
                    kill -KILL -- -"$exec_pid" 2>/dev/null || true
                else
                    kill -KILL "$exec_pid" 2>/dev/null || true
                fi
                break
            fi
        fi
        sleep "$poll_interval"
    done
    wait "$exec_pid" 2>/dev/null
    rc=$?
    kill "$tail_pid" 2>/dev/null || true
    wait "$tail_pid" 2>/dev/null || true
    set -e
    if [[ "$hung" -eq 1 ]]; then
        rc=124
    fi

    workload_finished_at="$(now_iso_utc)"
    workload_finish_epoch="$(date +%s)"
    workload_duration=$((workload_finish_epoch - workload_start_epoch))
    finished_at="$(now_iso_utc)"
    round_duration=$((workload_finish_epoch - ROUND_START_EPOCH))

    local status reason
    local workload_rc="$rc"
    local saw_done_marker=0
    local marker_rc=""
    # dut-control exec 在远端命令结束后会打印 DUT_CONTROL_DONE_<hash>:<rc>。
    # 有该标记说明远端命令确实执行完成，其 rc 是负载自身退出码；无标记且 rc 为
    # 2/64 才可能是 dut-control 自身的参数/能力错误。否则会把负载返回码 2
    # （例如 DUT 根文件系统转只读导致监控脚本写 .rc 失败）误判为控制错误并中止
    # 整个扫描，违反“异常记 fail 并继续”的约定。
    # 注意：串口会回显下发命令行，其中含有字面量 "DUT_CONTROL_DONE_<hash>:%s"，
    # 这不是真实完成标记（冒号后是 %s 而非数字）。因此只用带数字 rc 的正则匹配，
    # 且用 `|| true` 兜底，避免无匹配时因 set -euo pipefail 直接退出 1。
    marker_rc="$(grep -oE 'DUT_CONTROL_DONE_[0-9a-fA-F]+:[0-9]+' "$out_file" 2>/dev/null | tail -1 | sed 's/.*://' || true)"
    if [[ -n "$marker_rc" ]]; then
        saw_done_marker=1
        workload_rc="$marker_rc"
    fi
    if [[ "$hung" -eq 1 ]]; then
        status="fail"; reason="ps_heartbeat_timeout"
    elif grep -Fq "[serial-idle-probe] no serial response" "$out_file"; then
        status="fail"; reason="serial_idle_probe_no_response"
    elif grep -Fq "$FAILURE_MARKER" "$out_file"; then
        status="fail"; reason="failure_marker"
    elif grep -qE "EXT4-fs error|SQUASHFS error|Read-only file system" "$out_file"; then
        status="fail"; reason="dut_io_error"
    elif [[ "$workload_rc" -eq 0 ]]; then
        status="pass"; reason="completed"
    elif [[ "$workload_rc" -eq 2 || "$workload_rc" -eq 64 ]] && [[ "$saw_done_marker" -eq 0 ]]; then
        status="error"; reason="dut_control_error"
    else
        status="fail"; reason="workload_exit_$workload_rc"
    fi

    append_attempt_record "$value" "$status" "$workload_rc" "$out_file" "$reason" \
        "$ROUND_STARTED_AT" "$finished_at" "$round_duration" "$workload_duration"
    write_combined_serial_log "$value" "$boot_log" "$out_file" \
        "$ROUND_STARTED_AT" "$finished_at" "$status"
    echo "[value $value round $CURRENT_ROUND] $status (exec rc=$workload_rc, 运行 ${workload_duration}s, reason=$reason) -> $out_file"
    LAST_STATUS="$status"
    LAST_REASON="$reason"
    LAST_DURATION="$round_duration"
}

round_pass_total=0
round_fail_total=0
round_error_total=0
value_pass_total=0
value_fail_total=0
value_error_total=0
idx=0
for value in "${VALUES[@]}"; do
    idx=$((idx + 1))
    value_round_pass=0
    value_round_fail=0
    value_round_error=0
    value_total_duration=0
    value_round_lines=()
    fwtest_item_start "$value" "$idx" "$TOTAL"
    for ((rnd = 1; rnd <= ROUNDS_PER_VALUE; rnd++)); do
        CURRENT_ROUND="$rnd"
        ROUND_START_EPOCH="$(date +%s)"
        ROUND_STARTED_AT="$(now_iso_utc)"
        echo ""
        fwtest_round_start "$value" "$rnd" "$ROUNDS_PER_VALUE"
        boot_log=""
        do_boot=1
        boot_action=()
        interactions_file="$(mktemp)"
        write_interactions_file "$value" "$interactions_file"
        cp "$interactions_file" "$RESULTS_DIR/value-$value-r$rnd-interactions.json"
        if [[ "$REFLASH_BEFORE_EACH" -eq 1 ]]; then
            echo "[value $value round $rnd] 重新烧录固件、冷启动并注入 $value ..."
            boot_log="$RESULTS_DIR/value-$value-r$rnd-boot.log"
            boot_action=(prepare --firmware "$FIRMWARE_PATH" --pre-ready-interactions "$interactions_file")
        elif [[ "$idx" -gt 1 || "$rnd" -gt 1 || "$REBOOT_BEFORE_FIRST" -eq 1 ]]; then
            echo "[value $value round $rnd] 冷重启并注入 $value ..."
            boot_log="$RESULTS_DIR/value-$value-r$rnd-boot.log"
            boot_action=(reboot --mode cold --pre-ready-interactions "$interactions_file")
        else
            do_boot=0
            rm -f "$interactions_file"
            echo "[value $value round $rnd] 首次启动已就绪，直接执行测试 ..."
        fi

        if [[ "$do_boot" -eq 1 ]]; then
            reboot_rc=0
            set +e
            DUT_CONTROL_REPORT_RECOVERED_BOOT_FAILURE=1 \
            DUT_CONTROL_LOG_SERIAL_SENDS=1 \
                bash "$DUT_CONTROL_SCRIPT" --config "$RESOLVED_CONFIG" \
                "${boot_action[@]}" 2>&1 | python3 "$SCRIPT_DIR/serial-timestamp.py" | tee "$boot_log"
            reboot_rc=${PIPESTATUS[0]}
            set -e
            rm -f "$interactions_file"
            round_finished_at="$(now_iso_utc)"
            round_duration=$(( $(date +%s) - ROUND_START_EPOCH ))
            if [[ "$REFLASH_BEFORE_EACH" -eq 1 ]] && ! grep -Fq "[Flash] Verify: PASS" "$boot_log"; then
                append_attempt_record "$value" "error" "$reboot_rc" "$boot_log" "firmware_flash_failed" \
                    "$ROUND_STARTED_AT" "$round_finished_at" "$round_duration" 0
                write_combined_serial_log "$value" "$boot_log" "" \
                    "$ROUND_STARTED_AT" "$round_finished_at" "error"
                echo "[value $value round $rnd] 固件烧录失败或未检测到 Verify: PASS，中止扫描。" >&2
                value_round_error=$((value_round_error + 1))
                value_total_duration=$((value_total_duration + round_duration))
                HARNESS_ABORT=1
                fwtest_round_done "$value" "$rnd" "error" "firmware_flash_failed" "$round_duration"
                break 2
            fi
            if [[ "$reboot_rc" -eq 75 ]]; then
                append_attempt_record "$value" "fail" "$reboot_rc" "$boot_log" "boot_hang_recovered" \
                    "$ROUND_STARTED_AT" "$round_finished_at" "$round_duration" 0
                write_combined_serial_log "$value" "$boot_log" "" \
                    "$ROUND_STARTED_AT" "$round_finished_at" "fail"
                echo "[value $value round $rnd] 启动注入后卡死，已由 boff+bon 恢复；该轮记 fail，继续该值剩余轮次。" >&2
                value_round_fail=$((value_round_fail + 1))
                value_round_lines+=("round $rnd: fail (boot_hang_recovered) 总耗时 ${round_duration}s")
                value_total_duration=$((value_total_duration + round_duration))
                fwtest_round_done "$value" "$rnd" "fail" "boot_hang_recovered" "$round_duration"
                continue
            fi
            if [[ "$reboot_rc" -ne 0 ]]; then
                if [[ "$reboot_rc" -eq 2 || "$reboot_rc" -eq 64 ]]; then
                    append_attempt_record "$value" "error" "$reboot_rc" "$boot_log" "boot_error" \
                        "$ROUND_STARTED_AT" "$round_finished_at" "$round_duration" 0
                    write_combined_serial_log "$value" "$boot_log" "" \
                        "$ROUND_STARTED_AT" "$round_finished_at" "error"
                    echo "[value $value round $rnd] 冷启动调用错误 (rc=$reboot_rc)，中止扫描。" >&2
                    value_round_error=$((value_round_error + 1))
                    value_total_duration=$((value_total_duration + round_duration))
                    HARNESS_ABORT=1
                    fwtest_round_done "$value" "$rnd" "error" "boot_error" "$round_duration"
                    break 2
                fi
                append_attempt_record "$value" "fail" "$reboot_rc" "$boot_log" "boot_failed" \
                    "$ROUND_STARTED_AT" "$round_finished_at" "$round_duration" 0
                write_combined_serial_log "$value" "$boot_log" "" \
                    "$ROUND_STARTED_AT" "$round_finished_at" "fail"
                echo "[value $value round $rnd] 烧录后启动/登录失败；该轮记 fail，继续该值剩余轮次 (rc=$reboot_rc)。" >&2
                value_round_fail=$((value_round_fail + 1))
                value_round_lines+=("round $rnd: fail (boot_failed rc=$reboot_rc) 总耗时 ${round_duration}s")
                value_total_duration=$((value_total_duration + round_duration))
                fwtest_round_done "$value" "$rnd" "fail" "boot_failed" "$round_duration"
                continue
            fi
        fi

        run_test_for_value "$value" "$boot_log"
        case "$LAST_STATUS" in
            pass)  value_round_pass=$((value_round_pass + 1)); value_round_lines+=("round $rnd: pass (completed) 总耗时 ${LAST_DURATION}s") ;;
            fail)  value_round_fail=$((value_round_fail + 1)); value_round_lines+=("round $rnd: fail (${LAST_REASON}) 总耗时 ${LAST_DURATION}s") ;;
            error) value_round_error=$((value_round_error + 1)); value_round_lines+=("round $rnd: error (${LAST_REASON}) 总耗时 ${LAST_DURATION}s"); HARNESS_ABORT=1 ;;
        esac
        value_total_duration=$((value_total_duration + LAST_DURATION))
        fwtest_round_done "$value" "$rnd" "$LAST_STATUS" "$LAST_REASON" "$LAST_DURATION"
        if [[ "$HARNESS_ABORT" -eq 1 ]]; then
            break 2
        fi
    done

    round_pass_total=$((round_pass_total + value_round_pass))
    round_fail_total=$((round_fail_total + value_round_fail))
    round_error_total=$((round_error_total + value_round_error))
    if [[ "$value_round_error" -gt 0 ]]; then
        value_final="error"; value_error_total=$((value_error_total + 1))
    elif [[ "$value_round_pass" -eq "$ROUNDS_PER_VALUE" && "$value_round_fail" -eq 0 ]]; then
        value_final="pass"; value_pass_total=$((value_pass_total + 1))
    else
        value_final="fail"; value_fail_total=$((value_fail_total + 1))
    fi
    fwtest_item_done "$value" "$value_final" "$value_round_pass" "$value_round_fail" \
        "$value_round_error" "$ROUNDS_PER_VALUE" "$value_total_duration"
    build_value_serial_log "$value"
    echo ""
    echo "===== 值 $value 汇总: 最终 $value_final | pass=$value_round_pass fail=$value_round_fail error=$value_round_error (共 $ROUNDS_PER_VALUE 轮) ====="
    if [[ "${#value_round_lines[@]}" -gt 0 ]]; then
        for line in "${value_round_lines[@]}"; do
            echo "    $line"
        done
    fi
done

overall_status="succeeded"
if [[ "$HARNESS_ABORT" -eq 1 ]]; then
    overall_status="aborted"
elif [[ "$value_fail_total" -gt 0 || "$value_error_total" -gt 0 ]]; then
    overall_status="completed_with_failures"
fi

python3 - "$ATTEMPTS_JSONL" "$SUMMARY_PATH" "$overall_status" "$TOTAL" "$ROUNDS_PER_VALUE" <<'PY'
import json
import sys
from collections import OrderedDict
from pathlib import Path

attempts_path = Path(sys.argv[1])
summary_path = Path(sys.argv[2])
overall_status = sys.argv[3]
total_values = int(sys.argv[4])
rounds_per_value = int(sys.argv[5])

attempts = []
if attempts_path.is_file():
    with attempts_path.open(encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if line:
                attempts.append(json.loads(line))

by_value = OrderedDict()
for item in attempts:
    by_value.setdefault(item["value"], []).append(item)

values = {}
value_details = {}
round_pass = round_fail = round_error = 0
values_pass = values_fail = values_error = 0
for value, rounds in by_value.items():
    rounds_sorted = sorted(rounds, key=lambda x: x.get("round", 0))
    p = sum(1 for r in rounds_sorted if r.get("status") == "pass")
    f = sum(1 for r in rounds_sorted if r.get("status") == "fail")
    e = sum(1 for r in rounds_sorted if r.get("status") == "error")
    round_pass += p
    round_fail += f
    round_error += e
    if e > 0:
        final = "error"
        values_error += 1
    elif p == rounds_per_value and f == 0:
        final = "pass"
        values_pass += 1
    else:
        final = "fail"
        values_fail += 1
    values[value] = final
    first_non_pass_reason = next(
        (r.get("reason", "") for r in rounds_sorted if r.get("status") != "pass"),
        "completed",
    )
    value_details[value] = {
        "status": final,
        "pass_count": p,
        "fail_count": f,
        "error_count": e,
        "reason": first_non_pass_reason,
        "exit_code": rounds_sorted[0].get("exit_code", 0) if rounds_sorted else 0,
        "duration_seconds": sum(int(r.get("duration_seconds", 0)) for r in rounds_sorted),
        "workload_duration_seconds": sum(
            int(r.get("workload_duration_seconds", 0)) for r in rounds_sorted
        ),
        "rounds": [
            {
                "round": r.get("round"),
                "status": r.get("status"),
                "reason": r.get("reason"),
                "exit_code": r.get("exit_code"),
                "duration_seconds": r.get("duration_seconds"),
                "workload_duration_seconds": r.get("workload_duration_seconds"),
            }
            for r in rounds_sorted
        ],
    }

failed_values = [v for v, s in values.items() if s in ("fail", "error")]

payload = {
    "schema_version": 3,
    "status": overall_status,
    "rounds_per_value": rounds_per_value,
    "total": total_values,
    "executed": len(by_value),
    "pass_count": values_pass,
    "fail_count": values_fail,
    "error_count": values_error,
    "values_passed": values_pass,
    "values_failed": values_fail,
    "values_error": values_error,
    "round_pass_count": round_pass,
    "round_fail_count": round_fail,
    "round_error_count": round_error,
    "failed_values": failed_values,
    "values": values,
    "value_details": value_details,
}
summary_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n")
PY

echo ""
echo "============================================================"
echo " ca_slave_delay 参数扫描完成"
echo "  结果目录:   $RESULTS_DIR"
echo "  摘要文件:   $SUMMARY_PATH"
python3 - "$SUMMARY_PATH" <<'PY'
import json
import sys
from pathlib import Path

d = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
print(f"  状态:       {d.get('status')}")
print(f"  每值轮数:   {d.get('rounds_per_value')}")
print(f"  值总数:     {d.get('total')}  (已执行值 {d.get('executed')})")
print(
    "  值 pass/fail/error: "
    f"{d.get('values_passed')}/{d.get('values_failed')}/{d.get('values_error')}"
)
print(
    "  轮 pass/fail/error: "
    f"{d.get('round_pass_count')}/{d.get('round_fail_count')}/{d.get('round_error_count')}"
)
print("  逐值结果 (值 最终 pass/fail/error 总耗时 负载耗时):")
for value, detail in d.get("value_details", {}).items():
    print(
        "    {value}  {final:<5}  {p}/{f}/{e}  总耗时={dur}s 负载={wl}s".format(
            value=value,
            final=detail.get("status", ""),
            p=detail.get("pass_count", 0),
            f=detail.get("fail_count", 0),
            e=detail.get("error_count", 0),
            dur=detail.get("duration_seconds", 0),
            wl=detail.get("workload_duration_seconds", 0),
        )
    )
PY
echo "============================================================"

if [[ "$HARNESS_ABORT" -eq 1 ]]; then
    exit 2
fi
if [[ "$value_fail_total" -gt 0 || "$value_error_total" -gt 0 ]]; then
    exit 1
fi
exit 0
