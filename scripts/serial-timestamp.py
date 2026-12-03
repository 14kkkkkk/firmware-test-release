#!/usr/bin/env python3
"""Prefix each stdin line with a local [YYYY/MM/DD HH:MM:SS] timestamp.

Used by the firmware test runtime to add wall-clock timestamps to raw DUT
serial transcripts (boot logs and post-login workload logs) so every serial
line can be correlated to when it was received. The filter is idempotent:
lines that already carry a `[YYYY/MM/DD HH:MM:SS]:` prefix are passed through
unchanged so an already-stamped transcript is never double-stamped.

Structured progress markers (`[FWPROGRESS] {...}`) are also passed through
unchanged; the common runner renders them into timestamped progress lines and
JSONL events.
"""
from __future__ import annotations

import datetime
import re
import sys

TIMESTAMP_RE = re.compile(r"^\[\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}\]:")
PROGRESS_PREFIX = "[FWPROGRESS]"


def main() -> int:
    out = sys.stdout
    for raw in sys.stdin.buffer:
        line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
        if TIMESTAMP_RE.match(line) or line.lstrip().startswith(PROGRESS_PREFIX):
            out.write(f"{line}\n")
            out.flush()
            continue
        stamp = datetime.datetime.now().strftime("%Y/%m/%d %H:%M:%S")
        out.write(f"[{stamp}]: {line}\n")
        out.flush()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
