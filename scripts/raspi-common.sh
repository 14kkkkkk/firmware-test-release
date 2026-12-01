#!/usr/bin/env bash

_RASPI_COMMON_PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$_RASPI_COMMON_PROJECT_ROOT/scripts/common.sh"

load_config_value() {
    _load_config_value_python "json" "$@"
}

load_ssh_security_policy() {
    local -a policy
    mapfile -t policy < <(get_ssh_security_policy)
    # get_ssh_security_policy runs in a process-substitution subshell, so its
    # non-zero exit (e.g. an unsupported SSH_STRICT_HOST_KEY_CHECKING value)
    # is not visible here. Detect that failure by the resulting empty policy
    # and propagate it as a non-zero return, matching the archive raspi helper
    # contract that load_ssh_security_policy fails closed on invalid input
    # instead of emitting an empty StrictHostKeyChecking/UserKnownHostsFile pair.
    if [[ ${#policy[@]} -lt 2 || -z "${policy[0]}" ]]; then
        return 1
    fi
    printf '%s\n' "${policy[0]}|${policy[1]}"
}

run_ssh_with_password() {
    local host="$1"
    local port="$2"
    local user="$3"
    local password="$4"
    local command="${5-}"
    local ssh_timeout="${6:-30}"

    local ssh_policy
    ssh_policy="$(load_ssh_security_policy)"
    local strict_opt="${ssh_policy%%|*}"
    local known_hosts_opt="${ssh_policy#*|}"

    require_command ssh
    if command -v sshpass >/dev/null 2>&1; then
        SSHPASS="$password" sshpass -e ssh -o "StrictHostKeyChecking=$strict_opt" -o "UserKnownHostsFile=$known_hosts_opt" -o ServerAliveInterval=30 -p "$port" "${user}@${host}" "$command"
        return $?
    fi
    if command -v setsid >/dev/null 2>&1; then
        _run_with_ssh_askpass "$password" \
            ssh -o "StrictHostKeyChecking=$strict_opt" \
                -o "UserKnownHostsFile=$known_hosts_opt" \
                -o "ConnectTimeout=${ssh_timeout}" \
                -o ServerAliveInterval=30 \
                -o ServerAliveCountMax=3 \
                -p "$port" "${user}@${host}" "$command"
        return $?
    fi
    require_command expect
    run_ssh_with_password_expect "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$command" "$ssh_timeout"
}

run_scp_with_password() {
    local local_path="$1"
    local host="$2"
    local port="$3"
    local user="$4"
    local password="$5"
    local remote_path="$6"

    local ssh_policy
    ssh_policy="$(load_ssh_security_policy)"
    local strict_opt="${ssh_policy%%|*}"
    local known_hosts_opt="${ssh_policy#*|}"

    require_command scp
    if command -v sshpass >/dev/null 2>&1; then
        SSHPASS="$password" sshpass -e scp -o "StrictHostKeyChecking=$strict_opt" -o "UserKnownHostsFile=$known_hosts_opt" -P "$port" "$local_path" "${user}@${host}:${remote_path}"
        return $?
    fi
    if command -v setsid >/dev/null 2>&1; then
        _run_with_ssh_askpass "$password" \
            scp -o "StrictHostKeyChecking=$strict_opt" \
                -o "UserKnownHostsFile=$known_hosts_opt" \
                -o ServerAliveInterval=30 \
                -o ServerAliveCountMax=3 \
                -P "$port" "$local_path" "${user}@${host}:${remote_path}"
        return $?
    fi
    require_command expect
    run_scp_to_remote_expect "$local_path" "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$remote_path" 0
}

read_test_board_ip_from_serial() {
    local serial_port="$1"
    local serial_baud="$2"
    local serial_max_wait="$3"
    local ip_regex="${4:-}"

    _require_python_bin
    "$PYTHON_BIN" - "$serial_port" "$serial_baud" "$serial_max_wait" "$ip_regex" <<'PY'
import codecs
import re
import subprocess
import sys
import time

import serial

serial_port, serial_baud, serial_max_wait, ip_regex = sys.argv[1:5]
deadline = time.time() + max(float(serial_max_wait or "0"), 1.0)
pattern = re.compile(ip_regex or r"\b(?:\d{1,3}\.){3}\d{1,3}\b")
buffer = ""
decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
try:
    subprocess.run(["fuser", "-k", serial_port], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
except FileNotFoundError as exc:
    raise SystemExit(f"serial cleanup probe failed before open: {exc}")
ser = serial.Serial(serial_port, int(serial_baud or "115200"), timeout=0.2)
try:
    while time.time() < deadline:
        chunk = ser.read(256)
        if chunk:
            buffer += decoder.decode(chunk)
            match = pattern.search(buffer)
            if match:
                print(match.group(0))
                sys.exit(0)
        else:
            time.sleep(0.1)
finally:
    ser.close()

print(f"unable to parse TEST_BOARD_IP from serial output: {buffer}", file=sys.stderr)
sys.exit(1)
PY
}

resolve_test_board_ip() {
    local config_file="$1"
    local current_ip
    current_ip="$(load_first_config_value "$config_file" "TEST_BOARD_IP" "SERVER_IP")"
    if [[ -n "$current_ip" ]]; then
        printf '%s\n' "$current_ip"
        return 0
    fi

    local serial_port serial_baud serial_max_wait ip_regex
    serial_port="$(load_first_config_value "$config_file" "SERIAL_PORT")"
    serial_baud="$(load_first_config_value "$config_file" "SERIAL_BAUD" "BAUD_RATE")"
    serial_max_wait="$(load_first_config_value "$config_file" "SERIAL_MAX_WAIT")"
    ip_regex="$(load_first_config_value "$config_file" "TEST_BOARD_IP_REGEX")"

    if [[ -z "$serial_port" ]]; then
        echo "error: SERIAL_PORT is required to resolve TEST_BOARD_IP" >&2
        exit 1
    fi

    current_ip="$(read_test_board_ip_from_serial "$serial_port" "${serial_baud:-115200}" "${serial_max_wait:-60}" "$ip_regex")"
    update_config_value "$config_file" "TEST_BOARD_IP" "$current_ip" >/dev/null
    printf '%s\n' "$current_ip"
}

run_pyserial_command() {
    local serial_port="$1"
    local serial_baud="$2"
    local command_text="$3"
    local line_ending="${4:-crlf}"

    _require_python_bin
    "$PYTHON_BIN" - "$serial_port" "$serial_baud" "$command_text" "$line_ending" <<'PY'
import subprocess
import sys

import serial

serial_port, serial_baud, command_text, line_ending = sys.argv[1:5]
newline = "\r\n" if (line_ending or "").strip().lower() == "crlf" else "\n"
try:
    subprocess.run(["fuser", "-k", serial_port], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
except FileNotFoundError as exc:
    raise SystemExit(f"serial cleanup probe failed before open: {exc}")
ser = serial.Serial(serial_port, int(serial_baud or "115200"), timeout=1)
try:
    ser.write(f"{command_text}{newline}".encode("utf-8"))
    ser.flush()
finally:
    ser.close()
PY
}

shell_single_quote() {
    local value="$1"
    printf "'%s'" "${value//\'/\'\\\'\'}"
}

remote_pyserial_python_prelude() {
    local venv_dir="${REMOTE_PYSERIAL_VENV_DIR:-.ddr-stream-pyserial-venv}"

    cat <<EOF
set -e
REMOTE_PYSERIAL_VENV_DIR=$(shell_single_quote "$venv_dir")
if python3 -c 'import serial' >/dev/null 2>&1; then
    REMOTE_PYSERIAL_PYTHON=python3
else
    echo "[pyserial] python3 serial module is missing; preparing venv at \$REMOTE_PYSERIAL_VENV_DIR" >&2
    if [ ! -x "\$REMOTE_PYSERIAL_VENV_DIR/bin/python3" ]; then
        python3 -m venv "\$REMOTE_PYSERIAL_VENV_DIR" || exit 1
    fi
    REMOTE_PYSERIAL_PYTHON="\$REMOTE_PYSERIAL_VENV_DIR/bin/python3"
    if ! "\$REMOTE_PYSERIAL_PYTHON" -c 'import serial' >/dev/null 2>&1; then
        if ! "\$REMOTE_PYSERIAL_PYTHON" -m pip --version >/dev/null 2>&1; then
            "\$REMOTE_PYSERIAL_PYTHON" -m ensurepip --upgrade >/dev/null || exit 1
        fi
        "\$REMOTE_PYSERIAL_PYTHON" -m pip install pyserial >/dev/null
    fi
fi
EOF
}

run_remote_serial_cleanup_probe() {
    local pi_host="$1" pi_port="$2" pi_user="$3" pi_password="$4" serial_port="$5"
    if [[ -z "$serial_port" ]]; then
        echo "error: SERIAL_PORT is required for remote serial cleanup probe" >&2
        return 1
    fi

    local remote_command
    remote_command=$(cat <<EOF
$(remote_pyserial_python_prelude)
"\$REMOTE_PYSERIAL_PYTHON" - $(shell_single_quote "$serial_port") <<'PY'
import subprocess
import sys

serial_port = sys.argv[1]
subprocess.run(["fuser", "-k", serial_port], check=False)
PY
EOF
)
    run_ssh_with_password "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$remote_command" >/dev/null 2>&1
}

require_remote_serial_cleanup_probe() {
    local pi_host="$1" pi_port="$2" pi_user="$3" pi_password="$4" serial_port="$5" context_label="$6"
    if run_remote_serial_cleanup_probe "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$serial_port"; then
        return 0
    fi
    echo "error: remote serial cleanup probe failed before $context_label" >&2
    return 1
}

# Migrated from the archive monolith (archive ddr-stream-test.sh:259-327) as
# part of KI-4 closure (D1 T2.3). The DEFAULT DDR execution path runs the
# remote launcher through the Raspberry Pi pyserial proxy; this function opens
# the serial port, sends the command, streams output, and exits on the done
# marker carrying the remote exit code. The Python heredoc body is verbatim
# archive; only the trailing ssh call drops the CONFIG_FILE= prefix the archive
# monolith used (root run_ssh_with_password resolves SSH policy via
# load_ssh_security_policy, not CONFIG_FILE; see run_remote_serial_cleanup_probe
# above for the established root convention). CONFIG_FILE stays in-process
# visible for any callee that needs it, so no prefix/export is required.
run_raspberry_pi_command_over_pyserial() {
    local pi_host="$1"
    local pi_port="$2"
    local pi_user="$3"
    local pi_password="$4"
    local serial_port="$5"
    local serial_baud="$6"
    local dut_username="$7"
    local dut_password="$8"
    local command_text="$9"
    local max_wait="${10}"
    local done_marker="${11}"
    local login_prompt="${12:-ft login:}"
    local success_keyword="${13:-Welcome}"
    local privileged="${14:-0}"
    local probe_interval="${DUT_CONTROL_SERIAL_IDLE_PROBE_SECONDS:-0}"
    local probe_response="${DUT_CONTROL_SERIAL_IDLE_PROBE_RESPONSE_SECONDS:-10}"

    if [[ -z "$pi_host" || -z "$pi_user" ]]; then
        echo "错误: 缺少 Raspberry Pi SSH 连接信息，无法通过树莓派 pyserial 启动 DDR" >&2
        return 1
    fi
    if [[ -z "$serial_port" ]]; then
        echo "错误: SERIAL_PORT 为空，无法通过树莓派 pyserial 启动 DDR" >&2
        return 1
    fi
    if [[ -z "$dut_username" || -z "$dut_password" ]]; then
        echo "错误: 缺少 DUT 登录凭据，无法通过 pyserial 登录 DUT" >&2
        return 1
    fi

    local credential_payload_path remote_credential_path credential_marker remote_command remote_rc
    umask 077
    credential_marker="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \\n')"
    remote_credential_path=".dut-control-credential-$credential_marker"
    remote_command=$(cat <<EOF
$(remote_pyserial_python_prelude)
credential_payload_path=$(shell_single_quote "$remote_credential_path")
trap 'rm -f "\$credential_payload_path"' EXIT
"\$REMOTE_PYSERIAL_PYTHON" - $(shell_single_quote "$serial_port") $(shell_single_quote "$serial_baud") $(shell_single_quote "$dut_username") $(shell_single_quote "$remote_credential_path") $(shell_single_quote "$command_text") $(shell_single_quote "$max_wait") $(shell_single_quote "$done_marker") $(shell_single_quote "$login_prompt") $(shell_single_quote "$success_keyword") $(shell_single_quote "$privileged") $(shell_single_quote "$probe_interval") $(shell_single_quote "$probe_response") <<'PY'
import codecs
import re
import shlex
import subprocess
import sys
import time

import serial

serial_port, serial_baud, dut_username, credential_payload_path, command_text, max_wait, done_marker, login_prompt, success_keyword, privileged_raw, probe_interval_raw, probe_response_raw = sys.argv[1:13]
dut_password = open(credential_payload_path, encoding="utf-8").read()
privileged = privileged_raw == "1"
deadline = time.time() + max(float(max_wait or "3600"), 5.0)
marker_pattern = re.compile(re.escape(done_marker) + r":(\d+)")
sudo_password_prompt = f"{done_marker}:SUDO_PASSWORD:"
buffer = ""
login_state = "wait_prompt"
last_nudge_at = 0.0
last_rx_at = time.time()
redaction_tail = [""]
decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
read_error_streak = 0
probe_interval = max(float(probe_interval_raw or "0"), 0.0)
probe_response = max(float(probe_response_raw or "10"), 1.0)
last_probe_at = 0.0
probe_pending = False
probe_deadline = 0.0
probe_count = 0


def sendline(ser, text: str = "") -> None:
    ser.write(f"{text}\n".encode("utf-8"))
    ser.flush()


def has_login_prompt(text: str) -> bool:
    if login_prompt and login_prompt in text:
        return True
    return re.search(r"(?im)(?:^|\n).{0,80}(?:login|登录)\s*[:：]\s*$", text) is not None


def has_password_prompt(text: str) -> bool:
    return re.search(r"(?im)(?:^|\n).{0,80}(?:password|密码|口令)\s*[:：]\s*$", text) is not None


def has_sudo_password_prompt(text: str) -> bool:
    return re.search(r"(?m)^" + re.escape(sudo_password_prompt), text) is not None


def has_shell_prompt(text: str) -> bool:
    patterns = [
        r"(?:^|\n)[^\n]*[@:][^\n]*[\$#]\s*$",
        r"(?:^|\n)[^\n]*[\$#]\s*$",
    ]
    return any(re.search(pattern, text, re.MULTILINE) for pattern in patterns)


def write_redacted(text: str, *, final: bool = False) -> None:
    combined = redaction_tail[0] + text
    visible_parts = []
    while len(combined) >= len(dut_password):
        if combined.startswith(dut_password):
            visible_parts.append("[REDACTED]")
            combined = combined[len(dut_password):]
        else:
            visible_parts.append(combined[0])
            combined = combined[1:]
    if final:
        visible_parts.append(combined)
        combined = ""
    redaction_tail[0] = combined
    sys.stdout.write("".join(visible_parts))
    sys.stdout.flush()


try:
    subprocess.run(["fuser", "-k", serial_port], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
except FileNotFoundError as exc:
    raise SystemExit(f"serial cleanup probe failed before open: {exc}")

ser = serial.Serial(serial_port, int(serial_baud or "115200"), timeout=0.3)
try:
    sendline(ser)
    command_sent = False
    sudo_password_sent = False
    while time.time() < deadline:
        try:
            chunk = ser.read(512)
            read_error_streak = 0
        except (serial.SerialException, OSError):
            # USB-serial can transiently raise "readable but no data" after a
            # power event. Treat as no-data and periodically reopen instead of
            # aborting the command.
            chunk = b""
            read_error_streak += 1
            if read_error_streak % 20 == 0:
                try:
                    ser.close()
                except Exception:
                    pass
                try:
                    ser = serial.Serial(serial_port, int(serial_baud or "115200"), timeout=0.3)
                except Exception:
                    pass
            time.sleep(0.1)

        if chunk:
            text = decoder.decode(chunk)
            write_redacted(text)
            buffer += text
            last_nudge_at = time.time()
            last_rx_at = time.time()
            probe_pending = False
        elif time.time() - last_nudge_at > 1.5:
            if not command_sent:
                sendline(ser)
            last_nudge_at = time.time()

        if success_keyword and success_keyword in buffer and not command_sent:
            login_state = "logged_in"
            if has_shell_prompt(buffer):
                login_state = "shell_ready"

        if not command_sent and has_login_prompt(buffer):
            sendline(ser, dut_username)
            login_state = "login_sent"
            buffer = ""
            continue

        if not command_sent and has_password_prompt(buffer) and login_state == "login_sent":
            sendline(ser, dut_password)
            login_state = "password_sent"
            buffer = ""
            continue

        if not command_sent and (has_shell_prompt(buffer) or login_state == "logged_in"):
            command_body = f"sh -c {shlex.quote(command_text)}"
            if privileged:
                command_body = (
                    'if [ "\$(id -u)" -eq 0 ]; then '
                    f"{command_body}; else sudo -S -p {shlex.quote(sudo_password_prompt)} -- "
                    f"{command_body}; fi"
                )
            sendline(
                ser,
                f"{command_body}; __dut_control_rc=\$?; "
                f"printf '\\\\n{done_marker}:%s\\\\n' \"\$__dut_control_rc\"",
            )
            command_sent = True
            last_probe_at = time.time()
            buffer = ""
            continue

        if command_sent:
            if privileged and not sudo_password_sent and has_sudo_password_prompt(buffer):
                sendline(ser, dut_password)
                sudo_password_sent = True
                buffer = ""
                continue
            match = marker_pattern.search(buffer)
            if match:
                raise SystemExit(int(match.group(1)))

        if command_sent and probe_interval > 0:
            now = time.time()
            if probe_pending:
                if now >= probe_deadline:
                    print(
                        f"[serial-idle-probe] no serial response within "
                        f"{probe_response:.0f}s after Enter probe #{probe_count}; "
                        f"treating DUT as hung",
                        file=sys.stderr,
                        flush=True,
                    )
                    raise SystemExit(124)
            elif now - last_probe_at >= probe_interval:
                probe_count += 1
                print(
                    f"[serial-idle-probe] sending Enter probe #{probe_count} "
                    f"after {probe_interval:.0f}s",
                    file=sys.stderr,
                    flush=True,
                )
                try:
                    sendline(ser)
                except (serial.SerialException, OSError) as exc:
                    print(
                        f"[serial-idle-probe] serial write failed: {exc}; "
                        f"treating DUT as hung",
                        file=sys.stderr,
                        flush=True,
                    )
                    raise SystemExit(124)
                last_probe_at = now
                probe_pending = True
                probe_deadline = now + probe_response

        if not command_sent and probe_interval > 0:
            # 命令下发前若串口长时间完全无输出（例如 DUT 在登录/下发命令阶段就
            # panic/卡死），900s 探活尚未启用，否则会一直等到 exec_timeout
            # （默认 604800s）。这里用固定静默阈值提前判定挂死，退出 124，交由
            # 扫描记该轮 fail 并继续。
            pre_command_idle = max(probe_response * 6.0, 120.0)
            if time.time() - last_rx_at >= pre_command_idle:
                print(
                    f"[serial-idle-probe] no serial response within "
                    f"{pre_command_idle:.0f}s before command dispatch "
                    f"(state={login_state}); treating DUT as hung",
                    file=sys.stderr,
                    flush=True,
                )
                raise SystemExit(124)

    raise SystemExit(f"serial DDR command timed out before marker {done_marker!r} (state={login_state})")
finally:
    write_redacted("", final=True)
    ser.close()
PY
EOF
)
    credential_payload_path="$(mktemp)"
    chmod 600 "$credential_payload_path"
    printf '%s' "$dut_password" > "$credential_payload_path"
    if ! run_scp_with_password \
        "$credential_payload_path" "$pi_host" "$pi_port" "$pi_user" "$pi_password" \
        "$remote_credential_path"; then
        rm -f "$credential_payload_path"
        echo "error: failed to transfer temporary DUT credential payload" >&2
        return 1
    fi
    rm -f "$credential_payload_path"

    remote_rc=0
    run_ssh_with_password "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$remote_command" || remote_rc=$?
    if [[ "$remote_rc" -ne 0 ]]; then
        run_ssh_with_password \
            "$pi_host" "$pi_port" "$pi_user" "$pi_password" \
            "rm -f $(shell_single_quote "$remote_credential_path")" >/dev/null 2>&1 || true
    fi
    return "$remote_rc"
}

run_remote_serial_login_sequence() {
    local pi_host="$1" pi_port="$2" pi_user="$3" pi_password="$4" serial_port="$5" serial_baud="$6" username="$7" password="$8" max_wait="$9" login_prompt="${10:-ft login:}" success_keyword="${11:-Welcome}" power_on_command="${12:-}" power_on_retries="${13:-1}" probe_seconds="${14:-20}"
    if [[ -z "$serial_port" ]]; then
        echo "error: SERIAL_PORT is required for remote serial login" >&2
        exit 1
    fi
    require_remote_serial_cleanup_probe "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$serial_port" "remote serial login" || return 1

    local ssh_timeout_sec remote_command marker remote_helper helper_path
    local credential_path remote_credential_path
    _require_python_bin
    helper_path="$_RASPI_COMMON_PROJECT_ROOT/scripts/lib/raspi_serial_login.py"
    [[ -f "$helper_path" ]] || { echo "error: serial login helper is missing" >&2; return 1; }
    marker="$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    remote_helper=".firmware-test-serial-login-$marker.py"
    remote_credential_path=".firmware-test-serial-password-$marker"
    if ! run_scp_with_password "$helper_path" "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$remote_helper"; then
        return 1
    fi
    umask 077
    credential_path="$(mktemp)"
    chmod 600 "$credential_path"
    printf '%s' "$password" > "$credential_path"
    if ! run_scp_with_password "$credential_path" "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$remote_credential_path"; then
        rm -f "$credential_path"
        run_ssh_with_password "$pi_host" "$pi_port" "$pi_user" "$pi_password" \
            "rm -f $(shell_single_quote "$remote_helper")" >/dev/null 2>&1 || true
        return 1
    fi
    rm -f "$credential_path"
    remote_command=$(cat <<EOF
$(remote_pyserial_python_prelude)
trap 'rm -f $(shell_single_quote "$remote_helper") $(shell_single_quote "$remote_credential_path")' EXIT
"\$REMOTE_PYSERIAL_PYTHON" $(shell_single_quote "$remote_helper") \
    --serial-port $(shell_single_quote "$serial_port") \
    --serial-baud $(shell_single_quote "$serial_baud") \
    --username $(shell_single_quote "$username") \
    --credential-file $(shell_single_quote "$remote_credential_path") \
    --max-wait $(shell_single_quote "$max_wait") \
    --login-prompt $(shell_single_quote "$login_prompt") \
    --success-keyword $(shell_single_quote "$success_keyword") \
    --power-on-command $(shell_single_quote "$power_on_command") \
    --power-on-retries $(shell_single_quote "$power_on_retries") \
    --probe-seconds $(shell_single_quote "$probe_seconds")
EOF
)
    ssh_timeout_sec=$(( ${max_wait:-60} + 120 ))
    local remote_rc=0
    run_ssh_with_password "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$remote_command" "$ssh_timeout_sec" || remote_rc=$?
    if [[ "$remote_rc" -ne 0 ]]; then
        run_ssh_with_password "$pi_host" "$pi_port" "$pi_user" "$pi_password" \
            "rm -f $(shell_single_quote "$remote_helper") $(shell_single_quote "$remote_credential_path")" >/dev/null 2>&1 || true
    fi
    return "$remote_rc"
}

run_remote_pre_login_serial_interactions() {
    local pi_host="$1" pi_port="$2" pi_user="$3" pi_password="$4" serial_port="$5" serial_baud="$6" interactions_input="$7" default_timeout="${8:-60}" pre_trigger_command="${9:-}"
    if [[ -z "$interactions_input" || "$interactions_input" == "[]" ]]; then
        return 0
    fi
    if [[ -z "$serial_port" ]]; then
        echo "error: SERIAL_PORT is required for pre-login serial interactions" >&2
        exit 1
    fi

    local interactions_file temporary_interactions
    temporary_interactions="$(mktemp)"
    chmod 600 "$temporary_interactions"

    local ssh_timeout_sec remote_command marker remote_helper remote_steps helper_path
    _require_python_bin
    helper_path="$_RASPI_COMMON_PROJECT_ROOT/scripts/lib/serial_interaction.py"
    [[ -f "$helper_path" ]] || { rm -f "$temporary_interactions"; echo "error: serial interaction helper is missing" >&2; return 1; }
    if ! ssh_timeout_sec="$("$PYTHON_BIN" - "$interactions_input" "$temporary_interactions" "$default_timeout" <<'PY'
import ast
import json
import sys
from pathlib import Path

input_value, output_path, default_timeout_raw = sys.argv[1:4]
default_timeout = int(default_timeout_raw or "60")
if Path(input_value).is_file():
    raw = Path(input_value).read_text(encoding="utf-8")
else:
    raw = input_value
try:
    payload = json.loads(raw)
except json.JSONDecodeError:
    try:
        payload = ast.literal_eval(raw)
    except (SyntaxError, ValueError) as exc:
        raise SystemExit(f"invalid serial interactions: {exc}")
if isinstance(payload, dict):
    payload = payload.get("interactions")
if not isinstance(payload, list) or not payload:
    raise SystemExit("pre_login_serial_interactions expected JSON array")
total = 0
for item in payload:
    if not isinstance(item, dict):
        raise SystemExit("pre_login_serial_interactions item expected object")
    timeout = item.get("timeout_seconds", default_timeout)
    if isinstance(timeout, bool) or not isinstance(timeout, int) or timeout <= 0:
        raise SystemExit("timeout_seconds must be positive integer")
    total += timeout
Path(output_path).write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
print(total + 120)
PY
    )"; then
        rm -f "$temporary_interactions"
        return 1
    fi
    interactions_file="$temporary_interactions"
    marker="$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \\n')"
    remote_helper=".firmware-test-serial-interaction-$marker.py"
    remote_steps=".firmware-test-serial-steps-$marker.json"
    if ! run_scp_with_password "$helper_path" "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$remote_helper"; then
        rm -f "$temporary_interactions"
        return 1
    fi
    if ! run_scp_with_password "$interactions_file" "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$remote_steps"; then
        rm -f "$temporary_interactions"
        run_ssh_with_password "$pi_host" "$pi_port" "$pi_user" "$pi_password" "rm -f $(shell_single_quote "$remote_helper")" >/dev/null 2>&1 || true
        return 1
    fi
    rm -f "$temporary_interactions"
    local pre_trigger_arg=""
    if [[ -n "$pre_trigger_command" ]]; then
        pre_trigger_arg="--pre-trigger $(shell_single_quote "$pre_trigger_command")"
    fi
    local log_sends_arg=""
    if [[ "${DUT_CONTROL_LOG_SERIAL_SENDS:-0}" == "1" ]]; then
        log_sends_arg="--log-sends"
    fi
    remote_command=$(cat <<EOF
$(remote_pyserial_python_prelude)
trap 'rm -f $(shell_single_quote "$remote_helper") $(shell_single_quote "$remote_steps")' EXIT
"\$REMOTE_PYSERIAL_PYTHON" $(shell_single_quote "$remote_helper") \
    --steps-file $(shell_single_quote "$remote_steps") \
    --default-timeout $(shell_single_quote "$default_timeout") \
    $pre_trigger_arg \
    $log_sends_arg \
    pyserial --serial-port $(shell_single_quote "$serial_port") \
    --serial-baud $(shell_single_quote "$serial_baud")
EOF
)
    local remote_rc=0
    run_ssh_with_password "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$remote_command" "$ssh_timeout_sec" || remote_rc=$?
    if [[ "$remote_rc" -ne 0 ]]; then
        run_ssh_with_password "$pi_host" "$pi_port" "$pi_user" "$pi_password" \
            "rm -f $(shell_single_quote "$remote_helper") $(shell_single_quote "$remote_steps")" >/dev/null 2>&1 || true
    fi
    return "$remote_rc"
}

run_remote_serial_poweroff_sequence() {
    local pi_host="$1" pi_port="$2" pi_user="$3" pi_password="$4" serial_port="$5" serial_baud="$6" username="$7" password="$8" max_wait="$9" poweroff_command="${10:-sudo poweroff}" login_prompt_hint="${11:-}" no_response_rounds="${12:-5}"
    if [[ -z "$serial_port" ]]; then
        echo "error: SERIAL_PORT is required for remote serial poweroff" >&2
        exit 1
    fi
    if [[ -z "$username" || -z "$password" ]]; then
        echo "error: test board credentials are required for serial poweroff" >&2
        exit 1
    fi
    require_remote_serial_cleanup_probe "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$serial_port" "remote serial poweroff" || return 1

    local remote_command ssh_timeout_sec marker credential_path remote_credential_path
    umask 077
    marker="$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    remote_credential_path=".firmware-test-poweroff-password-$marker"
    credential_path="$(mktemp)"
    chmod 600 "$credential_path"
    printf '%s' "$password" > "$credential_path"
    if ! run_scp_with_password "$credential_path" "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$remote_credential_path"; then
        rm -f "$credential_path"
        return 1
    fi
    rm -f "$credential_path"
    remote_command=$(cat <<EOF
$(remote_pyserial_python_prelude)
trap 'rm -f $(shell_single_quote "$remote_credential_path")' EXIT
"\$REMOTE_PYSERIAL_PYTHON" - $(shell_single_quote "$serial_port") $(shell_single_quote "$serial_baud") $(shell_single_quote "$username") $(shell_single_quote "$remote_credential_path") $(shell_single_quote "$max_wait") $(shell_single_quote "$poweroff_command") $(shell_single_quote "$login_prompt_hint") $(shell_single_quote "$no_response_rounds") <<'PY'
import codecs
import re
import subprocess
import sys
import time

import serial

serial_port, serial_baud, username, credential_payload_path, max_wait, poweroff_command, login_prompt_hint, no_response_rounds = sys.argv[1:9]
password = open(credential_payload_path, encoding="utf-8").read()
if password.endswith("\n"):
    password = password[:-1]
idle_timeout = max(float(max_wait or "20"), 5.0)
deadline = time.time() + idle_timeout
# Absolute (non-resettable) cap for the whole poweroff sequence. The idle
# deadline above is reset by every line of output, so a DUT that keeps echoing
# its shell prompt (e.g. root filesystem turned read-only and `sudo poweroff`
# never takes effect) would otherwise loop forever. This cap guarantees the
# poweroff either confirms or fails within a bounded time.
absolute_timeout = max(idle_timeout * 9.0, 180.0)
absolute_deadline = time.time() + absolute_timeout
# A completely silent line means the DUT is already off; detect that after
# SERIAL_NO_RESPONSE_ROUNDS probe rounds instead of inflating the threshold to
# the full idle window (which made an already-off DUT wait out the whole timeout).
no_response_limit = max(int(no_response_rounds or "5"), 1)
# After the poweroff command was delivered and the console emitted output, this
# much silence means the DUT has finished powering down.
post_poweroff_silence_seconds = 15.0
serial_timeout = 0.3
password_prompt_grace_seconds = 8.0
buffer = ""
state = "need_shell"
poweroff_sent = False
last_nudge_at = 0.0
login_sent_at = 0.0
no_response_count = 0
saw_serial_output = False
last_rx_at = time.time()
decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")


def sendline(ser, text: str = "") -> None:
    ser.write(f"{text}\n".encode("utf-8"))
    ser.flush()


def has_shell_prompt(text: str) -> bool:
    patterns = [
        r"(?:^|\n)[^\n]*[@:][^\n]*[\$#]\s*$",
        r"(?:^|\n)[^\n]*[\$#]\s*$",
    ]
    return any(re.search(pattern, text, re.MULTILINE) for pattern in patterns)


def has_login_prompt(text: str) -> bool:
    if re.search(r"(?im)(?:^|\n).{0,80}(?:login|登录)\s*[:：]\s*$", text):
        return True
    if login_prompt_hint and re.search(re.escape(login_prompt_hint) + r".{0,40}login\s*[:：]\s*$", text, re.IGNORECASE | re.MULTILINE):
        return True
    return False


def has_password_prompt(text: str) -> bool:
    return re.search(r"(?im)(?:^|\n).{0,80}(?:password|密码|口令)\s*[:：]\s*$", text) is not None


def has_sudo_password_prompt(text: str) -> bool:
    return re.search(
        r"(?im)(?:^|\n).{0,160}"
        r"(?:\[sudo\][^\n]*(?:password|密码|口令)|password for [^\n]+|password|密码|口令)"
        r"\s*[:：]\s*$",
        text,
    ) is not None


def has_poweroff_confirmation(text: str) -> bool:
    lower = text.lower()
    markers = (
        "reached target power-off",
        "reached target system power off",
        "power down",
        "powering down",
        "powering off",
        "reboot: power down",
    )
    return any(marker in lower for marker in markers)


def has_sudo_failure(text: str) -> bool:
    lower = text.lower()
    markers = (
        "对不起，请重试",
        "sorry, try again",
        "incorrect password attempt",
        "错误密码尝试",
        "authentication failure",
    )
    return any(marker in lower for marker in markers)


def open_serial(port: str, baud: int, deadline: float):
    last_exc = None
    try:
        subprocess.run(["fuser", "-k", port], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except FileNotFoundError as exc:
        raise SystemExit(f"serial cleanup probe failed before open: {exc}")
    while time.time() < deadline:
        try:
            return serial.Serial(port, baud, timeout=serial_timeout)
        except serial.SerialException as exc:
            last_exc = exc
            if time.time() + 5 > deadline:
                break
            time.sleep(3)
    raise SystemExit(f"serial open failed: {last_exc}")


ser = open_serial(serial_port, int(serial_baud or "115200"), deadline)
try:
    sendline(ser)
    while time.time() < deadline:
        if time.time() > absolute_deadline:
            print(
                f"serial poweroff exceeded absolute timeout ({absolute_timeout:.0f}s) in state={state}; treating as poweroff failure",
                file=sys.stderr,
                flush=True,
            )
            sys.exit(1)
        try:
            chunk = ser.read(512)
        except (serial.SerialException, OSError):
            # USB-serial transient "readable but no data" after power events:
            # keep probing instead of aborting; no-response fallback still applies.
            if poweroff_sent:
                sys.exit(0)
            time.sleep(0.1)
            continue

        if chunk:
            text = decoder.decode(chunk)
            sys.stdout.write(text)
            sys.stdout.flush()
            buffer += text
            last_nudge_at = time.time()
            last_rx_at = time.time()
            saw_serial_output = True
            no_response_count = 0
            deadline = time.time() + idle_timeout
        elif time.time() - last_nudge_at > 1.5:
            # Do not submit a bare newline while the DUT is waiting for the
            # password; it would be treated as an empty password.
            if state != "login_sent":
                sendline(ser)
            last_nudge_at = time.time()
            if not saw_serial_output and not poweroff_sent and state == "need_shell":
                no_response_count += 1
            if no_response_count >= no_response_limit:
                print(
                    f"serial no response after {no_response_count} probe rounds; state={state}",
                    file=sys.stderr,
                    flush=True,
                )
                sys.exit(20)

        if not poweroff_sent and has_login_prompt(buffer):
            sendline(ser, username)
            state = "login_sent"
            login_sent_at = time.time()
            buffer = ""
            continue

        if not poweroff_sent and has_password_prompt(buffer):
            sendline(ser, password)
            state = "password_sent"
            buffer = ""
            continue

        if (
            not poweroff_sent
            and state == "login_sent"
            and time.time() - login_sent_at > password_prompt_grace_seconds
        ):
            # The password prompt may be lost to a serial read error. Send the
            # password once after a grace period so the shutdown can proceed.
            sendline(ser, password)
            state = "password_sent"
            buffer = ""
            continue

        if not poweroff_sent and has_shell_prompt(buffer):
            sendline(ser, poweroff_command)
            poweroff_sent = True
            state = "poweroff_sent"
            buffer = ""
            continue

        if poweroff_sent and has_sudo_password_prompt(buffer):
            sendline(ser, password)
            state = "sudo_password_sent"
            buffer = ""
            continue

        if poweroff_sent and has_sudo_failure(buffer):
            print("sudo password rejected; aborting poweroff", file=sys.stderr, flush=True)
            sys.exit(1)

        if poweroff_sent and has_poweroff_confirmation(buffer):
            time.sleep(2.0)
            sys.exit(0)
        if (
            poweroff_sent
            and saw_serial_output
            and (time.time() - last_rx_at) > post_poweroff_silence_seconds
        ):
            # Poweroff was delivered, the console emitted shutdown output, then
            # went silent: treat the DUT as powered off without waiting out the
            # full idle window.
            sys.exit(0)
    if poweroff_sent and saw_serial_output:
        # The poweroff command was delivered and the DUT is still emitting to
        # the console, so trust the soft poweroff: never hard-cut the GPIO.
        sys.exit(0)
    if not saw_serial_output:
        print(
            "serial poweroff got no serial response; force power-off fallback required",
            file=sys.stderr,
            flush=True,
        )
        sys.exit(20)
    print(
        f"serial poweroff sequence timed out before completion (state={state})",
        file=sys.stderr,
        flush=True,
    )
    sys.exit(1)
finally:
    ser.close()
PY
EOF
)
    ssh_timeout_sec=$(( ${max_wait:-60} + 120 ))
    local remote_rc=0
    run_ssh_with_password "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$remote_command" "$ssh_timeout_sec" || remote_rc=$?
    if [[ "$remote_rc" -ne 0 ]]; then
        run_ssh_with_password "$pi_host" "$pi_port" "$pi_user" "$pi_password" \
            "rm -f $(shell_single_quote "$remote_credential_path")" >/dev/null 2>&1 || true
    fi
    return "$remote_rc"
}

run_remote_serial_poweroff_with_force_fallback() {
    local pi_host="$1" pi_port="$2" pi_user="$3" pi_password="$4" serial_port="$5" serial_baud="$6" username="$7" password="$8" max_wait="$9" poweroff_command="${10:-sudo poweroff}" login_prompt_hint="${11:-}" force_poweroff_command="${12:-}" no_response_rounds="${13:-5}"
    local had_errexit=0
    case "$-" in
        *e*) had_errexit=1; set +e ;;
    esac
    run_remote_serial_poweroff_sequence "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$serial_port" "$serial_baud" "$username" "$password" "$max_wait" "$poweroff_command" "$login_prompt_hint" "$no_response_rounds"
    local status=$?
    if [[ "$had_errexit" == "1" ]]; then
        set -e
    fi
    if [[ "$status" == "0" ]]; then
        return 0
    fi
    if [[ "$status" == "20" ]]; then
        # Serial line completely silent: there is nothing to shut down. This rig
        # exposes a single toggle GPIO shared by power-on and power-off, so
        # running the force power-off command here would flip the DUT ON
        # instead. Treat the silence as "already off" and never toggle the GPIO.
        echo "serial poweroff: no serial response; treating DUT as already off (no GPIO toggle)" >&2
        return 0
    fi
    if [[ "${ALLOW_BOFF_POWER_CYCLE:-0}" == "1" && -n "$force_poweroff_command" ]]; then
        # The DUT answered on the serial line but did not complete the soft
        # poweroff (e.g. kernel soft lockup). It is still powered, so the
        # authorized hard power-off fallback is safe and required before the
        # next flash/boot.
        echo "serial poweroff failed (status=$status); authorized hard power-off via: $force_poweroff_command" >&2
        if run_ssh_with_password "$pi_host" "$pi_port" "$pi_user" "$pi_password" "$force_poweroff_command"; then
            return 0
        fi
        echo "error: authorized hard power-off command failed" >&2
        return 1
    fi
    return "$status"
}

build_remote_firmware_command() {
    local remote_firmware_dir="$1"
    local firmware_basename="$2"
    local flash_command="$3"
    local remote_firmware_path="$remote_firmware_dir/$firmware_basename"
    local command_text="$flash_command"

    if [[ "$command_text" == *"{firmware_file}"* ]]; then
        command_text="${command_text//\{firmware_file\}/$remote_firmware_path}"
    elif [[ "$command_text" == *"{firmware_basename}"* ]]; then
        command_text="${command_text//\{firmware_basename\}/$firmware_basename}"
    else
        command_text="$command_text $firmware_basename"
    fi
    printf "cd %s && %s\n" "$(shell_single_quote "$remote_firmware_dir")" "$command_text"
}

run_serial_login_sequence() {
    local serial_port="$1" serial_baud="$2" username="$3" password="$4" max_wait="$5" login_prompt="${6:-ft login:}" success_keyword="${7:-Welcome}"
    if [[ -z "$serial_port" ]]; then
        echo "error: SERIAL_PORT is required for serial login" >&2
        exit 1
    fi
    if [[ -z "$username" || -z "$password" ]]; then
        echo "error: credentials are required for serial login" >&2
        exit 1
    fi
    _require_python_bin
    "$PYTHON_BIN" - "$serial_port" "$serial_baud" "$username" "$password" "$max_wait" "$login_prompt" "$success_keyword" <<'PY'
import codecs
import re
import subprocess
import sys
import time

import serial

serial_port, serial_baud, username, password, max_wait, login_prompt, success_keyword = sys.argv[1:8]
deadline = time.time() + max(float(max_wait or "60"), 5.0)
buffer = ""
state = "wait_login"
last_nudge_at = 0.0
decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")


def sendline(ser, text: str = "") -> None:
    ser.write(f"{text}\n".encode("utf-8"))
    ser.flush()


def has_login_prompt(text: str) -> bool:
    if login_prompt and login_prompt in text:
        return True
    return re.search(r"(?im)(?:^|\n).{0,80}(?:login|登录)\s*[:：]\s*$", text) is not None


def has_password_prompt(text: str) -> bool:
    return re.search(r"(?im)(?:^|\n).{0,80}(?:password|密码|口令)\s*[:：]\s*$", text) is not None


try:
    subprocess.run(["fuser", "-k", serial_port], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
except FileNotFoundError as exc:
    raise SystemExit(f"serial cleanup probe failed before open: {exc}")
ser = serial.Serial(serial_port, int(serial_baud or "115200"), timeout=0.3)
try:
    sendline(ser)
    while time.time() < deadline:
        chunk = ser.read(512)
        if chunk:
            buffer += decoder.decode(chunk)
            last_nudge_at = time.time()
        elif time.time() - last_nudge_at > 1.5:
            if state != "wait_password":
                sendline(ser)
            last_nudge_at = time.time()

        if success_keyword and success_keyword in buffer:
            sys.exit(0)
        if state == "wait_login" and has_login_prompt(buffer):
            sendline(ser, username)
            state = "wait_password"
            buffer = ""
            continue
        if state == "wait_password" and has_password_prompt(buffer):
            sendline(ser, password)
            state = "wait_success"
            buffer = ""
            continue
    raise SystemExit(f"serial login sequence timed out before success keyword {success_keyword!r} (state={state})")
finally:
    ser.close()
PY
}

run_serial_poweroff_sequence() {
    local serial_port="$1" serial_baud="$2" username="$3" password="$4" max_wait="$5" poweroff_command="${6:-sudo poweroff}" login_prompt_hint="${7:-}"
    if [[ -z "$serial_port" ]]; then
        echo "error: SERIAL_PORT is required for serial poweroff" >&2
        exit 1
    fi
    if [[ -z "$username" || -z "$password" ]]; then
        echo "error: credentials are required for serial poweroff" >&2
        exit 1
    fi
    _require_python_bin
    "$PYTHON_BIN" - "$serial_port" "$serial_baud" "$username" "$password" "$max_wait" "$poweroff_command" "$login_prompt_hint" <<'PY'
import codecs
import re
import subprocess
import sys
import time

import serial

serial_port, serial_baud, username, password, max_wait, poweroff_command, login_prompt_hint = sys.argv[1:8]
deadline = time.time() + max(float(max_wait or "30"), 5.0)
serial_timeout = 0.3
password_prompt_grace_seconds = 8.0
buffer = ""
state = "need_shell"
poweroff_sent = False
last_nudge_at = 0.0
login_sent_at = 0.0
decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")


def sendline(ser, text: str = "") -> None:
    ser.write(f"{text}\n".encode("utf-8"))
    ser.flush()


def has_shell_prompt(text: str) -> bool:
    patterns = [
        r"(?:^|\n)[^\n]*[@:][^\n]*[$#]\s*$",
        r"(?:^|\n)[^\n]*[$#]\s*$",
    ]
    return any(re.search(pattern, text, re.MULTILINE) for pattern in patterns)


def has_login_prompt(text: str) -> bool:
    if re.search(r"(?im)(?:^|\n).{0,80}(?:login|登录)\s*[:：]\s*$", text):
        return True
    if login_prompt_hint and re.search(re.escape(login_prompt_hint) + r".{0,40}login\s*[:：]\s*$", text, re.IGNORECASE | re.MULTILINE):
        return True
    return False


def has_password_prompt(text: str) -> bool:
    return re.search(r"(?im)(?:^|\n).{0,80}(?:password|密码|口令)\s*[:：]\s*$", text) is not None


def has_sudo_password_prompt(text: str) -> bool:
    return re.search(
        r"(?im)(?:^|\n).{0,160}"
        r"(?:\[sudo\][^\n]*(?:password|密码|口令)|password for [^\n]+|password|密码|口令)"
        r"\s*[:：]\s*$",
        text,
    ) is not None


def has_poweroff_confirmation(text: str) -> bool:
    lower = text.lower()
    markers = (
        "reached target power-off",
        "reached target system power off",
        "power down",
        "powering down",
        "powering off",
        "reboot: power down",
    )
    return any(marker in lower for marker in markers)


def has_sudo_failure(text: str) -> bool:
    lower = text.lower()
    markers = (
        "对不起，请重试",
        "sorry, try again",
        "incorrect password attempt",
        "错误密码尝试",
        "authentication failure",
    )
    return any(marker in lower for marker in markers)


try:
    subprocess.run(["fuser", "-k", serial_port], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
except FileNotFoundError as exc:
    raise SystemExit(f"serial cleanup probe failed before open: {exc}")
ser = serial.Serial(serial_port, int(serial_baud or "115200"), timeout=serial_timeout)
try:
    sendline(ser)
    while time.time() < deadline:
        try:
            chunk = ser.read(512)
        except (serial.SerialException, OSError):
            # USB-serial transient "readable but no data" after power events:
            # keep probing instead of aborting; no-response fallback still applies.
            if poweroff_sent:
                sys.exit(0)
            time.sleep(0.1)
            continue

        if chunk:
            text = decoder.decode(chunk)
            buffer += text
            last_nudge_at = time.time()
        elif time.time() - last_nudge_at > 1.5:
            if state != "login_sent":
                sendline(ser)
            last_nudge_at = time.time()

        if not poweroff_sent and has_login_prompt(buffer):
            sendline(ser, username)
            state = "login_sent"
            login_sent_at = time.time()
            buffer = ""
            continue
        if not poweroff_sent and has_password_prompt(buffer):
            sendline(ser, password)
            state = "password_sent"
            buffer = ""
            continue
        if (
            not poweroff_sent
            and state == "login_sent"
            and time.time() - login_sent_at > password_prompt_grace_seconds
        ):
            sendline(ser, password)
            state = "password_sent"
            buffer = ""
            continue
        if not poweroff_sent and has_shell_prompt(buffer):
            sendline(ser, poweroff_command)
            poweroff_sent = True
            state = "poweroff_sent"
            buffer = ""
            continue
        if poweroff_sent and has_sudo_password_prompt(buffer):
            sendline(ser, password)
            state = "sudo_password_sent"
            buffer = ""
            continue
        if poweroff_sent and has_sudo_failure(buffer):
            print("sudo password rejected; aborting poweroff", file=sys.stderr, flush=True)
            sys.exit(1)
        if poweroff_sent and has_poweroff_confirmation(buffer):
            time.sleep(2.0)
            sys.exit(0)
    raise SystemExit(f"serial poweroff sequence timed out before completion (state={state})")
finally:
    ser.close()
PY
}

# 真实切断再恢复 EM100PRO 所在 USB 口的 VBUS，使其重新枚举。
# Raspberry Pi 上 `uhubctl -a off` 并不真正断电，EM100PRO 内部状态不会复位，
# 因此烧录会间歇性 `Verify: FAIL`；必须通过 USB_VBUS_EN/GPIO 断电。
# 所有 Raspberry Pi 传输通道的烧录路径共用此函数（不是某个场景专属）。
# 参数: <pi_host> <pi_port> <pi_user> <pi_pass> <remote_dir>
# 环境: DUT_CONTROL_VBUS_CYCLE_DELAY(默认8) / DUT_CONTROL_VBUS_CYCLE_WAIT(默认8)
raspi_usb_vbus_cycle_em100pro() {
    local pi_host="$1" pi_port="$2" pi_user="$3" pi_pass="$4" remote_dir="$5"
    local delay="${DUT_CONTROL_VBUS_CYCLE_DELAY:-8}"
    local wait="${DUT_CONTROL_VBUS_CYCLE_WAIT:-8}"
    local local_script="$_RASPI_COMMON_PROJECT_ROOT/scripts/raspi-usb-vbus-cycle.sh"
    local remote_script="$remote_dir/raspi-usb-vbus-cycle.sh"
    if [[ ! -f "$local_script" ]]; then
        echo "[usb-vbus] 未找到复位脚本: $local_script；跳过 EM100PRO 复位" >&2
        return 1
    fi
    if ! run_scp_with_password "$local_script" "$pi_host" "$pi_port" "$pi_user" "$pi_pass" "$remote_script"; then
        echo "[usb-vbus] 推送复位脚本到 Pi 失败；跳过 EM100PRO 复位" >&2
        return 1
    fi
    echo "[usb-vbus] 执行 EM100PRO USB VBUS 真实断电重枚举（delay=${delay}s wait=${wait}s）..." >&2
    run_ssh_with_password "$pi_host" "$pi_port" "$pi_user" "$pi_pass" \
        "chmod +x $(shell_single_quote "$remote_script") && $(shell_single_quote "$remote_script") cycle --delay $(shell_single_quote "$delay") --wait $(shell_single_quote "$wait")"
}
