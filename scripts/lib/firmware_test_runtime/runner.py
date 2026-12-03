from __future__ import annotations

import json
import os
import re
import signal
import subprocess
import sys
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

from .dut import DutClient, OperationResult, UnsupportedCapabilities
from .model import coerce_parameters, required_capabilities


PLACEHOLDER_RE = re.compile(r"\$\{([^{}]+)\}")


class ProcedureExecutionError(RuntimeError):
    pass


@dataclass
class StepFailure(ProcedureExecutionError):
    step_id: str
    message: str
    exit_code: int = 1

    def __str__(self) -> str:
        return f"{self.step_id}: {self.message}"


class ProcedureRunner:
    def __init__(
        self,
        package: dict[str, Any],
        dut: DutClient,
        workdir: str | Path,
        parameters: dict[str, Any],
        *,
        project_root: str | Path,
    ):
        self.package = package
        self.dut = dut
        self.workdir = Path(workdir).resolve()
        self.project_root = Path(project_root).resolve()
        self.parameters = parameters
        self.step_results: dict[str, dict[str, Any]] = {}
        self.records: list[dict[str, Any]] = []
        self._record_index = 0
        self.handlers: dict[str, Callable[[dict[str, Any], str], dict[str, Any]]] = {
            "assert": self._run_assert,
            "exec": self._run_exec,
            "host-exec": self._run_host_exec,
            "pull": self._run_transfer,
            "push": self._run_transfer,
            "reboot": self._run_reboot,
            "repeat": self._run_repeat,
            "serial-interact": self._run_serial_interact,
            "sleep": self._run_sleep,
        }

    @classmethod
    def from_raw_parameters(
        cls,
        package: dict[str, Any],
        dut: DutClient,
        workdir: str | Path,
        raw_parameters: dict[str, str],
        *,
        project_root: str | Path,
    ) -> "ProcedureRunner":
        return cls(
            package,
            dut,
            workdir,
            coerce_parameters(package, raw_parameters),
            project_root=project_root,
        )

    def run(self) -> dict[str, Any]:
        self.workdir.mkdir(parents=True, exist_ok=True, mode=0o700)
        (self.workdir / "steps").mkdir(mode=0o700, exist_ok=True)
        started = time.time()
        summary: dict[str, Any] = {
            "schema_version": 1,
            "procedure_id": self.package["id"],
            "test_name": self.package["test_name"],
            "status": "running",
            "started_at_epoch": started,
            "workdir": str(self.workdir),
            "required_capabilities": required_capabilities(self.package, self.parameters),
            "parameters": self.parameters,
            "steps": self.records,
        }
        summary_path = self.workdir / "summary.json"
        self._write_json(summary_path, summary)
        try:
            capabilities = self.dut.require_capabilities(summary["required_capabilities"])
            summary["transport_type"] = capabilities.get("transport_type")
            for step in self.package["steps"]:
                self._execute_step(step, step["id"])
            failures = [record for record in self.records if record["status"] == "failed"]
            summary["status"] = "failed" if failures else "passed"
            summary["exit_code"] = failures[0].get("exit_code", 1) if failures else 0
        except UnsupportedCapabilities as exc:
            summary["status"] = "blocked"
            summary["exit_code"] = 64
            summary["error"] = str(exc)
            summary["missing_capabilities"] = exc.missing
        except StepFailure as exc:
            summary["status"] = "failed"
            summary["exit_code"] = exc.exit_code
            summary["error"] = str(exc)
        except (OSError, RuntimeError, ValueError) as exc:
            summary["status"] = "failed"
            summary["exit_code"] = 1
            summary["error"] = str(exc)
        summary["finished_at_epoch"] = time.time()
        summary["duration_seconds"] = round(summary["finished_at_epoch"] - started, 6)
        self._write_json(summary_path, summary)
        return summary

    def _execute_step(self, raw_step: dict[str, Any], qualified_id: str) -> dict[str, Any]:
        if raw_step.get("action") == "repeat":
            # Keep nested steps raw so ${iteration} resolves per iteration,
            # after _run_repeat sets self.iteration.
            step = self._resolve(
                {key: value for key, value in raw_step.items() if key != "steps"}
            )
            step["steps"] = raw_step["steps"]
        else:
            step = self._resolve(raw_step)
        action = step["action"]
        record = {
            "id": qualified_id,
            "action": action,
            "status": "running",
            "started_at_epoch": time.time(),
        }
        self.records.append(record)
        try:
            output = self.handlers[action](step, qualified_id)
            record.update(output)
            if record.get("status") == "running":
                record["status"] = "passed"
            record.setdefault("exit_code", 0)
        except StepFailure as exc:
            record.update({"status": "failed", "exit_code": exc.exit_code, "error": exc.message})
            if not step.get("continue_on_failure", False):
                raise
        finally:
            record["finished_at_epoch"] = time.time()
            record["duration_seconds"] = round(
                record["finished_at_epoch"] - record["started_at_epoch"], 6
            )
            self._record_index += 1
            self._write_step_record(record)
            self.step_results[qualified_id] = record
            self.step_results[raw_step["id"]] = record
        return record

    def _run_exec(self, step: dict[str, Any], step_id: str) -> dict[str, Any]:
        args: list[str] = []
        if step.get("privileged"):
            args.append("--privileged")
        args.extend(["--command", str(step["command"])])
        return self._operation_or_fail(
            step_id,
            self.dut.invoke("exec", *args, timeout_seconds=self._timeout(step)),
        )

    def _run_transfer(self, step: dict[str, Any], step_id: str) -> dict[str, Any]:
        action = step["action"]
        return self._operation_or_fail(
            step_id,
            self.dut.invoke(
                action,
                "--source",
                str(step["source"]),
                "--target",
                str(step["target"]),
                timeout_seconds=self._timeout(step),
            ),
        )

    def _run_reboot(self, step: dict[str, Any], step_id: str) -> dict[str, Any]:
        mode = str(step["mode"])
        if mode not in {"warm", "cold"}:
            raise StepFailure(step_id, "resolved reboot mode must be warm or cold", 2)
        args = ["--mode", mode]
        if mode == "warm" and step.get("boot_timeout_seconds") is not None:
            args.extend(["--boot-timeout", str(step["boot_timeout_seconds"])])
        if mode == "warm" and step.get("boot_log"):
            args.extend(["--boot-log", str(step["boot_log"])])
        if step.get("boot_interactions"):
            interactions_path = (
                self.workdir / "steps" / f"{self._safe_name(step_id)}-boot-interactions.json"
            )
            self._write_json(interactions_path, step["boot_interactions"])
            args.extend(["--pre-ready-interactions", str(interactions_path)])
        return self._operation_or_fail(
            step_id,
            self.dut.invoke("reboot", *args, timeout_seconds=self._timeout(step)),
        )

    def _run_serial_interact(self, step: dict[str, Any], step_id: str) -> dict[str, Any]:
        interactions_path = self.workdir / "steps" / f"{self._safe_name(step_id)}-interactions.json"
        self._write_json(interactions_path, step["interactions"])
        args = ["--steps-file", str(interactions_path)]
        if step.get("default_timeout_seconds") is not None:
            args.extend(["--default-timeout", str(step["default_timeout_seconds"])])
        if step.get("transcript"):
            args.extend(["--transcript", str(step["transcript"])])
        output = self._operation_or_fail(
            step_id,
            self.dut.invoke("serial-interact", *args, timeout_seconds=self._timeout(step)),
        )
        output["interactions_file"] = str(interactions_path)
        return output

    def _run_assert(self, step: dict[str, Any], step_id: str) -> dict[str, Any]:
        source = step["source"]
        expected = step["expected"]
        operator = step["operator"]
        passed = False
        if operator == "contains":
            passed = str(expected) in str(source)
        elif operator == "not-contains":
            passed = str(expected) not in str(source)
        elif operator == "equals":
            passed = source == expected
        elif operator == "not-equals":
            passed = source != expected
        elif operator == "regex":
            passed = re.search(str(expected), str(source), re.MULTILINE) is not None
        elif operator == "exit-code":
            try:
                passed = int(source) == int(expected)
            except (TypeError, ValueError):
                passed = False
        if not passed:
            raise StepFailure(
                step_id,
                f"assertion failed: {operator}; expected={expected!r}; actual={source!r}",
            )
        return {"operator": operator, "expected": expected, "actual": source}

    def _run_host_exec(self, step: dict[str, Any], step_id: str) -> dict[str, Any]:
        started = time.monotonic()
        environment = os.environ.copy()
        environment.update({str(key): str(value) for key, value in step.get("environment", {}).items()})
        argv = [str(item) for item in step["argv"]]
        try:
            process = subprocess.Popen(
                argv,
                cwd=str(step.get("cwd", self.project_root)),
                env=environment,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                start_new_session=True,
            )
        except OSError as exc:
            result = OperationResult(
                action="host-exec",
                exit_code=127,
                stdout="",
                stderr=str(exc),
                duration_seconds=round(time.monotonic() - started, 6),
            )
            return self._operation_or_fail(step_id, result)

        stdout_chunks: list[str] = []
        stderr_chunks: list[str] = []

        def pump(stream: Any, sink: list[str]) -> None:
            # Echo every line while still capturing it for the step record.
            # Long-running host procedures must remain visible in the run
            # console and test.log instead of appearing only at completion.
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
            process.wait(timeout=self._timeout(step))
        except subprocess.TimeoutExpired:
            timed_out = True
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
        stdout_thread.join(timeout=10)
        stderr_thread.join(timeout=10)

        result = OperationResult(
            action="host-exec",
            exit_code=124 if timed_out else (process.returncode or 0),
            stdout="".join(stdout_chunks),
            stderr="".join(stderr_chunks),
            duration_seconds=round(time.monotonic() - started, 6),
            timed_out=timed_out,
        )
        return self._operation_or_fail(step_id, result)

    def _run_repeat(self, step: dict[str, Any], step_id: str) -> dict[str, Any]:
        try:
            count = int(step["count"])
        except (TypeError, ValueError) as exc:
            raise StepFailure(step_id, "repeat count must resolve to an integer", 2) from exc
        if count < 1:
            raise StepFailure(step_id, "repeat count must be positive", 2)
        failed_iterations: list[int] = []
        previous_iteration = getattr(self, "iteration", None)
        for iteration in range(1, count + 1):
            self.iteration = iteration
            iteration_failed = False
            for nested in step["steps"]:
                nested_id = f"{step_id}[{iteration}].{nested['id']}"
                try:
                    record = self._execute_step(nested, nested_id)
                    iteration_failed = iteration_failed or record["status"] == "failed"
                except StepFailure:
                    iteration_failed = True
                    if not step.get("continue_on_failure", False):
                        raise
                    break
            if iteration_failed:
                failed_iterations.append(iteration)
        if previous_iteration is None:
            self.__dict__.pop("iteration", None)
        else:
            self.iteration = previous_iteration
        if failed_iterations:
            raise StepFailure(step_id, f"repeat failed in iterations: {failed_iterations}")
        return {"iterations": count, "failed_iterations": []}

    def _run_sleep(self, step: dict[str, Any], step_id: str) -> dict[str, Any]:
        try:
            seconds = float(step["seconds"])
        except (TypeError, ValueError) as exc:
            raise StepFailure(step_id, "sleep seconds must resolve to a number", 2) from exc
        if seconds <= 0:
            raise StepFailure(step_id, "sleep seconds must be positive", 2)
        time.sleep(seconds)
        return {"seconds": seconds}

    def _resolve(self, value: Any) -> Any:
        if isinstance(value, dict):
            return {key: self._resolve(item) for key, item in value.items()}
        if isinstance(value, list):
            return [self._resolve(item) for item in value]
        if not isinstance(value, str):
            return value
        full = PLACEHOLDER_RE.fullmatch(value)
        if full:
            return self._lookup(full.group(1))
        return PLACEHOLDER_RE.sub(lambda match: str(self._lookup(match.group(1))), value)

    def _lookup(self, expression: str) -> Any:
        if expression == "workdir":
            return str(self.workdir)
        if expression == "project_root":
            return str(self.project_root)
        if expression == "config":
            return self.dut.config
        if expression == "iteration":
            if not hasattr(self, "iteration"):
                raise ValueError("${iteration} is only available inside repeat steps")
            return self.iteration
        parts = expression.split(".")
        if len(parts) == 2 and parts[0] == "parameters":
            if parts[1] not in self.parameters:
                raise ValueError(f"unresolved parameter placeholder: {expression}")
            return self.parameters[parts[1]]
        if len(parts) >= 3 and parts[0] == "steps":
            result = self.step_results.get(parts[1])
            if result is None:
                raise ValueError(f"step result is not available: {parts[1]}")
            current: Any = result
            for key in parts[2:]:
                if not isinstance(current, dict) or key not in current:
                    raise ValueError(f"step result field is not available: {expression}")
                current = current[key]
            return current
        raise ValueError(f"unsupported placeholder: {expression}")

    @staticmethod
    def _timeout(step: dict[str, Any]) -> int | None:
        if step.get("timeout_seconds") is None:
            return None
        timeout = int(step["timeout_seconds"])
        if timeout < 1:
            raise ValueError("timeout_seconds must resolve to a positive integer")
        return timeout

    @staticmethod
    def _operation_or_fail(step_id: str, result: OperationResult) -> dict[str, Any]:
        output = result.to_dict()
        if not result.ok:
            message = result.stderr.strip() or f"{result.action} exited with {result.exit_code}"
            raise StepFailure(step_id, message, result.exit_code or 1)
        return output

    def _write_step_record(self, record: dict[str, Any]) -> None:
        name = f"{self._record_index:03d}-{self._safe_name(record['id'])}.json"
        self._write_json(self.workdir / "steps" / name, record)

    @staticmethod
    def _safe_name(value: str) -> str:
        return re.sub(r"[^A-Za-z0-9_.-]+", "-", value).strip("-") or "step"

    @staticmethod
    def _write_json(path: Path, payload: Any) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_suffix(path.suffix + ".tmp")
        temporary.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        os.chmod(temporary, 0o600)
        temporary.replace(path)
