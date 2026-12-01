#!/usr/bin/env python3
from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import Any

from firmware_artifact_validator import ValidationError, validate_artifact


ROOT = Path(__file__).resolve().parents[2]
SCENARIO_ROOT = ROOT / "fixtures/firmware-test/bmc-wrapper-scenarios"
SCENARIO_SCHEMA = ROOT / "schemas/firmware-test/bmc-wrapper-scenario.schema.json"
FAILURE_MARKER_PRIORITY = [
    ("sensitive_output_seen", "sensitive_output_detected"),
    ("readiness_timeout_seen", "readiness_timeout"),
    ("flash_error_seen", "flash_error"),
    ("power_error_seen", "power_error"),
    ("upload_error_seen", "upload_error"),
    ("console_error_seen", "console_error"),
    ("cleanup_error_seen", "cleanup_error"),
]
FATAL_CODES = {"internal_error", "result_construction_failed"}
STATUS_EXIT_CODES = {"success": 0, "failed": 10, "blocked": 20}


def schema_metadata() -> dict[str, Any]:
    return json.loads(SCENARIO_SCHEMA.read_text(encoding="utf-8"))


def supported_subcommands() -> set[str]:
    return set(schema_metadata()["allowed_subcommands"])


def supported_bmc_types() -> set[str]:
    return set(schema_metadata()["allowed_bmc_types"])


def emit(payload: dict[str, Any]) -> int:
    sys.stdout.write("BMC_RESULT_JSON=" + json.dumps(payload, sort_keys=True, separators=(",", ":")) + "\n")
    return STATUS_EXIT_CODES[payload["status"]]


def emit_fatal(code: str) -> int:
    if code not in FATAL_CODES:
        raise ValueError(f"unknown fatal code: {code}")
    sys.stderr.write(f"BMC_FATAL={code}\n")
    return 70


def blocked(
    classifier_code: str,
    subcommand: str | None = None,
    *,
    selected_transport: str | None = None,
    bmc_type: str | None = None,
) -> dict[str, Any]:
    return {
        "schema_version": "1",
        "subcommand": subcommand,
        "status": "blocked",
        "classifier_code": classifier_code,
        "selected_transport": selected_transport,
        "bmc_type": bmc_type,
        "result": {},
        "raw_output_ref": f"mock-log:{classifier_code}",
        "redaction_status": "failed",
    }


def failed(
    classifier_code: str,
    subcommand: str,
    *,
    selected_transport: str = "bmc",
    bmc_type: str | None = None,
) -> dict[str, Any]:
    return {
        "schema_version": "1",
        "subcommand": subcommand,
        "status": "failed",
        "classifier_code": classifier_code,
        "selected_transport": selected_transport,
        "bmc_type": bmc_type,
        "result": {},
        "raw_output_ref": f"mock-log:{classifier_code}",
        "redaction_status": "failed",
    }


def success(payload: dict[str, Any]) -> dict[str, Any]:
    if payload["subcommand"] == "forced-poweroff-finalize":
        output = {
            "schema_version": "1",
            "subcommand": "forced-poweroff-finalize",
            "status": "success",
            "classifier_code": "forced_poweroff_finalized",
            "selected_transport": payload["selected_transport"],
            "bmc_type": payload["bmc_type"],
            "result": {"safe_shutdown_status": "forced_poweroff_success"},
            "raw_output_ref": "mock-log:forced_poweroff_finalized",
            "redaction_status": "clean",
        }
        validate_artifact("bmc-result", output)
        return output

    mock_result = payload["mock_result"]
    subcommand = payload["subcommand"]
    if mock_result.get("status") != "success":
        return blocked(
            "scenario_schema_invalid",
            subcommand,
            selected_transport=payload["selected_transport"],
            bmc_type=payload["bmc_type"],
        )
    result: dict[str, Any] = {}
    if subcommand == "power-status":
        result["power_status"] = mock_result.get("facts", {}).get("power_status")
    result = {
        "schema_version": "1",
        "subcommand": subcommand,
        "status": "success",
        "classifier_code": mock_result["classifier"],
        "selected_transport": payload["selected_transport"],
        "bmc_type": payload["bmc_type"],
        "result": result,
        "raw_output_ref": mock_result["raw_output_ref"],
        "redaction_status": "clean",
    }
    validate_artifact("bmc-result", result)
    return result


def parse_invocation(argv: list[str]) -> tuple[str, str] | dict[str, Any]:
    if len(argv) != 3 or argv[1] != "--scenario":
        subcommand = argv[0] if argv and not argv[0].startswith("-") else None
        return blocked("unsupported_invocation", subcommand)

    subcommand = argv[0]
    if subcommand not in supported_subcommands():
        return blocked("unknown_subcommand", subcommand)

    return subcommand, argv[2]


def resolve_scenario_path(subcommand: str, raw_path: str) -> Path | dict[str, Any]:
    scenario_path = Path(raw_path)
    if (
        scenario_path.is_absolute()
        or ".." in scenario_path.parts
        or scenario_path.parts[:3] == ("fixtures", "firmware-test", "bmc-wrapper-scenarios")
    ):
        return blocked("scenario_path_invalid", subcommand)

    candidate = SCENARIO_ROOT / scenario_path
    try:
        resolved_root = SCENARIO_ROOT.resolve(strict=True)
        resolved_candidate = candidate.resolve(strict=False)
    except OSError:
        return blocked("scenario_path_invalid", subcommand)

    if not resolved_candidate.is_relative_to(resolved_root):
        return blocked("scenario_path_invalid", subcommand)

    if candidate.is_symlink():
        return blocked("scenario_path_invalid", subcommand)

    if not candidate.is_file():
        return blocked("scenario_path_invalid", subcommand)

    return candidate


def load_scenario(path: Path, subcommand: str) -> tuple[dict[str, Any] | None, dict[str, Any] | None]:
    try:
        text = path.read_text(encoding="utf-8")
    except OSError:
        return None, blocked("scenario_path_invalid", subcommand)
    except UnicodeDecodeError:
        return None, blocked("scenario_json_invalid", subcommand)

    try:
        payload = json.loads(text)
    except json.JSONDecodeError:
        return None, blocked("scenario_json_invalid", subcommand)

    if not isinstance(payload, dict):
        return None, blocked("scenario_schema_invalid", subcommand)

    return payload, None


def classify_schema(payload: dict[str, Any], subcommand: str) -> dict[str, Any] | None:
    if payload.get("schema_version") != "1":
        return blocked("scenario_version_unsupported", subcommand)

    allowed_fields = {
        "schema_version",
        "scenario_id",
        "subcommand",
        "selected_transport",
        "bmc_type",
        "mock_result",
        "success_markers",
        "failure_markers",
    }
    extra_fields = sorted(set(payload) - allowed_fields)
    if extra_fields:
        return blocked("scenario_schema_invalid", subcommand)

    try:
        validate_artifact("bmc-wrapper-scenario", payload)
    except ValidationError as exc:
        return blocked("scenario_schema_invalid", subcommand)

    if payload["selected_transport"] != "bmc":
        return None
    if payload["subcommand"] == "forced-poweroff-finalize":
        return None

    mock_result = payload["mock_result"]
    for field in ("status", "classifier", "raw_output_ref"):
        if field not in mock_result:
            return blocked("scenario_schema_invalid", subcommand)
        if not isinstance(mock_result[field], str) or not mock_result[field].strip():
            return blocked("scenario_schema_invalid", subcommand)
    if mock_result["status"] not in {"success", "blocked"}:
        return blocked("scenario_schema_invalid", subcommand)
    facts = mock_result.get("facts", {})
    if not isinstance(facts, dict):
        return blocked("scenario_schema_invalid", subcommand)
    classifier_subcommands = {
        "preflight_ok": "preflight",
        "power_status_ok": "power-status",
        "cleanup_ok": "cleanup",
        "forced_poweroff_finalized": "forced-poweroff-finalize",
    }
    result_probe_subcommand = classifier_subcommands.get(mock_result["classifier"], payload["subcommand"])
    if result_probe_subcommand == "forced-poweroff-finalize":
        return None
    result_probe_result: dict[str, Any]
    if result_probe_subcommand == "power-status":
        result_probe_result = {"power_status": facts.get("power_status")}
    elif result_probe_subcommand == "forced-poweroff-finalize":
        result_probe_result = mock_result.get("result", {})
    else:
        result_probe_result = {}
    result_probe = {
        "schema_version": "1",
        "subcommand": result_probe_subcommand,
        "status": mock_result["status"],
        "classifier_code": mock_result["classifier"],
        "selected_transport": payload["selected_transport"],
        "bmc_type": payload["bmc_type"],
        "result": result_probe_result,
        "raw_output_ref": mock_result["raw_output_ref"],
        "redaction_status": "clean" if mock_result["status"] == "success" else "failed",
    }
    try:
        validate_artifact("bmc-result", result_probe)
    except ValidationError:
        return blocked("scenario_schema_invalid", subcommand)

    return None


def classify_7_1e(payload: dict[str, Any], subcommand: str) -> dict[str, Any] | None:
    if payload["selected_transport"] != "bmc":
        return blocked(
            "wrong_selected_transport",
            subcommand,
            selected_transport=payload["selected_transport"],
            bmc_type=payload["bmc_type"],
        )
    if payload["bmc_type"] not in supported_bmc_types():
        return failed("unknown_bmc_type", subcommand, bmc_type=payload["bmc_type"])
    markers = set(payload.get("failure_markers", []))
    for marker, classifier in FAILURE_MARKER_PRIORITY:
        if marker in markers:
            return failed(classifier, subcommand, bmc_type=payload["bmc_type"])
    if subcommand == "forced-poweroff-finalize":
        result = payload["mock_result"].get("result", {})
        if result.get("accepted_by_policy") is not True:
            return failed("forced_poweroff_not_accepted", subcommand, bmc_type=payload["bmc_type"])
        if not result.get("policy_ref"):
            return failed("forced_poweroff_policy_missing", subcommand, bmc_type=payload["bmc_type"])
        if result.get("cleanup_status") != "success":
            return failed("cleanup_failed", subcommand, bmc_type=payload["bmc_type"])
        if result.get("power_status") != "off":
            return failed("power_state_mismatch", subcommand, bmc_type=payload["bmc_type"])
    return None


def run(argv: list[str]) -> dict[str, Any]:
    invocation = parse_invocation(argv)
    if isinstance(invocation, dict):
        return invocation

    cli_subcommand, scenario_raw_path = invocation
    scenario_path = resolve_scenario_path(cli_subcommand, scenario_raw_path)
    if isinstance(scenario_path, dict):
        return scenario_path

    scenario, scenario_error = load_scenario(scenario_path, cli_subcommand)
    if scenario_error is not None:
        return scenario_error
    assert scenario is not None

    schema_error = classify_schema(scenario, cli_subcommand)
    if schema_error is not None:
        return schema_error

    scenario_subcommand = scenario["subcommand"]
    if scenario_subcommand not in supported_subcommands():
        return blocked("scenario_schema_invalid", cli_subcommand)

    if cli_subcommand != scenario_subcommand:
        return blocked(
            "scenario_subcommand_mismatch",
            cli_subcommand,
            selected_transport=scenario["selected_transport"],
            bmc_type=scenario["bmc_type"],
        )

    classifier = classify_7_1e(scenario, cli_subcommand)
    if classifier is not None:
        validate_artifact("bmc-result", classifier)
        return classifier

    return success(scenario)


def main(argv: list[str]) -> int:
    try:
        payload = run(argv)
    except Exception:
        return emit_fatal("internal_error")

    try:
        return emit(payload)
    except Exception:
        return emit_fatal("result_construction_failed")


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
