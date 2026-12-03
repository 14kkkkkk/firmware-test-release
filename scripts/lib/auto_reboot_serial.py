#!/usr/bin/env python3
"""Serial helper for the automatic reboot workflow (no-harness port).

This module keeps the boot-observe and reboot-after-login state machine in a
real Python file so shell heredoc expansion cannot corrupt regex literals or
prompt detection logic.

Single-round semantics: connect to the DUT serial console, wait for either the
login prompt or an already-present shell prompt, complete login when needed,
issue the reboot command, wait for the reboot confirmation, then wait for the
login prompt to reappear within the same boot timeout. Exit 0 means the DUT
rebooted and reached the login prompt inside the timeout.

Ported from the archive baseline `scripts/lib/auto_reboot_serial.py` and
adapted for the no-harness per-round boot-stability criterion.
"""

from __future__ import annotations

import argparse
import codecs
import contextlib
import io
import re
import signal
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any


LOGIN_FALLBACK_RE = re.compile(r"(?im)(?:^|\n).{0,80}(?:login|登录)\s*[:：]\s*$")
PASSWORD_RE = re.compile(r"(?im)(?:^|\n).{0,80}(?:password|密码|口令)\s*[:：]\s*$")
SUDO_PASSWORD_RE = re.compile(
    r"(?im)(?:^|\n).{0,160}"
    r"(?:\[sudo\][^\n]*(?:password|密码|口令)|password for [^\n]+|password|密码|口令)"
    r"\s*[:：]\s*$"
)
SHELL_PROMPT_RES = (
    re.compile(r"(?:^|\n)[^\n]*[@:][^\n]*[$#]\s*$", re.MULTILINE),
    re.compile(r"(?:^|\n)[^\n]*[$#]\s*$", re.MULTILINE),
)
REBOOT_MARKERS = (
    "reboot: power down",
    "restarting system",
    "system is going down for reboot",
)
REBOOT_PHASE_MARKER = "[AUTO_REBOOT_REBOOT_PHASE]"
BUFFER_LIMIT = 4096


@dataclass
class AutoRebootConfig:
    serial_port: str
    serial_baud: int
    boot_timeout_seconds: float
    post_login_timeout_seconds: float
    login_prompt: str
    username: str
    password: str
    success_keyword: str
    reboot_command: str | None


def has_login_prompt(text: str, login_prompt: str) -> bool:
    if login_prompt and login_prompt in text:
        return True
    return LOGIN_FALLBACK_RE.search(text) is not None


def find_password_prompt(text: str) -> re.Match[str] | None:
    return PASSWORD_RE.search(text)


def find_sudo_password_prompt(text: str) -> re.Match[str] | None:
    return SUDO_PASSWORD_RE.search(text)


def find_shell_prompt_match(text: str) -> re.Match[str] | None:
    for pattern in SHELL_PROMPT_RES:
        matches = list(pattern.finditer(text))
        if matches:
            return matches[-1]
    return None


def has_shell_prompt(text: str) -> bool:
    return find_shell_prompt_match(text) is not None


def trim_after_literal(text: str, literal: str) -> str:
    if not literal:
        return limit_buffer(text)
    index = text.rfind(literal)
    if index == -1:
        return limit_buffer(text)
    return normalize_post_match_suffix(text[index + len(literal) :])


def trim_after_match(text: str, match: re.Match[str] | None) -> str:
    if match is None:
        return limit_buffer(text)
    return normalize_post_match_suffix(text[match.end() :])


def trim_after_shell_prompt(text: str) -> str:
    return trim_after_match(text, find_shell_prompt_match(text))


def normalize_post_match_suffix(text: str) -> str:
    if text:
        return limit_buffer(text)
    return "\n"


def limit_buffer(text: str, limit: int = BUFFER_LIMIT) -> str:
    if len(text) <= limit:
        return text
    return text[-limit:]


def has_reboot_confirmation(text: str) -> bool:
    lowered = text.lower()
    return any(marker in lowered for marker in REBOOT_MARKERS)


def trim_after_reboot_marker(text: str) -> str:
    for marker in REBOOT_MARKERS:
        index = text.lower().rfind(marker)
        if index != -1:
            return limit_buffer(text[index + len(marker):])
    return ""


def _load_serial_module():
    try:
        import serial  # type: ignore
    except ModuleNotFoundError as exc:  # pragma: no cover - hardware/runtime dependency
        raise SystemExit(f"pyserial is required on the Raspberry Pi host: {exc}") from exc
    return serial


def cleanup_serial_owner(port: str) -> None:
    try:
        subprocess.run(
            ["fuser", "-k", port],
            check=False,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    except FileNotFoundError as exc:
        raise SystemExit(f"serial cleanup probe failed before open: {exc}") from exc


def open_serial(serial_module: Any, port: str, baud: int, deadline: float):
    last_exc: Exception | None = None
    cleanup_serial_owner(port)
    while time.time() < deadline:
        try:
            return serial_module.Serial(port, baud, timeout=0.3)
        except serial_module.SerialException as exc:  # pragma: no cover - requires real serial failures
            last_exc = exc
            if time.time() + 5 > deadline:
                break
            time.sleep(3)
    raise SystemExit(f"serial open failed: {last_exc}")


def sendline(ser: Any, text: str = "") -> None:
    ser.write(f"{text}\n".encode("utf-8"))
    ser.flush()


def run_round_attempt(config: AutoRebootConfig, ser: Any, *, output: io.TextIOBase | None = None) -> int:
    stream = output or sys.stdout
    boot_deadline = time.time() + max(float(config.boot_timeout_seconds or 1), 1.0)
    phase_deadline = boot_deadline
    buffer = ""
    state = "wait_prompt"
    command_sent = False
    reboot_observed = False
    last_nudge_at = 0.0
    decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")

    sendline(ser)
    while time.time() < phase_deadline:
        try:
            chunk = ser.read(512)
        except Exception as exc:  # pragma: no cover - requires real serial failures
            serial_name = exc.__class__.__name__
            if serial_name in {"SerialException", "OSError"} and command_sent:
                break
            raise

        now = time.time()
        if chunk:
            text = decoder.decode(chunk)
            stream.write(text)
            stream.flush()
            buffer = limit_buffer(buffer + text)
        elif now - last_nudge_at > 5:
            sendline(ser)
            last_nudge_at = now

        if state == "wait_prompt":
            if has_login_prompt(buffer, config.login_prompt):
                if not config.reboot_command:
                    return 0
                sendline(ser, config.username)
                state = "wait_password"
                phase_deadline = time.time() + max(float(config.post_login_timeout_seconds or 1), 1.0)
                buffer = trim_after_literal(buffer, config.login_prompt)
                continue
            if has_shell_prompt(buffer):
                if not config.reboot_command:
                    return 0
                state = "issue_reboot"
                buffer = trim_after_shell_prompt(buffer)
                continue

        if state == "wait_password":
            password_prompt = find_password_prompt(buffer)
            if password_prompt is not None:
                sendline(ser, config.password)
                state = "wait_success"
                buffer = trim_after_match(buffer, password_prompt)
                continue

        if state == "wait_success" and config.success_keyword and config.success_keyword in buffer:
            state = "issue_reboot"
            phase_deadline = boot_deadline
            buffer = trim_after_literal(buffer, config.success_keyword)
            continue

        if state == "issue_reboot" and not command_sent:
            stream.write(f"{REBOOT_PHASE_MARKER}\n")
            stream.flush()
            sendline(ser, config.reboot_command or "")
            command_sent = True
            state = "wait_reboot_effect"
            phase_deadline = boot_deadline
            buffer = trim_after_shell_prompt(buffer)
            continue

        if state == "wait_reboot_effect":
            sudo_prompt = find_sudo_password_prompt(buffer)
            if sudo_prompt is not None:
                sendline(ser, config.password)
                buffer = trim_after_match(buffer, sudo_prompt)
                continue
            if has_reboot_confirmation(buffer):
                reboot_observed = True
                state = "wait_post_login"
                phase_deadline = boot_deadline
                buffer = trim_after_reboot_marker(buffer)
                continue

        if state == "wait_post_login":
            if has_login_prompt(buffer, config.login_prompt):
                return 0

    if command_sent and not reboot_observed:
        raise SystemExit("serial reboot command timed out before reboot was observed")
    if reboot_observed:
        raise SystemExit(
            "serial boot observation timed out before the login prompt reappeared after reboot"
        )
    raise SystemExit("serial boot observation timed out before login or shell prompt was observed")


def install_signal_handlers(ser_holder: dict[str, Any]) -> None:
    def _handler(signum, _frame):  # pragma: no cover - signal paths are environment-dependent
        serial_obj = ser_holder.get("serial")
        if serial_obj is not None:
            with contextlib.suppress(Exception):
                serial_obj.close()
        raise SystemExit(128 + signum)

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, _handler)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Auto reboot serial boot observer")
    parser.add_argument("--serial-port", required=True)
    parser.add_argument("--serial-baud", default="115200")
    parser.add_argument("--boot-timeout-seconds", required=True)
    parser.add_argument("--post-login-timeout-seconds", required=True)
    parser.add_argument("--login-prompt", default="ft login:")
    parser.add_argument("--username", default="")
    parser.add_argument("--password", default="")
    parser.add_argument("--success-keyword", default="Welcome")
    parser.add_argument("--reboot-command", default="")
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    serial_module = _load_serial_module()
    config = AutoRebootConfig(
        serial_port=args.serial_port,
        serial_baud=int(args.serial_baud or "115200"),
        boot_timeout_seconds=float(args.boot_timeout_seconds or "1"),
        post_login_timeout_seconds=float(args.post_login_timeout_seconds or "1"),
        login_prompt=args.login_prompt,
        username=args.username,
        password=args.password,
        success_keyword=args.success_keyword,
        reboot_command=args.reboot_command or None,
    )
    deadline = time.time() + max(config.boot_timeout_seconds, 1.0)
    ser_holder: dict[str, Any] = {"serial": None}
    install_signal_handlers(ser_holder)
    ser = open_serial(serial_module, config.serial_port, config.serial_baud, deadline)
    ser_holder["serial"] = ser
    try:
        return run_round_attempt(config, ser)
    finally:
        with contextlib.suppress(Exception):
            ser.close()


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
