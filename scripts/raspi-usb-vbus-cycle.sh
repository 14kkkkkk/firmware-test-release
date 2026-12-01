#!/usr/bin/env bash
set -euo pipefail

TARGET_VIDPID="${TARGET_VIDPID:-04b4:1235}"
TARGET_NAME="${TARGET_NAME:-EM100PRO}"
UHUBCTL="${UHUBCTL:-/usr/sbin/uhubctl}"
PIN_CTRL="${PIN_CTRL:-/usr/bin/pinctrl}"
VBUS_GPIO="${VBUS_GPIO:-42}"
VBUS_ALT="${VBUS_ALT:-a2}"
HUB_LOCATION="${HUB_LOCATION:-}"
HUB_PORT="${HUB_PORT:-}"

ACTION="cycle"
DELAY=3
WAIT=5
VERIFY_TIMEOUT=20
COUNT=1
INTERVAL=2
FORCE=0
RESTORE_ON_EXIT=0

usage() {
    cat <<'USAGE'
Usage: raspi-usb-vbus-cycle.sh [action] [options]

Run this script directly on the Raspberry Pi. It cuts the real USB VBUS power
by overriding the USB_VBUS_EN pin, then restores it and verifies that the
target (default: DediProg EM100PRO, 04b4:1235) re-enumerates.

Important: on this Pi the USB_VBUS_EN GPIO controls the USB power switch for
all ports on the same switch, so the CH340 serial adapter also loses power
while the VBUS is cut.

Actions:
  cycle        Power off, wait, power on, verify re-enumeration (default)
  off          Cut USB VBUS and leave it off
  on           Restore USB VBUS and verify target is present
  status       Show target, hub port, and VBUS GPIO state
  list         List all switchable USB hubs and ports

Options:
  -a, --action ACTION      cycle|off|on|status|list
  -l, --hub LOCATION       USB hub location used for status/detection
  -p, --port PORT          Hub port number used for status/detection
      --vidpid VIDPID      Target USB VID:PID (default: 04b4:1235)
      --name NAME          Target name used in logs (default: EM100PRO)
      --gpio GPIO          USB_VBUS_EN GPIO number (default: 42)
      --alt ALT            GPIO alt function to restore (default: a2)
      --delay SECONDS      Power-off duration during cycle (default: 3)
      --wait SECONDS       Wait after power-on before verification (default: 5)
      --count N            Number of cycles (default: 1)
      --interval SECONDS   Delay between cycles (default: 2)
      --force              Cycle even if the target is not currently present
  -h, --help               Show this help

Environment:
  TARGET_VIDPID, TARGET_NAME, UHUBCTL, PIN_CTRL, VBUS_GPIO, VBUS_ALT,
  HUB_LOCATION, HUB_PORT

Examples:
  ./raspi-usb-vbus-cycle.sh status
  ./raspi-usb-vbus-cycle.sh cycle
  ./raspi-usb-vbus-cycle.sh cycle --count 10 --interval 5
  ./raspi-usb-vbus-cycle.sh off
  ./raspi-usb-vbus-cycle.sh on
USAGE
}

die() {
    echo "error: $*" >&2
    exit 1
}

log() {
    echo "[usb-hotplug] $*"
}

require_number() {
    [[ "$2" =~ ^[0-9]+$ ]] || die "$1 must be a non-negative integer, got: $2"
}

priv() {
    if [[ "$EUID" -eq 0 ]]; then
        "$@"
    else
        sudo -n "$@" || die "sudo failed; this script needs passwordless sudo for $*"
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        cycle|off|on|status|list)
            ACTION="$1"
            shift
            ;;
        -a|--action)
            [[ $# -ge 2 ]] || die "$1 requires a value"
            ACTION="$2"
            shift 2
            ;;
        -l|--hub)
            [[ $# -ge 2 ]] || die "$1 requires a value"
            HUB_LOCATION="$2"
            shift 2
            ;;
        -p|--port)
            [[ $# -ge 2 ]] || die "$1 requires a value"
            HUB_PORT="$2"
            shift 2
            ;;
        --vidpid)
            [[ $# -ge 2 ]] || die "$1 requires a value"
            TARGET_VIDPID="$2"
            shift 2
            ;;
        --name)
            [[ $# -ge 2 ]] || die "$1 requires a value"
            TARGET_NAME="$2"
            shift 2
            ;;
        --gpio)
            [[ $# -ge 2 ]] || die "$1 requires a value"
            VBUS_GPIO="$2"
            shift 2
            ;;
        --alt)
            [[ $# -ge 2 ]] || die "$1 requires a value"
            VBUS_ALT="$2"
            shift 2
            ;;
        --delay)
            [[ $# -ge 2 ]] || die "$1 requires a value"
            DELAY="$2"
            shift 2
            ;;
        --wait)
            [[ $# -ge 2 ]] || die "$1 requires a value"
            WAIT="$2"
            shift 2
            ;;
        --count)
            [[ $# -ge 2 ]] || die "$1 requires a value"
            COUNT="$2"
            shift 2
            ;;
        --interval)
            [[ $# -ge 2 ]] || die "$1 requires a value"
            INTERVAL="$2"
            shift 2
            ;;
        --force)
            FORCE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown argument: $1 (see --help)"
            ;;
    esac
done

case "$ACTION" in
    cycle|off|on|status|list) ;;
    *) die "invalid action: $ACTION (expected cycle|off|on|status|list)" ;;
esac

require_number "--delay" "$DELAY"
require_number "--wait" "$WAIT"
require_number "--count" "$COUNT"
require_number "--interval" "$INTERVAL"
require_number "--gpio" "$VBUS_GPIO"
[[ "$VBUS_GPIO" -ge 0 ]] || die "--gpio must be a valid GPIO number"
[[ "$COUNT" -ge 1 ]] || die "--count must be at least 1"

command -v awk >/dev/null 2>&1 || die "awk not found"
command -v lsusb >/dev/null 2>&1 || die "lsusb not found"
[[ -x "$UHUBCTL" ]] || die "$UHUBCTL not found or not executable"
[[ -x "$PIN_CTRL" ]] || die "$PIN_CTRL not found or not executable"

cleanup() {
    if [[ "$RESTORE_ON_EXIT" -eq 1 ]]; then
        log "restoring USB VBUS on GPIO$VBUS_GPIO before exit"
        priv "$PIN_CTRL" set "$VBUS_GPIO" "$VBUS_ALT" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

hub_status() {
    priv "$UHUBCTL" -l "$HUB_LOCATION" -p "$HUB_PORT"
}

target_present() {
    hub_status 2>/dev/null | grep -qi "$TARGET_VIDPID"
}

gpio_state() {
    priv "$PIN_CTRL" get "$VBUS_GPIO" 2>/dev/null || true
}

detect_target_port() {
    local out detected first
    out="$(priv "$UHUBCTL")" || die "failed to query USB hubs"
    detected="$(
        printf '%s\n' "$out" | awk -v target="$TARGET_VIDPID" '
            /^Current status for hub [0-9]+ / { hub = $5 }
            /^  Port [0-9]+:/ && index(tolower($0), tolower(target)) {
                port = $2
                sub(/:$/, "", port)
                print hub, port
            }
        '
    )"
    [[ -n "$detected" ]] || die "target $TARGET_VIDPID ($TARGET_NAME) not found on any switchable hub"
    first="$(printf '%s\n' "$detected" | head -n 1)"
    log "detected $TARGET_NAME on hub ${first%% *}, port ${first##* }"
    [[ -n "$HUB_LOCATION" ]] || HUB_LOCATION="${first%% *}"
    [[ -n "$HUB_PORT" ]] || HUB_PORT="${first##* }"
}

resolve_port() {
    if [[ -z "$HUB_LOCATION" || -z "$HUB_PORT" ]]; then
        detect_target_port
    fi
}

power_off() {
    log "cutting USB VBUS via GPIO$VBUS_GPIO"
    priv "$PIN_CTRL" set "$VBUS_GPIO" op dl
}

power_on() {
    log "restoring USB VBUS via GPIO$VBUS_GPIO ($VBUS_ALT)"
    priv "$PIN_CTRL" set "$VBUS_GPIO" "$VBUS_ALT"
    if [[ -n "$HUB_LOCATION" && -n "$HUB_PORT" ]]; then
        priv "$UHUBCTL" -l "$HUB_LOCATION" -p "$HUB_PORT" -a on >/dev/null 2>&1 || true
    fi
}

wait_for_target() {
    local before="$1"
    local after deadline
    deadline=$((SECONDS + VERIFY_TIMEOUT))
    while (( SECONDS < deadline )); do
        after="$(lsusb -d "$TARGET_VIDPID" 2>/dev/null || true)"
        if [[ -n "$after" && ( -z "$before" || "$before" != "$after" ) ]]; then
            log "re-enumerated: $after"
            return 0
        fi
        sleep 1
    done
    return 1
}

cycle_once() {
    if [[ "$FORCE" -ne 1 ]] && ! target_present; then
        die "$TARGET_NAME ($TARGET_VIDPID) is not present on hub $HUB_LOCATION port $HUB_PORT; use --force to cycle anyway"
    fi

    local before
    before="$(lsusb -d "$TARGET_VIDPID" 2>/dev/null || true)"
    RESTORE_ON_EXIT=1
    power_off
    sleep "$DELAY"
    power_on
    RESTORE_ON_EXIT=0
    sleep "$WAIT"
    wait_for_target "$before" || die "$TARGET_NAME did not re-enumerate within ${VERIFY_TIMEOUT}s after power cycle"
}

show_status() {
    resolve_port
    if target_present; then
        log "$TARGET_NAME present on hub $HUB_LOCATION port $HUB_PORT"
    else
        log "$TARGET_NAME absent on hub $HUB_LOCATION port $HUB_PORT"
    fi
    log "GPIO$VBUS_GPIO: $(gpio_state)"
    hub_status
}

case "$ACTION" in
    status)
        show_status
        ;;
    list)
        priv "$UHUBCTL"
        ;;
    off)
        power_off
        sleep 1
        if [[ -n "$HUB_LOCATION" && -n "$HUB_PORT" ]] && target_present; then
            die "$TARGET_NAME still present after VBUS cut; check --gpio/--alt"
        fi
        log "$TARGET_NAME is now powered off"
        ;;
    on)
        RESTORE_ON_EXIT=1
        power_on
        RESTORE_ON_EXIT=0
        sleep "$WAIT"
        wait_for_target "" || die "$TARGET_NAME is not present after restoring VBUS"
        log "$TARGET_NAME is now powered on"
        ;;
    cycle)
        resolve_port
        for ((i = 1; i <= COUNT; i++)); do
            [[ "$COUNT" -eq 1 ]] || log "cycle $i/$COUNT"
            cycle_once
            if (( i < COUNT )); then
                sleep "$INTERVAL"
            fi
        done
        ;;
esac
