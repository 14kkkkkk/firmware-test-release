#!/bin/bash
# Segment 1 of the DDR stream split (OpenSpec 7.3).
# Builds the remote execution payload (PAYLOAD_DIR) from node topology + rounds
# spec. It preserves the archive test semantics while keeping transport,
# credentials, privilege escalation, and hardware lifecycle behind dut-control.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

NODE_FILE="${1:-}"
PLAN_FILE="${2:-}"
CONFIG_FILE="${3:-}"
PAYLOAD_DIR="${4:-}"
DUT_CONTROL_SCRIPT="${DDR_DUT_CONTROL_SCRIPT:-$SCRIPT_DIR/dut-control.sh}"

if [[ -z "$NODE_FILE" || -z "$PLAN_FILE" || -z "$CONFIG_FILE" || -z "$PAYLOAD_DIR" ]]; then
    echo "用法: $0 <node_topology.json> <rounds_spec.json> <config_file> <payload_dir>" >&2
    exit 1
fi

if [[ ! -f "$NODE_FILE" ]]; then
    echo "错误: node topology 文件不存在: $NODE_FILE" >&2
    exit 1
fi

if [[ ! -f "$PLAN_FILE" ]]; then
    echo "错误: round 规格文件不存在: $PLAN_FILE" >&2
    exit 1
fi

require_command python3
require_command mkdir

# normalize_remote_workdir / validate_remote_workdir are payload-build-local
# safety helpers; they are NOT part of the 7.2 root helper surface
# (scripts/common.sh) and are intentionally defined here, matching the archive
# baseline (archive lines 93-134).
normalize_remote_workdir() {
    local remote_dir="$1"
    if [[ "$remote_dir" == */ ]]; then
        remote_dir="${remote_dir%/}"
    fi
    printf '%s\n' "$remote_dir"
}

validate_remote_workdir() {
    local remote_dir="$1"

    if [[ -z "$remote_dir" ]]; then
        echo "错误: WORKDIR_REMOTE 不能为空" >&2
        exit 1
    fi
    if [[ "$remote_dir" == /* ]]; then
        echo "错误: WORKDIR_REMOTE 必须是安全的相对目录，不能使用绝对路径: $remote_dir" >&2
        exit 1
    fi
    if [[ "$remote_dir" == */ ]]; then
        echo "错误: WORKDIR_REMOTE 必须是安全的相对目录，不能以路径分隔符结尾: $remote_dir" >&2
        exit 1
    fi

    local old_ifs="$IFS"
    local -a parts=()
    IFS='/'
    read -r -a parts <<<"$remote_dir"
    IFS="$old_ifs"

    local part
    for part in "${parts[@]}"; do
        if [[ -z "$part" || "$part" == "." || "$part" == ".." ]]; then
            echo "错误: WORKDIR_REMOTE 必须是安全的相对目录，不能包含空段、'.' 或 '..': $remote_dir" >&2
            exit 1
        fi
        if [[ ! "$part" =~ ^[A-Za-z0-9._-]+$ ]]; then
            echo "错误: WORKDIR_REMOTE 仅允许字母、数字、点、下划线、短横线和路径分隔符: $remote_dir" >&2
            exit 1
        fi
    done
}

RUN_TS="${RUN_TS:-$(date -u +"%Y%m%d-%H%M%S")-$$-$(head -c 3 /dev/urandom | od -An -tx1 | tr -d ' \n')}"
WORKDIR_LOCAL="${WORKDIR_LOCAL:-$PAYLOAD_DIR/..}"
# Keep the default relative to the remote login directory so scp can use it directly.
DEFAULT_WORKDIR_REMOTE='ddr-test'
WORKDIR_REMOTE="${WORKDIR_REMOTE:-$DEFAULT_WORKDIR_REMOTE}"
WORKDIR_REMOTE="$(normalize_remote_workdir "$WORKDIR_REMOTE")"
validate_remote_workdir "$WORKDIR_REMOTE"
RESULTS_PARENT_DIR="${RESULTS_PARENT_DIR:-$PAYLOAD_DIR/../ret}"
RESULTS_DIR_LOCAL="$RESULTS_PARENT_DIR/$RUN_TS"

if [[ -d "$RESULTS_DIR_LOCAL" ]] && [[ -n "$(find "$RESULTS_DIR_LOCAL" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
    echo "错误: 结果目录已存在且非空，疑似复用了相同 RUN_TS: $RESULTS_DIR_LOCAL" >&2
    exit 1
fi

mkdir -p "$WORKDIR_LOCAL" "$RESULTS_DIR_LOCAL"

FETCH_ROOT="$WORKDIR_LOCAL/fetch"
mkdir -p "$PAYLOAD_DIR" "$FETCH_ROOT"

NODE_SUMMARY_PATH="$PAYLOAD_DIR/node-topology.summary.json"
echo "[Preflight] 解析 node 拓扑..."
parse-node-topology.sh "$NODE_FILE" > "$NODE_SUMMARY_PATH"
echo "[Preflight] 探测远端运行时 CPU 集..."
# 该探测需要"命令的干净 stdout"，必须走 SSH 会话而非 pyserial 流式输出；
# pyserial 会透传整段登录会话流，污染 RUNTIME_CPU_SET_RAW 解析。
if ! RUNTIME_CPU_SET_OUTPUT=$(DUT_CONTROL_EXEC_MODE=ssh "$DUT_CONTROL_SCRIPT" --config "$CONFIG_FILE" exec \
    --command "cat /sys/devices/system/cpu/online"); then
    echo "错误: 无法通过 DUT control 获取远端运行时 CPU 集" >&2
    exit 1
fi

RUNTIME_CPU_SET_RAW=$(printf '%s' "$RUNTIME_CPU_SET_OUTPUT" | tr -d '[:space:]')
if [[ -z "$RUNTIME_CPU_SET_RAW" ]]; then
    echo "错误: 无法获取远端运行时 CPU 集" >&2
    exit 1
fi
if [[ ! "$RUNTIME_CPU_SET_RAW" =~ ^[0-9,-]+$ ]]; then
    echo "错误: 远端运行时 CPU 集格式无效: $RUNTIME_CPU_SET_OUTPUT" >&2
    exit 1
fi

$PYTHON_BIN - "$SCRIPT_DIR" "$NODE_SUMMARY_PATH" "$NODE_FILE" "$PLAN_FILE" "$CONFIG_FILE" "$PAYLOAD_DIR" "$FETCH_ROOT" "$WORKDIR_REMOTE" "$RUNTIME_CPU_SET_RAW" <<'PY'
import json
import os
import re
import shlex
import sys
from pathlib import Path

script_dir = Path(sys.argv[1])
node_summary_path = Path(sys.argv[2])
node_path = Path(sys.argv[3])
plan_path = Path(sys.argv[4])
config_path = Path(sys.argv[5])
payload_dir = Path(sys.argv[6])
fetch_root = Path(sys.argv[7])
workdir_remote = sys.argv[8]
runtime_cpu_set_raw = sys.argv[9]
sys.path.insert(0, str((script_dir / "lib").resolve()))

from ddr_schema_validator import ValidationError, parse_cpu_set as parse_runtime_cpu_set, validate_runtime_cpu_coverage  # noqa: E402
from runtime_config_loader import ConfigLoadError, load_config_file  # noqa: E402

def fail(message: str) -> None:
    raise SystemExit(message)

def load_json(path: Path) -> dict:
    try:
        with path.open(encoding="utf-8") as handle:
            return json.load(handle)
    except FileNotFoundError:
        fail(f"missing file: {path}")
    except json.JSONDecodeError as exc:
        fail(f"invalid json in {path}: {exc}")

def slugify(value: str) -> str:
    value = value.strip().lower()
    value = re.sub(r"[^a-z0-9]+", "-", value)
    value = re.sub(r"-{2,}", "-", value).strip("-")
    return value or "round"

def shell_quote(value) -> str:
    return shlex.quote("" if value is None else str(value))

def parse_bool(value, *, default=None):
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    if isinstance(value, str):
        lowered = value.strip().lower()
        if lowered in {"1", "true", "yes", "on"}:
            return True
        if lowered in {"0", "false", "no", "off"}:
            return False
    fail(f"expected boolean value, got {value!r}")

def require_mapping(obj, key, ctx):
    if key not in obj or obj[key] is None:
        fail(f"missing required field {ctx}.{key}")
    value = obj[key]
    if not isinstance(value, dict):
        fail(f"expected object at {ctx}.{key}")
    return value

def require_string(obj, key, ctx):
    if key not in obj or obj[key] is None:
        fail(f"missing required field {ctx}.{key}")
    value = obj[key]
    if not isinstance(value, str) or not value.strip():
        fail(f"expected non-empty string at {ctx}.{key}")
    return value.strip()

def require_int(obj, key, ctx):
    if key not in obj or obj[key] is None:
        fail(f"missing required field {ctx}.{key}")
    value = obj[key]
    if isinstance(value, bool) or not isinstance(value, int):
        fail(f"expected integer at {ctx}.{key}")
    return value

def require_safe_dir_name(obj, key, ctx):
    value = require_string(obj, key, ctx)
    if value in {".", ".."}:
        fail(f"{ctx}.{key} must be a safe directory name")
    if "/" in value or "\\" in value:
        fail(f"{ctx}.{key} must not contain path separators")
    if not re.fullmatch(r"[A-Za-z0-9._-]+", value):
        fail(f"{ctx}.{key} must contain only letters, digits, dot, underscore, and dash")
    return value

def load_config() -> dict:
    try:
        return load_config_file(
            config_path,
            board_farm_place=os.environ.get("BOARD_FARM_PLACE", "").strip() or None,
        )
    except ConfigLoadError as exc:
        fail(str(exc))

def parse_cpu_set(affinity: str) -> set[int]:
    if not isinstance(affinity, str) or not affinity.strip():
        fail("affinity must be a non-empty string")
    cpus: set[int] = set()
    for raw_part in affinity.split(","):
        part = raw_part.strip()
        if not part:
            fail(f"invalid empty affinity chunk in {affinity!r}")
        if "-" in part:
            start, end = part.split("-", 1)
            try:
                start_val = int(start.strip())
                end_val = int(end.strip())
            except ValueError:
                fail(f"invalid affinity range: {part}")
            if start_val > end_val:
                fail(f"invalid affinity range order: {part}")
            cpus.update(range(start_val, end_val + 1))
        else:
            try:
                cpus.add(int(part))
            except ValueError:
                fail(f"invalid affinity value: {part}")
    return cpus

def compress_cpu_set(cpus: set[int]) -> str:
    if not cpus:
        return ""
    values = sorted(cpus)
    ranges = []
    start = prev = values[0]
    for cpu in values[1:]:
        if cpu == prev + 1:
            prev = cpu
            continue
        ranges.append((start, prev))
        start = prev = cpu
    ranges.append((start, prev))
    parts = []
    for start, end in ranges:
        parts.append(str(start) if start == end else f"{start}-{end}")
    return ",".join(parts)

def build_round_command(binary_name: str, affinity: str, omp_num_threads: int) -> str:
    return (
        f"OMP_NUM_THREADS={omp_num_threads} "
        f"GOMP_CPU_AFFINITY={affinity} "
        f"numactl -C {affinity} ./{binary_name}"
    )

def format_metric_label(value):
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        if value.is_integer():
            return str(int(value))
        return format(value, ".15g")
    return str(value)

def compute_label_offsets(records):
    if not records:
        return {}

    sorted_records = sorted(records, key=lambda item: (item["x_value"], item["order"]))
    label_positions = {}
    offsets = [14, -14, 22, -22, 30, -30, 38, -38]
    for idx, item in enumerate(sorted_records):
        prev_value = sorted_records[idx - 1]["value"] if idx > 0 else None
        next_value = sorted_records[idx + 1]["value"] if idx + 1 < len(sorted_records) else None
        nearest_gap = None
        for neighbor in (prev_value, next_value):
            if neighbor is None:
                continue
            gap = abs(item["value"] - neighbor)
            nearest_gap = gap if nearest_gap is None else min(nearest_gap, gap)

        if nearest_gap is None:
            offset = 14
        elif nearest_gap < max(1.0, abs(item["value"]) * 0.02):
            offset = offsets[idx % len(offsets)]
        else:
            offset = 14 if idx % 2 == 0 else -14

        label_positions[item["round_id"]] = {
            "value": item["value"],
            "offset": offset,
        }

    return label_positions

def resolve_plan(plan: dict, config: dict, node_topology: dict) -> dict:
    allowed_cpus: set[int] = node_topology["allowed_cpus"]

    binary_path = plan.get("binary") or plan.get("binary_path") or "ddr_testfile/stream-test.elf"
    if not isinstance(binary_path, str) or not binary_path.strip():
        fail("binary_path must be a non-empty string")
    binary_path = binary_path.strip()
    binary_name = Path(binary_path).name

    local_results_name = plan.get("results_dir_name") or "results"
    if not isinstance(local_results_name, str) or not local_results_name.strip():
        fail("results_dir_name must be a non-empty string")
    local_results_name = require_safe_dir_name({"results_dir_name": local_results_name}, "results_dir_name", "plan")

    # Support affinity_list: semicolon-separated affinity strings
    affinity_list = plan.get("affinity_list")
    rounds = plan.get("rounds")

    if affinity_list and not rounds:
        # Auto-generate rounds from affinity_list
        if not isinstance(affinity_list, str) or not affinity_list.strip():
            fail("affinity_list must be a non-empty string")
        affinities = [a.strip() for a in affinity_list.split(";") if a.strip()]
        rounds = []
        for idx, aff in enumerate(affinities):
            # Calculate OMP_NUM_THREADS from affinity string
            # Supports formats: "0", "0-7", "0-7,16-19"
            round_cpus = parse_cpu_set(aff)
            canonical_affinity = compress_cpu_set(round_cpus)
            if canonical_affinity != aff:
                fail(
                    f"affinity_list entry {aff!r} must be canonical (sorted, merged, no overlaps); "
                    f"equivalent but non-canonical strings may be rejected. "
                    f"Expected {canonical_affinity}"
                )
            cpu_count = len(round_cpus)
            if not round_cpus.issubset(allowed_cpus):
                fail(f"affinity {aff!r} uses CPUs outside the provided node topology")
            rounds.append({
                "name": f"cpu-{canonical_affinity}",
                "series": "progressive",
                "affinity": canonical_affinity,
                "omp_num_threads": cpu_count,
                "background": False
            })

    if not isinstance(rounds, list) or not rounds:
        fail("rounds must be a non-empty array (or provide affinity_list)")

    metrics = plan.get("metrics")
    if not isinstance(metrics, list) or not metrics:
        fail("metrics must be a non-empty array")

    chart = require_mapping(plan, "chart", "plan")
    chart_x_axis = require_string(chart, "x_axis", "chart")
    chart_y_metric = require_string(chart, "y_metric", "chart")
    chart_mode = chart.get("mode", "combined")
    if chart_mode not in {"combined", "per_series"}:
        fail("chart.mode must be combined or per_series")

    background = require_mapping(plan, "background", "plan")
    background_mode = require_string(background, "mode", "background")

    normalized_rounds = []
    for index, round_item in enumerate(rounds):
        if not isinstance(round_item, dict):
            fail(f"expected round object at rounds[{index}]")
        ctx = f"rounds[{index}]"
        round_name = require_string(round_item, "name", ctx)
        round_series = round_item.get("series")
        if round_series is not None and (not isinstance(round_series, str) or not round_series.strip()):
            fail(f"expected non-empty string at {ctx}.series")
        round_series = round_series.strip() if isinstance(round_series, str) else round_name
        round_background = parse_bool(round_item.get("background"), default=None)
        round_command = round_item.get("command")
        if round_command is not None and (not isinstance(round_command, str) or not round_command.strip()):
            fail(f"expected non-empty string at {ctx}.command")
        affinity = round_item.get("affinity")
        if affinity is not None and (not isinstance(affinity, str) or not affinity.strip()):
            fail(f"expected non-empty string at {ctx}.affinity")
        omp_num_threads = round_item.get("omp_num_threads")
        if omp_num_threads is not None and (isinstance(omp_num_threads, bool) or not isinstance(omp_num_threads, int)):
            fail(f"expected integer at {ctx}.omp_num_threads")

        if affinity is None or omp_num_threads is None:
            fail(f"{ctx} requires both affinity and omp_num_threads")
        if round_command is None:
            round_command = build_round_command(binary_name, affinity, omp_num_threads)

        round_cpus = parse_cpu_set(affinity)
        canonical_affinity = compress_cpu_set(round_cpus)
        if canonical_affinity != affinity:
            fail(
                f"{ctx}.affinity must be canonical (sorted, merged, no overlaps); "
                f"equivalent but non-canonical strings may be rejected. "
                f"Expected {canonical_affinity}"
            )
        if not round_cpus.issubset(allowed_cpus):
            fail(f"{ctx}.affinity uses CPUs outside the provided node topology")
        if len(round_cpus) != omp_num_threads:
            fail(f"{ctx}.omp_num_threads does not match the affinity CPU count")
        expected_command = build_round_command(binary_name, canonical_affinity, len(round_cpus))
        if round_command != expected_command:
            fail(
                f"{ctx}.command must exactly match the canonical command derived from affinity "
                f"and thread count"
            )
        affinity = canonical_affinity
        omp_num_threads = len(round_cpus)
        round_command = expected_command

        if background_mode == "all":
            round_background = True
        elif background_mode in {"foreground", "none"}:
            round_background = False
        elif background_mode == "mixed":
            if round_background is None:
                fail(f"{ctx}.background must be set when background.mode is mixed")
        else:
            fail(f"unsupported background.mode: {background_mode}")

        if chart_x_axis not in {"GOMP_CPU_AFFINITY", "OMP_NUM_THREADS"}:
            fail("chart.x_axis must be GOMP_CPU_AFFINITY or OMP_NUM_THREADS")

        if affinity is None and chart_x_axis == "GOMP_CPU_AFFINITY":
            fail(f"{ctx}.affinity is required when chart.x_axis is GOMP_CPU_AFFINITY")
        if omp_num_threads is None and chart_x_axis == "OMP_NUM_THREADS":
            fail(f"{ctx}.omp_num_threads is required when chart.x_axis is OMP_NUM_THREADS")

        if affinity is None and chart_x_axis == "GOMP_CPU_AFFINITY" and round_command is not None:
            fail(f"{ctx}.affinity is required to populate the chosen x axis")

        if omp_num_threads is None and chart_x_axis == "OMP_NUM_THREADS" and round_command is not None:
            fail(f"{ctx}.omp_num_threads is required to populate the chosen x axis")

        if round_background is None:
            round_background = False

        round_id = f"r{index + 1:03d}-{slugify(round_name)}"
        script_name = f"{round_id}.sh"
        log_name = f"{round_id}.log"
        x_value = affinity if chart_x_axis == "GOMP_CPU_AFFINITY" else omp_num_threads

        normalized_rounds.append({
            "index": index,
            "id": round_id,
            "name": round_name,
            "series": round_series,
            "background": round_background,
            "affinity": affinity,
            "omp_num_threads": omp_num_threads,
            "command": round_command,
            "script": f"rounds/{script_name}",
            "log_file": f"{local_results_name}/rounds/{log_name}",
            "x_value": x_value,
        })

    normalized_metrics = []
    for index, metric in enumerate(metrics):
        if not isinstance(metric, dict):
            fail(f"expected metric object at metrics[{index}]")
        ctx = f"metrics[{index}]"
        name = require_string(metric, "name", ctx)
        keyword = require_string(metric, "keyword", ctx)
        value_position = require_string(metric, "value_position", ctx)
        unit = require_string(metric, "unit", ctx)
        extraction = require_mapping(metric, "extraction", ctx)
        method = require_string(extraction, "method", f"{ctx}.extraction")
        if value_position not in {"before", "after"}:
            fail(f"{ctx}.value_position must be before or after")
        if method not in {"regex", "offset"}:
            fail(f"{ctx}.extraction.method must be regex or offset")
        normalized_rule = {
            "name": name,
            "keyword": keyword,
            "value_position": value_position,
            "unit": unit,
            "extraction": {"method": method},
        }
        if method == "regex":
            pattern = require_string(extraction, "pattern", f"{ctx}.extraction")
            group = require_int(extraction, "group", f"{ctx}.extraction")
            normalized_rule["extraction"].update({"pattern": pattern, "group": group})
        else:
            offset = require_int(extraction, "offset", f"{ctx}.extraction")
            normalized_rule["extraction"].update({"offset": offset})
        normalized_metrics.append(normalized_rule)

    normalized = {
        "binary_path": binary_path,
        "binary_name": binary_name,
        "workdir_local": str(payload_dir.parent),
        "workdir_remote": workdir_remote,
        "results_dir_name": local_results_name,
        "background_mode": background_mode,
        "chart": {
            "x_axis": chart_x_axis,
            "y_metric": chart_y_metric,
            "mode": chart_mode,
        },
        "rounds": normalized_rounds,
        "metrics": normalized_metrics,
    }
    return normalized

def render_manifest_shell(data: dict) -> str:
    lines = [
        "#!/bin/bash",
        "# Auto-generated manifest for the DDR stream launcher.",
        "set -euo pipefail",
        "",
    ]
    for key, field in [
        ("ROUND_IDS", "id"),
        ("ROUND_NAMES", "name"),
        ("ROUND_SERIES", "series"),
        ("ROUND_SCRIPTS", "script"),
        ("ROUND_LOG_FILES", "log_file"),
        ("ROUND_X_VALUES", "x_value"),
    ]:
        values = " ".join(shell_quote(round_item[field]) for round_item in data["rounds"])
        lines.append(f"{key}=({values})")
    backgrounds = " ".join("1" if round_item["background"] else "0" for round_item in data["rounds"])
    lines.append(f"ROUND_BACKGROUND=({backgrounds})")
    lines.append(f"RESULTS_DIR_NAME={shell_quote(data['results_dir_name'])}")
    lines.append("")
    return "\n".join(lines)

def render_round_script(round_item: dict) -> str:
    return "\n".join([
        "#!/bin/bash",
        "set -euo pipefail",
        'SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"',
        'cd "$SCRIPT_DIR"',
        f"# round: {round_item['name']}",
        round_item["command"],
        "",
    ])

def render_launcher(data: dict) -> str:
    return "\n".join([
        "#!/bin/bash",
        "set -euo pipefail",
        'SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"',
        'source "$SCRIPT_DIR/rounds/manifest.sh"',
        'source "$SCRIPT_DIR/runtime.env"',
        'RESULT_DIR="$SCRIPT_DIR/$RESULTS_DIR_NAME"',
        'ROUND_LOG_DIR="$RESULT_DIR/rounds"',
        'rm -rf "$RESULT_DIR"',
        'mkdir -p "$ROUND_LOG_DIR"',
        ': > "$RESULT_DIR/test.log"',
        'timestamp() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }',
        'log() { printf "[%s] %s\\n" "$(timestamp)" "$*" | tee -a "$RESULT_DIR/test.log"; }',
        'set_transparent_hugepage_file() {',
        '    local thp_file="$1"',
        '    if ! echo madvise > "$thp_file"; then',
        '        log "failed to write madvise to $thp_file"',
        '        return 1',
        '    fi',
        '}',
        'configure_transparent_hugepage() {',
        '    if grep -q "\\[madvise\\]" /sys/kernel/mm/transparent_hugepage/enabled &&',
        '       grep -q "\\[madvise\\]" /sys/kernel/mm/transparent_hugepage/defrag; then',
        '        log "transparent hugepage policy already madvise, skip"',
        '        return 0',
        '    fi',
        '    if [[ "$(id -u)" != "0" ]]; then',
        '        log "DDR launcher requires a privileged DUT execution context"',
        '        return 1',
        '    fi',
        '    set_transparent_hugepage_file /sys/kernel/mm/transparent_hugepage/enabled || return 1',
        '    set_transparent_hugepage_file /sys/kernel/mm/transparent_hugepage/defrag || return 1',
        '    if ! grep -q "\\[madvise\\]" /sys/kernel/mm/transparent_hugepage/enabled; then',
        '        log "failed to set /sys/kernel/mm/transparent_hugepage/enabled to madvise"',
        '        return 1',
        '    fi',
        '    if ! grep -q "\\[madvise\\]" /sys/kernel/mm/transparent_hugepage/defrag; then',
        '        log "failed to set /sys/kernel/mm/transparent_hugepage/defrag to madvise"',
        '        return 1',
        '    fi',
        '    log "transparent hugepage policy is madvise"',
        '}',
        'log "starting DDR stream run"',
        'configure_transparent_hugepage || { log "transparent hugepage setup failed; aborting before DDR stream rounds"; exit 1; }',
        'pids=()',
        'names=()',
        'statuses=()',
        'for idx in "${!ROUND_SCRIPTS[@]}"; do',
        '    script_rel="${ROUND_SCRIPTS[$idx]}"',
        '    round_name="${ROUND_NAMES[$idx]}"',
        '    round_id="${ROUND_IDS[$idx]}"',
        '    background="${ROUND_BACKGROUND[$idx]}"',
        '    round_script="$SCRIPT_DIR/$script_rel"',
        '    round_log="$ROUND_LOG_DIR/${round_id}.log"',
        '    log "round start: $round_name"',
        '    if [[ "$background" == "1" ]]; then',
        '        bash "$round_script" >"$round_log" 2>&1 &',
        '        pids+=("$!")',
        '        names+=("$round_name")',
        '        statuses+=("pending")',
        '        log "round backgrounded: $round_name pid=$!"',
        '    else',
        '        if bash "$round_script" >"$round_log" 2>&1; then',
        '            log "round done: $round_name"',
        '        else',
        '            rc=$?',
        '            log "round failed: $round_name rc=$rc"',
        '            exit "$rc"',
        '        fi',
        '    fi',
        'done',
        'status=0',
        'for idx in "${!pids[@]}"; do',
        '    pid="${pids[$idx]}"',
        '    round_name="${names[$idx]}"',
        '    if wait "$pid"; then',
        '        log "background round done: $round_name"',
        '    else',
        '        rc=$?',
        '        log "background round failed: $round_name rc=$rc"',
        '        status="$rc"',
        '    fi',
        'done',
        'log "DDR stream run complete"',
        'exit "$status"',
        "",
    ])

config = load_config()
node_topology = load_json(node_summary_path)
if not isinstance(node_topology, dict):
    fail(f"expected object in {node_summary_path}")
if node_topology.get("schema_version") != 1:
    fail("node topology summary schema_version must be 1")
summary_nodes = node_topology.get("nodes")
if not isinstance(summary_nodes, list) or not summary_nodes:
    fail("node topology summary nodes must be a non-empty array")
allowed_cpus = node_topology.get("allowed_cpus")
if not isinstance(allowed_cpus, list):
    fail("node topology summary allowed_cpus must be a list")
try:
    runtime_cpu_set = parse_runtime_cpu_set(runtime_cpu_set_raw, "runtime_topology.available_cpus")
    validate_runtime_cpu_coverage(node_topology, runtime_cpu_set, "runtime_topology")
except ValidationError as exc:
    fail(str(exc))
node_topology["allowed_cpus"] = set(allowed_cpus)
plan = load_json(plan_path)
normalized = resolve_plan(plan, config, node_topology)
normalized["runtime_cpu_set"] = compress_cpu_set(runtime_cpu_set)

payload_dir.mkdir(parents=True, exist_ok=True)
(payload_dir / "rounds").mkdir(parents=True, exist_ok=True)
fetch_root.mkdir(parents=True, exist_ok=True)

binary_path = Path(normalized["binary_path"])
if not binary_path.is_file():
    fail(f"benchmark binary is missing: {binary_path}")

binary_copy = payload_dir / normalized["binary_name"]
binary_copy.write_bytes(binary_path.read_bytes())
binary_copy.chmod(0o755)

node_copy = payload_dir / "node-files" / node_path.name
node_copy.parent.mkdir(parents=True, exist_ok=True)
node_copy.write_text(node_path.read_text(encoding="utf-8"), encoding="utf-8")

normalized_path = payload_dir / "plan.normalized.json"
normalized_path.write_text(json.dumps(normalized, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

runtime_env = payload_dir / "runtime.env"
runtime_env.write_text(
    "\n".join([
        f"NODE_TOPOLOGY_FILE={shell_quote(str(node_copy))}",
        f"REMOTE_WORKDIR={shell_quote(normalized['workdir_remote'])}",
        f"REMOTE_PAYLOAD_DIR={shell_quote(normalized['workdir_remote'].rstrip('/') + '/payload')}",
        f"RESULTS_DIR_NAME={shell_quote(normalized['results_dir_name'])}",
        f"FETCH_ROOT={shell_quote(str(fetch_root))}",
        f"PAYLOAD_DIR={shell_quote(str(payload_dir))}",
    ]) + "\n",
    encoding="utf-8",
)

manifest_json = payload_dir / "rounds" / "manifest.json"
manifest_json.write_text(json.dumps(normalized, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

manifest_sh = payload_dir / "rounds" / "manifest.sh"
manifest_sh.write_text(render_manifest_shell(normalized) + "\n", encoding="utf-8")

for round_item in normalized["rounds"]:
    round_script = payload_dir / round_item["script"]
    round_script.write_text(render_round_script(round_item), encoding="utf-8")
    round_script.chmod(0o755)

launcher = payload_dir / "run-ddr-stream.sh"
launcher.write_text(render_launcher(normalized), encoding="utf-8")
launcher.chmod(0o755)

print(json.dumps(normalized, indent=2, ensure_ascii=False))
PY
