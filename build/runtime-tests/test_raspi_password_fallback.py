from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path


class RaspiPasswordFallbackTests(unittest.TestCase):
    root = Path(__file__).resolve().parents[1]

    def make_fake_bin(self, directory: Path) -> Path:
        bin_dir = directory / "bin"
        bin_dir.mkdir()
        (bin_dir / "setsid").write_text(
            """#!/bin/sh
while [ "${1:-}" = "-w" ]; do shift; done
exec "$@"
""",
            encoding="utf-8",
        )
        (bin_dir / "ssh").write_text(
            """#!/bin/sh
printf 'ssh-args=%s\\n' "$*" >> "${FAKE_SSH_LOG:?}"
printf 'askpass=%s\\n' "${SSH_ASKPASS:-}" >> "${FAKE_SSH_LOG:?}"
printf 'password=%s\\n' "$("${SSH_ASKPASS:?}")" >> "${FAKE_SSH_LOG:?}"
if [ "${FAKE_SSH_READ_STDIN:-0}" = "1" ]; then
    read -r line || true
    printf 'stdin=%s\\n' "$line" >> "${FAKE_SSH_LOG:?}"
fi
printf '%s\\n' "${SSH_ASKPASS:-}" > "${FAKE_ASKPASS_PATH:-/dev/null}"
exit 0
""",
            encoding="utf-8",
        )
        (bin_dir / "scp").write_text(
            """#!/bin/sh
printf 'scp-args=%s\\n' "$*" >> "${FAKE_SSH_LOG:?}"
printf 'password=%s\\n' "$("${SSH_ASKPASS:?}")" >> "${FAKE_SSH_LOG:?}"
exit 0
""",
            encoding="utf-8",
        )
        for name in ("setsid", "ssh", "scp"):
            (bin_dir / name).chmod(0o700)
        return bin_dir

    def test_ssh_and_scp_use_askpass_when_sshpass_is_absent(self):
        with tempfile.TemporaryDirectory() as directory:
            temp_root = Path(directory)
            bin_dir = self.make_fake_bin(temp_root)
            log = temp_root / "calls.log"
            askpass_path_file = temp_root / "askpass-path"
            environment = os.environ.copy()
            environment.update(
                {
                    "PATH": f"{bin_dir}:{environment['PATH']}",
                    "FAKE_SSH_LOG": str(log),
                    "FAKE_ASKPASS_PATH": str(askpass_path_file),
                }
            )
            completed = subprocess.run(
                [
                    "bash",
                    "-c",
                    (
                        'command() { if [[ "$*" == "-v sshpass" ]]; then return 1; fi; builtin command "$@"; }\n'
                        'source scripts/raspi-common.sh\n'
                        'run_ssh_with_password example.test 22 ft secret "echo hi" 10\n'
                        'run_scp_with_password /tmp/source example.test 22 ft secret /tmp/target\n'
                    ),
                ],
                cwd=str(self.root),
                env=environment,
                capture_output=True,
                text=True,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            calls = log.read_text(encoding="utf-8")
            self.assertIn("password=secret", calls)
            self.assertIn("ssh-args=", calls)
            self.assertIn("scp-args=", calls)
            askpass_path = Path(askpass_path_file.read_text(encoding="utf-8").strip())
            self.assertFalse(askpass_path.exists(), "temporary askpass script must be removed")

    def test_common_ssh_and_scp_use_askpass_when_sshpass_is_absent(self):
        with tempfile.TemporaryDirectory() as directory:
            temp_root = Path(directory)
            bin_dir = self.make_fake_bin(temp_root)
            log = temp_root / "calls.log"
            config = temp_root / "config.json"
            config.write_text(
                '{"SSH_STRICT_HOST_KEY_CHECKING":"no","SSH_KNOWN_HOSTS_FILE":"/dev/null"}',
                encoding="utf-8",
            )
            environment = os.environ.copy()
            environment.update(
                {
                    "PATH": f"{bin_dir}:{environment['PATH']}",
                    "FAKE_SSH_LOG": str(log),
                    "SSH_CONFIG_FILE": str(config),
                }
            )
            completed = subprocess.run(
                [
                    "bash",
                    "-c",
                    (
                        'command() { if [[ "$*" == "-v sshpass" ]]; then return 1; fi; builtin command "$@"; }\n'
                        'source scripts/common.sh\n'
                        'run_ssh_with_password example.test 22 ft secret "echo hi"\n'
                        'run_scp_with_password /tmp/source example.test 22 ft secret /tmp/target\n'
                    ),
                ],
                cwd=str(self.root),
                env=environment,
                capture_output=True,
                text=True,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            calls = log.read_text(encoding="utf-8")
            self.assertIn("password=secret", calls)
            self.assertIn("ssh-args=", calls)
            self.assertIn("scp-args=", calls)

    def test_password_stdin_is_forwarded_to_remote_sudo(self):
        with tempfile.TemporaryDirectory() as directory:
            temp_root = Path(directory)
            bin_dir = self.make_fake_bin(temp_root)
            log = temp_root / "calls.log"
            config = temp_root / "config.json"
            config.write_text(
                '{"SSH_STRICT_HOST_KEY_CHECKING":"no","SSH_KNOWN_HOSTS_FILE":"/dev/null"}',
                encoding="utf-8",
            )
            environment = os.environ.copy()
            environment.update(
                {
                    "PATH": f"{bin_dir}:{environment['PATH']}",
                    "FAKE_SSH_LOG": str(log),
                    "FAKE_SSH_READ_STDIN": "1",
                    "SSH_CONFIG_FILE": str(config),
                }
            )
            completed = subprocess.run(
                [
                    "bash",
                    "-c",
                    (
                        'command() { if [[ "$*" == "-v sshpass" ]]; then return 1; fi; builtin command "$@"; }\n'
                        'source scripts/common.sh\n'
                        "printf 'secret\\n' | run_ssh_with_password_stdin example.test 22 ft secret \"sudo -S -p '' id\"\n"
                    ),
                ],
                cwd=str(self.root),
                env=environment,
                capture_output=True,
                text=True,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            calls = log.read_text(encoding="utf-8")
            self.assertIn("password=secret", calls)
            self.assertIn("stdin=secret", calls)
            self.assertIn("sudo -S", calls)


if __name__ == "__main__":
    unittest.main()
