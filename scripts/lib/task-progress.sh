#!/usr/bin/env bash

task_progress_python_bin() {
    if [[ -n "${PYTHON_BIN:-}" ]]; then
        printf '%s\n' "$PYTHON_BIN"
        return 0
    fi
    printf '%s\n' "python3"
}

emit_progress_event() {
    local phase="$1"
    local status="$2"
    local message="${3:-}"
    local details_json="${4:-{}}"
    local progress_file="${FIRMWARE_TEST_PROGRESS_FILE:-}"
    local status_file="${FIRMWARE_TEST_STATUS_FILE:-}"

    if [[ -z "$progress_file" || -z "$status_file" ]]; then
        return 0
    fi

    "$(task_progress_python_bin)" - \
        "$progress_file" \
        "$status_file" \
        "${FIRMWARE_TEST_RUN_ID:-}" \
        "${FIRMWARE_TEST_WORKDIR:-}" \
        "${FIRMWARE_TEST_LOG_FILE:-}" \
        "$phase" \
        "$status" \
        "$message" \
        "$details_json" <<'PY'
import datetime as _dt
import json
import sys
from pathlib import Path

(
    progress_file,
    status_file,
    run_id,
    workdir,
    test_log_file,
    phase,
    status,
    message,
    details_raw,
) = sys.argv[1:10]

try:
    details = json.loads(details_raw) if details_raw.strip() else {}
except json.JSONDecodeError as exc:
    raise SystemExit(f"progress details must be JSON: {exc}")
if not isinstance(details, dict):
    raise SystemExit("progress details must be a JSON object")

now = _dt.datetime.now(_dt.timezone.utc).isoformat().replace("+00:00", "Z")
event = {
    "timestamp": now,
    "run_id": run_id,
    "phase": phase,
    "status": status,
    "message": message,
    "workdir": workdir,
    "progress_file": progress_file,
    "status_file": status_file,
    "test_log_file": test_log_file,
}
event.update(details)

progress_path = Path(progress_file)
status_path = Path(status_file)
progress_path.parent.mkdir(parents=True, exist_ok=True)
status_path.parent.mkdir(parents=True, exist_ok=True)
with progress_path.open("a", encoding="utf-8") as handle:
    json.dump(event, handle, ensure_ascii=False)
    handle.write("\n")
with status_path.open("w", encoding="utf-8") as handle:
    json.dump(event, handle, ensure_ascii=False, indent=2)
    handle.write("\n")
PY
}

emit_progress_event_kv() {
    local phase="$1"
    local status="$2"
    local message="${3:-}"
    shift 3
    local progress_file="${FIRMWARE_TEST_PROGRESS_FILE:-}"
    local status_file="${FIRMWARE_TEST_STATUS_FILE:-}"

    if [[ -z "$progress_file" || -z "$status_file" ]]; then
        return 0
    fi

    "$(task_progress_python_bin)" - \
        "$progress_file" \
        "$status_file" \
        "${FIRMWARE_TEST_RUN_ID:-}" \
        "${FIRMWARE_TEST_WORKDIR:-}" \
        "${FIRMWARE_TEST_LOG_FILE:-}" \
        "$phase" \
        "$status" \
        "$message" \
        "$@" <<'PY'
import datetime as _dt
import json
import sys
from pathlib import Path

progress_file, status_file, run_id, workdir, test_log_file, phase, status, message = sys.argv[1:9]
items = sys.argv[9:]
details = {}
for item in items:
    key, found, value = item.partition("=")
    if not found or not key:
        raise SystemExit(f"progress detail must be key=value: {item!r}")
    if value.isdigit() or (value.startswith("-") and value[1:].isdigit()):
        details[key] = int(value)
    else:
        details[key] = value

now = _dt.datetime.now(_dt.timezone.utc).isoformat().replace("+00:00", "Z")
event = {
    "timestamp": now,
    "run_id": run_id,
    "phase": phase,
    "status": status,
    "message": message,
    "workdir": workdir,
    "progress_file": progress_file,
    "status_file": status_file,
    "test_log_file": test_log_file,
}
event.update(details)

progress_path = Path(progress_file)
status_path = Path(status_file)
progress_path.parent.mkdir(parents=True, exist_ok=True)
status_path.parent.mkdir(parents=True, exist_ok=True)
with progress_path.open("a", encoding="utf-8") as handle:
    json.dump(event, handle, ensure_ascii=False)
    handle.write("\n")
with status_path.open("w", encoding="utf-8") as handle:
    json.dump(event, handle, ensure_ascii=False, indent=2)
    handle.write("\n")
PY
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    if [[ "${1:-}" != "emit" ]]; then
        echo "usage: task-progress.sh emit <phase> <status> [message] [details-json]" >&2
        exit 2
    fi
    shift
    emit_progress_event "$@"
fi
