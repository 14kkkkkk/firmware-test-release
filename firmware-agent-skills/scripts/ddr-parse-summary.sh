#!/bin/bash
# Segment 4 of the DDR stream split (OpenSpec 7.3).
# Parses fetched logs into metrics.json/summary.json/charts (Step 5) and prints
# the result summary (Step 6). Mirrors archive ddr-stream-test.sh lines
# 1085-1410. The embedded parse Python heredoc is copied VERBATIM from the
# archive baseline; do not reformat, rename, or paraphrase it.
#
# Caller contract — REMOTE_EXIT (important):
# In the archive monolith REMOTE_EXIT was a shell variable that survived from
# Step 3 (remote-exec) to Step 5 (parse). In the split layout each segment is a
# separate process, so REMOTE_EXIT does NOT cross process boundaries
# automatically. The caller MUST do one of:
#   (a) short-circuit: run ddr-parse-summary.sh only when ddr-remote-exec.sh
#       exited 0; otherwise skip parsing; OR
#   (b) propagate explicitly:  REMOTE_EXIT=<remote-exec exit> ddr-parse-summary.sh ...
# This script reads REMOTE_EXIT from the environment (default 0) and, when
# nonzero, still parses/logs but exits with that code at the end (matching the
# archive: a nonzero remote run still produces metrics, then propagates the
# exit code). Choose (b) to preserve that archive behavior verbatim.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

# Fail early and clearly if the python runtime is absent (the parse heredoc
# needs it). Uses _require_python_bin (common.sh), the same venv-aware runtime
# check ddr-payload-build.sh and the rest of the root helper surface use.
#
# D1 (KI-2): the parse heredoc is invoked with $PYTHON_BIN (the venv-aware
# interpreter common.sh resolves), NOT bare `python3`. This unifies the two
# segments' interpreter choice so a venv config no longer splits payload-build
# and parse-summary across different Python environments. This is an explicit
# versioned deviation from the archive baseline, which invoked the heredoc with
# bare `python3` (archive:1086); the Python heredoc BODY below is still copied
# verbatim from the archive — only the *call line* changed. See D1 decision and
# D1-PLAN T2.2 in phase5-7-3-followup-decisions.md.
_require_python_bin

RESULTS_DIR="${1:-}"
WORKDIR_LOCAL="${2:-}"

if [[ -z "$RESULTS_DIR" || -z "$WORKDIR_LOCAL" ]]; then
    echo "用法: $0 <results_dir> <workdir_local>" >&2
    exit 1
fi

# Mirror archive lines 991-995. In the split layout the caller passes the
# fetched-results directory and the local workdir (where metrics/summary land).
PLAN_NORMALIZED="$WORKDIR_LOCAL/payload/plan.normalized.json"
RESULTS_FETCH_DIR="$RESULTS_DIR"
RESULTS_DIR_LOCAL="$WORKDIR_LOCAL"
# See the caller-contract block in the header: REMOTE_EXIT is supplied by the
# caller (exported) to preserve the archive's nonzero-remote-exit propagation.
REMOTE_EXIT="${REMOTE_EXIT:-0}"

echo ""
echo "[Step 5] 解析日志并生成 metrics/summary/chart..."
"$PYTHON_BIN" - "$PLAN_NORMALIZED" "$RESULTS_FETCH_DIR" "$RESULTS_DIR_LOCAL" <<'PY'
import json
import re
import statistics
import sys
from pathlib import Path

plan_path = Path(sys.argv[1])
results_dir = Path(sys.argv[2])
workdir_local = Path(sys.argv[3])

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

def parse_number(value: str):
    cleaned = value.replace(",", "").strip()
    match = re.search(r"[-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?", cleaned)
    if not match:
        fail(f"unable to parse numeric value from: {value!r}")
    number = float(match.group(0))
    return int(number) if number.is_integer() else number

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

def find_token_index(tokens, keyword):
    for idx, token in enumerate(tokens):
        if keyword == token or keyword in token:
            return idx
    return None

def extract_from_line(line: str, rule: dict):
    keyword = rule["keyword"]
    value_position = rule["value_position"]
    extraction = rule["extraction"]
    method = extraction["method"]
    if keyword not in line:
        return None
    left, _, right = line.partition(keyword)
    candidate = left if value_position == "before" else right
    candidate = candidate.strip()
    if method == "regex":
        match = re.search(extraction["pattern"], candidate)
        if not match:
            return None
        group = extraction["group"]
        try:
            return match.group(group).strip()
        except IndexError:
            fail(f"regex group {group} is unavailable for rule {rule['name']}")
    if method == "offset":
        tokens = line.split()
        keyword_idx = find_token_index(tokens, keyword)
        if keyword_idx is None:
            return None
        offset = extraction["offset"]
        if value_position == "after":
            target = keyword_idx + offset
        else:
            target = keyword_idx - offset
        if target < 0 or target >= len(tokens):
            return None
        return tokens[target].strip()
    fail(f"unsupported extraction method: {method}")

plan = load_json(plan_path)
rounds = plan["rounds"]
metrics = plan["metrics"]
chart = plan["chart"]
selected_metric_name = chart["y_metric"]
metric_rules = {metric["name"]: metric for metric in metrics}
if selected_metric_name not in metric_rules:
    fail(f"chart.y_metric not found in metrics: {selected_metric_name}")

records = []
per_round = []
for round_item in rounds:
    log_name = round_item["log_file"]
    prefix = results_dir.name + "/"
    if log_name.startswith(prefix):
        log_name = log_name[len(prefix):]
    log_path = results_dir / log_name
    if not log_path.is_file():
        fail(f"missing round log: {log_path}")
    lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
    extracted = {}
    for metric in metrics:
        matches = []
        for line in lines:
            if metric["keyword"] not in line:
                continue
            value = extract_from_line(line, metric)
            if value is not None and value != "":
                matches.append(value)
        if not matches:
            fail(f"no matches for metric {metric['name']} in {log_path}")
        if len(matches) > 1:
            fail(
                f"multiple matches for metric {metric['name']} in {log_path}; "
                "refine the extraction rule so it yields exactly one value"
            )
        raw_value = matches[0]
        extracted[metric["name"]] = {
            "raw": raw_value,
            "numeric": parse_number(raw_value),
            "unit": metric["unit"],
        }

    selected = extracted[selected_metric_name]
    record = {
        "order": round_item["index"],
        "round_id": round_item["id"],
        "round_name": round_item["name"],
        "series": round_item["series"],
        "background": round_item["background"],
        "affinity": round_item["affinity"],
        "omp_num_threads": round_item["omp_num_threads"],
        "x_value": round_item["x_value"],
        "selected_metric": selected_metric_name,
        "value": selected["numeric"],
        "value_label": format_metric_label(selected["numeric"]),
        "value_raw": selected["raw"],
        "unit": selected["unit"],
        "command": round_item["command"],
        "log_file": round_item["log_file"],
        "metrics": extracted,
    }
    records.append(record)
    per_round.append(record)

chart_records = records
label_positions = compute_label_offsets(chart_records)
for item in chart_records:
    label_info = label_positions.get(item["round_id"], {})
    item["label_offset"] = label_info.get("offset", 0)

metrics_output = {
    "selected_metric": selected_metric_name,
    "records": records,
    "chart_records": chart_records,
}

values = [item["value"] for item in chart_records]
summary = {
    "round_count": len(records),
    "metric_count": len(metrics),
    "selected_metric": selected_metric_name,
    "selected_metric_stats": {
        "min": min(values) if values else None,
        "max": max(values) if values else None,
        "mean": statistics.fmean(values) if values else None,
    },
    "rounds": per_round,
    "chart": chart,
}

metrics_path = workdir_local / "metrics.json"
summary_path = workdir_local / "summary.json"
metrics_path.write_text(json.dumps(metrics_output, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
summary_path.write_text(json.dumps(summary, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

chart_mode = chart.get("mode", "combined")
x_type = "quantitative" if chart["x_axis"] == "OMP_NUM_THREADS" else "nominal"
chart_outputs = {}

def build_chart_spec(records):
    return {
        "$schema": "https://vega.github.io/schema/vega-lite/v5.json",
        "layer": [
            {
                "data": {"values": records},
                "mark": {"type": "line", "point": True},
                "encoding": {
                    "x": {"field": "x_value", "type": x_type},
                    "y": {"field": "value", "type": "quantitative", "title": selected_metric_name},
                    "tooltip": [
                        {"field": "round_name", "type": "nominal"},
                        {"field": "series", "type": "nominal"},
                        {"field": "x_value", "type": x_type},
                        {"field": "value", "type": "quantitative"},
                    ],
                },
            },
            {
                "data": {"values": records},
                "mark": {"type": "text", "fontSize": 11, "fontWeight": "bold", "color": "#111827"},
                "encoding": {
                    "x": {"field": "x_value", "type": x_type},
                    "y": {"field": "value", "type": "quantitative"},
                    "yOffset": {"field": "label_offset", "type": "quantitative"},
                    "text": {"field": "value_label", "type": "nominal"},
                },
            },
        ],
    }

def write_html(path, chart_spec, title):
    html = f"""<!doctype html>
<html lang=\"en\">
<head>
  <meta charset=\"utf-8\" />
  <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\" />
  <title>{title}</title>
  <script src=\"https://cdn.jsdelivr.net/npm/vega@5\"></script>
  <script src=\"https://cdn.jsdelivr.net/npm/vega-lite@5\"></script>
  <script src=\"https://cdn.jsdelivr.net/npm/vega-embed@6\"></script>
  <style>
    body {{ font-family: sans-serif; margin: 24px; }}
    #vis {{ width: 100%; max-width: 2400px; }}
  </style>
</head>
<body>
  <h2>DDR Stream Chart - {title}</h2>
  <div id=\"vis\"></div>
  <script>
    const spec = {json.dumps(chart_spec, ensure_ascii=False)};
    vegaEmbed('#vis', spec, {{actions: true, width: 900, height: 600}}).catch(console.error);
  </script>
</body>
</html>"""
    path.write_text(html, encoding="utf-8")

if chart_mode == "per_series":
    all_series = list(dict.fromkeys(item["series"] for item in chart_records))
    for series_name in all_series:
        series_records = [r for r in chart_records if r["series"] == series_name]
        series_slug = re.sub(r"[^a-z0-9]+", "-", series_name.lower()).strip("-")
        chart_spec = build_chart_spec(series_records)
        md_path = workdir_local / f"chart-{series_slug}.vega-lite.md"
        html_path = workdir_local / f"chart-{series_slug}.html"
        md_path.write_text("```vega-lite\n" + json.dumps(chart_spec, indent=2, ensure_ascii=False) + "\n```\n", encoding="utf-8")
        write_html(html_path, chart_spec, f"{selected_metric_name} - {series_name}")
        chart_outputs[series_slug] = {"md": str(md_path), "html": str(html_path)}
else:
    chart_spec = build_chart_spec(chart_records)
    if len({item["series"] for item in chart_records}) > 1:
        chart_spec["layer"][0]["encoding"]["color"] = {"field": "series", "type": "nominal"}
    md_path = workdir_local / "chart.vega-lite.md"
    html_path = workdir_local / "chart.html"
    md_path.write_text("```vega-lite\n" + json.dumps(chart_spec, indent=2, ensure_ascii=False) + "\n```\n", encoding="utf-8")
    write_html(html_path, chart_spec, selected_metric_name)
    chart_outputs["all"] = {"md": str(md_path), "html": str(html_path)}

result = {
    "metrics": str(metrics_path),
    "summary": str(summary_path),
}
if chart_mode == "per_series":
    result["chart"] = {}
    for series_slug, paths in chart_outputs.items():
        result["chart"][series_slug] = {"md": paths["md"], "html": paths["html"]}
else:
    result["chart"] = chart_outputs["all"]["md"]
    result["chart_md"] = chart_outputs["all"]["md"]
    result["chart_html"] = chart_outputs["all"]["html"]

print(json.dumps(result, indent=2, ensure_ascii=False))
PY

if [[ "$REMOTE_EXIT" -ne 0 ]]; then
    echo "警告: 远端调度返回非零退出码: $REMOTE_EXIT" >&2
fi

echo ""
echo "=========================================="
echo "DDR Stream Test 完成"
echo "=========================================="
echo "结果目录: $RESULTS_DIR_LOCAL"
echo "指标文件: $RESULTS_DIR_LOCAL/metrics.json"
echo "摘要文件: $RESULTS_DIR_LOCAL/summary.json"
echo "图表文件(MD): $RESULTS_DIR_LOCAL/chart*.vega-lite.md"
echo "图表文件(HTML): $RESULTS_DIR_LOCAL/chart*.html"
echo "=========================================="
echo ""
echo "[Step 6] 结果摘要:"
show-ddr-results.sh "$RESULTS_DIR_LOCAL" || true

if [[ "$REMOTE_EXIT" -ne 0 ]]; then
    exit "$REMOTE_EXIT"
fi
