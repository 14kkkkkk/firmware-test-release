#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

print_help() {
    cat <<'HELP'
Usage: parse-node-topology.sh [OPTIONS] <node_topology.json>

Validate a DDR node topology JSON file and print a normalized summary
to stdout. This is the canonical node topology preflight checker used
by both the DDR skill and the DDR runner.

The node topology file describes NUMA node layout: each node has a
node_id, a CPU affinity set, and a cpu_count. Affinity strings must
be canonical (sorted, merged ranges, comma-separated). Node ids must
be unique and sorted.

Options:
  --help, -h   Show this help message and exit.

Arguments:
  node_topology.json   Path to the node topology JSON file (required).

Validation rules:
  - schema_version must be 1
  - nodes must be a non-empty array
  - node_id values must be unique and sorted ascending
  - affinity must be a canonical CPU-set string (e.g. "0-3" not "0,1,2,3")
  - cpu_count must match the number of CPUs in the affinity set
  - different nodes must not overlap in CPU coverage

Output:
  A normalized JSON summary printed to stdout:
  {
    "schema_version": 1,
    "node_count": <N>,
    "total_cpu_count": <N>,
    "allowed_cpus": [<sorted list>],
    "nodes": [
      { "node_id": <int>, "affinity": "<canonical>", "cpu_count": <int> }
    ]
  }

Exit codes:
  0   Validation passed, summary printed to stdout.
  1   Validation failed or file missing.

Examples:
  bash scripts/parse-node-topology.sh ddr_testfile/node-topology.json
  bash scripts/parse-node-topology.sh --help
HELP
}

if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

NODE_FILE="${1:-}"
if [[ -z "$NODE_FILE" ]]; then
    echo "用法: $0 <node_topology.json>" >&2
    echo "试试: $0 --help" >&2
    exit 1
fi

if [[ ! -f "$NODE_FILE" ]]; then
    echo "错误: node topology 文件不存在: $NODE_FILE" >&2
    exit 1
fi

require_command python3

python3 - "$NODE_FILE" <<'PY'
import json
import re
import sys
from pathlib import Path

node_path = Path(sys.argv[1])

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

node_topology = load_json(node_path)
if not isinstance(node_topology, dict):
    fail(f"expected object in {node_path}")

schema_version = node_topology.get("schema_version")
if schema_version != 1:
    fail("node topology schema_version must be 1")

nodes = node_topology.get("nodes")
if not isinstance(nodes, list) or not nodes:
    fail("node topology nodes must be a non-empty array")

seen_ids = set()
summary_nodes = []
allowed_cpus: set[int] = set()
for index, node in enumerate(nodes):
    if not isinstance(node, dict):
        fail(f"expected node object at nodes[{index}]")
    ctx = f"nodes[{index}]"
    if "cpus" in node:
        fail(f"{ctx}.cpus is no longer supported; remove the field")
    node_id = require_int(node, "node_id", ctx)
    affinity = require_string(node, "affinity", ctx)
    cpu_count = require_int(node, "cpu_count", ctx)
    if node_id in seen_ids:
        fail(f"duplicate node_id: {node_id}")
    seen_ids.add(node_id)
    cpus = parse_cpu_set(affinity)
    canonical_affinity = compress_cpu_set(cpus)
    if canonical_affinity != affinity:
        fail(
            f"{ctx}.affinity must be canonical (sorted, merged, no overlaps); "
            f"equivalent but non-canonical strings may be rejected. "
            f"Expected {canonical_affinity}"
        )
    if len(cpus) != cpu_count:
        fail(f"{ctx}.cpu_count does not match affinity size")
    overlap = sorted(cpus & allowed_cpus)
    if overlap:
        overlap_text = compress_cpu_set(set(overlap))
        fail(f"{ctx}.affinity overlaps with a previous node on CPUs: {overlap_text}")
    allowed_cpus.update(cpus)
    summary_nodes.append({
        "node_id": node_id,
        "affinity": affinity,
        "cpu_count": cpu_count,
    })

node_ids = [item["node_id"] for item in summary_nodes]
if node_ids != sorted(node_ids):
    fail("node_id values must be sorted in ascending order")

summary = {
    "schema_version": schema_version,
    "node_count": len(summary_nodes),
    "total_cpu_count": len(allowed_cpus),
    "allowed_cpus": sorted(allowed_cpus),
    "nodes": summary_nodes,
}

print(json.dumps(summary, indent=2, ensure_ascii=False))
PY
