#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path


SCRIPT_DIR = Path(__file__).resolve().parent
PROJECT_ROOT = SCRIPT_DIR.parent
sys.path.insert(0, str(SCRIPT_DIR / "lib"))

from firmware_test_runtime.catalog import discover_procedures  # noqa: E402
from firmware_test_runtime.dut import DutClient  # noqa: E402
from firmware_test_runtime.model import (  # noqa: E402
    PackageValidationError,
    load_package,
    required_capabilities,
)
from firmware_test_runtime.runner import ProcedureRunner  # noqa: E402


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Firmware test procedure package runtime")
    subparsers = parser.add_subparsers(dest="command", required=True)

    validate = subparsers.add_parser("validate", help="validate one procedure package")
    validate.add_argument("--package", required=True)

    requirements = subparsers.add_parser("requirements", help="print required DUT capabilities")
    requirements.add_argument("--package", required=True)
    requirements.add_argument("--json", action="store_true")
    requirements.add_argument("--param", action="append", default=[], metavar="NAME=VALUE")

    boot = subparsers.add_parser("write-boot-interactions", help="write pre-ready interactions")
    boot.add_argument("--package", required=True)
    boot.add_argument("--output", required=True)

    catalog = subparsers.add_parser("catalog", help="discover procedure packages")
    catalog.add_argument("--root", default=str(PROJECT_ROOT / "procedures"))

    run = subparsers.add_parser("run", help="execute test-specific procedure steps")
    run.add_argument("--package", required=True)
    run.add_argument("--config", required=True)
    run.add_argument("--workdir")
    run.add_argument("--dut-control", default=str(SCRIPT_DIR / "dut-control.sh"))
    run.add_argument("--param", action="append", default=[], metavar="NAME=VALUE")
    return parser


def parse_parameters(values: list[str]) -> dict[str, str]:
    output: dict[str, str] = {}
    for item in values:
        if "=" not in item:
            raise PackageValidationError(f"invalid --param {item!r}; expected NAME=VALUE")
        name, value = item.split("=", 1)
        if not name or name in output:
            raise PackageValidationError(f"invalid or duplicate --param name: {name!r}")
        output[name] = value
    return output


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        if args.command == "catalog":
            print(json.dumps(list(discover_procedures(args.root).values()), ensure_ascii=False, indent=2))
            return 0

        package = load_package(args.package)
        if args.command == "validate":
            return 0
        if args.command == "requirements":
            raw_parameters = parse_parameters(args.param)
            from firmware_test_runtime.model import coerce_parameters

            capabilities = required_capabilities(
                package, coerce_parameters(package, raw_parameters)
            )
            if args.json:
                print(json.dumps(capabilities))
            else:
                print("\n".join(capabilities))
            return 0
        if args.command == "write-boot-interactions":
            output = Path(args.output)
            output.parent.mkdir(parents=True, exist_ok=True)
            output.write_text(
                json.dumps(package.get("boot_interactions", []), ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            os.chmod(output, 0o600)
            return 0
        if args.command == "run":
            if os.environ.get("FIRMWARE_TEST_LIFECYCLE_OWNED") != "1":
                print(
                    "error: procedure packages must run through scripts/firmware-test-task.sh",
                    file=sys.stderr,
                )
                return 1
            workdir = args.workdir or os.environ.get("FIRMWARE_TEST_WORKDIR")
            if not workdir:
                print("error: procedure workdir is not configured", file=sys.stderr)
                return 2
            runner = ProcedureRunner.from_raw_parameters(
                package,
                DutClient(args.dut_control, args.config),
                Path(workdir) / "procedure",
                parse_parameters(args.param),
                project_root=PROJECT_ROOT,
            )
            summary = runner.run()
            print(json.dumps(summary, ensure_ascii=False, indent=2))
            return int(summary["exit_code"])
    except (OSError, PackageValidationError, RuntimeError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
