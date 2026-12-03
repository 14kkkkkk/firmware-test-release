#!/usr/bin/env bash

_BMC_COMMON_PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$_BMC_COMMON_PROJECT_ROOT/scripts/common.sh"

# BMC transport primitives for DUT control over SOL-over-SSH.
#
# Transport model (mirrors the pre-refactor BMC decision record):
#   1. BMC management SSH  (ssh_port, default from allocation) runs power
#      commands: obmcutil chassison / obmcutil chassisoff, and
#      ipmitool chassis power status.
#   2. SOL console         (serial_over_ssh_port, allocation-provided) forwards
#      the DUT serial console; commands are written to and output read from that SSH
#      session, driven by a bounded Python state machine (no third-party deps).
#   3. Firmware upload     (scp) to the BMC upload dir (~/fw-test/files).
#   4. Flash               runs the bmc_type flash script on the BMC.
#
# Credentials and hosts are resolved from flat runtime config keys at execution
# time; planning artifacts only carry *_ref values. Fail closed whenever a
# required BMC connection value is missing.

bmc_load_config_value() {
    load_config_value "$@"
}

bmc_load_first_config_value() {
    load_first_config_value "$@"
}

bmc_require_connection() {
    local host="$1" user="$2" port="$3"
    if [[ -z "$host" || -z "$user" ]]; then
        echo "错误: BMC 连接信息缺失 (BMC_HOST/BMC_USERNAME 为空)，拒绝执行 BMC 命令" >&2
        return 1
    fi
    if [[ -z "$port" ]]; then
        echo "错误: BMC SSH 端口缺失 (BMC_SSH_PORT 为空)，必须由 allocation 显式提供" >&2
        return 1
    fi
    return 0
}

# run_bmc_ssh <host> <port> <user> <password> <command...>
# Run a non-interactive command on the BMC management SSH channel.
run_bmc_ssh() {
    local host="$1" port="$2" user="$3" password="$4"
    shift 4
    if ! bmc_require_connection "$host" "$user" "$port"; then
        return 1
    fi
    run_ssh_with_password "$host" "$port" "$user" "$password" "$*"
}

# run_bmc_scp <local_path> <host> <port> <user> <password> <remote_path>
# Upload a local file to the BMC (firmware upload channel).
run_bmc_scp() {
    local local_path="$1" host="$2" port="$3" user="$4" password="$5" remote_path="$6"
    if ! bmc_require_connection "$host" "$user" "$port"; then
        return 1
    fi
    run_scp_with_password "$local_path" "$host" "$port" "$user" "$password" "$remote_path"
}

# bmc_power_status <host> <port> <user> <password> [status_command]
# Emits "on", "off", or "unknown" from BMC power status output.
# Supports both ipmitool ("Chassis Power is on") and obmcutil state
# ("CurrentHostState ... HostState.Running / HostState.Off").
bmc_power_status() {
    local host="$1" port="$2" user="$3" password="$4"
    local status_command="${5:-obmcutil state}"
    local output
    if ! bmc_require_connection "$host" "$user" "$port"; then
        return 1
    fi
    output="$(run_bmc_ssh "$host" "$port" "$user" "$password" "$status_command" 2>/dev/null || true)"
    case "$output" in
        *"Chassis Power is on"*|*power\ is\ on*|*"HostState.Running"*|*"HostState.On"*|*"HostState.PoweringOn"*) echo "on" ;;
        *"Chassis Power is off"*|*power\ is\ off*|*"HostState.Off"*|*"HostState.PoweringOff"*) echo "off" ;;
        *) echo "unknown" ;;
    esac
}

# bmc_power_on <host> <port> <user> <password> [power_on_command]
bmc_power_on() {
    local host="$1" port="$2" user="$3" password="$4"
    local power_on_command="${5:-obmcutil chassison}"
    run_bmc_ssh "$host" "$port" "$user" "$password" "$power_on_command"
}

# build_bmc_power_on_ssh_command <host> <port> <user> <password> <power_on_command>
# Build a single shell command string (run on the runner host) that issues the
# BMC power-on via SSH. Used as the serial_interaction.py --pre-trigger so the
# SOL session is attached before power-on and early boot output is not missed.
build_bmc_power_on_ssh_command() {
    local host="$1" port="$2" user="$3" password="$4" power_on_command="${5:-obmcutil chassison}"
    local ssh_policy=()
    SSH_CONFIG_FILE="${SSH_CONFIG_FILE:-${CONFIG_FILE:-}}" mapfile -t ssh_policy < <(get_ssh_security_policy)
    local strict="${ssh_policy[0]:-accept-new}"
    local known_hosts="${ssh_policy[1]:-/dev/null}"
    local quoted_host="$(shell_single_quote "$host")"
    local quoted_cmd="$(shell_single_quote "$power_on_command")"
    local cmd="ssh -o StrictHostKeyChecking=${strict} -o UserKnownHostsFile=${known_hosts} -o ConnectTimeout=10 -p ${port} ${user}@${quoted_host} ${quoted_cmd}"
    if [[ -n "$password" ]]; then
        cmd="SSHPASS=$(shell_single_quote "$password") sshpass -e ${cmd}"
    fi
    printf '%s' "$cmd"
}

# bmc_power_off <host> <port> <user> <password> [power_off_command]
bmc_power_off() {
    local host="$1" port="$2" user="$3" password="$4"
    local power_off_command="${5:-obmcutil chassisoff}"
    run_bmc_ssh "$host" "$port" "$user" "$password" "$power_off_command"
}

# bmc_sol_run <sol_port> <host> <user> <password> <script_args...>
# Drive a bounded SOL-over-SSH session on the DUT serial console.
#
# The SOL SSH channel forwards the DUT serial console: stdin is written to the
# DUT serial line and DUT serial output arrives on stdout. A pseudo-TTY is
# required for interactive serial output, so ssh runs with -tt. The embedded
# Python state machine (stdlib only) logs in to the DUT (login/password
# prompts), waits for a shell prompt, sends the command text plus a done marker
# carrying the remote exit code, streams output, and exits with that remote
# exit code. Non-interactive, with explicit timeouts and no infinite serial
# tail.
bmc_sol_run() {
    local sol_port="$1" host="$2" user="$3" password="$4"
    shift 4
    local dut_username="${1:-}" dut_password="${2:-}" command_text="${3:-}"
    local max_wait="${4:-600}" done_marker="${5:-}" login_prompt="${6:-}" success_keyword="${7:-}"
    local login_prompt_hint="${8:-}"

    if [[ -z "$sol_port" || -z "$host" || -z "$user" ]]; then
        echo "错误: BMC SOL 连接信息缺失 (serial_over_ssh_port/BMC_HOST/BMC_USERNAME)" >&2
        return 1
    fi
    if [[ -z "$command_text" ]]; then
        echo "错误: SOL 命令文本为空，拒绝执行" >&2
        return 1
    fi
    if [[ -z "$done_marker" ]]; then
        echo "错误: done marker 为空，拒绝执行 SOL 会话" >&2
        return 1
    fi

    local config_file="${SSH_CONFIG_FILE:-${CONFIG_FILE:-}}"
    local -a ssh_policy
    SSH_CONFIG_FILE="$config_file" mapfile -t ssh_policy < <(get_ssh_security_policy)
    _require_python_bin

    # Pass the resolved connection values only through env/argv of the Python
    # driver; never echo them into the command string or logs.
    SOL_PORT="$sol_port" SOL_HOST="$host" SOL_USER="$user" SOL_PASS="$password" \
    SOL_DUT_USER="$dut_username" SOL_DUT_PASS="$dut_password" \
    SOL_COMMAND="$command_text" SOL_MAX_WAIT="$max_wait" \
    SOL_DONE_MARKER="$done_marker" SOL_LOGIN_PROMPT="$login_prompt" \
    SOL_SUCCESS_KEYWORD="$success_keyword" SOL_LOGIN_PROMPT_HINT="$login_prompt_hint" \
    SOL_STRICT_OPT="${ssh_policy[0]}" SOL_KNOWN_HOSTS_OPT="${ssh_policy[1]}" \
        "$PYTHON_BIN" - "$_BMC_COMMON_PROJECT_ROOT" <<'PY'
import codecs
import os
import re
import selectors
import subprocess
import sys
import time
from pathlib import Path

root = Path(sys.argv[1])

def shutil_which(name):
    for d in os.environ.get("PATH", "").split(os.pathsep):
        p = Path(d) / name
        if p.is_file() and os.access(p, os.X_OK):
            return str(p)
    return None

def find_sshpass():
    return shutil_which("sshpass")

host = os.environ["SOL_HOST"]
port = os.environ["SOL_PORT"]
user = os.environ["SOL_USER"]
password = os.environ["SOL_PASS"]
dut_user = os.environ.get("SOL_DUT_USER", "")
dut_pass = os.environ.get("SOL_DUT_PASS", "")
command = os.environ["SOL_COMMAND"]
max_wait = int(os.environ.get("SOL_MAX_WAIT", "600") or "600")
done_marker = os.environ["SOL_DONE_MARKER"]
login_prompt = os.environ.get("SOL_LOGIN_PROMPT", "")
success_keyword = os.environ.get("SOL_SUCCESS_KEYWORD", "")
login_prompt_hint = os.environ.get("SOL_LOGIN_PROMPT_HINT", "")
strict_opt = os.environ["SOL_STRICT_OPT"]
known_hosts_opt = os.environ["SOL_KNOWN_HOSTS_OPT"]
deadline = time.time() + max(max_wait, 5)
marker_re = re.compile(re.escape(done_marker) + r":(\d+)")
begin_marker = done_marker + "_BEGIN"
buffer = ""
state = "wait_login"
command_sent = False
decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
ssh_pass_bin = find_sshpass()
if password and not ssh_pass_bin:
    print("sshpass is required for password-authenticated BMC SOL", file=sys.stderr)
    raise SystemExit(127)

def has_login(text):
    if login_prompt and login_prompt in text:
        return True
    # Match both English "login:" and localized prompts such as "登录：" or
    # "login：" (full-width colon). Kylin and other localized DUTs emit the
    # username prompt as "login" or "登录" with a half- or full-width colon.
    return re.search(r"(?im)(?:^|\n).{0,80}(?:login|登录)\s*[:：]\s*$", text) is not None

def has_password(text):
    # Match "password:", "Password:", and localized "密码：" (full-width colon).
    # Without the localized match the state machine stalls in login_sent and
    # never sends the DUT password, timing out and eventually locking the
    # DUT account after repeated login failures.
    return re.search(r"(?im)(?:^|\n).{0,80}(?:password|密码|口令)\s*[:：]\s*$", text) is not None

def has_shell(text):
    patterns = [
        r"(?:^|\n)[^\n]*[@:][^\n]*[$#]\s*$",
        r"(?:^|\n)[^\n]*[$#]\s*$",
    ]
    return any(re.search(p, text, re.MULTILINE) for p in patterns)

argv = ["ssh", "-tt", "-o", f"StrictHostKeyChecking={strict_opt}",
        "-o", f"UserKnownHostsFile={known_hosts_opt}",
        "-o", "ConnectTimeout=10", "-p", port, f"{user}@{host}"]
child_env = os.environ.copy()
child_env.pop("SOL_PASS", None)
child_env.pop("SOL_DUT_PASS", None)
if ssh_pass_bin:
    argv = [ssh_pass_bin, "-e"] + argv
    child_env["SSHPASS"] = password

proc = subprocess.Popen(
    argv,
    env=child_env,
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
)
selector = selectors.DefaultSelector()
if proc.stdout:
    selector.register(proc.stdout, selectors.EVENT_READ)

def send(text):
    if proc.stdin and proc.poll() is None:
        proc.stdin.write((text + "\n").encode("utf-8"))
        proc.stdin.flush()

send("")
try:
    while time.time() < deadline:
        events = selector.select(timeout=min(0.2, max(deadline - time.time(), 0)))
        if not events:
            if proc.poll() is not None:
                break
            continue
        chunk = os.read(proc.stdout.fileno(), 4096) if proc.stdout else b""
        if not chunk:
            if proc.poll() is not None:
                break
            continue
        text = decoder.decode(chunk)
        # The SOL transcript (login prompt, shell prompt, command echo, markers)
        # is diagnostic only and must not pollute the command's stdout, which
        # callers capture via $(...). Keep the raw transcript on stderr; emit
        # the extracted command output on stdout in the marker-match branch.
        sys.stderr.write(text)
        sys.stderr.flush()
        buffer = (buffer + text)[-65536:]

        # echo_off_sent must be handled first so that, once stty -echo has been
        # sent, a re-appearing shell prompt advances to the command send step
        # instead of re-entering the stty -echo branch (which caused an endless
        # prompt loop) or being reset by a residual success keyword. This branch
        # always continues to avoid falling through.
        if not command_sent and state == "echo_off_sent":
            if has_shell(buffer):
                send(
                    f"printf '\\n{begin_marker}\\n'; {command}; "
                    f"printf '\\n{done_marker}:%s\\n' $?; stty echo"
                )
                command_sent = True
                buffer = ""
            continue

        if success_keyword and success_keyword in buffer and not command_sent:
            state = "logged_in"
        if not command_sent and has_login(buffer):
            send(dut_user)
            state = "login_sent"
            buffer = ""
            continue
        if not command_sent and state == "login_sent" and has_password(buffer):
            send(dut_pass)
            state = "password_sent"
            buffer = ""
            continue
        if not command_sent and (has_shell(buffer) or state == "logged_in"):
            send("stty -echo")
            state = "echo_off_sent"
            buffer = ""
            continue
        if command_sent:
            # poweroff (and similar commands that never return to the shell)
            # kill the shell before the trailing done-marker printf runs, so the
            # marker never appears. Treat platform shutdown evidence as success
            # instead of misreading a completed poweroff as a marker timeout.
            # Normal commands never emit these keywords, so this is safe.
            if re.search(r"(?im)(?:System Off|reboot: Power down)", buffer):
                proc.stdin.close() if proc.stdin else None
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.terminate()
                sys.exit(0)
            match = marker_re.search(buffer)
            if match:
                out_start = buffer.find(begin_marker)
                if out_start >= 0:
                    out_start += len(begin_marker)
                    if buffer[out_start:out_start + 1] == "\n":
                        out_start += 1
                    sys.stdout.write(buffer[out_start:match.start()])
                    sys.stdout.flush()
                proc.stdin.close() if proc.stdin else None
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.terminate()
                sys.exit(int(match.group(1)))
    if proc.poll() is None:
        proc.terminate()
    # The loop may break on channel EOF (poweroff closes the SOL channel)
    # before the System Off chunk is processed, so re-check the buffer for
    # shutdown evidence one last time before reporting a marker timeout.
    if re.search(r"(?im)(?:System Off|reboot: Power down)", buffer):
        sys.exit(0)
    print(
        f"BMC SOL command timed out before marker {done_marker!r} (state={state})",
        file=sys.stderr,
    )
    raise SystemExit(20)
finally:
    selector.close()
    if proc.poll() is None:
        try:
            proc.kill()
        except OSError:
            pass
PY
}

# bmc_sol_interact <sol_port> <host> <user> <password> <steps_file> [default_timeout] [transcript] [pre_trigger]
# Run the transport-neutral expect/send contract before or after DUT login.
# When pre_trigger is non-empty, it is executed locally (on the runner host) after
# the SOL session is established and before the interaction loop, so an early
# power-on command can be issued without missing the boot prompt.
bmc_sol_interact() {
    local sol_port="$1" host="$2" user="$3" password="$4" steps_file="$5"
    local default_timeout="${6:-60}" transcript="${7:-}" pre_trigger="${8:-}"
    if [[ -z "$sol_port" || -z "$host" || -z "$user" ]]; then
        echo "错误: BMC SOL 连接信息缺失，无法执行串口交互" >&2
        return 1
    fi
    if [[ -z "$steps_file" || ! -f "$steps_file" ]]; then
        echo "错误: 串口交互步骤文件不存在: $steps_file" >&2
        return 2
    fi

    local config_file="${SSH_CONFIG_FILE:-${CONFIG_FILE:-}}"
    local -a ssh_policy ssh_command serial_args
    SSH_CONFIG_FILE="$config_file" mapfile -t ssh_policy < <(get_ssh_security_policy)
    if [[ ${#ssh_policy[@]} -lt 2 || -z "${ssh_policy[0]}" ]]; then
        echo "错误: 无法解析 BMC SOL SSH 安全策略" >&2
        return 2
    fi
    ssh_command=(
        ssh -tt
        -o "StrictHostKeyChecking=${ssh_policy[0]}"
        -o "UserKnownHostsFile=${ssh_policy[1]}"
        -o ConnectTimeout=10
        -p "$sol_port" "${user}@${host}"
    )
    if [[ -n "$password" ]]; then
        if ! command -v sshpass >/dev/null 2>&1; then
            echo "错误: password-authenticated BMC SOL requires sshpass" >&2
            return 127
        fi
        ssh_command=(sshpass -e "${ssh_command[@]}")
    fi
    serial_args=(
        --steps-file "$steps_file"
        --default-timeout "$default_timeout"
    )
    [[ -n "$transcript" ]] && serial_args+=(--transcript "$transcript")
    [[ -n "$pre_trigger" ]] && serial_args+=(--pre-trigger "$pre_trigger")
    serial_args+=(command -- "${ssh_command[@]}")
    SSHPASS="$password" "$PYTHON_BIN" \
        "$_BMC_COMMON_PROJECT_ROOT/scripts/lib/serial_interaction.py" "${serial_args[@]}"
}
