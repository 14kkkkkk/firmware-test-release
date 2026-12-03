from __future__ import annotations

import json
import subprocess
import sys
import threading
import time
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any


@dataclass
class OperationResult:
    action: str
    exit_code: int
    stdout: str
    stderr: str
    duration_seconds: float
    timed_out: bool = False

    @property
    def ok(self) -> bool:
        return self.exit_code == 0 and not self.timed_out

    def to_dict(self) -> dict[str, Any]:
        output = asdict(self)
        output["ok"] = self.ok
        return output


class DutClient:
    """Transport-neutral subprocess client for scripts/dut-control.sh."""

    def __init__(self, control_script: str | Path, config: str | Path):
        self.control_script = str(Path(control_script).resolve())
        self.config = str(Path(config).resolve())

    def invoke(
        self,
        action: str,
        *args: str,
        timeout_seconds: int | None = None,
    ) -> OperationResult:
        argv = ["bash", self.control_script, "--config", self.config, action, *args]
        started = time.monotonic()
        try:
            process = subprocess.Popen(
                argv,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
        except OSError as exc:
            return OperationResult(
                action=action,
                exit_code=127,
                stdout="",
                stderr=str(exc),
                duration_seconds=round(time.monotonic() - started, 6),
            )

        stdout_chunks: list[str] = []
        stderr_chunks: list[str] = []

        def pump(stream: Any, sink: list[str]) -> None:
            # Echo each line to stderr so long-running DUT actions remain visible
            # in the run console while still being captured for the step record.
            try:
                for line in iter(stream.readline, ""):
                    sink.append(line)
                    sys.stderr.write(line)
                    sys.stderr.flush()
            except (OSError, ValueError):
                pass
            finally:
                try:
                    stream.close()
                except OSError:
                    pass

        stdout_thread = threading.Thread(
            target=pump, args=(process.stdout, stdout_chunks), daemon=True
        )
        stderr_thread = threading.Thread(
            target=pump, args=(process.stderr, stderr_chunks), daemon=True
        )
        stdout_thread.start()
        stderr_thread.start()

        timed_out = False
        try:
            process.wait(timeout=timeout_seconds)
        except subprocess.TimeoutExpired:
            timed_out = True
            process.kill()
            process.wait()
        stdout_thread.join(timeout=10)
        stderr_thread.join(timeout=10)

        return OperationResult(
            action=action,
            exit_code=124 if timed_out else (process.returncode or 0),
            stdout="".join(stdout_chunks),
            stderr="".join(stderr_chunks),
            duration_seconds=round(time.monotonic() - started, 6),
            timed_out=timed_out,
        )

    def capabilities(self) -> dict[str, Any]:
        result = self.invoke("capabilities", timeout_seconds=30)
        if not result.ok:
            raise RuntimeError(result.stderr.strip() or "DUT capability discovery failed")
        try:
            payload = json.loads(result.stdout)
        except json.JSONDecodeError as exc:
            raise RuntimeError(f"DUT capability discovery returned invalid JSON: {exc}") from exc
        if not isinstance(payload, dict) or not isinstance(payload.get("capabilities"), list):
            raise RuntimeError("DUT capability discovery returned an invalid contract")
        return payload

    def require_capabilities(self, required: list[str]) -> dict[str, Any]:
        payload = self.capabilities()
        available = set(payload["capabilities"])
        missing = sorted(set(required) - available)
        if missing:
            raise UnsupportedCapabilities(missing, payload)
        return payload


class UnsupportedCapabilities(RuntimeError):
    def __init__(self, missing: list[str], discovered: dict[str, Any]):
        self.missing = missing
        self.discovered = discovered
        super().__init__("selected adapter is missing capabilities: " + ", ".join(missing))
