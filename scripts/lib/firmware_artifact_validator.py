from __future__ import annotations

import json
import re
import sys
from pathlib import Path
from typing import Any


class ValidationError(ValueError):
    pass


WORKFLOWS = {
    "ddr-stream",
    "auto-reboot",
    "dut-safe-poweroff",
    "result-visualization",
    "board-farm-resource",
    "stdin-matrix",
    "procedure",
    "requirement-clarification",
}
WORKFLOW_HINTS = WORKFLOWS - {"requirement-clarification"} | {"unknown"}
TRANSPORTS = {"raspberry_pi", "bmc"}
TRANSPORT_SOURCES = {"board-farm-allocation", "allocation-derived-runtime-config"}
PLANNING_STATUS = {"needs-input", "planned", "blocked"}
RUNTIME_STATUS = {"not-started", "running", "blocked", "complete"}
BOARD_STATUS = {
    "running",
    "shutting_down",
    "release_requested",
    "resource_released",
    "finalize_skipped",
    "shutdown_failed",
    "release_hook_failed",
    "resource_release_failed",
}
RELEASE_STATUS = {"pending", "blocked", "released", "release_failed", "release_mcp_failed"}
SAFE_SHUTDOWN_STATUS = {"success", "failed", "forced_poweroff_success"}
CLEANUP_STATUS = {"success", "failed"}
FORCED_POWEROFF_RELEASE_TRANSPORTS = {"bmc"}
BMC_SCHEMA_OWNED_METADATA = {
    "allowed_selected_transports",
    "allowed_bmc_types",
    "allowed_success_markers",
    "allowed_failure_markers",
    "result_fields_by_subcommand",
    "facts_fields_by_subcommand",
}
BMC_SCENARIO_SCHEMA_PATH = (
    Path(__file__).resolve().parents[2] / "schemas/firmware-test/bmc-wrapper-scenario.schema.json"
)
BMC_RESULT_SCHEMA_PATH = (
    Path(__file__).resolve().parents[2] / "schemas/firmware-test/bmc-result.schema.json"
)
TEST_PROCEDURE_PACKAGE_SCHEMA_PATH = (
    Path(__file__).resolve().parents[2] / "schemas/firmware-test/test-procedure-package.schema.json"
)
BMC_SCENARIO_FORBIDDEN_FIELDS = {
    "host",
    "hostname",
    "ip",
    "username",
    "password",
    "token",
    "credential",
    "credential_ref",
    "private_key",
    "raw_log_path",
    "readiness_evidence",
}


def load_json(path: Path) -> dict[str, Any]:
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise ValidationError(f"{path}: invalid JSON: {exc}") from exc
    if not isinstance(payload, dict):
        raise ValidationError(f"{path}: artifact must be a JSON object")
    return payload


def _load_schema_metadata(path: Path) -> dict[str, Any]:
    return load_json(path)


def _fail(ctx: str, message: str) -> None:
    raise ValidationError(f"{ctx}: {message}")


def _require_mapping(value: Any, ctx: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        _fail(ctx, "must be an object")
    return value


def _require_list(value: Any, ctx: str, *, allow_empty: bool = False) -> list[Any]:
    if not isinstance(value, list):
        _fail(ctx, "must be an array")
    if not allow_empty and not value:
        _fail(ctx, "must be a non-empty array")
    return value


def _require_string(value: Any, ctx: str) -> str:
    if not isinstance(value, str) or not value.strip():
        _fail(ctx, "must be a non-empty string")
    return value


def _require_int(value: Any, ctx: str) -> int:
    if not isinstance(value, int) or isinstance(value, bool):
        _fail(ctx, "must be an integer")
    return value


def _require_bool(value: Any, ctx: str) -> bool:
    if not isinstance(value, bool):
        _fail(ctx, "must be a boolean")
    return value


def _require_optional_string(value: Any, ctx: str) -> str | None:
    if value is None:
        return None
    if not isinstance(value, str):
        _fail(ctx, "must be a string")
    return value


def _normalized_key(value: str) -> str:
    return value.replace("-", "_").lower()


def _reject_sensitive_keys(value: Any, ctx: str, denylist: set[str]) -> None:
    if isinstance(value, dict):
        for key, item in value.items():
            key_ctx = f"{ctx}.{key}"
            if _normalized_key(str(key)) in denylist:
                _fail(key_ctx, "must not use sensitive field names")
            _reject_sensitive_keys(item, key_ctx, denylist)
    elif isinstance(value, list):
        for index, item in enumerate(value):
            _reject_sensitive_keys(item, f"{ctx}[{index}]", denylist)


def _reject_forbidden_keys(value: Any, ctx: str, denylist: set[str], message: str) -> None:
    if isinstance(value, dict):
        for key, item in value.items():
            key_ctx = f"{ctx}.{key}"
            if _normalized_key(str(key)) in denylist:
                _fail(key_ctx, message)
            _reject_forbidden_keys(item, key_ctx, denylist, message)
    elif isinstance(value, list):
        for index, item in enumerate(value):
            _reject_forbidden_keys(item, f"{ctx}[{index}]", denylist, message)


def _require_raw_output_ref(value: Any, ctx: str, schema: dict[str, Any]) -> str:
    raw_output_ref = _require_string(value, ctx)
    prefix = schema["allowed_raw_output_ref_prefix"]
    if not raw_output_ref.startswith(prefix):
        _fail(ctx, f"must start with {prefix}")
    raw_output_id = raw_output_ref.removeprefix(prefix)
    if not re.fullmatch(schema["raw_output_ref_id_pattern"], raw_output_id):
        _fail(ctx, "must use a flat mock-log identifier")
    return raw_output_ref


def _require_version(payload: dict[str, Any], ctx: str, version: int) -> None:
    if payload.get("schema_version") != version:
        _fail(f"{ctx}.schema_version", f"must be {version}")


def _require_fields(payload: dict[str, Any], ctx: str, fields: list[str]) -> None:
    for field in fields:
        if field not in payload:
            _fail(f"{ctx}.{field}", "is required")


def _require_workflow(value: Any, ctx: str) -> str:
    workflow = _require_string(value, ctx)
    if workflow not in WORKFLOWS:
        _fail(ctx, f"must be one of: {', '.join(sorted(WORKFLOWS))}")
    return workflow


def _require_workflow_hint(value: Any, ctx: str) -> str:
    workflow = _require_string(value, ctx)
    if workflow not in WORKFLOW_HINTS:
        _fail(ctx, f"must be one of: {', '.join(sorted(WORKFLOW_HINTS))}")
    return workflow


def _require_transport(value: Any, ctx: str) -> str:
    transport = _require_string(value, ctx)
    if transport not in TRANSPORTS:
        _fail(ctx, f"must be one of: {', '.join(sorted(TRANSPORTS))}")
    return transport


def validate_workflow_route(payload: dict[str, Any], ctx: str = "workflow-route") -> None:
    _require_version(payload, ctx, 1)
    _require_fields(
        payload,
        ctx,
        [
            "workflow",
            "entry_skill",
            "required_agents",
            "required_skills",
            "artifacts",
            "planning_status",
            "runtime_status",
        ],
    )
    _require_workflow(payload["workflow"], f"{ctx}.workflow")
    if payload["entry_skill"] != "firmware-test-orchestrator":
        _fail(f"{ctx}.entry_skill", "must be firmware-test-orchestrator")
    _require_list(payload["required_agents"], f"{ctx}.required_agents", allow_empty=True)
    _require_list(payload["required_skills"], f"{ctx}.required_skills", allow_empty=True)
    _require_mapping(payload["artifacts"], f"{ctx}.artifacts")
    if payload["planning_status"] not in PLANNING_STATUS:
        _fail(f"{ctx}.planning_status", f"must be one of: {', '.join(sorted(PLANNING_STATUS))}")
    if payload["runtime_status"] not in RUNTIME_STATUS:
        _fail(f"{ctx}.runtime_status", f"must be one of: {', '.join(sorted(RUNTIME_STATUS))}")
    if payload.get("selected_transport_required") is not None:
        _require_bool(payload["selected_transport_required"], f"{ctx}.selected_transport_required")


def validate_normalized_requirement(
    payload: dict[str, Any], ctx: str = "normalized-requirement"
) -> None:
    _require_version(payload, ctx, 1)
    _require_fields(
        payload,
        ctx,
        ["workflow_hint", "normalized_requirement", "uncertainties", "user_confirmation_required"],
    )
    _require_workflow_hint(payload["workflow_hint"], f"{ctx}.workflow_hint")
    _require_mapping(payload["normalized_requirement"], f"{ctx}.normalized_requirement")
    _require_list(payload["uncertainties"], f"{ctx}.uncertainties", allow_empty=True)
    _require_bool(payload["user_confirmation_required"], f"{ctx}.user_confirmation_required")


def validate_selected_transport(payload: dict[str, Any], ctx: str = "selected-transport") -> None:
    _require_version(payload, ctx, 1)
    _require_fields(
        payload,
        ctx,
        ["logical_board", "task_id", "transport_type", "source", "allocation_id", "endpoints"],
    )
    _require_string(payload["logical_board"], f"{ctx}.logical_board")
    _require_string(payload["task_id"], f"{ctx}.task_id")
    transport = _require_transport(payload["transport_type"], f"{ctx}.transport_type")
    source = _require_string(payload["source"], f"{ctx}.source")
    if source not in TRANSPORT_SOURCES:
        _fail(
            f"{ctx}.source",
            "must be Board Farm derived; allowed sources are: "
            f"{', '.join(sorted(TRANSPORT_SOURCES))}",
        )
    _require_string(payload["allocation_id"], f"{ctx}.allocation_id")
    endpoints = _require_mapping(payload["endpoints"], f"{ctx}.endpoints")
    endpoint_transports = {key for key in endpoints if key in TRANSPORTS and endpoints.get(key)}
    if transport not in endpoint_transports:
        _fail(f"{ctx}.endpoints", f"must contain endpoint for selected transport {transport}")
    if len(endpoint_transports) > 1:
        _fail(f"{ctx}.endpoints", "must not contain both raspberry_pi and bmc endpoints")
    if transport == "bmc":
        bmc = _require_mapping(endpoints.get("bmc"), f"{ctx}.endpoints.bmc")
        dut = _require_mapping(endpoints.get("dut"), f"{ctx}.endpoints.dut")
        for field in ("bmc_host_ref", "credential_ref"):
            _require_string(bmc.get(field), f"{ctx}.endpoints.bmc.{field}")
        _require_int(
            bmc.get("serial_over_ssh_port"),
            f"{ctx}.endpoints.bmc.serial_over_ssh_port",
        )
        for field in ("host_ref", "credential_ref"):
            _require_string(dut.get(field), f"{ctx}.endpoints.dut.{field}")
        _require_int(dut.get("ssh_port"), f"{ctx}.endpoints.dut.ssh_port")
        if bmc["credential_ref"] == dut["credential_ref"]:
            _fail(
                f"{ctx}.endpoints.dut.credential_ref",
                "must be independent from the BMC credential_ref",
            )


def validate_task_list(payload: dict[str, Any], ctx: str = "task-list") -> None:
    _require_fields(
        payload,
        ctx,
        ["schema_version", "workflow", "execution_mode", "logical_boards", "tasks", "allocation_policy"],
    )
    if payload["schema_version"] != 2:
        _fail(f"{ctx}.schema_version", "must be 2")
    workflow = _require_workflow(payload["workflow"], f"{ctx}.workflow")
    if workflow not in {"ddr-stream", "auto-reboot"}:
        _fail(f"{ctx}.workflow", "must be ddr-stream or auto-reboot")
    _require_string(payload["execution_mode"], f"{ctx}.execution_mode")
    logical_boards = _require_list(payload["logical_boards"], f"{ctx}.logical_boards")
    board_ids: set[str] = set()
    for index, board in enumerate(logical_boards):
        board_obj = _require_mapping(board, f"{ctx}.logical_boards[{index}]")
        logical_id = _require_string(board_obj.get("logical_id"), f"{ctx}.logical_boards[{index}].logical_id")
        if logical_id in board_ids:
            _fail(f"{ctx}.logical_boards[{index}].logical_id", "must be unique")
        board_ids.add(logical_id)
        if "board_farm_tags" in board_obj:
            _require_list(board_obj["board_farm_tags"], f"{ctx}.logical_boards[{index}].board_farm_tags")
        transport_type = board_obj.get("transport_type")
        if transport_type is not None:
            _require_transport(transport_type, f"{ctx}.logical_boards[{index}].transport_type")
        if board_obj.get("exclusive") is not None:
            _require_bool(board_obj["exclusive"], f"{ctx}.logical_boards[{index}].exclusive")
    tasks = _require_list(payload["tasks"], f"{ctx}.tasks")
    for index, task in enumerate(tasks):
        task_obj = _require_mapping(task, f"{ctx}.tasks[{index}]")
        _require_string(task_obj.get("task_id"), f"{ctx}.tasks[{index}].task_id")
        _require_string(task_obj.get("task_card_path"), f"{ctx}.tasks[{index}].task_card_path")
        logical_board = _require_string(task_obj.get("logical_board"), f"{ctx}.tasks[{index}].logical_board")
        if logical_board not in board_ids:
            _fail(f"{ctx}.tasks[{index}].logical_board", "must reference a known logical board")
    _require_mapping(payload["allocation_policy"], f"{ctx}.allocation_policy")


def validate_task_card(payload: dict[str, Any], ctx: str = "task-card") -> None:
    _require_fields(payload, ctx, ["schema_version", "workflow", "task_id", "logical_board", "firmware"])
    if payload["schema_version"] != 2:
        _fail(f"{ctx}.schema_version", "must be 2")
    workflow = _require_workflow(payload["workflow"], f"{ctx}.workflow")
    if workflow not in {"ddr-stream", "auto-reboot"}:
        _fail(f"{ctx}.workflow", "must be ddr-stream or auto-reboot")
    _require_string(payload["task_id"], f"{ctx}.task_id")
    _require_string(payload["logical_board"], f"{ctx}.logical_board")
    _require_mapping(payload["firmware"], f"{ctx}.firmware")
    if payload.get("machine_credentials"):
        _fail(f"{ctx}.machine_credentials", "must not be present in Phase 4 task cards")


def validate_test_procedure_package(
    payload: dict[str, Any], ctx: str = "test-procedure-package"
) -> None:
    schema = _load_schema_metadata(TEST_PROCEDURE_PACKAGE_SCHEMA_PATH)
    if payload.get("schema_version") == 2:
        try:
            from firmware_test_runtime.model import (
                PackageValidationError,
                validate_package as validate_runtime_package,
            )

            validate_runtime_package(payload, ctx)
        except PackageValidationError as exc:
            raise ValidationError(str(exc)) from exc
        return
    _require_version(payload, ctx, 1)
    _reject_forbidden_keys(
        payload,
        ctx,
        {_normalized_key(field) for field in schema["forbidden_lifecycle_fields"]},
        "must not own hardware lifecycle",
    )
    _require_fields(payload, ctx, schema["required"])
    _require_string(payload["workflow"], f"{ctx}.workflow")
    _require_string(payload["test_name"], f"{ctx}.test_name")
    _require_mapping(payload["test_inputs"], f"{ctx}.test_inputs")
    commands = _require_list(payload["command_sequence"], f"{ctx}.command_sequence")
    for index, command in enumerate(commands):
        command_obj = _require_mapping(command, f"{ctx}.command_sequence[{index}]")
        _require_string(command_obj.get("step_id"), f"{ctx}.command_sequence[{index}].step_id")
        _require_string(command_obj.get("command_ref"), f"{ctx}.command_sequence[{index}].command_ref")
        if "args" in command_obj:
            args = _require_list(
                command_obj["args"],
                f"{ctx}.command_sequence[{index}].args",
                allow_empty=True,
            )
            for arg_index, arg in enumerate(args):
                _require_string(arg, f"{ctx}.command_sequence[{index}].args[{arg_index}]")
    _require_string(payload["result_artifact"], f"{ctx}.result_artifact")
    criteria = _require_list(payload["pass_fail_criteria"], f"{ctx}.pass_fail_criteria")
    for index, criterion in enumerate(criteria):
        criterion_obj = _require_mapping(criterion, f"{ctx}.pass_fail_criteria[{index}]")
        _require_string(criterion_obj.get("metric"), f"{ctx}.pass_fail_criteria[{index}].metric")
        _require_string(criterion_obj.get("operator"), f"{ctx}.pass_fail_criteria[{index}].operator")
        if "expected" not in criterion_obj:
            _fail(f"{ctx}.pass_fail_criteria[{index}].expected", "is required")
    lifecycle_contract = _require_string(payload["lifecycle_contract"], f"{ctx}.lifecycle_contract")
    allowed = set(schema["allowed_lifecycle_contract"])
    if lifecycle_contract not in allowed:
        _fail(f"{ctx}.lifecycle_contract", f"must be one of: {', '.join(sorted(allowed))}")
    _require_string(payload["selected_transport_ref"], f"{ctx}.selected_transport_ref")
    readiness = _require_list(payload["readiness_artifacts"], f"{ctx}.readiness_artifacts")
    for index, item in enumerate(readiness):
        _require_string(item, f"{ctx}.readiness_artifacts[{index}]")


def validate_status(payload: dict[str, Any], ctx: str = "status") -> None:
    _require_version(payload, ctx, 1)
    _require_fields(
        payload,
        ctx,
        [
            "workflow",
            "logical_board",
            "board_status",
            "current_task",
            "completed_tasks",
            "total_tasks",
            "last_event",
        ],
    )
    _require_workflow(payload["workflow"], f"{ctx}.workflow")
    _require_string(payload["logical_board"], f"{ctx}.logical_board")
    if payload["board_status"] not in BOARD_STATUS:
        _fail(f"{ctx}.board_status", f"must be one of: {', '.join(sorted(BOARD_STATUS))}")
    _require_string(payload["current_task"], f"{ctx}.current_task")
    completed = _require_int(payload["completed_tasks"], f"{ctx}.completed_tasks")
    total = _require_int(payload["total_tasks"], f"{ctx}.total_tasks")
    if completed < 0 or total < 1 or completed > total:
        _fail(f"{ctx}.completed_tasks", "must be between 0 and total_tasks")
    event = _require_mapping(payload["last_event"], f"{ctx}.last_event")
    _require_string(event.get("time"), f"{ctx}.last_event.time")
    _require_string(event.get("message_zh"), f"{ctx}.last_event.message_zh")


def validate_release_request(payload: dict[str, Any], ctx: str = "release-request") -> None:
    _require_version(payload, ctx, 1)
    _require_fields(
        payload,
        ctx,
        [
            "workflow",
            "logical_board",
            "task_id",
            "requester_id",
            "selected_transport",
            "safe_shutdown",
            "cleanup",
            "release_status",
        ],
    )
    _require_workflow(payload["workflow"], f"{ctx}.workflow")
    _require_string(payload["logical_board"], f"{ctx}.logical_board")
    _require_string(payload["task_id"], f"{ctx}.task_id")
    _require_string(payload["requester_id"], f"{ctx}.requester_id")
    transport = _require_transport(payload["selected_transport"], f"{ctx}.selected_transport")
    safe_shutdown = _require_mapping(payload["safe_shutdown"], f"{ctx}.safe_shutdown")
    cleanup = _require_mapping(payload["cleanup"], f"{ctx}.cleanup")
    safe_status = _require_string(safe_shutdown.get("status"), f"{ctx}.safe_shutdown.status")
    if safe_status not in SAFE_SHUTDOWN_STATUS:
        _fail(f"{ctx}.safe_shutdown.status", f"must be one of: {', '.join(sorted(SAFE_SHUTDOWN_STATUS))}")
    cleanup_status = _require_string(cleanup.get("status"), f"{ctx}.cleanup.status")
    if cleanup_status not in CLEANUP_STATUS:
        _fail(f"{ctx}.cleanup.status", f"must be one of: {', '.join(sorted(CLEANUP_STATUS))}")
    release_status = _require_string(payload["release_status"], f"{ctx}.release_status")
    if release_status not in RELEASE_STATUS:
        _fail(f"{ctx}.release_status", f"must be one of: {', '.join(sorted(RELEASE_STATUS))}")
    if "reason" in safe_shutdown:
        _require_string(safe_shutdown["reason"], f"{ctx}.safe_shutdown.reason")
    if "reason" in cleanup:
        _require_string(cleanup["reason"], f"{ctx}.cleanup.reason")
    if safe_status == "failed" and "reason" not in safe_shutdown:
        _fail(f"{ctx}.safe_shutdown.reason", "is required")
    if cleanup_status == "failed" and "reason" not in cleanup:
        _fail(f"{ctx}.cleanup.reason", "is required")
    accepted_by_policy = None
    if "accepted_by_policy" in safe_shutdown:
        accepted_by_policy = _require_bool(
            safe_shutdown["accepted_by_policy"], f"{ctx}.safe_shutdown.accepted_by_policy"
        )
    policy_ref = None
    if "policy_ref" in safe_shutdown:
        policy_ref = _require_string(safe_shutdown["policy_ref"], f"{ctx}.safe_shutdown.policy_ref")
    if accepted_by_policy is True and policy_ref is None:
        _fail(f"{ctx}.safe_shutdown.policy_ref", "is required")
    if release_status != "released":
        return
    if safe_status == "success":
        if cleanup_status != "success":
            _fail(f"{ctx}.cleanup.status", "cannot be released; cleanup.status must be success")
        return
    if safe_status == "failed":
        _fail(f"{ctx}.safe_shutdown.status", "cannot be released when safe_shutdown.status is failed")
    if safe_status == "forced_poweroff_success":
        if transport not in FORCED_POWEROFF_RELEASE_TRANSPORTS:
            _fail(
                f"{ctx}.selected_transport",
                "does not support forced_poweroff_success release",
            )
        if "accepted_by_policy" not in safe_shutdown:
            _fail(f"{ctx}.safe_shutdown.accepted_by_policy", "is required")
        if accepted_by_policy is not True:
            _fail(f"{ctx}.safe_shutdown.accepted_by_policy", "must be true")
        if "policy_ref" not in safe_shutdown:
            _fail(f"{ctx}.safe_shutdown.policy_ref", "is required")
        if cleanup_status != "success":
            _fail(f"{ctx}.cleanup.status", "cannot be released; cleanup.status must be success")
        return


def validate_bmc_wrapper_scenario(
    payload: dict[str, Any], ctx: str = "bmc-wrapper-scenario"
) -> None:
    schema = _load_schema_metadata(BMC_SCENARIO_SCHEMA_PATH)
    result_schema = _load_schema_metadata(BMC_RESULT_SCHEMA_PATH)
    _require_fields(
        payload,
        ctx,
        schema["required"],
    )
    if payload["schema_version"] != "1":
        _fail(f"{ctx}.schema_version", "must be 1")
    forbidden = sorted((BMC_SCENARIO_FORBIDDEN_FIELDS | BMC_SCHEMA_OWNED_METADATA) & payload.keys())
    if forbidden:
        _fail(f"{ctx}.{forbidden[0]}", "must not be present in mock wrapper scenarios")
    mock_result = payload.get("mock_result")
    if isinstance(mock_result, dict):
        nested_forbidden = sorted(BMC_SCHEMA_OWNED_METADATA & mock_result.keys())
        if nested_forbidden:
            _fail(f"{ctx}.mock_result.{nested_forbidden[0]}", "must not override schema metadata")
        result = mock_result.get("result")
        if isinstance(result, dict):
            result_forbidden = sorted(BMC_SCHEMA_OWNED_METADATA & result.keys())
            if result_forbidden:
                _fail(
                    f"{ctx}.mock_result.result.{result_forbidden[0]}",
                    "must not override schema metadata",
                )
    _require_string(payload["scenario_id"], f"{ctx}.scenario_id")
    subcommand = _require_string(payload["subcommand"], f"{ctx}.subcommand")
    allowed_subcommands = set(schema["allowed_subcommands"])
    if subcommand not in allowed_subcommands:
        _fail(f"{ctx}.subcommand", f"must be one of: {', '.join(sorted(allowed_subcommands))}")
    selected_transport = _require_string(payload["selected_transport"], f"{ctx}.selected_transport")
    allowed_transports = set(schema["allowed_selected_transports"])
    if selected_transport not in allowed_transports:
        _fail(f"{ctx}.selected_transport", f"must be one of: {', '.join(sorted(allowed_transports))}")
    _require_string(payload["bmc_type"], f"{ctx}.bmc_type")
    for field, allowed in (
        ("success_markers", set(schema["allowed_success_markers"])),
        ("failure_markers", set(schema["allowed_failure_markers"])),
    ):
        if field not in payload:
            continue
        markers = _require_list(payload[field], f"{ctx}.{field}", allow_empty=True)
        seen: set[str] = set()
        for index, marker in enumerate(markers):
            token = _require_string(marker, f"{ctx}.{field}[{index}]")
            if token not in allowed:
                _fail(f"{ctx}.{field}", f"contains unsupported token {token}")
            if token in seen:
                _fail(f"{ctx}.{field}", f"contains duplicate token {token}")
            seen.add(token)
    if selected_transport == "bmc":
        mock_result = _require_mapping(payload.get("mock_result"), f"{ctx}.mock_result")
        facts = mock_result.get("facts", {})
        if not isinstance(facts, dict):
            _fail(f"{ctx}.mock_result.facts", "must be an object")
        allowed_facts = set(schema["facts_fields_by_subcommand"][subcommand])
        extra_facts = sorted(set(facts) - allowed_facts)
        if extra_facts:
            _fail(f"{ctx}.mock_result.facts.{extra_facts[0]}", "must not be present")
        result = mock_result.get("result", {})
        if not isinstance(result, dict):
            _fail(f"{ctx}.mock_result.result", "must be an object")
        allowed_result = set(schema["result_fields_by_subcommand"][subcommand])
        extra_result = sorted(set(result) - allowed_result)
        if extra_result:
            _fail(f"{ctx}.mock_result.result.{extra_result[0]}", "must not be present")
        if "raw_output_ref" in mock_result:
            _require_raw_output_ref(
                mock_result["raw_output_ref"],
                f"{ctx}.mock_result.raw_output_ref",
                result_schema,
            )
        if subcommand == "forced-poweroff-finalize" and not payload.get("failure_markers"):
            if "accepted_by_policy" in result:
                _require_bool(
                    result["accepted_by_policy"],
                    f"{ctx}.mock_result.result.accepted_by_policy",
                )
            for field in ("policy_ref", "cleanup_status", "power_status"):
                _require_optional_string(
                    result.get(field),
                    f"{ctx}.mock_result.result.{field}",
                )
    elif "mock_result" in payload:
        _fail(f"{ctx}.mock_result", "must not be present for non-bmc transport")


def validate_bmc_result(payload: dict[str, Any], ctx: str = "bmc-result") -> None:
    schema = _load_schema_metadata(BMC_RESULT_SCHEMA_PATH)
    scenario_schema = _load_schema_metadata(BMC_SCENARIO_SCHEMA_PATH)
    sensitive_keys = {_normalized_key(field) for field in schema["sensitive_field_name_denylist"]}
    _reject_sensitive_keys(payload, ctx, sensitive_keys)
    required = schema["required"]
    _require_fields(
        payload,
        ctx,
        required,
    )
    extra = sorted(set(payload) - set(required))
    if extra:
        _fail(f"{ctx}.{extra[0]}", "must not be present")
    if payload["schema_version"] != "1":
        _fail(f"{ctx}.schema_version", "must be 1")
    subcommand = payload["subcommand"]
    if subcommand is not None:
        _require_string(subcommand, f"{ctx}.subcommand")
    status = _require_string(payload["status"], f"{ctx}.status")
    allowed_status = set(schema["allowed_status"])
    if status not in allowed_status:
        _fail(f"{ctx}.status", f"must be one of: {', '.join(sorted(allowed_status))}")
    classifier_code = _require_string(payload["classifier_code"], f"{ctx}.classifier_code")
    allowed_classifiers = set(schema["allowed_classifier_code"])
    if classifier_code not in allowed_classifiers:
        _fail(f"{ctx}.classifier_code", f"must be one of: {', '.join(sorted(allowed_classifiers))}")
    selected_transport = payload["selected_transport"]
    allowed_transports = set(scenario_schema["allowed_selected_transports"])
    if selected_transport is not None and selected_transport not in allowed_transports:
        _fail(f"{ctx}.selected_transport", "must be bmc, mock, or null")
    bmc_type = payload["bmc_type"]
    if bmc_type is not None:
        _require_string(bmc_type, f"{ctx}.bmc_type")
    if status == "success":
        if selected_transport != "bmc":
            _fail(f"{ctx}.selected_transport", "must be bmc for success")
        if bmc_type is None:
            _fail(f"{ctx}.bmc_type", "must be non-null for success")
    elif status == "failed" and selected_transport != "bmc":
        _fail(f"{ctx}.selected_transport", "must be bmc for failed")
    if selected_transport == "mock" and classifier_code != "wrong_selected_transport":
        _fail(f"{ctx}.selected_transport", "must only be mock for wrong_selected_transport")
    result = _require_mapping(payload["result"], f"{ctx}.result")
    if status in {"blocked", "failed"}:
        if result:
            _fail(f"{ctx}.result", f"must be empty for {status}")
    elif subcommand in schema["result_fields_by_subcommand"]:
        allowed_result = set(schema["result_fields_by_subcommand"][subcommand])
        if set(result) != allowed_result:
            _fail(f"{ctx}.result", f"must contain only allowed fields for {subcommand}")
        if "power_status" in result:
            power_status = _require_string(result["power_status"], f"{ctx}.result.power_status")
            if power_status not in {"on", "off", "unknown"}:
                _fail(f"{ctx}.result.power_status", "must be on, off, or unknown")
        if "safe_shutdown_status" in result:
            safe_shutdown_status = _require_string(
                result["safe_shutdown_status"], f"{ctx}.result.safe_shutdown_status"
            )
            if safe_shutdown_status != "forced_poweroff_success":
                _fail(f"{ctx}.result.safe_shutdown_status", "must be forced_poweroff_success")
    else:
        _fail(f"{ctx}.subcommand", "must be non-null for success")
    _require_raw_output_ref(payload["raw_output_ref"], f"{ctx}.raw_output_ref", schema)
    redaction_status = _require_string(payload["redaction_status"], f"{ctx}.redaction_status")
    allowed_redaction = set(schema["allowed_redaction_status"])
    if redaction_status not in allowed_redaction:
        _fail(
            f"{ctx}.redaction_status",
            f"must be one of: {', '.join(sorted(allowed_redaction))}",
        )
    expected_redaction = "clean" if status == "success" else "failed"
    if redaction_status != expected_redaction:
        _fail(f"{ctx}.redaction_status", f"must be {expected_redaction} for {status}")


VALIDATORS = {
    "workflow-route": validate_workflow_route,
    "normalized-requirement": validate_normalized_requirement,
    "selected-transport": validate_selected_transport,
    "task-list": validate_task_list,
    "task-card": validate_task_card,
    "test-procedure-package": validate_test_procedure_package,
    "status": validate_status,
    "release-request": validate_release_request,
    "bmc-wrapper-scenario": validate_bmc_wrapper_scenario,
    "bmc-result": validate_bmc_result,
}


def validate_artifact(kind: str, payload: dict[str, Any], ctx: str | None = None) -> None:
    try:
        validator = VALIDATORS[kind]
    except KeyError as exc:
        raise ValidationError(f"unknown artifact kind: {kind}") from exc
    validator(payload, ctx or kind)


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    if len(args) != 2:
        print(
            "usage: firmware_artifact_validator.py <artifact-kind> <path.json>",
            file=sys.stderr,
        )
        return 2
    kind, artifact_path = args
    try:
        validate_artifact(kind, load_json(Path(artifact_path)))
    except (OSError, ValidationError) as exc:
        print(f"validation failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
