#!/bin/bash
set -euo pipefail

print_help() {
    cat <<'HELP'
Usage: show-ddr-results.sh [OPTIONS] <results_directory>

Read summary.json from a DDR stream test results directory and print a
standardized human-readable summary. Use this script to present results
after a DDR test completes — do not write ad-hoc parsing commands.

Output includes:
  - Overall statistics (metric name, round count, min/max/mean)
  - Chart configuration (x_axis, mode)
  - Per-round detail table (round name, threads, affinity, value)
  - Generated artifacts listing (JSON, HTML, Vega-Lite MD)

Options:
  --help, -h   Show this help message and exit.

Arguments:
  results_directory   Path to a DDR results directory (e.g. ret/20260506-122540/).
                      The directory must contain a summary.json file.

Exit codes:
  0   Summary printed successfully.
  1   summary.json not found in the given directory.

Examples:
  bash scripts/show-ddr-results.sh ret/20260506-122540
  bash scripts/show-ddr-results.sh --help
HELP
}

if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

RESULTS_DIR="${1:-}"

if [[ -z "$RESULTS_DIR" ]]; then
    echo "Usage: ./show-ddr-results.sh <results_directory>" >&2
    echo "试试: $0 --help" >&2
    exit 1
fi

SUMMARY_FILE="$RESULTS_DIR/summary.json"

if [[ ! -f "$SUMMARY_FILE" ]]; then
    echo "Error: summary.json not found in $RESULTS_DIR" >&2
    exit 1
fi

require_command() {
    local cmd="$1"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: $cmd not installed" >&2
        exit 1
    fi
}

require_command python3

RESULTS_DIR="$(cd "$RESULTS_DIR" && pwd)"

python3 - "$RESULTS_DIR" <<'PY'
import json
import sys
from collections import defaultdict
from pathlib import Path

results_dir = Path(sys.argv[1])
summary_path = results_dir / "summary.json"

with summary_path.open(encoding="utf-8") as f:
    data = json.load(f)

round_count = data["round_count"]
metric_count = data["metric_count"]
selected_metric = data["selected_metric"]
stats = data["selected_metric_stats"]
chart = data["chart"]

# Header
print("=" * 64)
print("  DDR Stream Test Results")
print("=" * 64)
print()
print(f"  Metric:       {selected_metric}")
print(f"  Total Rounds: {round_count}")
print(f"  Metrics/Log:  {metric_count}")
print(f"  Min:          {stats['min']:.1f} MB/s")
print(f"  Max:          {stats['max']:.1f} MB/s")
print(f"  Mean:         {stats['mean']:.1f} MB/s")
print()

# Chart config
print(f"  Chart X-Axis: {chart['x_axis']}")
print(f"  Chart Mode:   {chart['mode']}")
print()

# Per-series breakdown
series_data = defaultdict(list)
for r in data["rounds"]:
    series_data[r["series"]].append(r)

if len(series_data) > 1:
    print("-" * 64)
    print(f"  Per-Series Breakdown ({len(series_data)} series)")
    print("-" * 64)
    print(f"  {'Series':<12} {'Rounds':>6} {'Min':>12} {'Max':>12} {'Mean':>12}")
    print(f"  {'-'*12} {'-'*6} {'-'*12} {'-'*12} {'-'*12}")
    for series_name in sorted(series_data):
        items = series_data[series_name]
        vals = [it["value"] for it in items]
        print(f"  {series_name:<12} {len(items):>6} {min(vals):>12.1f} {max(vals):>12.1f} {sum(vals)/len(vals):>12.1f}")
    print()

# Per-series detail (if only a few series)
if len(series_data) <= 8:
    print("-" * 64)
    print("  Per-Round Detail")
    print("-" * 64)
    x_label = "Threads" if chart["x_axis"] == "OMP_NUM_THREADS" else "Affinity"
    for series_name in sorted(series_data):
        print()
        print(f"  [{series_name}]")
        items = sorted(series_data[series_name], key=lambda r: r["omp_num_threads"])
        print(f"    {'Round':<18} {x_label:>8} {'Affinity':>14} {'Value':>14}")
        print(f"    {'-'*18} {'-'*8} {'-'*14} {'-'*14}")
        for r in items:
            print(f"    {r['round_name']:<18} {r['omp_num_threads']:>8} {r['affinity']:>14} {r['value_label']:>14}")
    print()

# Generated files
print("-" * 64)
print("  Generated Artifacts")
print("-" * 64)
artifact_types = defaultdict(list)
for path in sorted(results_dir.iterdir()):
    if path.is_file():
        ext = path.suffix
        artifact_types[ext].append(path.name)

for ext in sorted(artifact_types):
    label = {".json": "JSON data", ".html": "Charts (HTML)", ".md": "Charts (Vega-Lite MD)"}.get(ext, f"{ext} files")
    print(f"  {label}:")
    for name in artifact_types[ext]:
        print(f"    {name}")

print()
print("=" * 64)
PY
