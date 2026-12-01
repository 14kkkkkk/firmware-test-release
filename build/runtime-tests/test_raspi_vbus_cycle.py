from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/raspi-usb-vbus-cycle.sh"


class UsbVbusCycleTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.log = self.root / "calls.log"
        self.marker = self.root / "pin-fail-once"
        self.count = self.root / "lsusb.count"
        self.write_tool("pinctrl", '''
printf '%s\\n' "$*" >> "$FAKE_CALLS"
if [ "$1" = set ] && [ "$3" = a2 ] && [ ! -e "$FAKE_PIN_FAIL_ONCE" ]; then
    : > "$FAKE_PIN_FAIL_ONCE"
    exit 9
fi
''')
        self.write_tool("uhubctl", '''
printf 'uhubctl %s\\n' "$*" >> "$FAKE_CALLS"
case " $* " in
    *" -a on "*) exit 0 ;;
esac
printf 'Current status for hub 1 [test]:\\n  Port 2: 0503 power high, 04b4:1235 EM100PRO\\n'
''')
        self.write_tool("lsusb", '''
n=$(cat "$FAKE_LSUSB_COUNT" 2>/dev/null || printf 0)
n=$((n + 1))
printf '%s' "$n" > "$FAKE_LSUSB_COUNT"
if [ "$n" -eq 1 ]; then
    printf 'Bus 001 Device 001: ID 04b4:1235 EM100PRO\\n'
else
    printf 'Bus 001 Device 002: ID 04b4:1235 EM100PRO\\n'
fi
''')
        self.write_tool("sleep", 'exit 0\n')
        self.write_tool("sudo", 'if [ "${1:-}" = -n ]; then shift; fi\nexec "$@"\n')

    def write_tool(self, name: str, body: str):
        path = self.bin / name
        path.write_text("#!/bin/sh\n" + body, encoding="utf-8")
        path.chmod(0o700)

    def run_cycle(self, *, fail_restore=False):
        if not fail_restore:
            self.marker.touch()
        env = {
            **os.environ,
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "FAKE_CALLS": str(self.log),
            "FAKE_PIN_FAIL_ONCE": str(self.marker),
            "FAKE_LSUSB_COUNT": str(self.count),
            "PIN_CTRL": str(self.bin / "pinctrl"),
            "UHUBCTL": str(self.bin / "uhubctl"),
            "HUB_LOCATION": "1",
            "HUB_PORT": "2",
            "VERIFY_TIMEOUT": "2",
        }
        return subprocess.run(
            ["bash", str(SCRIPT), "cycle", "--force", "--delay", "0", "--wait", "0"],
            env=env, capture_output=True, text=True, timeout=5,
        )

    def test_cycle_uses_calibrated_vbus_pin_and_waits_for_reenumeration(self):
        result = self.run_cycle()
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.log.read_text(encoding="utf-8").splitlines()
        self.assertIn("set 42 op dl", calls)
        self.assertIn("set 42 a2", calls)
        self.assertIn("uhubctl -l 1 -p 2 -a on", calls)

    def test_failed_restore_attempts_calibrated_cleanup(self):
        result = self.run_cycle(fail_restore=True)
        self.assertNotEqual(result.returncode, 0)
        calls = self.log.read_text(encoding="utf-8").splitlines()
        self.assertIn("set 42 op dl", calls)
        self.assertEqual(calls.count("set 42 a2"), 2, calls)


if __name__ == "__main__":
    unittest.main()
