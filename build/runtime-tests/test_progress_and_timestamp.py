from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ProgressAndTimestampTests(unittest.TestCase):
    def test_serial_timestamp_is_idempotent_and_passes_progress_markers(self):
        payload = (
            "plain line\n"
            "[2026/11/23 14:20:00]: already stamped\n"
            '[FWPROGRESS] {"phase":"item","status":"running","message":"hello"}\n'
        )
        completed = subprocess.run(
            [sys.executable, str(ROOT / "scripts/serial-timestamp.py")],
            input=payload,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        lines = completed.stdout.splitlines()
        self.assertRegex(lines[0], r"^\[\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}\]: plain line$")
        self.assertEqual(lines[1], "[2026/11/23 14:20:00]: already stamped")
        self.assertEqual(
            lines[2],
            '[FWPROGRESS] {"phase":"item","status":"running","message":"hello"}',
        )

    def test_progress_helpers_persist_events_and_print_timestamped_lines(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            progress_file = root / "progress.jsonl"
            status_file = root / "status.json"
            env = {
                "FIRMWARE_TEST_PROGRESS_FILE": str(progress_file),
                "FIRMWARE_TEST_STATUS_FILE": str(status_file),
                "FIRMWARE_TEST_RUN_ID": "test-run",
                "FIRMWARE_TEST_WORKDIR": str(root),
                "FIRMWARE_TEST_LOG_FILE": str(root / "test.log"),
            }
            script = f"""
set -euo pipefail
source "{ROOT / 'scripts/lib/task-progress.sh'}"
fwtest_item_start "0x130" 4 33
fwtest_round_start "0x130" 1 3
fwtest_round_done "0x130" 1 fail failure_marker 1702
fwtest_item_done "0x130" fail 0 3 0 3 4290
"""
            completed = subprocess.run(
                ["bash", "-c", script],
                capture_output=True,
                text=True,
                timeout=30,
                env={**os.environ, **env},
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            for line in completed.stderr.splitlines():
                self.assertRegex(line, r"^\[\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}\]: ")

            events = [json.loads(line) for line in progress_file.read_text().splitlines()]
            self.assertEqual(
                [(e["phase"], e["status"]) for e in events],
                [("item", "running"), ("round", "running"), ("round", "fail"), ("item", "fail")],
            )
            self.assertEqual(events[3]["item"], "0x130")
            self.assertEqual(events[3]["pass_count"], 0)
            self.assertEqual(events[3]["fail_count"], 3)
            self.assertEqual(events[3]["error_count"], 0)
            self.assertEqual(events[3]["rounds"], 3)
            status = json.loads(status_file.read_text())
            self.assertEqual(status["phase"], "item")
            self.assertEqual(status["status"], "fail")

    def test_progress_marker_is_parsed_into_event(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            progress_file = root / "progress.jsonl"
            status_file = root / "status.json"
            env = {
                "FIRMWARE_TEST_PROGRESS_FILE": str(progress_file),
                "FIRMWARE_TEST_STATUS_FILE": str(status_file),
                "FIRMWARE_TEST_RUN_ID": "test-run",
                "FIRMWARE_TEST_WORKDIR": str(root),
                "FIRMWARE_TEST_LOG_FILE": str(root / "test.log"),
            }
            script = f"""
set -euo pipefail
source "{ROOT / 'scripts/lib/task-progress.sh'}"
emit_progress_from_json '{{"phase":"round","status":"running","message":"marker round","item":"0x140","round":2}}'
"""
            completed = subprocess.run(
                ["bash", "-c", script],
                capture_output=True,
                text=True,
                timeout=30,
                env={**os.environ, **env},
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            self.assertRegex(
                completed.stdout.strip(),
                r"^\[\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}\]: marker round$",
            )
            event = json.loads(progress_file.read_text().splitlines()[-1])
            self.assertEqual(event["phase"], "round")
            self.assertEqual(event["status"], "running")
            self.assertEqual(event["item"], "0x140")
            self.assertEqual(event["round"], 2)


if __name__ == "__main__":
    unittest.main()
