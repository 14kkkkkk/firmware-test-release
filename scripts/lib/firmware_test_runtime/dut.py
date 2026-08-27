from __future__ import annotations

import json
import subprocess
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
            completed = subprocess.run(
                argv,
                check=False,
                capture_output=True,
                text=True,
                timeout=timeout_seconds,
            )
            return OperationResult(
                action=action,
                exit_code=completed.returncode,
                stdout=completed.stdout,
                stderr=completed.stderr,
                duration_seconds=round(time.monotonic() - started, 6),
            )
        except subprocess.TimeoutExpired as exc:
            stdout = exc.stdout.decode() if isinstance(exc.stdout, bytes) else (exc.stdout or "")
            stderr = exc.stderr.decode() if isinstance(exc.stderr, bytes) else (exc.stderr or "")
            return OperationResult(
                action=action,
                exit_code=124,
                stdout=stdout,
                stderr=stderr,
                duration_seconds=round(time.monotonic() - started, 6),
                timed_out=True,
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
