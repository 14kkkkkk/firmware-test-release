#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

print_help() {
    cat <<'HELP'
Usage: ddr-task-preflight.sh [OPTIONS] <node_topology.json> <rounds_spec.json> [task_card.json]

Preflight checker for a DDR task. Validates dependency files, inspects
the rounds spec for schema correctness, checks the approved.json marker
for a valid confirm token, and detects stale intermediate artifacts
from previous runs before execution starts.

Options:
  --help, -h   Show this help message and exit.

Arguments:
  node_topology.json   Path to the node topology JSON file (required).
  rounds_spec.json     Path to the rounds specification JSON file (required).
  task_card.json       Optional task card JSON for multi-task runs.

Exit codes:
  0   All checks passed, no issues found.
  1   Missing required arguments or validation failure.

Examples:
  bash scripts/ddr-task-preflight.sh node.json rounds_spec.json
  bash scripts/ddr-task-preflight.sh node.json rounds_spec.json task-card.json
  bash scripts/ddr-task-preflight.sh --help
HELP
}

if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

NODE_FILE="${1:-}"
PLAN_FILE="${2:-}"
TASK_CARD_FILE="${3:-}"

usage() {
    echo "用法: $0 <node_topology.json> <rounds_spec.json> [task_card.json]" >&2
    echo "试试: $0 --help" >&2
}

if [[ -z "$NODE_FILE" || -z "$PLAN_FILE" ]]; then
    usage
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

python3 - "$SCRIPT_DIR" "$PWD" "$NODE_FILE" "$PLAN_FILE" "$TASK_CARD_FILE" <<'PY'
import glob
import json
import os
import sys
from pathlib import Path

script_dir = Path(sys.argv[1]).resolve()
cwd = Path(sys.argv[2]).resolve()
node_raw = sys.argv[3]
plan_raw = sys.argv[4]
task_card_raw = sys.argv[5]
repo_root = script_dir.parent.resolve()
sys.path.insert(0, str((script_dir / "lib").resolve()))

from ddr_schema_validator import (  # noqa: E402
    ValidationError,
    validate_approved_payload,
    validate_rounds_spec_payload,
    validate_task_card_payload,
)
current_run_root_raw = os.environ.get("CURRENT_RUN_ROOT", "").strip()
planned_workdir_raw = os.environ.get("PLANNED_WORKDIR_LOCAL", "").strip()
state_root_raw = os.environ.get("OMX_MULTI_TASK_STATE_ROOT", "").strip()
current_run_root = Path(current_run_root_raw).resolve() if current_run_root_raw else None
planned_workdir = Path(planned_workdir_raw).resolve() if planned_workdir_raw else None
state_root = Path(state_root_raw).resolve() if state_root_raw else repo_root / ".omx" / "ddr-stream" / "task-runs"


def fail(message: str) -> None:
    raise SystemExit(message)


def resolve_path(raw: str) -> Path:
    if not raw:
        return None
    path = Path(raw)
    if path.is_absolute():
        return path.resolve()
    if path.parts and path.parts[0] in {".omx", ".claude", "scripts"}:
        return (repo_root / path).resolve()
    candidate = (cwd / path).resolve()
    if candidate.exists():
        return candidate
    repo_candidate = (repo_root / path).resolve()
    if repo_candidate.exists():
        return repo_candidate
    return candidate


def load_json(path: Path) -> dict:
    try:
        with path.open(encoding="utf-8") as handle:
            return json.load(handle)
    except FileNotFoundError:
        fail(f"missing file: {path}")
    except json.JSONDecodeError as exc:
        fail(f"invalid json in {path}: {exc}")


def is_relative_to(path: Path, base: Path) -> bool:
    try:
        path.relative_to(base)
        return True
    except ValueError:
        return False


def add_entry(target: list, *, category: str, kind: str, path: Path, note: str) -> None:
    target.append(
        {
            "category": category,
            "kind": kind,
            "path": str(path),
            "note": note,
        }
    )


node_path = resolve_path(node_raw)
plan_path = resolve_path(plan_raw)
task_card_path = resolve_path(task_card_raw) if task_card_raw else None

task_id = None
task_dir = None
if task_card_path:
    if not task_card_path.is_file():
        fail(f"task card file does not exist: {task_card_path}")
    task_card = load_json(task_card_path)
    try:
        validate_task_card_payload(task_card, str(task_card_path))
    except ValidationError as exc:
        fail(str(exc))
    raw_task_id = task_card.get("task_id")
    if raw_task_id is not None:
        if isinstance(raw_task_id, int):
            task_id = f"{raw_task_id:02d}"
        elif isinstance(raw_task_id, str) and raw_task_id.strip().isdigit():
            task_id = f"{int(raw_task_id.strip()):02d}"
        else:
            fail(f"invalid task_id in {task_card_path}")
    task_dir = task_card_path.parent

dependencies = []
cleanup_candidates = []

if node_path:
    if not node_path.is_file():
        fail(f"node topology file does not exist: {node_path}")
    add_entry(
        dependencies,
        category="dependency",
        kind="node_topology",
        path=node_path,
        note="Current task node topology input",
    )

if plan_path:
    if not plan_path.is_file():
        fail(f"rounds spec file does not exist: {plan_path}")
    plan_payload = load_json(plan_path)
    try:
        validate_rounds_spec_payload(plan_payload, str(plan_path))
    except ValidationError as exc:
        fail(str(exc))
    add_entry(
        dependencies,
        category="dependency",
        kind="rounds_spec",
        path=plan_path,
        note="Current task rounds_spec path",
    )
    approval_marker = plan_path.parent / "approved.json"
    if approval_marker.exists():
        approval_payload = load_json(approval_marker)
        try:
            validate_approved_payload(approval_payload, str(approval_marker))
        except ValidationError as exc:
            fail(str(exc))
        add_entry(
            dependencies,
            category="dependency",
            kind="rounds_spec_approval_marker",
            path=approval_marker,
            note="Approval marker for the current task rounds_spec",
        )
    else:
        add_entry(
            cleanup_candidates,
            category="plan_file",
            kind="unapproved_rounds_spec",
            path=plan_path,
            note="Current task rounds_spec exists without an approval marker; confirm whether to delete and reconfigure",
        )

if task_card_path:
    add_entry(
        dependencies,
        category="dependency",
        kind="task_card",
        path=task_card_path,
        note="Current task card input",
    )

shared_tmp = repo_root / "tmp" / "ddr-stream-results"
if shared_tmp.exists() and (planned_workdir is None or planned_workdir == shared_tmp):
    add_entry(
        cleanup_candidates,
        category="runtime_artifact",
        kind="tmp_workspace",
        path=shared_tmp,
        note="Shared DDR scratch workspace from previous runs",
    )

if task_dir:
    legacy_task_config = task_dir / "config.json"
    if legacy_task_config.exists():
        add_entry(
            cleanup_candidates,
            category="runtime_artifact",
            kind="legacy_task_config",
            path=legacy_task_config,
            note="Legacy task-local config beside the task card",
        )

if task_id:
    run_root = state_root
    for path_text in sorted(glob.glob(str(run_root / "run-*" / f"task-{task_id}" / "config.json"))):
        path_obj = Path(path_text)
        if current_run_root and is_relative_to(path_obj, current_run_root):
            continue
        add_entry(
            cleanup_candidates,
            category="runtime_artifact",
            kind="task_runtime_config",
            path=path_obj,
            note="Previous run's generated runtime config for this task id",
        )

    for path_text in sorted(glob.glob(str(run_root / "run-*" / f"task-{task_id}" / "preflight.json"))):
        path_obj = Path(path_text)
        if current_run_root and is_relative_to(path_obj, current_run_root):
            continue
        add_entry(
            cleanup_candidates,
            category="runtime_artifact",
            kind="task_preflight_report",
            path=path_obj,
            note="Previous run's preflight report for this task id",
        )

    for path_text in sorted(glob.glob(str(run_root / "run-*" / "manifest.json"))):
        path_obj = Path(path_text)
        if current_run_root and is_relative_to(path_obj, current_run_root):
            continue
        add_entry(
            cleanup_candidates,
            category="runtime_artifact",
            kind="run_manifest",
            path=path_obj,
            note="Previous multi-task manifest; verify it does not belong to the current run before reuse",
        )

report = {
    "schema_version": 1,
    "task_id": task_id,
    "dependencies": dependencies,
    "cleanup_candidates": cleanup_candidates,
    "has_cleanup_candidates": bool(cleanup_candidates),
}

print(json.dumps(report, indent=2, ensure_ascii=False))
PY
