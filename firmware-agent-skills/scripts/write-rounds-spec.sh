#!/bin/bash
# Generate a validated rounds_spec.json from confirmed DDR planning parameters.
# Usage:
#   ./write-rounds-spec.sh <node_topology.json> <output_rounds_spec.json> [options]
#
# Common options:
#   --chart-x-axis <OMP_NUM_THREADS|GOMP_CPU_AFFINITY>
#   --chart-y-metric <metric_name>
#   --background-mode <all|foreground|none|mixed>
#   --metric <Copy|Scale|Add|Triad>            (repeatable)
#   --metric-spec "name=...;keyword=...;position=...;method=offset;offset=...;unit=..."
#   --metric-spec "name=...;keyword=...;position=...;method=regex;pattern=...;group=...;unit=..."
#   --affinity-list "<aff1;aff2;...>"
#   --round "name=...;series=...;affinity=...;threads=...;background=..."
#   --background-flags "<true,false,...>"      (only with --affinity-list and mixed mode)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

usage() {
    cat >&2 <<'EOF'
用法: ./write-rounds-spec.sh <node_topology.json> <output_rounds_spec.json> [options]

必选项:
  --chart-x-axis <OMP_NUM_THREADS|GOMP_CPU_AFFINITY>
  --chart-y-metric <metric_name>

round 输入（三选一）:
  --affinity-list "<aff1;aff2;...>"
  --round "name=...;series=...;affinity=...;threads=...;background=..."
  --progressive-steps "<n1>,<n2>,..."   每个 node 依次取前 n 个核成 round，值必须严格递增；递减或无顺序请用 --round

可选项:
  --binary-path <path>              默认: ddr_testfile/stream-test.elf
  --results-dir-name <name>         默认: results
  --background-mode <mode>          默认: none
  --chart-mode <mode>               默认: combined (combined|per_series)
  --background-flags "<b1,b2,...>"  affinity-list + mixed 模式下逐 round 后台标记
  --series <name>                   affinity-list 自动生成 rounds 时使用，默认: progressive
  --metric <Copy|Scale|Add|Triad>   可重复；默认: Copy Scale Add Triad
  --metric-spec "<spec>"            自定义 metric 定义；支持 offset 或 regex；可重复
EOF
}

for arg in "$@"; do
    if [[ "$arg" == "--help" || "$arg" == "-h" ]]; then
        usage
        exit 0
    fi
done

NODE_FILE="${1:-}"
OUTPUT_FILE="${2:-}"

if [[ -z "$NODE_FILE" || -z "$OUTPUT_FILE" ]]; then
    usage
    exit 1
fi

if [[ "$NODE_FILE" == --* || "$NODE_FILE" == -* ]]; then
    echo "错误: 位置参数必须以 <node_topology.json> <output_rounds_spec.json> 开头，再接可选参数" >&2
    echo "示例: $0 node.json out.json --chart-x-axis ... --chart-y-metric ..." >&2
    exit 1
fi

shift $(( $# >= 2 ? 2 : $# ))

if [[ ! -f "$NODE_FILE" ]]; then
    echo "错误: node topology 文件不存在: $NODE_FILE" >&2
    exit 1
fi

require_command() {
    local cmd="$1"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "错误: $cmd 未安装" >&2
        exit 1
    fi
}

require_command python3

python3 - "$SCRIPT_DIR" "$NODE_FILE" "$OUTPUT_FILE" "$@" <<'PY'
import argparse
import json
import re
import shlex
import sys
from pathlib import Path

script_dir = Path(sys.argv[1]).resolve()
node_path = Path(sys.argv[2]).resolve()
output_path = Path(sys.argv[3]).resolve()
argv = sys.argv[4:]
sys.path.insert(0, str((script_dir / "lib").resolve()))

from ddr_schema_validator import ValidationError, validate_rounds_spec_payload  # noqa: E402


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
    values = sorted(cpus)
    if not values:
        return ""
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


def parse_bool(value: str) -> bool:
    lowered = value.strip().lower()
    if lowered in {"1", "true", "yes", "on"}:
        return True
    if lowered in {"0", "false", "no", "off"}:
        return False
    fail(f"invalid boolean value: {value!r}; accepted: true/false/yes/no/on/off/1/0")


def parse_round_spec(spec: str) -> dict:
    result: dict[str, str] = {}
    for item in spec.split(";"):
        item = item.strip()
        if not item:
            continue
        if "=" not in item:
            fail(f"invalid round spec fragment: {item!r}")
        key, value = item.split("=", 1)
        result[key.strip()] = value.strip()
    affinity = result.get("affinity")
    threads = result.get("threads") or result.get("omp_num_threads")
    if not affinity or not threads:
        fail("each --round requires affinity and threads")
    return {
        "name": result.get("name", f"cpu-{affinity.replace(',', '-')}"),
        "series": result.get("series", "progressive"),
        "affinity": affinity,
        "omp_num_threads": int(threads),
        "background": parse_bool(result["background"]) if "background" in result else None,
        "command": result.get("command"),
    }


def build_round_command(binary_name: str, affinity: str, omp_num_threads: int) -> str:
    return (
        f"OMP_NUM_THREADS={omp_num_threads} "
        f"GOMP_CPU_AFFINITY={affinity} "
        f"numactl -C {affinity} ./{binary_name}"
    )


def normalize_metric_name(metric: str) -> str:
    raw = metric.strip()
    if not raw:
        fail("metric name must be non-empty")
    if raw.endswith("_bandwidth"):
        return raw
    return f"{raw}_bandwidth"


def parse_metric_spec(spec: str) -> dict:
    result: dict[str, str] = {}
    for item in spec.split(";"):
        item = item.strip()
        if not item:
            continue
        if "=" not in item:
            fail(f"invalid metric spec fragment: {item!r}")
        key, value = item.split("=", 1)
        result[key.strip()] = value.strip()

    name = result.get("name")
    keyword = result.get("keyword")
    position = result.get("position") or result.get("value_position")
    method = result.get("method")
    unit = result.get("unit")
    if not name or not keyword or not position or not method or not unit:
        fail("each --metric-spec requires name, keyword, position, method, and unit")
    if position not in {"before", "after"}:
        fail(f"invalid metric position: {position!r}")

    extraction: dict[str, object] = {"method": method}
    if method == "offset":
        offset = result.get("offset")
        if offset is None:
            fail("metric-spec with method=offset requires offset")
        try:
            extraction["offset"] = int(offset)
        except ValueError:
            fail(f"invalid metric offset: {offset!r}")
    elif method == "regex":
        pattern = result.get("pattern")
        group = result.get("group")
        if pattern is None or group is None:
            fail("metric-spec with method=regex requires pattern and group")
        try:
            extraction["group"] = int(group)
        except ValueError:
            fail(f"invalid metric group: {group!r}")
        extraction["pattern"] = pattern
    else:
        fail(f"unsupported metric method: {method!r}")

    return {
        "name": name,
        "keyword": keyword,
        "value_position": position,
        "unit": unit,
        "extraction": extraction,
    }


def resolve_chart_y_metric(raw_value: str, metric_names: set[str]) -> str:
    raw = raw_value.strip()
    if not raw:
        fail("chart-y-metric must be non-empty")
    if raw in metric_names:
        return raw
    normalized = normalize_metric_name(raw)
    if normalized in metric_names:
        return normalized
    fail(f"chart-y-metric {raw_value!r} must match one of the generated metric names: {sorted(metric_names)}")


def build_standard_metric(metric: str) -> dict:
    raw = metric.strip()
    canonical = raw.capitalize()
    if canonical not in {"Copy", "Scale", "Add", "Triad"}:
        fail(f"unsupported standard metric: {metric!r}")
    return {
        "name": f"{canonical}_bandwidth",
        "keyword": f"{canonical}:",
        "value_position": "after",
        "unit": "MB/s",
        "extraction": {
            "method": "offset",
            "offset": 1,
        },
    }


parser = argparse.ArgumentParser(add_help=False)
parser.add_argument("--binary-path", default="ddr_testfile/stream-test.elf")
parser.add_argument("--results-dir-name", default="results")
parser.add_argument("--affinity-list")
parser.add_argument("--round", action="append", default=[])
parser.add_argument("--progressive-steps")
parser.add_argument("--metric", action="append", default=[])
parser.add_argument("--metric-spec", action="append", default=[])
parser.add_argument("--chart-x-axis", required=True)
parser.add_argument("--chart-y-metric", required=True)
parser.add_argument("--chart-mode", default="combined")
parser.add_argument("--background-mode", default="none")
parser.add_argument("--background-flags")
parser.add_argument("--series", default="progressive")
args = parser.parse_args(argv)

if args.chart_mode not in {"combined", "per_series"}:
    fail("--chart-mode must be combined or per_series")

if sum(bool(x) for x in (args.affinity_list, args.round, args.progressive_steps)) != 1:
    fail("provide exactly one of --affinity-list, --round, or --progressive-steps")

node_topology = load_json(node_path)
if node_topology.get("schema_version") != 1:
    fail("node topology schema_version must be 1")
nodes = node_topology.get("nodes")
if not isinstance(nodes, list) or not nodes:
    fail("node topology nodes must be a non-empty array")

allowed_cpus: set[int] = set()
seen_ids: set[int] = set()
for index, node in enumerate(nodes):
    if not isinstance(node, dict):
        fail(f"expected object at nodes[{index}]")
    node_id = node.get("node_id")
    if isinstance(node_id, bool) or not isinstance(node_id, int):
        fail(f"expected integer at nodes[{index}].node_id")
    if node_id in seen_ids:
        fail(f"duplicate node_id: {node_id}")
    seen_ids.add(node_id)
    affinity = node.get("affinity")
    if not isinstance(affinity, str) or not affinity.strip():
        fail(f"expected non-empty string at nodes[{index}].affinity")
    cpus = parse_cpu_set(affinity)
    canonical = compress_cpu_set(cpus)
    if canonical != affinity:
        fail(f"nodes[{index}].affinity must be canonical; expected {canonical}")
    cpu_count = node.get("cpu_count")
    if isinstance(cpu_count, bool) or not isinstance(cpu_count, int):
        fail(f"expected integer at nodes[{index}].cpu_count")
    if len(cpus) != cpu_count:
        fail(f"nodes[{index}].cpu_count does not match affinity size")
    overlap = cpus & allowed_cpus
    if overlap:
        fail(f"nodes[{index}].affinity overlaps with a previous node on CPUs: {compress_cpu_set(overlap)}")
    allowed_cpus.update(cpus)

binary_name = Path(args.binary_path).name
rounds: list[dict] = []

background_flags = None
if args.background_flags:
    background_flags = [parse_bool(item) for item in args.background_flags.split(",") if item.strip()]

if args.affinity_list:
    affinities = [item.strip() for item in args.affinity_list.split(";") if item.strip()]
    if not affinities:
        fail("affinity-list must contain at least one affinity")
    if args.background_mode == "mixed":
        if background_flags is None:
            fail("--background-flags is required when --background-mode=mixed with --affinity-list")
        if len(background_flags) != len(affinities):
            fail("--background-flags length must match affinity count")
    for index, affinity in enumerate(affinities):
        cpus = parse_cpu_set(affinity)
        canonical = compress_cpu_set(cpus)
        if canonical != affinity:
            fail(f"affinity-list entry {affinity!r} must be canonical; expected {canonical}")
        if not cpus.issubset(allowed_cpus):
            fail(f"affinity-list entry {affinity!r} uses CPUs outside the node topology")
        threads = len(cpus)
        if args.background_mode == "all":
            background = True
        elif args.background_mode in {"none", "foreground"}:
            background = False
        else:
            background = background_flags[index]
        rounds.append({
            "name": f"cpu-{canonical.replace(',', '-')}",
            "series": args.series,
            "affinity": canonical,
            "omp_num_threads": threads,
            "background": background,
            "command": build_round_command(binary_name, canonical, threads),
        })
elif args.progressive_steps:
    raw_steps = [s.strip() for s in args.progressive_steps.split(",") if s.strip()]
    try:
        steps = [int(s) for s in raw_steps]
    except ValueError as exc:
        fail(f"--progressive-steps values must be integers: {exc}")
    if not steps:
        fail("--progressive-steps must contain at least one step")
    invalid_steps = [s for s in steps if s <= 0]
    if invalid_steps:
        fail(f"--progressive-steps values must be positive; got {invalid_steps}")
    for i in range(1, len(steps)):
        if steps[i] <= steps[i - 1]:
            fail(
                f"--progressive-steps must strictly increase; got {steps[i]} after {steps[i - 1]}. "
                f"Use --round to specify rounds in any order."
            )
    series_prefix = args.series
    for node in sorted(nodes, key=lambda node: node["node_id"]):
        node_id = node["node_id"]
        full_cpus = sorted(parse_cpu_set(node["affinity"]))
        full_count = len(full_cpus)
        for step in steps:
            if step > full_count:
                fail(f"node {node_id} has {full_count} CPUs, step {step} exceeds it")
            subset = full_cpus[:step]
            affinity = compress_cpu_set(set(subset))
            if args.background_mode == "all":
                background = True
            elif args.background_mode in {"none", "foreground"}:
                background = False
            else:
                fail("--background-mode=mixed is not supported with --progressive-steps")
            rounds.append({
                "name": f"{series_prefix}{node_id}-{step}c",
                "series": f"{series_prefix}{node_id}",
                "affinity": affinity,
                "omp_num_threads": step,
                "background": background,
                "command": build_round_command(binary_name, affinity, step),
            })
else:
    for round_spec in args.round:
        item = parse_round_spec(round_spec)
        cpus = parse_cpu_set(item["affinity"])
        canonical = compress_cpu_set(cpus)
        if canonical != item["affinity"]:
            fail(f"round affinity {item['affinity']!r} must be canonical; expected {canonical}")
        if not cpus.issubset(allowed_cpus):
            fail(f"round affinity {item['affinity']!r} uses CPUs outside the node topology")
        if len(cpus) != item["omp_num_threads"]:
            fail(f"round {item['name']!r} threads do not match affinity CPU count")
        canonical_command = build_round_command(binary_name, canonical, item["omp_num_threads"])
        if item["command"] is not None and item["command"] != canonical_command:
            fail(
                f"round {item['name']!r} command must exactly match the canonical command derived "
                f"from affinity and thread count"
            )
        if args.background_mode == "all":
            background = True
        elif args.background_mode in {"none", "foreground"}:
            background = False
        else:
            if item["background"] is None:
                fail(f"round {item['name']!r} must specify background when --background-mode=mixed")
            background = item["background"]
        rounds.append({
            "name": item["name"],
            "series": item["series"],
            "affinity": canonical,
            "omp_num_threads": item["omp_num_threads"],
            "background": background,
            "command": canonical_command,
        })

metrics = []
for metric in args.metric:
    metrics.append(build_standard_metric(metric))
for metric_spec in args.metric_spec:
    metrics.append(parse_metric_spec(metric_spec))
if not metrics:
    metrics = [build_standard_metric(metric) for metric in ["Copy", "Scale", "Add", "Triad"]]
metric_names = {metric["name"] for metric in metrics}
if len(metric_names) != len(metrics):
    fail("metric names must be unique across --metric and --metric-spec inputs")
chart_y_metric = resolve_chart_y_metric(args.chart_y_metric, metric_names)

payload = {
    "binary_path": args.binary_path,
    "results_dir_name": args.results_dir_name,
    "background": {
        "mode": args.background_mode,
    },
    "chart": {
        "x_axis": args.chart_x_axis,
        "y_metric": chart_y_metric,
        "mode": args.chart_mode,
    },
    "rounds": rounds,
    "metrics": metrics,
}

if args.affinity_list:
    payload["affinity_list"] = args.affinity_list

try:
    validate_rounds_spec_payload(payload, str(output_path))
except ValidationError as exc:
    fail(str(exc))

output_path.parent.mkdir(parents=True, exist_ok=True)
output_path.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
print(output_path)
PY
