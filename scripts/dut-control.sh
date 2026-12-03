#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

usage() {
    cat <<'HELP'
Usage:
  dut-control.sh --config <place.json> prepare --firmware <firmware.bin> [--poweroff-complete] [--pre-ready-interactions <path>]
  dut-control.sh --config <place.json> capabilities
  dut-control.sh --config <place.json> capability-gate --require <capability> [--require <capability> ...]
  dut-control.sh --config <place.json> power-on [--pre-ready-interactions <path>]
  dut-control.sh --config <place.json> safe-poweroff
  dut-control.sh --config <place.json> reboot --mode <warm|cold> [--boot-timeout SEC] [--boot-log <path>] [--pre-ready-interactions <path>]
  dut-control.sh --config <place.json> exec [--privileged] --command <command>
  dut-control.sh --config <place.json> push --source <path> --target <path>
  dut-control.sh --config <place.json> pull --source <path> --target <path>
  dut-control.sh --config <place.json> serial-interact --steps-file <steps.json> [--transcript <path>]

Stable DUT lifecycle boundary for test skills. The run-scoped config selects
exactly one transport adapter (raspberry_pi or bmc); runtime fallback is forbidden.

Exit codes:
  0   action completed
  2   invalid invocation or config
  64  selected adapter does not implement the requested capability
  *   selected adapter failure, propagated unchanged
HELP
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    usage
    exit 0
fi
if [[ "${1:-}" != "--config" || -z "${2:-}" ]]; then
    usage >&2
    exit 2
fi

CONFIG_FILE="$2"
if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "error: DUT control config does not exist: $CONFIG_FILE" >&2
    exit 2
fi

PYTHON_BIN="${PYTHON_BIN:-python3}"
if ! command -v "$PYTHON_BIN" >/dev/null 2>&1; then
    echo "error: Python interpreter is unavailable: $PYTHON_BIN" >&2
    exit 2
fi
TRANSPORT_TYPE="$("$PYTHON_BIN" - "$CONFIG_FILE" <<'PY'
import json
import sys
from pathlib import Path

try:
    payload = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
except (OSError, json.JSONDecodeError) as exc:
    raise SystemExit(f"error: invalid DUT control config: {exc}")
if not isinstance(payload, dict):
    raise SystemExit("error: DUT control config must be a JSON object")

candidates = set()
for value in (payload.get("transport_type"), payload.get("TRANSPORT_TYPE")):
    if isinstance(value, str) and value.strip():
        candidates.add(value.strip())
tags = payload.get("tags")
if isinstance(tags, dict) and isinstance(tags.get("transport_type"), str):
    candidates.add(tags["transport_type"].strip())
binding = payload.get("control_binding")
if isinstance(binding, dict) and isinstance(binding.get("control_type"), str):
    candidates.add(binding["control_type"].strip())
endpoints = payload.get("endpoints")
if isinstance(endpoints, dict) and isinstance(endpoints.get("bmc"), dict):
    candidates.add("bmc")
if len(candidates) != 1:
    raise SystemExit("error: config must contain exactly one DUT control transport")
transport = next(iter(candidates))
if transport not in {"raspberry_pi", "bmc"}:
    raise SystemExit(f"error: unsupported DUT control transport: {transport}")
print(transport)
PY
)" || exit 2

case "$TRANSPORT_TYPE" in
    raspberry_pi)
        ADAPTER="${DUT_CONTROL_RASPBERRY_PI_ADAPTER:-$SCRIPT_DIR/dut-control-raspberry-pi.sh}"
        ;;
    bmc)
        ADAPTER="${DUT_CONTROL_BMC_ADAPTER:-$SCRIPT_DIR/dut-control-bmc.sh}"
        ;;
esac
if [[ ! -f "$ADAPTER" ]]; then
    echo "error: selected DUT control adapter is missing: $ADAPTER" >&2
    exit 64
fi

if [[ "${3:-}" == "capability-gate" ]]; then
    shift 3
    REQUIRED_CAPABILITIES=()
    while [[ $# -gt 0 ]]; do
        if [[ "$1" != "--require" || -z "${2:-}" ]]; then
            echo "error: capability-gate requires one or more --require <capability> arguments" >&2
            exit 2
        fi
        REQUIRED_CAPABILITIES+=("$2")
        shift 2
    done
    if [[ ${#REQUIRED_CAPABILITIES[@]} -eq 0 ]]; then
        echo "error: capability-gate requires at least one capability" >&2
        exit 2
    fi
    CAPABILITIES_JSON="$(bash "$ADAPTER" --config "$CONFIG_FILE" capabilities)" || exit $?
    "$PYTHON_BIN" - "$CAPABILITIES_JSON" "${REQUIRED_CAPABILITIES[@]}" <<'PY'
import json
import sys

payload = json.loads(sys.argv[1])
required = sys.argv[2:]
available = set(payload.get("capabilities", []))
missing = sorted(set(required) - available)
result = {
    "schema_version": 1,
    "ok": not missing,
    "transport_type": payload.get("transport_type"),
    "required": required,
    "missing": missing,
}
print(json.dumps(result, separators=(",", ":")))
raise SystemExit(64 if missing else 0)
PY
    exit $?
fi

exec bash "$ADAPTER" "$@"
