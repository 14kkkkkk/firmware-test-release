#!/usr/bin/env python3
"""Bounded expect/send interactions over a serial stream.

The same step contract is used for Raspberry Pi pyserial and BMC SOL-over-SSH:

    [{"wait_for": "prompt", "send": "reply", "send_enter": true,
      "timeout_seconds": 60, "regex": false}]

Sent values are never echoed by this helper. Incoming serial output is streamed
to stdout and may optionally be mirrored to a transcript file.
"""

from __future__ import annotations

import argparse
import codecs
import contextlib
import json
import os
import re
import selectors
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, BinaryIO, Protocol


class InteractionError(RuntimeError):
    pass


class Session(Protocol):
    def read(self, timeout_seconds: float) -> bytes: ...

    def write(self, payload: bytes) -> None: ...

    def close(self) -> None: ...


def load_interactions(path: str | Path, default_timeout: int = 60) -> list[dict[str, Any]]:
    try:
        payload = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise InteractionError(f"invalid serial interaction file: {exc}") from exc
    if isinstance(payload, dict):
        payload = payload.get("interactions")
    if not isinstance(payload, list) or not payload:
        raise InteractionError("serial interactions must be a non-empty JSON array")
    output: list[dict[str, Any]] = []
    for index, raw in enumerate(payload):
        if not isinstance(raw, dict):
            raise InteractionError(f"serial interaction {index} must be an object")
        wait_for = raw.get("wait_for")
        if not isinstance(wait_for, str) or not wait_for:
            raise InteractionError(f"serial interaction {index}.wait_for must be non-empty")
        if "send" in raw and not isinstance(raw["send"], str):
            raise InteractionError(f"serial interaction {index}.send must be a string")
        timeout = raw.get("timeout_seconds", default_timeout)
        if isinstance(timeout, bool) or not isinstance(timeout, int) or timeout < 1:
            raise InteractionError(
                f"serial interaction {index}.timeout_seconds must be a positive integer"
            )
        regex = raw.get("regex", False)
        send_enter = raw.get("send_enter", True)
        if not isinstance(regex, bool) or not isinstance(send_enter, bool):
            raise InteractionError(
                f"serial interaction {index}.regex/send_enter must be boolean"
            )
        if regex:
            try:
                re.compile(wait_for)
            except re.error as exc:
                raise InteractionError(f"serial interaction {index} has invalid regex: {exc}") from exc
        output.append(
            {
                "wait_for": wait_for,
                "send": raw.get("send"),
                "send_enter": send_enter,
                "timeout_seconds": timeout,
                "regex": regex,
            }
        )
    return output


class CommandSession:
    def __init__(self, argv: list[str]):
        if not argv:
            raise InteractionError("serial command argv must not be empty")
        try:
            self.process = subprocess.Popen(
                argv,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
        except OSError as exc:
            raise InteractionError(f"cannot start serial command: {exc}") from exc
        self.selector = selectors.DefaultSelector()
        if self.process.stdout is None:
            raise InteractionError("serial command stdout is unavailable")
        self.selector.register(self.process.stdout, selectors.EVENT_READ)

    def read(self, timeout_seconds: float) -> bytes:
        events = self.selector.select(timeout=max(timeout_seconds, 0))
        if not events:
            if self.process.poll() is not None:
                raise InteractionError(
                    f"serial command exited before interactions completed: {self.process.returncode}"
                )
            return b""
        if self.process.stdout is None:
            return b""
        chunk = os.read(self.process.stdout.fileno(), 4096)
        if not chunk and self.process.poll() is not None:
            raise InteractionError(
                f"serial command closed before interactions completed: {self.process.returncode}"
            )
        return chunk

    def write(self, payload: bytes) -> None:
        if self.process.stdin is None or self.process.poll() is not None:
            raise InteractionError("serial command stdin is unavailable")
        self.process.stdin.write(payload)
        self.process.stdin.flush()

    def close(self) -> None:
        self.selector.close()
        if self.process.stdin is not None:
            with contextlib.suppress(OSError):
                self.process.stdin.close()
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()


class PySerialSession:
    def __init__(self, port: str, baud: int):
        try:
            import serial  # type: ignore
        except ModuleNotFoundError as exc:
            raise InteractionError(f"pyserial is required on the serial host: {exc}") from exc
        try:
            subprocess.run(
                ["fuser", "-k", port],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except FileNotFoundError as exc:
            raise InteractionError(f"serial cleanup probe failed: {exc}") from exc
        try:
            self.serial = serial.Serial(port, baud, timeout=0.2)
        except Exception as exc:
            raise InteractionError(f"cannot open serial port {port}: {exc}") from exc

    def read(self, timeout_seconds: float) -> bytes:
        deadline = time.monotonic() + max(timeout_seconds, 0)
        while time.monotonic() < deadline:
            try:
                chunk = self.serial.read(512)
            except Exception as exc:
                # USB-serial adapters (e.g. CH340) can transiently report
                # "readable but no data" right after DUT power-on (device
                # disconnected / multiple access). Treat it as no-data and
                # keep waiting; the outer timeout bounds this loop.
                time.sleep(0.1)
                continue
            if chunk:
                return chunk
        return b""

    def write(self, payload: bytes) -> None:
        self.serial.write(payload)
        self.serial.flush()

    def close(self) -> None:
        self.serial.close()


def _match_end(buffer: str, interaction: dict[str, Any]) -> int | None:
    pattern = interaction["wait_for"]
    if interaction.get("regex", False):
        match = re.search(pattern, buffer, re.MULTILINE)
        return match.end() if match else None
    index = buffer.find(pattern)
    return None if index < 0 else index + len(pattern)


def run_interactions(
    session: Session,
    interactions: list[dict[str, Any]],
    *,
    output: BinaryIO | None = None,
    transcript: BinaryIO | None = None,
    log_sends: bool = False,
) -> None:
    stream = output or sys.stdout.buffer
    buffer = ""
    decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")

    def send_value(interaction: dict[str, Any], index: int) -> None:
        value = str(interaction["send"])
        ending = b"\r\n" if interaction.get("send_enter", True) else b""
        session.write(value.encode("utf-8") + ending)
        if log_sends:
            print(
                f"[serial-interaction] send step {index}: "
                f"<redacted length={len(value.encode('utf-8'))}> "
                f"at {time.monotonic():.3f}",
                file=sys.stderr,
                flush=True,
            )

    for index, interaction in enumerate(interactions):
        idle_timeout = interaction["timeout_seconds"]
        deadline = time.monotonic() + idle_timeout
        sent = False
        while True:
            match_end = _match_end(buffer, interaction)
            if match_end is not None:
                if log_sends:
                    print(
                        f"[serial-interaction] match step {index} "
                        f"at {time.monotonic():.3f}",
                        file=sys.stderr,
                        flush=True,
                    )
                buffer = buffer[match_end:]
                break
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise InteractionError(
                    f"serial interaction {index} idle timeout: no serial output for "
                    f"{idle_timeout}s while waiting for {interaction['wait_for']!r}"
                )
            chunk = session.read(min(0.2, remaining))
            if not chunk:
                continue
            deadline = time.monotonic() + idle_timeout
            text = decoder.decode(chunk)
            buffer = (buffer + text)[-65536:]
            match_end = _match_end(buffer, interaction)
            if match_end is not None:
                # Send before streaming this chunk: the stream write can block
                # on the SSH/stdout path and the DUT prompt window may be short.
                if log_sends:
                    print(
                        f"[serial-interaction] match step {index} "
                        f"at {time.monotonic():.3f}",
                        file=sys.stderr,
                        flush=True,
                    )
                buffer = buffer[match_end:]
                if interaction.get("send") is not None:
                    send_value(interaction, index)
                    sent = True
                stream.write(chunk)
                stream.flush()
                if transcript is not None:
                    transcript.write(chunk)
                    transcript.flush()
                break
            stream.write(chunk)
            stream.flush()
            if transcript is not None:
                transcript.write(chunk)
                transcript.flush()
        if not sent and interaction.get("send") is not None:
            send_value(interaction, index)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Bounded serial expect/send interaction driver")
    parser.add_argument("--steps-file", required=True)
    parser.add_argument("--default-timeout", type=int, default=60)
    parser.add_argument("--transcript")
    parser.add_argument(
        "--log-sends",
        action="store_true",
        help="Log each sent value to stderr for run-log verification (opt-in; may expose non-secret test values).",
    )
    parser.add_argument(
        "--pre-trigger",
        help=(
            "Optional shell command to run on the serial host AFTER the serial port "
            "is opened and BEFORE the interaction loop starts (e.g. a power-on "
            "command). Ensures early boot output is not missed."
        ),
    )
    subparsers = parser.add_subparsers(dest="mode", required=True)
    pyserial = subparsers.add_parser("pyserial")
    pyserial.add_argument("--serial-port", required=True)
    pyserial.add_argument("--serial-baud", type=int, default=115200)
    command = subparsers.add_parser("command")
    command.add_argument("argv", nargs=argparse.REMAINDER)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        interactions = load_interactions(args.steps_file, args.default_timeout)
        if args.mode == "pyserial":
            session: Session = PySerialSession(args.serial_port, args.serial_baud)
        else:
            command_argv = args.argv[1:] if args.argv[:1] == ["--"] else args.argv
            session = CommandSession(command_argv)
        if args.pre_trigger:
            trigger = subprocess.run(
                args.pre_trigger,
                shell=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
            )
            if trigger.returncode != 0:
                raise InteractionError(
                    f"pre-trigger command failed (rc={trigger.returncode})"
                )
        transcript_handle = None
        try:
            if args.transcript:
                transcript_path = Path(args.transcript)
                transcript_path.parent.mkdir(parents=True, exist_ok=True)
                transcript_handle = transcript_path.open("wb")
            run_interactions(
                session,
                interactions,
                transcript=transcript_handle,
                log_sends=args.log_sends,
            )
        finally:
            if transcript_handle is not None:
                transcript_handle.close()
            session.close()
    except InteractionError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 20
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
