from __future__ import annotations

import json
import re
from pathlib import Path
from typing import Any


class PackageValidationError(ValueError):
    """Raised when a procedure package violates the runtime contract."""


STEP_ID_RE = re.compile(r"^[a-z][a-z0-9_-]{0,63}$")
CAPABILITY_RE = re.compile(r"^[a-z][a-z0-9_.-]{1,63}$")
PARAMETER_RE = re.compile(r"^[a-z][a-z0-9_]{0,63}$")
PLACEHOLDER_PARAMETER_RE = re.compile(r"^\$\{parameters\.([a-z][a-z0-9_]*)\}$")

SENSITIVE_KEYS = {
    "credential",
    "credential_ref",
    "credentials",
    "host",
    "hostname",
    "ip",
    "machine_credentials",
    "password",
    "private_key",
    "token",
    "username",
}
FORBIDDEN_LIFECYCLE_KEYS = {
    "board_farm_release",
    "cleanup",
    "endpoints",
    "firmware",
    "flash",
    "flashing",
    "power_on_login",
    "safe_shutdown",
    "selected_transport",
    "transport_type",
}
PARAMETER_TYPES = {"string", "integer", "number", "boolean", "path"}
ASSERT_OPERATORS = {
    "contains",
    "not-contains",
    "equals",
    "not-equals",
    "regex",
    "exit-code",
}
STEP_ACTIONS = {
    "assert",
    "exec",
    "host-exec",
    "pull",
    "push",
    "reboot",
    "repeat",
    "serial-interact",
    "sleep",
}


def _fail(path: str, message: str) -> None:
    raise PackageValidationError(f"{path}: {message}")


def _normalized_key(value: object) -> str:
    return str(value).replace("-", "_").lower()


def _reject_sensitive_keys(value: Any, path: str) -> None:
    if isinstance(value, dict):
        for key, item in value.items():
            key_path = f"{path}.{key}"
            if _normalized_key(key) in SENSITIVE_KEYS:
                _fail(key_path, "sensitive connection data is forbidden in procedure packages")
            _reject_sensitive_keys(item, key_path)
    elif isinstance(value, list):
        for index, item in enumerate(value):
            _reject_sensitive_keys(item, f"{path}[{index}]")


def _reject_lifecycle_keys(value: Any, path: str) -> None:
    if isinstance(value, dict):
        for key, item in value.items():
            key_path = f"{path}.{key}"
            if _normalized_key(key) in FORBIDDEN_LIFECYCLE_KEYS:
                _fail(key_path, "hardware lifecycle must remain external")
            _reject_lifecycle_keys(item, key_path)
    elif isinstance(value, list):
        for index, item in enumerate(value):
            _reject_lifecycle_keys(item, f"{path}[{index}]")


def _require_string(value: Any, path: str) -> str:
    if not isinstance(value, str) or not value.strip():
        _fail(path, "must be a non-empty string")
    return value


def _validate_interactions(value: Any, path: str, *, allow_empty: bool = False) -> None:
    if not isinstance(value, list) or (not value and not allow_empty):
        _fail(path, "must be a non-empty array")
    for index, item in enumerate(value):
        item_path = f"{path}[{index}]"
        if not isinstance(item, dict):
            _fail(item_path, "must be an object")
        _require_string(item.get("wait_for"), f"{item_path}.wait_for")
        if "send" in item and not isinstance(item["send"], str):
            _fail(f"{item_path}.send", "must be a string")
        if "send_enter" in item and not isinstance(item["send_enter"], bool):
            _fail(f"{item_path}.send_enter", "must be a boolean")
        if "regex" in item and not isinstance(item["regex"], bool):
            _fail(f"{item_path}.regex", "must be a boolean")
        timeout = item.get("timeout_seconds", 60)
        if isinstance(timeout, bool) or not isinstance(timeout, int) or timeout < 1:
            _fail(f"{item_path}.timeout_seconds", "must be a positive integer")
        extra = sorted(set(item) - {"wait_for", "send", "send_enter", "regex", "timeout_seconds"})
        if extra:
            _fail(f"{item_path}.{extra[0]}", "is not supported")


def _validate_parameter_spec(name: str, value: Any, path: str) -> None:
    if not PARAMETER_RE.fullmatch(name):
        _fail(path, "parameter name must match [a-z][a-z0-9_]{0,63}")
    if not isinstance(value, dict):
        _fail(path, "must be an object")
    parameter_type = value.get("type", "string")
    if parameter_type not in PARAMETER_TYPES:
        _fail(f"{path}.type", f"must be one of: {', '.join(sorted(PARAMETER_TYPES))}")
    if "required" in value and not isinstance(value["required"], bool):
        _fail(f"{path}.required", "must be a boolean")
    if value.get("required") is True and "default" in value:
        _fail(path, "must not define both required=true and default")
    if "enum" in value:
        enum = value["enum"]
        if not isinstance(enum, list) or not enum:
            _fail(f"{path}.enum", "must be a non-empty array")
        if "default" in value and value["default"] not in enum:
            _fail(f"{path}.default", "must be included in enum")
    extra = sorted(set(value) - {"type", "required", "default", "enum", "description"})
    if extra:
        _fail(f"{path}.{extra[0]}", "is not supported")


def _validate_step(step: Any, path: str, seen_ids: set[str]) -> None:
    if not isinstance(step, dict):
        _fail(path, "must be an object")
    step_id = _require_string(step.get("id"), f"{path}.id")
    if not STEP_ID_RE.fullmatch(step_id):
        _fail(f"{path}.id", "must match [a-z][a-z0-9_-]{0,63}")
    if step_id in seen_ids:
        _fail(f"{path}.id", f"duplicate step id: {step_id}")
    seen_ids.add(step_id)
    action = _require_string(step.get("action"), f"{path}.action")
    if action not in STEP_ACTIONS:
        _fail(f"{path}.action", f"must be one of: {', '.join(sorted(STEP_ACTIONS))}")
    if "continue_on_failure" in step and not isinstance(step["continue_on_failure"], bool):
        _fail(f"{path}.continue_on_failure", "must be a boolean")

    common = {"id", "action", "description", "continue_on_failure"}
    allowed: set[str]
    if action == "exec":
        _require_string(step.get("command"), f"{path}.command")
        if "privileged" in step and not isinstance(step["privileged"], bool):
            _fail(f"{path}.privileged", "must be a boolean")
        allowed = common | {"command", "privileged", "timeout_seconds"}
    elif action in {"push", "pull"}:
        _require_string(step.get("source"), f"{path}.source")
        _require_string(step.get("target"), f"{path}.target")
        allowed = common | {"source", "target", "timeout_seconds"}
    elif action == "reboot":
        mode = _require_string(step.get("mode"), f"{path}.mode")
        if "${" not in mode and mode not in {"warm", "cold"}:
            _fail(f"{path}.mode", "must be warm or cold")
        if "boot_interactions" in step:
            _validate_interactions(step["boot_interactions"], f"{path}.boot_interactions")
        allowed = common | {
            "mode",
            "boot_timeout_seconds",
            "boot_log",
            "boot_interactions",
            "timeout_seconds",
        }
    elif action == "serial-interact":
        _validate_interactions(step.get("interactions"), f"{path}.interactions")
        allowed = common | {"interactions", "default_timeout_seconds", "transcript", "timeout_seconds"}
    elif action == "assert":
        if "source" not in step:
            _fail(f"{path}.source", "is required")
        operator = _require_string(step.get("operator"), f"{path}.operator")
        if operator not in ASSERT_OPERATORS:
            _fail(f"{path}.operator", f"must be one of: {', '.join(sorted(ASSERT_OPERATORS))}")
        if "expected" not in step:
            _fail(f"{path}.expected", "is required")
        allowed = common | {"source", "operator", "expected"}
    elif action == "host-exec":
        argv = step.get("argv")
        if not isinstance(argv, list) or not argv:
            _fail(f"{path}.argv", "must be a non-empty array")
        for index, arg in enumerate(argv):
            _require_string(arg, f"{path}.argv[{index}]")
        allowed = common | {"argv", "cwd", "environment", "timeout_seconds"}
        environment = step.get("environment", {})
        if not isinstance(environment, dict):
            _fail(f"{path}.environment", "must be an object")
        for key, item in environment.items():
            _require_string(key, f"{path}.environment key")
            _require_string(item, f"{path}.environment.{key}")
    elif action == "repeat":
        count = step.get("count")
        if not isinstance(count, (int, str)) or isinstance(count, bool):
            _fail(f"{path}.count", "must be an integer or parameter placeholder")
        if isinstance(count, int) and count < 1:
            _fail(f"{path}.count", "must be positive")
        nested = step.get("steps")
        if not isinstance(nested, list) or not nested:
            _fail(f"{path}.steps", "must be a non-empty array")
        nested_seen: set[str] = set()
        for index, item in enumerate(nested):
            _validate_step(item, f"{path}.steps[{index}]", nested_seen)
        allowed = common | {"count", "steps"}
    elif action == "sleep":
        seconds = step.get("seconds")
        if not isinstance(seconds, (int, float, str)) or isinstance(seconds, bool):
            _fail(f"{path}.seconds", "must be a positive number or parameter placeholder")
        if isinstance(seconds, (int, float)) and seconds <= 0:
            _fail(f"{path}.seconds", "must be positive")
        allowed = common | {"seconds"}
    else:  # pragma: no cover - STEP_ACTIONS and branches must stay aligned
        raise AssertionError(action)

    if "timeout_seconds" in step:
        timeout = step["timeout_seconds"]
        if not isinstance(timeout, (int, str)) or isinstance(timeout, bool):
            _fail(f"{path}.timeout_seconds", "must be a positive integer or parameter placeholder")
        if isinstance(timeout, int) and timeout < 1:
            _fail(f"{path}.timeout_seconds", "must be positive")
    extra = sorted(set(step) - allowed)
    if extra:
        _fail(f"{path}.{extra[0]}", "is not supported for this action")


def validate_package(payload: Any, path: str = "test-procedure-package") -> dict[str, Any]:
    if not isinstance(payload, dict):
        _fail(path, "must be an object")
    if payload.get("schema_version") != 2:
        _fail(f"{path}.schema_version", "must be 2")
    _reject_sensitive_keys(payload, path)
    _reject_lifecycle_keys(payload, path)

    package_id = _require_string(payload.get("id"), f"{path}.id")
    if not STEP_ID_RE.fullmatch(package_id):
        _fail(f"{path}.id", "must match [a-z][a-z0-9_-]{0,63}")
    _require_string(payload.get("workflow"), f"{path}.workflow")
    _require_string(payload.get("test_name"), f"{path}.test_name")
    if payload.get("lifecycle_contract") != "external":
        _fail(f"{path}.lifecycle_contract", "must be external")

    capabilities = payload.get("requires", [])
    if not isinstance(capabilities, list):
        _fail(f"{path}.requires", "must be an array")
    seen_capabilities: set[str] = set()
    for index, capability in enumerate(capabilities):
        token = _require_string(capability, f"{path}.requires[{index}]")
        if not CAPABILITY_RE.fullmatch(token):
            _fail(f"{path}.requires[{index}]", "has an invalid capability name")
        if token in seen_capabilities:
            _fail(f"{path}.requires[{index}]", f"duplicate capability: {token}")
        seen_capabilities.add(token)

    parameters = payload.get("parameters", {})
    if not isinstance(parameters, dict):
        _fail(f"{path}.parameters", "must be an object")
    for name, spec in parameters.items():
        _validate_parameter_spec(name, spec, f"{path}.parameters.{name}")

    _validate_interactions(
        payload.get("boot_interactions", []),
        f"{path}.boot_interactions",
        allow_empty=True,
    )
    steps = payload.get("steps")
    if not isinstance(steps, list) or not steps:
        _fail(f"{path}.steps", "must be a non-empty array")
    seen_ids: set[str] = set()
    for index, step in enumerate(steps):
        _validate_step(step, f"{path}.steps[{index}]", seen_ids)

    allowed_top_level = {
        "schema_version",
        "id",
        "workflow",
        "test_name",
        "description",
        "lifecycle_contract",
        "requires",
        "parameters",
        "boot_interactions",
        "steps",
    }
    extra = sorted(set(payload) - allowed_top_level)
    if extra:
        _fail(f"{path}.{extra[0]}", "is not supported")
    return payload


def load_package(path: str | Path) -> dict[str, Any]:
    package_path = Path(path)
    try:
        payload = json.loads(package_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise PackageValidationError(f"{package_path}: invalid JSON: {exc}") from exc
    except OSError as exc:
        raise PackageValidationError(f"{package_path}: {exc}") from exc
    return validate_package(payload, str(package_path))


def required_capabilities(
    payload: dict[str, Any], parameters: dict[str, Any] | None = None
) -> list[str]:
    capabilities = list(payload.get("requires", []))
    action_capabilities = {
        "exec": "os.exec",
        "pull": "file.pull",
        "push": "file.push",
        "serial-interact": "serial.interact",
    }

    def visit(steps: list[dict[str, Any]]) -> None:
        for step in steps:
            action = step["action"]
            capability = action_capabilities.get(action)
            if capability and capability not in capabilities:
                capabilities.append(capability)
            if action == "reboot":
                mode: Any = step["mode"]
                match = PLACEHOLDER_PARAMETER_RE.fullmatch(str(mode))
                if match and parameters is not None:
                    mode = parameters.get(match.group(1), mode)
                reboot_capability = None if "${" in str(mode) else f"power.reboot.{mode}"
            else:
                reboot_capability = None
            if reboot_capability:
                if reboot_capability not in capabilities:
                    capabilities.append(reboot_capability)
            if action == "reboot" and step.get("boot_interactions"):
                if "serial.interact" not in capabilities:
                    capabilities.append("serial.interact")
            if action == "repeat":
                visit(step["steps"])

    visit(payload.get("steps", []))
    if payload.get("boot_interactions") and "serial.interact" not in capabilities:
        capabilities.append("serial.interact")
    return capabilities


def coerce_parameters(payload: dict[str, Any], raw_values: dict[str, str]) -> dict[str, Any]:
    specs = payload.get("parameters", {})
    unknown = sorted(set(raw_values) - set(specs))
    if unknown:
        _fail(f"parameters.{unknown[0]}", "is not declared by the procedure package")
    resolved: dict[str, Any] = {}
    for name, spec in specs.items():
        if name in raw_values:
            raw: Any = raw_values[name]
        elif "default" in spec:
            raw = spec["default"]
        elif spec.get("required"):
            _fail(f"parameters.{name}", "is required")
        else:
            continue
        parameter_type = spec.get("type", "string")
        try:
            if parameter_type == "integer":
                value = int(raw)
            elif parameter_type == "number":
                value = float(raw)
            elif parameter_type == "boolean":
                if isinstance(raw, bool):
                    value = raw
                elif str(raw).lower() in {"1", "true", "yes"}:
                    value = True
                elif str(raw).lower() in {"0", "false", "no"}:
                    value = False
                else:
                    raise ValueError("expected true/false")
            else:
                value = str(raw)
        except (TypeError, ValueError) as exc:
            _fail(f"parameters.{name}", f"cannot be converted to {parameter_type}: {exc}")
        if "enum" in spec and value not in spec["enum"]:
            _fail(f"parameters.{name}", f"must be one of: {spec['enum']}")
        resolved[name] = value
    return resolved
