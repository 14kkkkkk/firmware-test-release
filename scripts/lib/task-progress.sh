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

# ---------------------------------------------------------------------------
# Generic, test-agnostic progress API.
#
# Any test procedure (bash) can source this library through the exported
# FIRMWARE_TEST_PROGRESS_LIB path and emit structured, real-time progress
# without knowing anything about the common runner internals:
#
#   fwtest_round_start <item> <round> <total_rounds>
#   fwtest_round_done  <item> <round> <status> [reason] [duration_seconds]
#   fwtest_item_start  <item> [index] [total_items]
#   fwtest_item_done   <item> <status> <pass> <fail> <error> [rounds] [duration_seconds]
#
# Every call writes a JSONL event + status snapshot (when running under
# firmware-test-task.sh) and prints one timestamped human line so the console
# shows progress in real time. Non-bash producers may instead print a marker
# line `[FWPROGRESS] {"phase":"...","status":"...","message":"..."}`; the
# common runner renders/persists it identically.
# ---------------------------------------------------------------------------
fwtest_timestamp() {
    date '+%Y/%m/%d %H:%M:%S'
}

fwtest_report() {
    local phase="$1"
    local status="$2"
    local message="$3"
    shift 3
    local stamp
    stamp="$(fwtest_timestamp)"
    printf '[%s]: %s\n' "$stamp" "$message" >&2
    emit_progress_event_kv "$phase" "$status" "$message" "$@" >&2 || true
}

fwtest_round_start() {
    local item="$1"
    local round="$2"
    local total="${3:-}"
    local message="round begin: item=$item round=$round"
    [[ -n "$total" ]] && message+="/$total"
    local details=("item=$item" "round=$round")
    [[ -n "$total" ]] && details+=("total=$total")
    fwtest_report round running "$message" "${details[@]}"
}

fwtest_round_done() {
    local item="$1"
    local round="$2"
    local status="$3"
    local reason="${4:-}"
    local duration="${5:-}"
    local message="round end: item=$item round=$round status=$status"
    [[ -n "$reason" ]] && message+=" reason=$reason"
    [[ -n "$duration" ]] && message+=" duration=${duration}s"
    local details=("item=$item" "round=$round")
    [[ -n "$reason" ]] && details+=("reason=$reason")
    [[ -n "$duration" ]] && details+=("duration_seconds=$duration")
    fwtest_report round "$status" "$message" "${details[@]}"
}

fwtest_item_start() {
    local item="$1"
    local index="${2:-}"
    local total="${3:-}"
    local message="item begin: $item"
    [[ -n "$index" && -n "$total" ]] && message+=" ($index/$total)"
    local details=("item=$item")
    [[ -n "$index" ]] && details+=("index=$index")
    [[ -n "$total" ]] && details+=("total=$total")
    fwtest_report item running "$message" "${details[@]}"
}

fwtest_item_done() {
    local item="$1"
    local status="$2"
    local pass="${3:-0}"
    local fail="${4:-0}"
    local error="${5:-0}"
    local rounds="${6:-}"
    local duration="${7:-}"
    local message="item end: $item final=$status pass=$pass fail=$fail error=$error"
    [[ -n "$rounds" ]] && message+=" rounds=$rounds"
    [[ -n "$duration" ]] && message+=" duration=${duration}s"
    local details=(
        "item=$item"
        "pass_count=$pass"
        "fail_count=$fail"
        "error_count=$error"
    )
    [[ -n "$rounds" ]] && details+=("rounds=$rounds")
    [[ -n "$duration" ]] && details+=("duration_seconds=$duration")
    fwtest_report item "$status" "$message" "${details[@]}"
}

# Parse a `[FWPROGRESS] {json}` marker (language-agnostic producer) and write a
# normalized progress event. Prints the timestamped human line to stdout so the
# common runner can render and append it to test.log.
emit_progress_from_json() {
    local payload="$1"
    "$(task_progress_python_bin)" - \
        "${FIRMWARE_TEST_PROGRESS_FILE:-}" \
        "${FIRMWARE_TEST_STATUS_FILE:-}" \
        "${FIRMWARE_TEST_RUN_ID:-}" \
        "${FIRMWARE_TEST_WORKDIR:-}" \
        "${FIRMWARE_TEST_LOG_FILE:-}" \
        "$payload" <<'PY'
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
    payload,
) = sys.argv[1:7]

try:
    data = json.loads(payload)
except json.JSONDecodeError as exc:
    raise SystemExit(f"invalid [FWPROGRESS] JSON: {exc}")
if not isinstance(data, dict):
    raise SystemExit("[FWPROGRESS] payload must be a JSON object")

phase = str(data.pop("phase", "test_progress") or "test_progress")
status = str(data.pop("status", "running") or "running")
message = str(data.pop("message", "") or "")
if not message:
    message = json.dumps(data, ensure_ascii=False)

stamp = _dt.datetime.now().strftime("%Y/%m/%d %H:%M:%S")
print(f"[{stamp}]: {message}", flush=True)

if progress_file and status_file:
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
    event.update(data)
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
