#!/usr/bin/env python3
from __future__ import annotations

import argparse
import csv
import json
import os
import re
import shlex
import struct
import subprocess
import sys
import time
from pathlib import Path
from typing import Any


ELF_MACHINES = {
    0x03: "i386",
    0x28: "arm",
    0x3E: "x86_64",
    0xB7: "aarch64",
    0xF3: "riscv",
}

ARCH_ALIASES = {
    "amd64": "x86_64",
    "x64": "x86_64",
    "x86-64": "x86_64",
    "x86_64": "x86_64",
    "arm64": "aarch64",
    "aarch64": "aarch64",
    "armv8l": "aarch64",
    "i386": "i386",
    "i486": "i386",
    "i586": "i386",
    "i686": "i386",
    "x86": "i386",
    "arm": "arm",
    "armv7l": "arm",
    "armv7": "arm",
    "riscv64": "riscv",
    "riscv": "riscv",
}


class MatrixError(ValueError):
    pass


def normalize_arch(value: str) -> str:
    token = value.strip().lower()
    return ARCH_ALIASES.get(token, token)


ARCH_TOKEN_RE = re.compile(
    r"(?im)(?:^|\n)\s*"
    r"(aarch64|armv8l|x86_64|amd64|x86-64|i[3-6]86|riscv64|riscv|armv7l|armv7|arm)"
    r"\s*(?:\r?\n|$)"
)


def extract_dut_arch(output: str) -> str:
    """Extract the architecture token from serial/SSH command output.

    Raspberry Pi DUT control returns the full console transcript (command
    echo, marker line, shell prompt), not only the command's stdout. Find the
    architecture token on its own line instead of normalizing the transcript.
    """
    match = ARCH_TOKEN_RE.search(output)
    if match:
        return normalize_arch(match.group(1))
    return normalize_arch(output)


def read_elf_arch(path: Path) -> str | None:
    try:
        with path.open("rb") as handle:
            header = handle.read(20)
    except OSError as exc:
        raise MatrixError(f"unable to read binary: {exc}") from exc
    if len(header) < 20 or header[:4] != b"\x7fELF":
        return None
    data_encoding = header[5]
    if data_encoding == 1:
        endian = "<"
    elif data_encoding == 2:
        endian = ">"
    else:
        raise MatrixError(f"unsupported ELF data encoding: {data_encoding}")
    machine = struct.unpack(endian + "H", header[18:20])[0]
    return ELF_MACHINES.get(machine, f"elf-machine-0x{machine:02x}")


PLACEHOLDER_RE = re.compile(r"\{([a-zA-Z_][a-zA-Z0-9_]*)\}")


def render(value: str, fields: dict[str, str]) -> str:
    def replace(match: re.Match[str]) -> str:
        key = match.group(1)
        if key not in fields:
            raise MatrixError(f"unknown matrix field: {key}")
        return str(fields[key])

    return PLACEHOLDER_RE.sub(replace, value)


def _read_matrix_file(path: Path) -> dict[str, Any]:
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise MatrixError(f"{path}: invalid JSON: {exc}") from exc
    except OSError as exc:
        raise MatrixError(f"{path}: {exc}") from exc
    if not isinstance(payload, dict):
        raise MatrixError(f"{path}: matrix must be a JSON object")
    return payload


def _stringify(value: Any) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    if value is None:
        return ""
    return str(value)


def _expand_combinations(
    order: list[str], axes: dict[str, list[Any]], fixed: dict[str, Any]
) -> list[dict[str, Any]]:
    combinations: list[dict[str, Any]] = [{}]
    for name in order:
        values = axes.get(name)
        if not isinstance(values, list) or not values:
            raise MatrixError(f"axis {name!r} must be a non-empty array")
        next_combinations: list[dict[str, Any]] = []
        for prefix in combinations:
            for value in values:
                item = dict(prefix)
                item[name] = value
                next_combinations.append(item)
        combinations = next_combinations
    result: list[dict[str, Any]] = []
    for combination in combinations:
        merged = dict(fixed)
        merged.update(combination)
        result.append(merged)
    return result


def build_cases(payload: dict[str, Any]) -> list[dict[str, Any]]:
    explicit = payload.get("cases")
    if explicit is not None:
        if not isinstance(explicit, list) or not explicit:
            raise MatrixError("cases must be a non-empty array")
        cases: list[dict[str, Any]] = []
        for index, item in enumerate(explicit, start=1):
            if not isinstance(item, dict):
                raise MatrixError(f"cases[{index - 1}] must be an object")
            stdin = item.get("stdin", "")
            if not isinstance(stdin, str):
                raise MatrixError(f"cases[{index - 1}].stdin must be a string")
            args = item.get("args", [])
            if not isinstance(args, list) or any(not isinstance(arg, str) for arg in args):
                raise MatrixError(f"cases[{index - 1}].args must be an array of strings")
            values = item.get("values", {})
            if not isinstance(values, dict):
                raise MatrixError(f"cases[{index - 1}].values must be an object")
            name = _stringify(item.get("name", f"case-{index}"))
            cases.append(
                {
                    "index": index,
                    "name": name,
                    "values": {str(key): _stringify(value) for key, value in values.items()},
                    "stdin": stdin,
                    "args": list(args),
                }
            )
        return cases

    axes = payload.get("axes", {})
    if not isinstance(axes, dict):
        raise MatrixError("axes must be an object")
    fixed = payload.get("fixed", {})
    if not isinstance(fixed, dict):
        raise MatrixError("fixed must be an object")
    order = payload.get("order")
    if order is None:
        order = list(axes)
    if not isinstance(order, list) or any(not isinstance(item, str) for item in order):
        raise MatrixError("order must be an array of field names")
    unknown = sorted(set(order) - set(axes))
    if unknown:
        raise MatrixError(f"order references unknown axes: {', '.join(unknown)}")

    combinations = _expand_combinations(order, axes, fixed)
    stdin_template = payload.get("stdin_template")
    args_template = payload.get("args_template", [])
    name_template = payload.get("name_template")
    if stdin_template is None:
        stdin_template = "\n".join("{" + name + "}" for name in order) + "\n"
    if not isinstance(stdin_template, str):
        raise MatrixError("stdin_template must be a string")
    if not isinstance(args_template, list) or any(
        not isinstance(item, str) for item in args_template
    ):
        raise MatrixError("args_template must be an array of strings")
    if name_template is not None and not isinstance(name_template, str):
        raise MatrixError("name_template must be a string")

    cases: list[dict[str, Any]] = []
    for index, combination in enumerate(combinations, start=1):
        values = {str(key): _stringify(value) for key, value in combination.items()}
        name = (
            render(name_template, values)
            if name_template is not None
            else "-".join(f"{key}={values[key]}" for key in order)
        )
        cases.append(
            {
                "index": index,
                "name": name,
                "values": values,
                "stdin": render(stdin_template, values),
                "args": [render(item, values) for item in args_template],
            }
        )
    return cases


def run_process(argv: list[str], timeout_seconds: float) -> tuple[int, str, str, bool, float]:
    started = time.monotonic()
    try:
        completed = subprocess.run(
            argv,
            check=False,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout_seconds,
        )
        return (
            completed.returncode,
            completed.stdout,
            completed.stderr,
            False,
            round(time.monotonic() - started, 6),
        )
    except subprocess.TimeoutExpired as exc:
        stdout = exc.stdout if isinstance(exc.stdout, str) else ""
        stderr = exc.stderr if isinstance(exc.stderr, str) else ""
        return 124, stdout, stderr, True, round(time.monotonic() - started, 6)
    except OSError as exc:
        return 127, "", str(exc), False, round(time.monotonic() - started, 6)


def dut_command(
    control_script: Path, config: Path, timeout_seconds: float, *args: str
) -> tuple[int, str, str, bool, float]:
    argv = ["bash", str(control_script), "--config", str(config), *args]
    return run_process(argv, timeout_seconds)


def remote_command(remote_dir: str, remote_binary: str, case: dict[str, Any]) -> str:
    program = " ".join(
        [shlex.quote(remote_binary), *(shlex.quote(arg) for arg in case["args"])]
    )
    stdin = case["stdin"]
    if stdin:
        return (
            f"cd {shlex.quote(remote_dir)} && "
            f"printf '%s' {shlex.quote(stdin)} | {program}"
        )
    return f"cd {shlex.quote(remote_dir)} && {program}"


def extract_lines(text: str, pattern: str) -> list[str]:
    if not pattern:
        return []
    try:
        compiled = re.compile(pattern, re.MULTILINE)
    except re.error as exc:
        raise MatrixError(f"invalid extract regex: {exc}") from exc
    return [match.group(0).strip() for match in compiled.finditer(text)]


def write_json(path: Path, payload: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.chmod(temporary, 0o600)
    temporary.replace(path)


def write_markdown(path: Path, payload: dict[str, Any]) -> None:
    lines = [
        f"# {payload['test_name']}",
        "",
        f"- binary: `{payload['binary']}`",
        f"- remote binary: `{payload['remote_binary']}`",
        f"- local arch: `{payload['local_arch'] or 'unknown'}`",
        f"- DUT arch: `{payload['dut_arch'] or 'unknown'}`",
        f"- status: `{payload['summary']['status']}`",
        f"- cases: {payload['summary']['total']}",
        f"- executed: {payload['summary']['executed']}",
        f"- passed: {payload['summary']['passed']}",
        f"- failed: {payload['summary']['failed']}",
        "",
        "| # | case | exit | ok | extracted |",
        "|---|------|------|----|-----------|",
    ]
    for case in payload["cases"]:
        extracted = "<br>".join(case["extracted"]).replace("|", "\\|")
        lines.append(
            f"| {case['index']} | {case['name']} | {case['exit_code']} | "
            f"{'yes' if case['ok'] else 'no'} | {extracted} |"
        )
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    os.chmod(path, 0o600)


def write_csv(path: Path, cases: list[dict[str, Any]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as handle:
        writer = csv.writer(handle)
        writer.writerow(["index", "name", "exit_code", "ok", "extracted"])
        for case in cases:
            writer.writerow(
                [
                    case["index"],
                    case["name"],
                    case["exit_code"],
                    "true" if case["ok"] else "false",
                    " | ".join(case["extracted"]),
                ]
            )
    os.chmod(path, 0o600)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Push one executable to the DUT and run stdin/argument matrix cases."
    )
    parser.add_argument("--binary", required=True)
    parser.add_argument("--matrix", required=True)
    parser.add_argument("--remote-dir", default="/tmp/firmware-test-stdin-matrix")
    parser.add_argument("--remote-name")
    parser.add_argument("--config", required=True)
    parser.add_argument("--workdir", required=True)
    parser.add_argument(
        "--dut-control",
        default=os.environ.get(
            "FIRMWARE_DUT_CONTROL_SCRIPT", str(Path(__file__).with_name("dut-control.sh"))
        ),
    )
    parser.add_argument("--case-timeout-seconds", type=float, default=300)
    parser.add_argument("--timeout-seconds", type=float, default=7200)
    parser.add_argument("--extract-regex", default="")
    parser.add_argument("--allow-arch-mismatch", action="store_true")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    binary = Path(args.binary).expanduser().resolve()
    matrix_path = Path(args.matrix).expanduser().resolve()
    config = Path(args.config).expanduser().resolve()
    control_script = Path(args.dut_control).expanduser().resolve()
    workdir = Path(args.workdir).expanduser().resolve()
    output_dir = workdir / "stdin-matrix"
    output_dir.mkdir(parents=True, exist_ok=True, mode=0o700)

    if not binary.is_file():
        print(f"error: binary does not exist: {binary}", file=sys.stderr)
        return 2
    if not matrix_path.is_file():
        print(f"error: matrix does not exist: {matrix_path}", file=sys.stderr)
        return 2
    if not config.is_file():
        print(f"error: config does not exist: {config}", file=sys.stderr)
        return 2
    if not control_script.is_file():
        print(f"error: dut-control does not exist: {control_script}", file=sys.stderr)
        return 2

    payload: dict[str, Any] = {
        "schema_version": 1,
        "test_name": "stdin matrix execution",
        "binary": str(binary),
        "matrix": str(matrix_path),
        "remote_dir": args.remote_dir,
        "remote_binary": "",
        "local_arch": None,
        "dut_arch": None,
        "preflight": {"ok": False, "error": ""},
        "extract_regex": args.extract_regex,
        "cases": [],
        "summary": {
            "status": "pending",
            "total": 0,
            "executed": 0,
            "passed": 0,
            "failed": 0,
        },
    }

    def blocked(message: str, *, write_preflight: bool = False) -> int:
        payload["preflight"] = {"ok": False, "error": message}
        payload["summary"]["status"] = "blocked"
        if write_preflight:
            write_json(output_dir / "preflight.json", payload["preflight"])
        write_json(output_dir / "results.json", payload)
        print(f"error: {message}", file=sys.stderr)
        return 2

    try:
        matrix_payload = _read_matrix_file(matrix_path)
        cases = build_cases(matrix_payload)
        if not args.extract_regex and isinstance(matrix_payload.get("extract_regex"), str):
            payload["extract_regex"] = matrix_payload["extract_regex"]
        allow_arch_mismatch = args.allow_arch_mismatch or bool(
            matrix_payload.get("allow_arch_mismatch", False)
        )
    except MatrixError as exc:
        return blocked(str(exc))

    payload["summary"]["total"] = len(cases)
    if payload["extract_regex"]:
        try:
            re.compile(payload["extract_regex"], re.MULTILINE)
        except re.error as exc:
            return blocked(f"invalid extract regex: {exc}")
    payload["remote_binary"] = (
        args.remote_name
        if args.remote_name
        else f"{args.remote_dir.rstrip('/')}/{binary.name}"
    )

    try:
        local_arch = read_elf_arch(binary)
    except MatrixError as exc:
        return blocked(str(exc))
    payload["local_arch"] = local_arch

    if local_arch is not None:
        exit_code, stdout, stderr, _, _ = dut_command(
            control_script, config, 60, "exec", "--command", "uname -m"
        )
        if exit_code != 0:
            message = stderr.strip() or stdout.strip() or f"uname -m exited with {exit_code}"
            return blocked(
                f"unable to determine DUT architecture: {message}",
                write_preflight=True,
            )
        dut_arch = extract_dut_arch(stdout)
        payload["dut_arch"] = dut_arch
        if dut_arch != local_arch and not allow_arch_mismatch:
            message = (
                f"local binary architecture {local_arch} does not match "
                f"DUT architecture {dut_arch}; refusing to execute"
            )
            return blocked(message, write_preflight=True)
        if dut_arch != local_arch:
            print(
                f"warning: architecture mismatch allowed by request: "
                f"binary={local_arch} dut={dut_arch}",
                file=sys.stderr,
            )

    payload["preflight"] = {"ok": True, "error": ""}
    write_json(output_dir / "preflight.json", payload["preflight"])

    exit_code, stdout, stderr, _, _ = dut_command(
        control_script,
        config,
        120,
        "exec",
        "--command",
        f"mkdir -p {shlex.quote(args.remote_dir)}",
    )
    if exit_code != 0:
        message = stderr.strip() or f"remote directory creation exited with {exit_code}"
        return blocked(message, write_preflight=True)

    exit_code, stdout, stderr, _, _ = dut_command(
        control_script,
        config,
        300,
        "push",
        "--source",
        str(binary),
        "--target",
        payload["remote_binary"],
    )
    if exit_code != 0:
        message = stderr.strip() or f"binary push exited with {exit_code}"
        return blocked(message, write_preflight=True)

    exit_code, stdout, stderr, _, _ = dut_command(
        control_script,
        config,
        120,
        "exec",
        "--command",
        f"chmod +x {shlex.quote(payload['remote_binary'])}",
    )
    if exit_code != 0:
        message = stderr.strip() or f"chmod exited with {exit_code}"
        return blocked(message, write_preflight=True)

    case_dir = output_dir / "cases"
    case_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    failed = 0
    deadline = time.monotonic() + args.timeout_seconds
    for case in cases:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            exit_code = 124
            stdout = ""
            stderr = "matrix total timeout exceeded"
            timed_out = True
            duration = 0.0
        else:
            command = remote_command(args.remote_dir, payload["remote_binary"], case)
            exit_code, stdout, stderr, timed_out, duration = dut_command(
                control_script,
                config,
                min(args.case_timeout_seconds, remaining),
                "exec",
                "--command",
                command,
            )
        ok = exit_code == 0 and not timed_out
        if not ok:
            failed += 1
        try:
            extracted = extract_lines(stdout + "\n" + stderr, payload["extract_regex"])
        except MatrixError as exc:
            payload["summary"]["status"] = "blocked"
            write_json(output_dir / "results.json", payload)
            print(f"error: {exc}", file=sys.stderr)
            return 2
        record = {
            "index": case["index"],
            "name": case["name"],
            "values": case["values"],
            "stdin": case["stdin"],
            "args": case["args"],
            "exit_code": exit_code,
            "ok": ok,
            "timed_out": timed_out,
            "duration_seconds": duration,
            "stdout": stdout,
            "stderr": stderr,
            "extracted": extracted,
        }
        (case_dir / f"{case['index']:03d}.stdout.txt").write_text(stdout, encoding="utf-8")
        (case_dir / f"{case['index']:03d}.stderr.txt").write_text(stderr, encoding="utf-8")
        payload["cases"].append(record)

    payload["summary"] = {
        "status": "passed" if failed == 0 else "failed",
        "total": len(cases),
        "executed": len(cases),
        "passed": len(cases) - failed,
        "failed": failed,
    }
    write_json(output_dir / "results.json", payload)
    write_csv(output_dir / "results.csv", payload["cases"])
    write_markdown(output_dir / "results.md", payload)

    print(f"stdin matrix results: {output_dir / 'results.md'}")
    print(
        f"status={payload['summary']['status']} "
        f"cases={payload['summary']['total']} "
        f"executed={payload['summary']['executed']} "
        f"passed={payload['summary']['passed']} "
        f"failed={payload['summary']['failed']}"
    )
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
