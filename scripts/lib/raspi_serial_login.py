#!/usr/bin/env python3
"""Remote pyserial login readiness with a serial-confirmed power-on fallback.

Opens the DUT serial port and probes with a newline. Only when the serial line
stays completely silent for a probe window does it pulse the configured
power-on command (GPIO), because the rig exposes a single power GPIO and an
already-running DUT must not be toggled blindly. Once the DUT becomes
responsive it drives the login prompt: it (re)sends the username whenever the
login prompt appears and the password whenever the password prompt appears,
rate-limited and capped, so a lost early keystroke or a reprinted prompt
recovers instead of looping empty newlines. All serial output is streamed to
stdout so the boot log stays visible.

USB-serial adapters on the Pi can transiently raise "readable but no data"
right after a power event. Such read errors are treated as no-data (the port is
periodically reopened) so they never skip the power-on fallback or the prompt
handling.

Exit codes:
  0   success keyword observed (login ready)
  20  timed out before the success keyword
  1   serial or environment error
"""

from __future__ import annotations

import argparse
import codecs
import re
import subprocess
import sys
import time
from pathlib import Path

RESEND_INTERVAL_SECONDS = 2.0
PASSWORD_PROMPT_GRACE_SECONDS = 8.0
MAX_CREDENTIAL_SENDS = 10
REOPEN_EVERY_ERRORS = 20
# Boot output can stop for a long time before getty prints its prompt, and a
# prompt can be lost to a transient USB-serial read error. Keep probing after
# output has appeared so the prompt is re-emitted instead of waiting silently
# until the deadline.
NUDGE_INTERVAL_SECONDS = 5.0


def sendline(ser, text: str = "") -> None:
    ser.write(f"{text}\n".encode("utf-8"))
    ser.flush()


def has_login_prompt(text: str, hint: str) -> bool:
    if hint and hint in text:
        return True
    return (
        re.search(r"(?im)(?:^|\n).{0,80}(?:login|登录)\s*[:：]\s*$", text)
        is not None
    )


def has_password_prompt(text: str) -> bool:
    return (
        re.search(r"(?im)(?:^|\n).{0,80}(?:password|密码|口令)\s*[:：]\s*$", text)
        is not None
    )


def has_shell_prompt(text: str) -> bool:
    patterns = (
        r"(?:^|\n)[^\n]*[@:][^\n]*[$#]\s*$",
        r"(?:^|\n)[^\n]*[$#]\s*$",
    )
    return any(re.search(pattern, text, re.MULTILINE) for pattern in patterns)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serial-port", required=True)
    parser.add_argument("--serial-baud", type=int, default=115200)
    parser.add_argument("--username", default="")
    parser.add_argument("--password", default="")
    parser.add_argument(
        "--credential-file",
        default="",
        help="Read the password from this file instead of --password.",
    )
    parser.add_argument(
        "--max-wait",
        type=float,
        default=60,
        help="Maximum seconds without any serial output before failing (idle timeout, not a total deadline).",
    )
    parser.add_argument("--login-prompt", default="")
    parser.add_argument("--success-keyword", default="")
    parser.add_argument("--power-on-command", default="")
    parser.add_argument("--power-on-retries", type=int, default=1)
    parser.add_argument("--probe-seconds", type=float, default=20.0)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    password = args.password
    if args.credential_file:
        try:
            password = Path(args.credential_file).read_text(encoding="utf-8")
        except OSError as exc:
            print(f"error: unable to read credential file: {exc}", file=sys.stderr)
            return 1
        if password.endswith("\n"):
            password = password[:-1]

    try:
        import serial  # type: ignore
    except ModuleNotFoundError as exc:
        print(f"error: pyserial is required: {exc}", file=sys.stderr)
        return 1

    try:
        subprocess.run(
            ["fuser", "-k", args.serial_port],
            check=False,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    except FileNotFoundError as exc:
        print(f"error: serial cleanup probe failed before open: {exc}", file=sys.stderr)
        return 1

    idle_timeout = max(float(args.max_wait or 60), 5.0)
    probe_window = max(float(args.probe_seconds or 0), 0.0)
    retries_left = max(int(args.power_on_retries or 0), 0)
    baud = int(args.serial_baud or 115200)

    def open_serial():
        return serial.Serial(args.serial_port, baud, timeout=0.3)

    try:
        ser = open_serial()
    except Exception as exc:  # pyserial raises SerialException and friends
        print(f"error: cannot open serial port {args.serial_port}: {exc}", file=sys.stderr)
        return 1

    buffer = ""
    saw_output = False
    last_output_at = time.time()
    last_rx_at = last_output_at
    next_probe_at = time.time() + probe_window
    # Incremental decoding keeps multi-byte prompt characters such as "密码："
    # intact when the serial adapter splits a UTF-8 sequence across reads.
    decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
    username_sent = 0
    password_sent = 0
    last_username_at = 0.0
    last_password_at = 0.0
    blind_password_sent = False
    read_error_streak = 0
    read_exception_reported = False
    write_error_count = 0

    def safe_sendline(text: str = "") -> None:
        nonlocal ser, write_error_count
        try:
            sendline(ser, text)
        except (serial.SerialException, OSError) as exc:
            write_error_count += 1
            if write_error_count == 1:
                print(
                    f"[serial-login] serial write exception "
                    f"({exc.__class__.__name__}: {exc}); the DUT may not have "
                    f"received the last input",
                    file=sys.stderr,
                    flush=True,
                )

    def pulse_power_on(reason: str) -> None:
        print(f"[serial-login] {reason}; pulsing power-on: {args.power_on_command!r}", flush=True)
        try:
            subprocess.run(args.power_on_command, shell=True, check=False)
        except OSError as exc:
            print(f"[serial-login] power-on command failed: {exc}", file=sys.stderr, flush=True)

    try:
        safe_sendline()
        while True:
            now = time.time()
            if now - last_rx_at > idle_timeout:
                break
            try:
                chunk = ser.read(512)
                read_error_streak = 0
            except (serial.SerialException, OSError) as exc:
                # Transient USB-serial error after a power event: treat as
                # no-data and periodically reopen instead of skipping the loop.
                # This is a benign adapter quirk ("readable but no data"), not
                # a broken serial line, so report it once with detail instead
                # of spamming one line per streak.
                chunk = b""
                read_error_streak += 1
                if not read_exception_reported:
                    read_exception_reported = True
                    print(
                        f"[serial-login] transient USB-serial read exception "
                        f"({exc.__class__.__name__}: {exc}); continuing "
                        f"(serial line is still live)",
                        file=sys.stderr,
                        flush=True,
                    )
                if read_error_streak % REOPEN_EVERY_ERRORS == 0:
                    print("[serial-login] reopening serial port after repeated read exceptions", flush=True)
                    try:
                        ser.close()
                    except Exception:
                        pass
                    try:
                        ser = open_serial()
                    except Exception:
                        pass
                time.sleep(0.1)

            now = time.time()
            if chunk:
                text = decoder.decode(chunk)
                sys.stdout.write(text)
                sys.stdout.flush()
                buffer += text
                saw_output = True
                last_output_at = now
                last_rx_at = now
            elif now - last_output_at > (
                NUDGE_INTERVAL_SECONDS if saw_output else 1.5
            ):
                # A nudge is a bare newline. Never send it while the DUT is
                # waiting for the password after the username, or the login
                # program treats it as an empty password and reports
                # "login incorrect" (and can lock the account).
                if username_sent == 0 or password_sent > 0:
                    safe_sendline()
                last_output_at = now

            if (
                not saw_output
                and args.power_on_command
                and retries_left > 0
                and now >= next_probe_at
            ):
                pulse_power_on(
                    f"serial silent for {probe_window:.0f}s ({retries_left} retries left)"
                )
                retries_left -= 1
                next_probe_at = now + probe_window
                continue

            if args.success_keyword and args.success_keyword in buffer:
                return 0

            # Some DUT images print no localized/English "Welcome" banner.
            # Once the password has been delivered, a shell prompt is an
            # equally reliable login-ready signal.
            if password_sent and has_shell_prompt(buffer[-400:]):
                return 0

            window = buffer[-400:]
            if (
                has_password_prompt(window)
                and password_sent < MAX_CREDENTIAL_SENDS
                and now - last_password_at > RESEND_INTERVAL_SECONDS
            ):
                safe_sendline(password)
                password_sent += 1
                blind_password_sent = True
                last_password_at = now
                buffer = ""
                continue
            if (
                has_login_prompt(window, args.login_prompt)
                and username_sent < MAX_CREDENTIAL_SENDS
                and now - last_username_at > RESEND_INTERVAL_SECONDS
            ):
                safe_sendline(args.username)
                username_sent += 1
                blind_password_sent = False
                last_username_at = now
                buffer = ""
                continue
            if (
                username_sent > 0
                and password_sent < MAX_CREDENTIAL_SENDS
                and not blind_password_sent
                and now - last_username_at > PASSWORD_PROMPT_GRACE_SECONDS
            ):
                # The password prompt can be lost to a transient USB-serial
                # read error. If the DUT is waiting for the password, send it
                # once even without a visible prompt; if the username was lost
                # instead, this is consumed as a username and the DUT will
                # reprint the login prompt for a clean retry.
                safe_sendline(password)
                password_sent += 1
                blind_password_sent = True
                last_password_at = now
                buffer = ""
                continue

        print(
            "error: serial login sequence idle timeout: no serial output for "
            f"{idle_timeout:.0f}s before success keyword {args.success_keyword!r} "
            f"(state=user={username_sent}, password={password_sent})",
            file=sys.stderr,
        )
        return 20
    finally:
        try:
            ser.close()
        except Exception:
            pass


if __name__ == "__main__":
    raise SystemExit(main())
