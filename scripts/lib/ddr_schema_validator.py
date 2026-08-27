#!/usr/bin/env python3
"""Schema-level validators for DDR multi-task workflow artifacts.

This module intentionally uses only Python stdlib so scripts can call it
without extra dependencies.
"""

from __future__ import annotations

import json
from datetime import datetime
from pathlib import Path
from typing import Any


class ValidationError(ValueError):
    """Raised when an artifact does not satisfy the expected schema."""


def _fail(ctx: str, message: str) -> None:
    raise ValidationError(f"{ctx}: {message}")


def _require_mapping(value: Any, ctx: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        _fail(ctx, "expected object")
    return value


def _require_nonempty_string(value: Any, ctx: str) -> str:
    if not isinstance(value, str) or not value.strip():
        _fail(ctx, "expected non-empty string")
    return value.strip()


def _optional_nonempty_string(value: Any, ctx: str) -> str | None:
    if value is None:
        return None
    return _require_nonempty_string(value, ctx)


def _require_bool(value: Any, ctx: str) -> bool:
    if not isinstance(value, bool):
        _fail(ctx, "expected boolean")
    return value


def _require_int(value: Any, ctx: str) -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        _fail(ctx, "expected integer")
    return value


def _optional_bool(value: Any, ctx: str) -> bool | None:
    if value is None:
        return None
    return _require_bool(value, ctx)


def _optional_int(value: Any, ctx: str) -> int | None:
    if value is None:
        return None
    return _require_int(value, ctx)


def _validate_pre_login_serial_interactions(value: Any, ctx: str) -> None:
    if not isinstance(value, list):
        _fail(ctx, "expected array")
    for index, raw_item in enumerate(value):
        item_ctx = f"{ctx}[{index}]"
        item = _require_mapping(raw_item, item_ctx)
        allowed_keys = {"wait_for", "send", "send_enter", "timeout_seconds"}
        unknown_keys = sorted(set(item) - allowed_keys)
        if unknown_keys:
            _fail(f"{item_ctx}.{unknown_keys[0]}", "unsupported key")
        _require_nonempty_string(item.get("wait_for"), f"{item_ctx}.wait_for")
        if "send" not in item:
            _fail(f"{item_ctx}.send", "expected string")
        if not isinstance(item["send"], str):
            _fail(f"{item_ctx}.send", "expected string")
        if "send_enter" in item and item["send_enter"] is not None:
            _require_bool(item["send_enter"], f"{item_ctx}.send_enter")
        if "timeout_seconds" in item and item["timeout_seconds"] is not None:
            timeout = _require_int(item["timeout_seconds"], f"{item_ctx}.timeout_seconds")
            if timeout <= 0:
                _fail(f"{item_ctx}.timeout_seconds", "must be positive")


def _parse_iso8601(value: str, ctx: str) -> None:
    probe = value.replace("Z", "+00:00")
    try:
        datetime.fromisoformat(probe)
    except ValueError as exc:
        _fail(ctx, f"invalid ISO8601 timestamp: {exc}")


def load_json_file(path: Path) -> dict[str, Any]:
    try:
        with path.open(encoding="utf-8") as handle:
            payload = json.load(handle)
    except FileNotFoundError:
        _fail(str(path), "file does not exist")
    except json.JSONDecodeError as exc:
        _fail(str(path), f"invalid json: {exc}")

    return _require_mapping(payload, str(path))


def parse_cpu_set(affinity: str, ctx: str) -> set[int]:
    value = _require_nonempty_string(affinity, ctx)
    cpus: set[int] = set()
    for raw_part in value.split(","):
        part = raw_part.strip()
        if not part:
            _fail(ctx, f"invalid empty affinity chunk in {value!r}")
        if "-" in part:
            start_raw, end_raw = part.split("-", 1)
            try:
                start = int(start_raw.strip())
                end = int(end_raw.strip())
            except ValueError:
                _fail(ctx, f"invalid affinity range: {part}")
            if start > end:
                _fail(ctx, f"invalid affinity range order: {part}")
            cpus.update(range(start, end + 1))
        else:
            try:
                cpus.add(int(part))
            except ValueError:
                _fail(ctx, f"invalid affinity value: {part}")
    return cpus


def compress_cpu_set(cpus: set[int]) -> str:
    values = sorted(cpus)
    if not values:
        return ""
    ranges: list[tuple[int, int]] = []
    start = prev = values[0]
    for cpu in values[1:]:
        if cpu == prev + 1:
            prev = cpu
            continue
        ranges.append((start, prev))
        start = prev = cpu
    ranges.append((start, prev))
    parts: list[str] = []
    for start, end in ranges:
        parts.append(str(start) if start == end else f"{start}-{end}")
    return ",".join(parts)


def validate_runtime_cpu_coverage(payload: dict[str, Any], available_cpus: set[int], ctx: str) -> None:
    if not isinstance(available_cpus, set) or not available_cpus:
        _fail(ctx, "available_cpus must be a non-empty set")
    nodes = payload.get("nodes")
    if not isinstance(nodes, list) or not nodes:
        _fail(f"{ctx}.nodes", "must be a non-empty array")
    for index, node in enumerate(nodes):
        node_ctx = f"{ctx}.nodes[{index}]"
        item = _require_mapping(node, node_ctx)
        affinity = _require_nonempty_string(item.get("affinity"), f"{node_ctx}.affinity")
        cpus = parse_cpu_set(affinity, f"{node_ctx}.affinity")
        extra = cpus - available_cpus
        if extra:
            _fail(
                f"{node_ctx}.affinity",
                f"uses CPUs outside the runtime CPU set: {compress_cpu_set(extra)}",
            )


def validate_task_list_payload(payload: dict[str, Any], ctx: str) -> None:
    schema_version = payload.get("schema_version", 1)
    if schema_version not in {1, 2}:
        _fail(f"{ctx}.schema_version", "must be 1 or 2")

    execution_mode = payload.get("execution_mode")
    if schema_version == 2:
        allowed_modes = {"multi_machine_parallel"}
    else:
        allowed_modes = {"single_machine_sequential"}
    if execution_mode not in allowed_modes:
        expected = ", ".join(sorted(allowed_modes))
        if schema_version == 2:
            _fail(f"{ctx}.execution_mode", f"schema_version 2 must use one of: {expected}")
        _fail(f"{ctx}.execution_mode", f"must be one of: {expected}")

    tasks = payload.get("tasks")
    if not isinstance(tasks, list) or not tasks:
        _fail(f"{ctx}.tasks", "must be a non-empty array")

    logical_board_labels: set[str] = set()
    referenced_logical_boards: set[str] = set()
    if schema_version == 2:
        logical_boards = payload.get("logical_boards")
        if not isinstance(logical_boards, list) or not logical_boards:
            _fail(f"{ctx}.logical_boards", "must be a non-empty array for schema_version 2")
        for index, board in enumerate(logical_boards):
            board_ctx = f"{ctx}.logical_boards[{index}]"
            board_obj = _require_mapping(board, board_ctx)
            raw_label = board_obj.get("logical_id", board_obj.get("label"))
            label = _require_nonempty_string(raw_label, f"{board_ctx}.logical_id")
            if label in logical_board_labels:
                _fail(f"{board_ctx}.logical_id", f"duplicate logical board id: {label}")
            logical_board_labels.add(label)
            tags = board_obj.get("board_farm_tags")
            if tags is not None:
                if not isinstance(tags, list) or not tags:
                    _fail(f"{board_ctx}.board_farm_tags", "must be a non-empty array")
                for tag_index, tag in enumerate(tags):
                    _require_nonempty_string(tag, f"{board_ctx}.board_farm_tags[{tag_index}]")

            requirements = board_obj.get("resource_requirements")
            if requirements is not None:
                requirements = _require_mapping(requirements, f"{board_ctx}.resource_requirements")
                _optional_nonempty_string(requirements.get("board"), f"{board_ctx}.resource_requirements.board")
                transport_type = requirements.get("transport_type", "raspberry_pi")
                if transport_type != "raspberry_pi":
                    _fail(f"{board_ctx}.resource_requirements.transport_type", "must be raspberry_pi")
                _optional_nonempty_string(
                    requirements.get("product_line"),
                    f"{board_ctx}.resource_requirements.product_line",
                )
                _optional_nonempty_string(
                    requirements.get("preferred_place"),
                    f"{board_ctx}.resource_requirements.preferred_place",
                )

            if tags is None and requirements is None:
                _fail(
                    f"{board_ctx}.board_farm_tags",
                    "must be provided unless legacy resource_requirements is used",
                )
            if tags is not None and requirements is not None:
                _fail(
                    f"{board_ctx}.resource_requirements",
                    "must not be combined with board_farm_tags",
                )
            _optional_bool(board_obj.get("exclusive"), f"{board_ctx}.exclusive")

        allocation_policy = payload.get("allocation_policy", {})
        if allocation_policy is not None:
            policy = _require_mapping(allocation_policy, f"{ctx}.allocation_policy")
            if "allow_substitute_place" in policy:
                _fail(
                    f"{ctx}.allocation_policy.allow_substitute_place",
                    "is no longer supported",
                )
            if "max_parallelism" in policy:
                _fail(
                    f"{ctx}.allocation_policy.max_parallelism",
                    "is derived from logical_boards and must not be provided",
                )
            wait_timeout = _optional_int(
                policy.get("wait_timeout_seconds"),
                f"{ctx}.allocation_policy.wait_timeout_seconds",
            )
            if wait_timeout is not None and wait_timeout < 0:
                _fail(f"{ctx}.allocation_policy.wait_timeout_seconds", "must be non-negative")
            _optional_bool(
                policy.get("require_allocation_confirmation"),
                f"{ctx}.allocation_policy.require_allocation_confirmation",
            )
            _optional_bool(policy.get("fail_fast"), f"{ctx}.allocation_policy.fail_fast")

    for index, task in enumerate(tasks):
        item_ctx = f"{ctx}.tasks[{index}]"
        task_obj = _require_mapping(task, item_ctx)
        _require_nonempty_string(task_obj.get("task_card_path"), f"{item_ctx}.task_card_path")
        if schema_version == 2:
            logical_board = _require_nonempty_string(task_obj.get("logical_board"), f"{item_ctx}.logical_board")
            if logical_board not in logical_board_labels:
                _fail(f"{item_ctx}.logical_board", f"unknown logical board label: {logical_board}")
            referenced_logical_boards.add(logical_board)

    if schema_version == 2:
        unused_boards = logical_board_labels - referenced_logical_boards
        if unused_boards:
            _fail(
                f"{ctx}.logical_boards",
                f"contains unused logical board ids: {', '.join(sorted(unused_boards))}",
            )


def validate_task_card_payload(payload: dict[str, Any], ctx: str) -> None:
    task_id = payload.get("task_id")
    if task_id is not None:
        if isinstance(task_id, int):
            if task_id < 0:
                _fail(f"{ctx}.task_id", "must be non-negative")
        elif isinstance(task_id, str):
            if not task_id.strip().isdigit():
                _fail(f"{ctx}.task_id", "must be a decimal string such as 01")
        else:
            _fail(f"{ctx}.task_id", "must be integer or decimal string")

    transport_type = payload.get("transport_type", "raspberry_pi")
    if transport_type != "raspberry_pi":
        _fail(f"{ctx}.transport_type", "must be raspberry_pi")

    logical_board = payload.get("logical_board")
    if logical_board is not None:
        _require_nonempty_string(logical_board, f"{ctx}.logical_board")

    resource_requirements = payload.get("resource_requirements")
    if resource_requirements is not None:
        requirements = _require_mapping(resource_requirements, f"{ctx}.resource_requirements")
        _optional_nonempty_string(requirements.get("board"), f"{ctx}.resource_requirements.board")
        req_transport_type = requirements.get("transport_type", "raspberry_pi")
        if req_transport_type != "raspberry_pi":
            _fail(f"{ctx}.resource_requirements.transport_type", "must be raspberry_pi")
        _optional_bool(requirements.get("exclusive"), f"{ctx}.resource_requirements.exclusive")
        _optional_nonempty_string(requirements.get("product_line"), f"{ctx}.resource_requirements.product_line")
        _optional_nonempty_string(requirements.get("preferred_place"), f"{ctx}.resource_requirements.preferred_place")

    board_farm_tags = payload.get("board_farm_tags")
    if board_farm_tags is not None:
        if not isinstance(board_farm_tags, list) or not board_farm_tags:
            _fail(f"{ctx}.board_farm_tags", "must be a non-empty array")
        for tag_index, tag in enumerate(board_farm_tags):
            _require_nonempty_string(tag, f"{ctx}.board_farm_tags[{tag_index}]")

    credentials = payload.get("machine_credentials")
    if credentials is None:
        credentials = {}
    credentials = _require_mapping(credentials, f"{ctx}.machine_credentials")
    credential_keys = (
        "raspberry_pi_ip",
        "raspberry_pi_username",
        "raspberry_pi_passwd",
        "server_ip",
        "server_username",
        "server_passwd",
    )

    for key in credential_keys:
        value = credentials.get(key)
        if value is not None and value != "":
            _require_nonempty_string(value, f"{ctx}.machine_credentials.{key}")

    firmware = _require_mapping(payload.get("firmware"), f"{ctx}.firmware")
    needs_flash = _require_bool(firmware.get("needs_flash"), f"{ctx}.firmware.needs_flash")
    image_path = firmware.get("image_path")
    if needs_flash:
        _require_nonempty_string(image_path, f"{ctx}.firmware.image_path")
    elif image_path is not None and not isinstance(image_path, str):
        _fail(f"{ctx}.firmware.image_path", "must be string or null")

    _require_nonempty_string(payload.get("node_topology_path"), f"{ctx}.node_topology_path")
    _require_nonempty_string(payload.get("rounds_spec_path"), f"{ctx}.rounds_spec_path")

    runtime_settings = payload.get("runtime_settings")
    if runtime_settings is not None:
        settings = _require_mapping(runtime_settings, f"{ctx}.runtime_settings")
        if "LOGIN_PROMPT" in settings and settings["LOGIN_PROMPT"] is not None:
            _require_nonempty_string(settings["LOGIN_PROMPT"], f"{ctx}.runtime_settings.LOGIN_PROMPT")
        if "LOGIN_SUCCESS_KEYWORD" in settings and settings["LOGIN_SUCCESS_KEYWORD"] is not None:
            _require_nonempty_string(
                settings["LOGIN_SUCCESS_KEYWORD"],
                f"{ctx}.runtime_settings.LOGIN_SUCCESS_KEYWORD",
            )
        if "SERIAL_MAX_WAIT" in settings and settings["SERIAL_MAX_WAIT"] is not None:
            wait_value = settings["SERIAL_MAX_WAIT"]
            if isinstance(wait_value, str):
                if not wait_value.strip():
                    _fail(f"{ctx}.runtime_settings.SERIAL_MAX_WAIT", "must be non-empty")
            elif isinstance(wait_value, bool) or not isinstance(wait_value, int):
                _fail(f"{ctx}.runtime_settings.SERIAL_MAX_WAIT", "must be integer or string")
        if "SERIAL_NO_RESPONSE_ROUNDS" in settings and settings["SERIAL_NO_RESPONSE_ROUNDS"] is not None:
            rounds_value = settings["SERIAL_NO_RESPONSE_ROUNDS"]
            if isinstance(rounds_value, str):
                if not rounds_value.strip():
                    _fail(f"{ctx}.runtime_settings.SERIAL_NO_RESPONSE_ROUNDS", "must be non-empty")
            elif isinstance(rounds_value, bool) or not isinstance(rounds_value, int):
                _fail(f"{ctx}.runtime_settings.SERIAL_NO_RESPONSE_ROUNDS", "must be integer or string")
        if "pre_login_serial_interactions" in settings and settings["pre_login_serial_interactions"] is not None:
            _validate_pre_login_serial_interactions(
                settings["pre_login_serial_interactions"],
                f"{ctx}.runtime_settings.pre_login_serial_interactions",
            )
        for key in (
            "SERIAL_PORT",
            "SERIAL_BAUD",
            "REMOTE_FIRMWARE_DIR",
            "FLASH_COMMAND",
            "POWER_OFF_SERIAL_COMMAND",
            "FORCE_POWER_OFF_COMMAND",
            "POWER_ON_COMMAND",
            "POWER_CYCLE_COMMAND",
            "TEST_BOARD_IP_REGEX",
            "TEST_BOARD_SSH_PORT",
            "PI_PORT",
            "RUN_TEST_COMMAND",
            "DDR_START_VIA_PYSERIAL",
            "DDR_SERIAL_MAX_WAIT",
        ):
            if key in settings and settings[key] is not None:
                _require_nonempty_string(settings[key], f"{ctx}.runtime_settings.{key}")
        if "SSH_STRICT_HOST_KEY_CHECKING" in settings and settings["SSH_STRICT_HOST_KEY_CHECKING"] is not None:
            _require_nonempty_string(
                settings["SSH_STRICT_HOST_KEY_CHECKING"],
                f"{ctx}.runtime_settings.SSH_STRICT_HOST_KEY_CHECKING",
            )
        if "SSH_KNOWN_HOSTS_FILE" in settings and settings["SSH_KNOWN_HOSTS_FILE"] is not None:
            _require_nonempty_string(
                settings["SSH_KNOWN_HOSTS_FILE"],
                f"{ctx}.runtime_settings.SSH_KNOWN_HOSTS_FILE",
            )


def validate_rounds_spec_payload(payload: dict[str, Any], ctx: str) -> None:
    if "binary_path" in payload and payload["binary_path"] is not None:
        _require_nonempty_string(payload["binary_path"], f"{ctx}.binary_path")
    if "results_dir_name" in payload and payload["results_dir_name"] is not None:
        _require_nonempty_string(payload["results_dir_name"], f"{ctx}.results_dir_name")

    affinity_list = payload.get("affinity_list")
    if affinity_list is not None:
        _require_nonempty_string(affinity_list, f"{ctx}.affinity_list")

    rounds = payload.get("rounds")
    if rounds is not None:
        if not isinstance(rounds, list) or not rounds:
            _fail(f"{ctx}.rounds", "must be a non-empty array when provided")
        for index, round_item in enumerate(rounds):
            round_ctx = f"{ctx}.rounds[{index}]"
            item = _require_mapping(round_item, round_ctx)
            _require_nonempty_string(item.get("name"), f"{round_ctx}.name")
            if "series" in item and item["series"] is not None:
                _require_nonempty_string(item["series"], f"{round_ctx}.series")
            if "affinity" in item and item["affinity"] is not None:
                _require_nonempty_string(item["affinity"], f"{round_ctx}.affinity")
            if "omp_num_threads" in item and item["omp_num_threads"] is not None:
                threads = _require_int(item["omp_num_threads"], f"{round_ctx}.omp_num_threads")
                if threads <= 0:
                    _fail(f"{round_ctx}.omp_num_threads", "must be > 0")
            if "command" in item and item["command"] is not None:
                _require_nonempty_string(item["command"], f"{round_ctx}.command")
            if "background" in item and item["background"] is not None:
                _require_bool(item["background"], f"{round_ctx}.background")

    if rounds is None and affinity_list is None:
        _fail(ctx, "must provide at least one of rounds or affinity_list")

    metrics = payload.get("metrics")
    if not isinstance(metrics, list) or not metrics:
        _fail(f"{ctx}.metrics", "must be a non-empty array")
    for index, metric in enumerate(metrics):
        metric_ctx = f"{ctx}.metrics[{index}]"
        item = _require_mapping(metric, metric_ctx)
        _require_nonempty_string(item.get("name"), f"{metric_ctx}.name")
        _require_nonempty_string(item.get("keyword"), f"{metric_ctx}.keyword")
        position = _require_nonempty_string(item.get("value_position"), f"{metric_ctx}.value_position")
        if position not in {"before", "after"}:
            _fail(f"{metric_ctx}.value_position", "must be before or after")
        _require_nonempty_string(item.get("unit"), f"{metric_ctx}.unit")
        extraction = _require_mapping(item.get("extraction"), f"{metric_ctx}.extraction")
        method = _require_nonempty_string(extraction.get("method"), f"{metric_ctx}.extraction.method")
        if method == "offset":
            _require_int(extraction.get("offset"), f"{metric_ctx}.extraction.offset")
        elif method == "regex":
            _require_nonempty_string(extraction.get("pattern"), f"{metric_ctx}.extraction.pattern")
            _require_int(extraction.get("group"), f"{metric_ctx}.extraction.group")
        else:
            _fail(f"{metric_ctx}.extraction.method", "must be offset or regex")

    chart = _require_mapping(payload.get("chart"), f"{ctx}.chart")
    x_axis = _require_nonempty_string(chart.get("x_axis"), f"{ctx}.chart.x_axis")
    if x_axis not in {"GOMP_CPU_AFFINITY", "OMP_NUM_THREADS"}:
        _fail(f"{ctx}.chart.x_axis", "must be GOMP_CPU_AFFINITY or OMP_NUM_THREADS")
    _require_nonempty_string(chart.get("y_metric"), f"{ctx}.chart.y_metric")

    background = _require_mapping(payload.get("background"), f"{ctx}.background")
    mode = _require_nonempty_string(background.get("mode"), f"{ctx}.background.mode")
    if mode not in {"all", "foreground", "none", "mixed"}:
        _fail(f"{ctx}.background.mode", "must be all|foreground|none|mixed")


def validate_approved_payload(payload: dict[str, Any], ctx: str) -> None:
    schema_version = payload.get("schema_version")
    if schema_version != 1:
        _fail(f"{ctx}.schema_version", "must be 1")

    approved = payload.get("approved")
    if approved is not True:
        _fail(f"{ctx}.approved", "must be true")

    approved_at = _require_nonempty_string(payload.get("approved_at"), f"{ctx}.approved_at")
    _parse_iso8601(approved_at, f"{ctx}.approved_at")

    _require_nonempty_string(payload.get("rounds_spec_path"), f"{ctx}.rounds_spec_path")

    _require_nonempty_string(payload.get("confirm_token"), f"{ctx}.confirm_token")
