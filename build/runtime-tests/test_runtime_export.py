"""Exercise DDR paths in an extracted runtime, with fake segments only."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class RuntimeExportTests(unittest.TestCase):
    def test_no_git_orchestrator_and_path_rejection(self):
        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory) / "runtime"
            shutil.copytree(ROOT / "scripts", project / "scripts")
            segments = Path(directory) / "segments"
            segments.mkdir()
            (segments / "ddr-payload-build.sh").write_text(
                'mkdir -p "$4"\nprintf "RESULTS_DIR_NAME=results\\n" > "$4/runtime.env"\n')
            for name in ("ddr-remote-exec.sh", "ddr-result-fetch.sh", "ddr-parse-summary.sh"):
                (segments / name).write_text("exit 0\n")
            config = Path(directory) / "input.json"
            config.write_text("{}")
            env = {"PATH": "/usr/bin:/bin", "DDR_SEGMENT_DIR": str(segments)}
            command = ["bash", str(project / "scripts/ddr-stream-test.sh"), *[str(config)] * 3]
            good = subprocess.run(command, env=env, cwd=directory, capture_output=True, text=True)
            self.assertEqual(good.returncode, 0, good.stderr)
            self.assertTrue((project / "ret").is_dir())
            outside = Path(directory) / "outside"
            outside.mkdir()
            (project / "tmp/escape").symlink_to(outside, target_is_directory=True)
            for payload in (outside / "payload", project / "tmp/escape/payload",
                            project / "tmp/new/../../scripts/payload", project / "scripts/payload"):
                bad = subprocess.run(command, env={**env, "PAYLOAD_DIR": str(payload)},
                                     cwd=directory, capture_output=True, text=True)
                self.assertNotEqual(bad.returncode, 0, str(payload))
            # Exercise the real fetch segment's guard without reaching a DUT.
            (outside / "runtime.env").write_text("RESULTS_DIR_NAME=results\n")
            bad = subprocess.run(["bash", str(project / "scripts/ddr-result-fetch.sh"),
                                  str(outside), str(config)], env=env, capture_output=True, text=True)
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("runtime path", bad.stderr)


if __name__ == "__main__":
    unittest.main()
