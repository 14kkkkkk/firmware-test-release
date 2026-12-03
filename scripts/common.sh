#!/usr/bin/env bash

_COMMON_PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENV_DIR="$_COMMON_PROJECT_ROOT/.venv"
PYTHON_BIN="python3"

_ensure_venv() {
    if [[ -x "$VENV_DIR/bin/python3" ]]; then
        PYTHON_BIN="$VENV_DIR/bin/python3"
        return 0
    fi

    if command -v python3 >/dev/null 2>&1; then
        PYTHON_BIN="python3"
        return 0
    fi

    echo "error: python3 is required" >&2
    exit 1
}

_ensure_venv

# Append scripts/ to PATH so sibling scripts (parse-node-topology.sh,
# ssh-server.sh, scp-dir-*.sh, show-ddr-results.sh) resolve in production.
# Appended (not prepended) so test harness fakes (on PATH front) take priority.
_SCRIPTS_DIR="$_COMMON_PROJECT_ROOT/scripts"
case ":$PATH:" in
  *:"$_SCRIPTS_DIR":*) ;;
  *) PATH="$PATH:$_SCRIPTS_DIR"; export PATH ;;
esac

resolve_config_path() {
    local script_dir="$1"
    local resolved
    resolved="$(_resolve_config_file_path_python "$script_dir")" || exit 1
    printf '%s\n' "$resolved"
}

_resolve_config_file_path_python() {
    _require_python_bin
    local _board_farm_place="${BOARD_FARM_PLACE:-}"
    "$PYTHON_BIN" - "$1" "$_COMMON_PROJECT_ROOT/scripts/lib" "$_board_farm_place" <<'PY'
import sys
from pathlib import Path
script_dir, lib_dir, board_farm_place_raw = sys.argv[1], sys.argv[2], sys.argv[3]
board_farm_place = board_farm_place_raw.strip() or None
sys.path.insert(0, lib_dir)
from runtime_config_loader import ConfigLoadError, resolve_config_file_path
try:
    path = resolve_config_file_path(Path(script_dir), board_farm_place=board_farm_place)
except ConfigLoadError as exc:
    print(str(exc), file=sys.stderr)
    raise SystemExit(1)
print(str(path))
PY
}

resolve_server_ip() {
    local script_dir="$1"
    local config_file="${2:-$(resolve_config_path "$script_dir")}"
    local server_ip

    server_ip="$(load_config_value "$config_file" "SERVER_IP" "")"
    if [[ -z "$server_ip" ]]; then
        server_ip="$(load_first_config_value "$config_file" "TEST_BOARD_IP")"
    fi
    if [[ -n "$server_ip" ]]; then
        printf '%s\n' "$server_ip"
        return 0
    fi

    if [[ ! -x "$script_dir/get-server-ip.sh" ]]; then
        echo "error: SERVER_IP is empty and get-server-ip.sh is missing" >&2
        return 1
    fi

    server_ip="$("$script_dir/get-server-ip.sh")"
    if [[ -z "$server_ip" ]]; then
        echo "error: unable to resolve SERVER_IP" >&2
        return 1
    fi
    printf '%s\n' "$server_ip"
}

require_command() {
    local cmd="$1"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "error: $cmd is required" >&2
        exit 1
    fi
}

get_ssh_security_policy() {
    local strict="${SSH_STRICT_HOST_KEY_CHECKING:-}"
    local known_hosts="${SSH_KNOWN_HOSTS_FILE:-}"
    local config_file="${SSH_CONFIG_FILE:-${CONFIG_FILE:-}}"

    if [[ -n "$config_file" && -f "$config_file" ]]; then
        [[ -z "$strict" ]] && strict="$(load_config_value "$config_file" "SSH_STRICT_HOST_KEY_CHECKING" "yes")"
        [[ -z "$known_hosts" ]] && known_hosts="$(load_config_value "$config_file" "SSH_KNOWN_HOSTS_FILE" "$HOME/.ssh/known_hosts")"
    fi

    strict="${strict:-yes}"
    known_hosts="${known_hosts:-$HOME/.ssh/known_hosts}"

    case "$strict" in
        yes|true|1) printf 'yes\n%s\n' "$known_hosts" ;;
        accept-new) printf 'accept-new\n%s\n' "$known_hosts" ;;
        no|false|0) printf 'no\n/dev/null\n' ;;
        *)
            echo "error: SSH_STRICT_HOST_KEY_CHECKING supports yes|accept-new|no" >&2
            exit 1
            ;;
    esac
}

build_ssh_security_args() {
    local -a policy
    mapfile -t policy < <(get_ssh_security_policy)
    printf '%s\n' -o "StrictHostKeyChecking=${policy[0]}" -o "UserKnownHostsFile=${policy[1]}"
}

expand_known_hosts_path() {
    local known_hosts_file="$1"
    case "$known_hosts_file" in
        \~) printf '%s\n' "$HOME" ;;
        \~/*) printf '%s/%s\n' "$HOME" "${known_hosts_file#\~/}" ;;
        *) printf '%s\n' "$known_hosts_file" ;;
    esac
}

cleanup_host_key_entry() {
    local host="$1"
    local port="$2"
    local known_hosts_file="$3"

    [[ "$known_hosts_file" == "/dev/null" ]] && return 0
    require_command ssh-keygen
    known_hosts_file="$(expand_known_hosts_path "$known_hosts_file")"
    ssh-keygen -R "$host" -f "$known_hosts_file" >/dev/null 2>&1 || true
    ssh-keygen -R "[$host]:$port" -f "$known_hosts_file" >/dev/null 2>&1 || true
}

has_host_key_mismatch_in_log() {
    local log_file="$1"
    [[ -f "$log_file" ]] || return 1
    grep -Eiq "REMOTE HOST IDENTIFICATION HAS CHANGED|Offending [^[:space:]]+ key in|POSSIBLE DNS SPOOFING DETECTED" "$log_file"
}

has_unknown_host_key_in_log() {
    local log_file="$1"
    [[ -f "$log_file" ]] || return 1
    grep -Eiq "No [A-Z0-9-]+ host key is known for .* strict checking|The authenticity of host .* can't be established" "$log_file"
}

_require_python_bin() {
    if [[ "$PYTHON_BIN" == */* ]]; then
        if [[ -x "$PYTHON_BIN" ]]; then
            return 0
        fi
        echo "error: python runtime is required: $PYTHON_BIN" >&2
        exit 1
    fi
    require_command "$PYTHON_BIN"
}

_load_config_value_python() {
    local json_mode="$1"
    local config_file="$2"
    local key="$3"
    local default="${4-}"

    _require_python_bin
    "$PYTHON_BIN" - "$json_mode" "$config_file" "$key" "$default" "$_COMMON_PROJECT_ROOT/scripts/lib" <<'PY'
import json
import os
import sys
from pathlib import Path

json_mode, config_file, key, default, lib_dir = sys.argv[1:6]
sys.path.insert(0, lib_dir)

from runtime_config_loader import ConfigLoadError, load_config_file

try:
    data = load_config_file(
        Path(config_file),
        board_farm_place=os.environ.get("BOARD_FARM_PLACE", "").strip() or None,
    )
except ConfigLoadError as exc:
    print(str(exc), file=sys.stderr)
    raise SystemExit(1)

value = data.get(key, "")
if value in (None, ""):
    value = default or ""
if isinstance(value, str):
    print(value)
elif json_mode == "json":
    print(json.dumps(value))
else:
    print(str(value))
PY
}

load_config_value() {
    _load_config_value_python "str" "$@"
}

load_first_config_value() {
    local config_file="$1"
    shift

    local key value
    for key in "$@"; do
        value="$(load_config_value "$config_file" "$key" "")"
        if [[ -n "$value" ]]; then
            printf '%s\n' "$value"
            return 0
        fi
    done
    printf '\n'
}

validate_test_procedure_package_if_set() {
    local package_path="${TEST_PROCEDURE_PACKAGE:-}"
    if [[ -z "$package_path" ]]; then
        return 0
    fi
    if [[ ! -f "$package_path" ]]; then
        echo "错误: TEST_PROCEDURE_PACKAGE 不存在: $package_path" >&2
        return 1
    fi

    _require_python_bin
    "$PYTHON_BIN" "$_COMMON_PROJECT_ROOT/scripts/lib/firmware_artifact_validator.py" \
        test-procedure-package "$package_path"
}

update_config_value() {
    local config_file="$1"
    local key="$2"
    local value="$3"

    if [[ "$config_file" == *.yaml || "$config_file" == *.yml ]]; then
        echo "error: cannot write YAML runtime config: $config_file" >&2
        return 1
    fi

    _require_python_bin
    "$PYTHON_BIN" - "$config_file" "$key" "$value" <<'PY'
import json
import sys

config_file, key, value = sys.argv[1:4]
try:
    with open(config_file, encoding="utf-8") as handle:
        data = json.load(handle)
except FileNotFoundError:
    print(f"config file does not exist: {config_file}", file=sys.stderr)
    raise SystemExit(1)
except json.JSONDecodeError as exc:
    print(f"invalid config json: {config_file}: {exc}", file=sys.stderr)
    raise SystemExit(1)

data[key] = value
with open(config_file, "w", encoding="utf-8") as handle:
    json.dump(data, handle, indent=2, ensure_ascii=False)
    handle.write("\n")
PY
}

_run_with_ssh_askpass() {
    local password="$1"
    shift
    local password_file askpass rc=0
    umask 077
    password_file="$(mktemp)"
    askpass="$(mktemp)"
    chmod 600 "$password_file"
    chmod 700 "$askpass"
    printf '%s' "$password" > "$password_file"
    cat > "$askpass" <<EOF
#!/bin/sh
cat $(printf '%q' "$password_file")
printf '\\n'
EOF
    (
        SSH_ASKPASS="$askpass" \
        SSH_ASKPASS_REQUIRE=force \
        DISPLAY="${DISPLAY:-:0}" \
        setsid -w "$@" < /dev/null
    ) || rc=$?
    rm -f "$password_file" "$askpass"
    return "$rc"
}

_run_with_ssh_askpass_keep_stdin() {
    local password="$1"
    shift
    local password_file askpass rc=0
    umask 077
    password_file="$(mktemp)"
    askpass="$(mktemp)"
    chmod 600 "$password_file"
    chmod 700 "$askpass"
    printf '%s' "$password" > "$password_file"
    cat > "$askpass" <<EOF
#!/bin/sh
cat $(printf '%q' "$password_file")
printf '\\n'
EOF
    (
        SSH_ASKPASS="$askpass" \
        SSH_ASKPASS_REQUIRE=force \
        DISPLAY="${DISPLAY:-:0}" \
        setsid -w "$@"
    ) || rc=$?
    rm -f "$password_file" "$askpass"
    return "$rc"
}

run_ssh_with_password_sshpass() {
    local host="$1" port="$2" user="$3" password="$4" strict_opt="$5" known_hosts_opt="$6" command="${7-}"
    local -a ssh_args=(-o "StrictHostKeyChecking=${strict_opt}" -o "UserKnownHostsFile=${known_hosts_opt}" -o ConnectTimeout=10 -p "$port" "${user}@${host}")
    if [[ -n "$command" ]]; then
        SSHPASS="$password" sshpass -e ssh "${ssh_args[@]}" "$command"
    else
        SSHPASS="$password" sshpass -e ssh "${ssh_args[@]}"
    fi
}

run_ssh_with_password_expect() {
    local host="$1" port="$2" user="$3" password="$4" strict_opt="$5" known_hosts_opt="$6" command="${7-}"
    local timeout="${8:--1}"
    SSH_HOST="$host" SSH_PORT="$port" SSH_USER="$user" SSH_PASS="$password" SSH_COMMAND="$command" SSH_TIMEOUT="$timeout" SSH_STRICT_OPT="$strict_opt" SSH_KNOWN_HOSTS_OPT="$known_hosts_opt" expect <<'EOF'
set timeout $env(SSH_TIMEOUT)
set command $env(SSH_COMMAND)
if {$command ne ""} {
  spawn ssh -o StrictHostKeyChecking=$env(SSH_STRICT_OPT) -o UserKnownHostsFile=$env(SSH_KNOWN_HOSTS_OPT) -o ConnectTimeout=10 -p $env(SSH_PORT) "$env(SSH_USER)@$env(SSH_HOST)" $command
} else {
  spawn ssh -o StrictHostKeyChecking=$env(SSH_STRICT_OPT) -o UserKnownHostsFile=$env(SSH_KNOWN_HOSTS_OPT) -o ConnectTimeout=10 -p $env(SSH_PORT) "$env(SSH_USER)@$env(SSH_HOST)"
}
expect {
  -re "(?i)are you sure you want to continue connecting.*" { send -- "yes\r"; exp_continue }
  -re "(?i)password:" { send -- "$env(SSH_PASS)\r"; exp_continue }
  timeout { exit 1 }
  eof
}
set wait_status [wait]
exit [lindex $wait_status 3]
EOF
}

run_ssh_with_password_stdin() {
    local host="$1" port="$2" user="$3" password="$4" command="${5-}"
    local config_file="${SSH_CONFIG_FILE:-${CONFIG_FILE:-}}"
    if [[ -z "$config_file" ]]; then
        config_file="$(resolve_config_path "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)")"
    fi
    local SSH_CONFIG_FILE="$config_file"

    require_command ssh
    local -a policy
    mapfile -t policy < <(get_ssh_security_policy)
    local strict_opt="${policy[0]}"
    local known_hosts_opt="${policy[1]}"

    if command -v sshpass >/dev/null 2>&1; then
        SSHPASS="$password" sshpass -e ssh -o "StrictHostKeyChecking=$strict_opt" -o "UserKnownHostsFile=$known_hosts_opt" -o ConnectTimeout=10 -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -p "$port" "${user}@${host}" "$command"
        return $?
    fi
    if command -v setsid >/dev/null 2>&1; then
        _run_with_ssh_askpass_keep_stdin "$password" \
            ssh -o "StrictHostKeyChecking=$strict_opt" \
                -o "UserKnownHostsFile=$known_hosts_opt" \
                -o ConnectTimeout=10 \
                -o ServerAliveInterval=30 \
                -o ServerAliveCountMax=3 \
                -p "$port" "${user}@${host}" "$command"
        return $?
    fi
    echo "error: password-stdin SSH requires sshpass or setsid" >&2
    return 1
}

run_ssh_with_password() {
    local host="$1" port="$2" user="$3" password="$4" command="${5-}" ssh_timeout="${6:-}"
    local config_file="${SSH_CONFIG_FILE:-${CONFIG_FILE:-}}"
    if [[ -z "$config_file" ]]; then
        config_file="$(resolve_config_path "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)")"
    fi
    local SSH_CONFIG_FILE="$config_file"

    require_command ssh
    local -a policy
    mapfile -t policy < <(get_ssh_security_policy)
    local strict_opt="${policy[0]}"
    local known_hosts_opt="${policy[1]}"
    local attempt_log rc backend="expect"
    attempt_log="$(mktemp)"

    if command -v sshpass >/dev/null 2>&1; then
        backend="sshpass"
        rc=0
        run_ssh_with_password_sshpass "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$command" 2> "$attempt_log" || rc=$?
        cat "$attempt_log" >&2
    elif command -v setsid >/dev/null 2>&1; then
        backend="askpass"
        rc=0
        _run_with_ssh_askpass "$password" \
            ssh -o "StrictHostKeyChecking=$strict_opt" \
                -o "UserKnownHostsFile=$known_hosts_opt" \
                -o ConnectTimeout=10 \
                -o ServerAliveInterval=30 \
                -o ServerAliveCountMax=3 \
                -p "$port" "${user}@${host}" "$command" 2> "$attempt_log" || rc=$?
        cat "$attempt_log" >&2
    else
        require_command expect
        export SSH_ATTEMPT_LOG="$attempt_log"
        rc=0
        run_ssh_with_password_expect "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$command" "${ssh_timeout:--1}" 2> "$attempt_log" || rc=$?
        cat "$attempt_log" >&2
        unset SSH_ATTEMPT_LOG
    fi

    if [[ $rc -eq 0 ]]; then
        rm -f "$attempt_log"
        return 0
    fi

    if [[ $rc -eq 255 && "$strict_opt" == "yes" && "$known_hosts_opt" != "/dev/null" ]] && (has_host_key_mismatch_in_log "$attempt_log" || has_unknown_host_key_in_log "$attempt_log"); then
        if has_host_key_mismatch_in_log "$attempt_log"; then
            cleanup_host_key_entry "$host" "$port" "$known_hosts_opt"
        fi
        strict_opt="accept-new"
        rc=0
        if [[ "$backend" == "sshpass" ]]; then
            run_ssh_with_password_sshpass "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$command" || rc=$?
        elif [[ "$backend" == "askpass" ]]; then
            _run_with_ssh_askpass "$password" \
                ssh -o "StrictHostKeyChecking=$strict_opt" \
                    -o "UserKnownHostsFile=$known_hosts_opt" \
                    -o ConnectTimeout=10 \
                    -o ServerAliveInterval=30 \
                    -o ServerAliveCountMax=3 \
                    -p "$port" "${user}@${host}" "$command" || rc=$?
        else
            run_ssh_with_password_expect "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$command" "${ssh_timeout:--1}" || rc=$?
        fi
        rm -f "$attempt_log"
        return $rc
    fi

    rm -f "$attempt_log"
    return $rc
}

run_scp_to_remote_sshpass() {
    local local_path="$1" host="$2" port="$3" user="$4" password="$5" strict_opt="$6" known_hosts_opt="$7" remote_path="$8" recursive="${9:-0}"
    local -a args=(-o "StrictHostKeyChecking=${strict_opt}" -o "UserKnownHostsFile=${known_hosts_opt}" -o ConnectTimeout=10 -P "$port")
    [[ "$recursive" == "1" ]] && args+=(-r)
    SSHPASS="$password" sshpass -e scp "${args[@]}" "$local_path" "${user}@${host}:${remote_path}"
}

run_scp_to_remote_expect() {
    local local_path="$1" host="$2" port="$3" user="$4" password="$5" strict_opt="$6" known_hosts_opt="$7" remote_path="$8" recursive="${9:-0}"
    SCP_LOCAL_PATH="$local_path" SCP_HOST="$host" SCP_PORT="$port" SCP_USER="$user" SCP_PASS="$password" SCP_REMOTE_PATH="$remote_path" SCP_RECURSIVE="$recursive" SCP_STRICT_OPT="$strict_opt" SCP_KNOWN_HOSTS_OPT="$known_hosts_opt" expect <<'EOF'
set args [list scp -o StrictHostKeyChecking=$env(SCP_STRICT_OPT) -o UserKnownHostsFile=$env(SCP_KNOWN_HOSTS_OPT) -o ConnectTimeout=10 -P $env(SCP_PORT)]
if {$env(SCP_RECURSIVE) eq "1"} { lappend args -r }
lappend args $env(SCP_LOCAL_PATH) "$env(SCP_USER)@$env(SCP_HOST):$env(SCP_REMOTE_PATH)"
spawn {*}$args
expect {
  -re "(?i)are you sure you want to continue connecting.*" { send -- "yes\r"; exp_continue }
  -re "(?i)password:" { send -- "$env(SCP_PASS)\r"; exp_continue }
  timeout { exit 1 }
  eof
}
set wait_status [wait]
exit [lindex $wait_status 3]
EOF
}

run_scp_from_remote_sshpass() {
    local host="$1" port="$2" user="$3" password="$4" strict_opt="$5" known_hosts_opt="$6" remote_path="$7" local_path="$8" recursive="${9:-0}"
    local -a args=(-o "StrictHostKeyChecking=${strict_opt}" -o "UserKnownHostsFile=${known_hosts_opt}" -o ConnectTimeout=10 -P "$port")
    [[ "$recursive" == "1" ]] && args+=(-r)
    SSHPASS="$password" sshpass -e scp "${args[@]}" "${user}@${host}:${remote_path}" "$local_path"
}

run_scp_from_remote_expect() {
    local host="$1" port="$2" user="$3" password="$4" strict_opt="$5" known_hosts_opt="$6" remote_path="$7" local_path="$8" recursive="${9:-0}"
    SCP_PULL_HOST="$host" SCP_PULL_PORT="$port" SCP_PULL_USER="$user" SCP_PULL_PASS="$password" SCP_PULL_REMOTE_PATH="$remote_path" SCP_PULL_LOCAL_PATH="$local_path" SCP_PULL_RECURSIVE="$recursive" SCP_STRICT_OPT="$strict_opt" SCP_KNOWN_HOSTS_OPT="$known_hosts_opt" expect <<'EOF'
set args [list scp -o StrictHostKeyChecking=$env(SCP_STRICT_OPT) -o UserKnownHostsFile=$env(SCP_KNOWN_HOSTS_OPT) -o ConnectTimeout=10 -P $env(SCP_PULL_PORT)]
if {$env(SCP_PULL_RECURSIVE) eq "1"} { lappend args -r }
lappend args "$env(SCP_PULL_USER)@$env(SCP_PULL_HOST):$env(SCP_PULL_REMOTE_PATH)" $env(SCP_PULL_LOCAL_PATH)
spawn {*}$args
expect {
  -re "(?i)are you sure you want to continue connecting.*" { send -- "yes\r"; exp_continue }
  -re "(?i)password:" { send -- "$env(SCP_PULL_PASS)\r"; exp_continue }
  timeout { exit 1 }
  eof
}
set wait_status [wait]
exit [lindex $wait_status 3]
EOF
}

_scp_policy() {
    local config_file="${SSH_CONFIG_FILE:-${CONFIG_FILE:-}}"
    if [[ -z "$config_file" ]]; then
        config_file="$(resolve_config_path "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)")"
    fi
    SSH_CONFIG_FILE="$config_file" get_ssh_security_policy
}

run_scp_with_password() {
    local local_path="$1" host="$2" port="$3" user="$4" password="$5" remote_path="$6" recursive="${7:-0}"
    require_command scp
    local -a policy
    mapfile -t policy < <(_scp_policy)
    local strict_opt="${policy[0]}"
    local known_hosts_opt="${policy[1]}"
    local attempt_log rc backend="expect"
    attempt_log="$(mktemp)"

    if command -v sshpass >/dev/null 2>&1; then
        backend="sshpass"
        rc=0
        run_scp_to_remote_sshpass "$local_path" "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$remote_path" "$recursive" 2> "$attempt_log" || rc=$?
        cat "$attempt_log" >&2
    elif command -v setsid >/dev/null 2>&1; then
        backend="askpass"
        local -a scp_args=(scp -o "StrictHostKeyChecking=$strict_opt" -o "UserKnownHostsFile=$known_hosts_opt" -o ConnectTimeout=10 -P "$port")
        [[ "$recursive" == "1" ]] && scp_args+=(-r)
        scp_args+=("$local_path" "${user}@${host}:${remote_path}")
        rc=0
        _run_with_ssh_askpass "$password" "${scp_args[@]}" 2> "$attempt_log" || rc=$?
        cat "$attempt_log" >&2
    else
        require_command expect
        rc=0
        run_scp_to_remote_expect "$local_path" "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$remote_path" "$recursive" 2> "$attempt_log" || rc=$?
        cat "$attempt_log" >&2
    fi

    if [[ $rc -eq 0 ]]; then
        rm -f "$attempt_log"
        return 0
    fi

    # scp exits 1 (not 255) on a host-key failure, unlike ssh which exits 255.
    # Retry on any non-zero rc; the attempt_log host-key check below scopes the
    # retry to host-key mismatch/unknown only. The stderr is captured
    # synchronously (2> file, then cat) so the log check never races an async
    # process substitution that may not have flushed the file yet. The
    # `|| rc=$?` guard keeps the failing command from tripping `set -e` before
    # the log is replayed and inspected.
    if [[ $rc -ne 0 && "$strict_opt" == "yes" && "$known_hosts_opt" != "/dev/null" ]] && (has_host_key_mismatch_in_log "$attempt_log" || has_unknown_host_key_in_log "$attempt_log"); then
        if has_host_key_mismatch_in_log "$attempt_log"; then
            cleanup_host_key_entry "$host" "$port" "$known_hosts_opt"
        fi
        strict_opt="accept-new"
        rc=0
        if [[ "$backend" == "sshpass" ]]; then
            run_scp_to_remote_sshpass "$local_path" "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$remote_path" "$recursive" || rc=$?
        elif [[ "$backend" == "askpass" ]]; then
            local -a scp_retry_args=(scp -o "StrictHostKeyChecking=$strict_opt" -o "UserKnownHostsFile=$known_hosts_opt" -o ConnectTimeout=10 -P "$port")
            [[ "$recursive" == "1" ]] && scp_retry_args+=(-r)
            scp_retry_args+=("$local_path" "${user}@${host}:${remote_path}")
            _run_with_ssh_askpass "$password" "${scp_retry_args[@]}" || rc=$?
        else
            run_scp_to_remote_expect "$local_path" "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$remote_path" "$recursive" || rc=$?
        fi
        rm -f "$attempt_log"
        return $rc
    fi

    rm -f "$attempt_log"
    return $rc
}

run_scp_from_remote_with_password() {
    local host="$1" port="$2" user="$3" password="$4" remote_path="$5" local_path="$6" recursive="${7:-0}"
    require_command scp
    local -a policy
    mapfile -t policy < <(_scp_policy)
    local strict_opt="${policy[0]}"
    local known_hosts_opt="${policy[1]}"
    local attempt_log rc backend="expect"
    attempt_log="$(mktemp)"

    if command -v sshpass >/dev/null 2>&1; then
        backend="sshpass"
        rc=0
        run_scp_from_remote_sshpass "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$remote_path" "$local_path" "$recursive" 2> "$attempt_log" || rc=$?
        cat "$attempt_log" >&2
    else
        require_command expect
        rc=0
        run_scp_from_remote_expect "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$remote_path" "$local_path" "$recursive" 2> "$attempt_log" || rc=$?
        cat "$attempt_log" >&2
    fi

    if [[ $rc -eq 0 ]]; then
        rm -f "$attempt_log"
        return 0
    fi

    # scp exits 1 (not 255) on a host-key failure; retry on any non-zero rc
    # scoped by the attempt_log host-key check below. stderr is captured
    # synchronously so the log check never races an async process substitution.
    # The `|| rc=$?` guard keeps the failing command from tripping `set -e`.
    if [[ $rc -ne 0 && "$strict_opt" == "yes" && "$known_hosts_opt" != "/dev/null" ]] && (has_host_key_mismatch_in_log "$attempt_log" || has_unknown_host_key_in_log "$attempt_log"); then
        if has_host_key_mismatch_in_log "$attempt_log"; then
            cleanup_host_key_entry "$host" "$port" "$known_hosts_opt"
        fi
        strict_opt="accept-new"
        rc=0
        if [[ "$backend" == "sshpass" ]]; then
            run_scp_from_remote_sshpass "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$remote_path" "$local_path" "$recursive" || rc=$?
        else
            run_scp_from_remote_expect "$host" "$port" "$user" "$password" "$strict_opt" "$known_hosts_opt" "$remote_path" "$local_path" "$recursive" || rc=$?
        fi
        rm -f "$attempt_log"
        return $rc
    fi

    rm -f "$attempt_log"
    return $rc
}

# --- D3 security helpers (d1-security-fix-plan, HIGH1/HIGH2) ---
# payload/runtime.env is an UNAUTHENTICATED file: any process that can write the
# gitignored tmp/ tree can tamper with it. These helpers read its KEY=value lines
# with a strict whitelist (no shell interpretation) and validate paths/basenames
# before any rm/scp/ssh consumes a value. See docs/maintenance/d1-security-fix-plan.md.

# Whitelist of keys payload-build emits.
# Anything outside this set in runtime.env is treated as tampering -> fail closed.
_RUNTIME_ENV_WHITELISTED_KEYS=(
    SERVER_IP NODE_TOPOLOGY_FILE REMOTE_WORKDIR REMOTE_PAYLOAD_DIR
    RESULTS_DIR_NAME FETCH_ROOT PAYLOAD_DIR
)

# Bare-value charset: shlex.quote leaves safe-char values unquoted. Must match
# this set exactly, else reject (pure whitelist — no injection blacklist).
_RUNTIME_ENV_BARE_VALUE_RE='^[A-Za-z0-9_./:=-]+$'
# shlex.quote encodes apostrophe inside single-quoted value as '"'"'
# (end-quote, escaped-quote, resume-quote). Decode back to literal '.
_RUNTIME_ENV_APOSTROPHE_MARKER="'\"'\"'"
_RUNTIME_ENV_QUOTE="'"

# load_runtime_env_safe <runtime.env path>
# Parses KEY=value lines into caller-scope variables (whitelisted keys only).
# NEVER uses source/eval on the file. Runs in-process (NOT via $()) so its
# direct assignments reach the caller and its exit propagates under set -e.
# Fail-closed (exit 1) on: non-whitelisted key, bare value with non-whitelist
# chars, unclosed single-quote, comment line, malformed line.
# NOTE: single-quoted content ('...') is extracted verbatim — its characters
# are NOT charset-validated (only the closing quote is checked). Security for
# values entering command strings/paths relies on the caller applying
# assert_no_shell_meta / assert_safe_basename to the parsed value.
load_runtime_env_safe() {
    local env_path="$1"
    local line key value lineno=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        # Blank line -> skip (benign).
        [[ -z "$line" ]] && continue
        # Must be KEY=value. Reject anything else (comments, bare commands,
        # unquoted assignments with shell syntax — the HIGH1 attack surface).
        if [[ ! "$line" =~ ^([A-Z_]+)=(.*)$ ]]; then
            echo "错误: runtime.env:$lineno 非 KEY=value 行 (拒绝执行): $line" >&2
            return 1
        fi
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        # Whitelist the key BEFORE any assignment.
        local key_ok=0
        local wk
        for wk in "${_RUNTIME_ENV_WHITELISTED_KEYS[@]}"; do
            if [[ "$key" == "$wk" ]]; then key_ok=1; break; fi
        done
        if [[ "$key_ok" -eq 0 ]]; then
            echo "错误: runtime.env:$lineno 非白名单 key (拒绝): $key" >&2
            return 1
        fi
        # Value form: either single-quoted '...' or bare safe-chars.
        if [[ "$value" == \'* ]]; then
            # Single-quoted: must be closed (trailing '). Extract literal content.
            if [[ "$value" != *\' ]] || [[ "${#value}" -lt 2 ]]; then
                echo "错误: runtime.env:$lineno 单引号串未闭合: $line" >&2
                return 1
            fi
            value="${value#\'}"
            # FIX-6: decode the '"'"' apostrophe marker back to a literal
            # single-quote before the closing quote is stripped.
            value="${value//"$_RUNTIME_ENV_APOSTROPHE_MARKER"/"$_RUNTIME_ENV_QUOTE"}"
            value="${value%\'}"
        else
            # Bare: must match the whitelist charset (no quotes/spaces/shell-meta).
            if [[ ! "$value" =~ $_RUNTIME_ENV_BARE_VALUE_RE ]]; then
                echo "错误: runtime.env:$lineno 裸值含非法字符 (拒绝): $line" >&2
                return 1
            fi
        fi
        # Direct assignment to caller scope (no local, no declare -g). bash
        # function-scope direct assignment writes the caller's variable.
        # shellcheck disable=SC2086
        printf -v "$key" '%s' "$value"
    done < "$env_path"
    return 0
}

# assert_path_under_approved_root <path> <approved_root> [<approved_root> ...]
# Fail-closed (exit 1) unless <path> canonicalizes under one of the approved
# roots. Uses cd + pwd -P (portable; no realpath -m which busybox/macOS lack).
# Path may not exist yet (FETCH_ROOT is mkdir'd later) -> cd to deepest existing
# parent, append remaining segments, then pwd -P resolves symlinks.
assert_path_under_approved_root() {
    local target="$1"
    shift
    [[ -z "$target" ]] && { echo "错误: 路径校验拒绝空值" >&2; return 1; }
    # HIGH-2 (D3 R2 / FIX-1): a symlink under the approved roots can point
    # outside (e.g. tmp/evil -> /etc). payload-build creates artifacts via
    # mkdir -p (never symlinks), so a symlink here has no legitimate use ->
    # reject. Order: empty check -> symlink check -> normalize -> prefix.
    if [[ -L "$target" ]]; then
        echo "错误: 路径校验拒绝符号链接 (可能指向批准根外): $target" >&2
        return 1
    fi
    local norm
    norm="$(_normalize_path "$target")" || return 1
    local root root_norm
    for root in "$@"; do
        root_norm="$(_normalize_path "$root")" || return 1
        if [[ "$norm" == "$root_norm" || "$norm" == "$root_norm/"* ]]; then
            return 0
        fi
    done
    echo "错误: 路径不在批准根下 (拒绝): $target" >&2
    echo "       规范化: $norm" >&2
    echo "       批准根: $*" >&2
    return 1
}

# _normalize_path <path> -> echo canonical absolute path (cd + pwd -P based).
# Anchors relative paths to PWD; resolves ..,.,symlinks. Path need not exist.
_normalize_path() {
    local target="$1"
    [[ "$target" == /* ]] || target="$PWD/$target"
    local phys=""
    # Walk up until cd succeeds, collecting the unmatched tail.
    local cur="$target" tail=""
    while [[ -n "$cur" && "$cur" != "/" ]]; do
        if cd "$cur" 2>/dev/null; then
            phys="$(pwd -P)"
            break
        fi
        tail="/$(basename "$cur")$tail"
        cur="$(dirname "$cur")"
    done
    if [[ -z "$phys" ]]; then
        # Reached "/" without a cd-able dir — shouldn't happen for valid paths.
        phys="/"
        tail="${target#/}"
    fi
    printf '%s%s\n' "$phys" "$tail"
}

# assert_safe_basename <value> <label>
# Fail-closed (exit 1) unless <value> is a pure basename safe for use in a path
# segment or a remote command string. Rejects: empty, ., .., anything containing
# '/', shell metacharacters (quotes/backtick/$/;/\/|/&/newline), leading/trailing
# dot, whitespace, control chars. Used for RESULTS_DIR_NAME and other pure
# basename values (single path segment). For remote paths that may contain '/'
# (REMOTE_PAYLOAD_DIR, WORKDIR_REMOTE) interpolated into command strings, use
# assert_no_shell_meta instead.
assert_safe_basename() {
    local value="$1" label="${2:-value}"
    [[ -n "$value" ]] || { echo "错误: $label 为空 (拒绝)" >&2; return 1; }
    [[ "$value" == "." || "$value" == ".." ]] && {
        echo "错误: $label 是 '.' 或 '..' (拒绝)" >&2; return 1; }
    # Pure basename: only [A-Za-z0-9._-], not '.'/'..'. No '/', no shell-meta.
    if [[ ! "$value" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "错误: $label 含非法字符 (仅允许 字母数字._-，拒绝 '/$/;|&\" 空格 等): $value" >&2
        return 1
    fi
    return 0
}

# assert_no_shell_meta <value> <label>
# Fail-closed (exit 1) if <value> contains shell metacharacters that could
# break out of a double-quoted remote command string. Rejects: " ` $ ; \ | &
# newline. (Single-quote ' is safe inside "..." so allowed.) For values that
# MUST be interpolated into a remote ssh/pyserial command string.
assert_no_shell_meta() {
    local value="$1" label="${2:-value}"
    # Using a case glob to stay POSIX-friendly and avoid quoting hell.
    case "$value" in
        *\"*|*\`*|*\$*|*\;*|*\\*|*\|*|*\&*|*$'\n'*)
            echo "错误: $label 含 shell 元字符 (拒绝插入远端命令串): $value" >&2
            return 1
            ;;
    esac
    return 0
}
