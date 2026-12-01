"""Shared runtime config loader for JSON config and board-farm place flattening."""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any


class ConfigLoadError(ValueError):
    """Raised when runtime config cannot be resolved or parsed."""


class NoConfigFileFound(ConfigLoadError):
    """No config candidate was found — distinct from 'explicit config missing'."""


def _fail(message: str) -> None:
    raise ConfigLoadError(message)


def _require_mapping(value: Any, ctx: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        _fail(f"expected object in {ctx}")
    return value


def _load_json(path: Path) -> dict[str, Any]:
    with path.open(encoding="utf-8") as handle:
        data = json.load(handle)
    return _require_mapping(data, str(path))


def _looks_like_place_object(payload: dict[str, Any]) -> bool:
    return "place_name" in payload and (
        "connection" in payload
        or "test_board" in payload
        or "firmware" in payload
        or "endpoints" in payload
    )


def _looks_like_bmc_endpoint(payload: dict[str, Any]) -> bool:
    """Detect a BMC allocation endpoint or selected-transport artifact.

    BMC endpoints are identified by the credential/host/type refs that are
    unique to the BMC control surface. A selected-transport artifact nests the
    endpoint under ``endpoints.bmc``; a raw BMC place exposes it directly.
    """
    endpoint: Any = payload
    nested = payload.get("endpoints")
    if isinstance(nested, dict) and isinstance(nested.get("bmc"), dict):
        endpoint = nested["bmc"]
    if not isinstance(endpoint, dict):
        return False
    return (
        any(key in endpoint for key in ("bmc_host_ref", "credential_ref", "bmc_type"))
        and not _looks_like_place_object(endpoint)
    )


BMC_FLAT_KEYS: dict[str, str] = {
    "place_name": "BMC_PLACE_NAME",
    "bmc_type": "BMC_TYPE",
    "bmc_host_ref": "BMC_HOST_REF",
    "ssh_port": "BMC_SSH_PORT",
    "serial_over_ssh_port": "BMC_SERIAL_OVER_SSH_PORT",
    "credential_ref": "BMC_CREDENTIAL_REF",
    "power_on_command_ref": "BMC_POWER_ON_COMMAND_REF",
    "power_off_command_ref": "BMC_POWER_OFF_COMMAND_REF",
    "power_status_command_ref": "BMC_POWER_STATUS_COMMAND_REF",
    "safe_shutdown_policy_ref": "BMC_SAFE_SHUTDOWN_POLICY_REF",
    "flash_script_ref": "BMC_FLASH_SCRIPT_REF",
    "log_output_ref": "BMC_LOG_OUTPUT_REF",
    "boot_success_pattern_ref": "BMC_BOOT_SUCCESS_PATTERN_REF",
    "login_ready_pattern_ref": "BMC_LOGIN_READY_PATTERN_REF",
    "firmware_upload_dir_ref": "BMC_FIRMWARE_UPLOAD_DIR_REF",
    "firmware_upload_dir": "BMC_FIRMWARE_UPLOAD_DIR",
    "scp_upload_ref": "BMC_SCP_UPLOAD_REF",
}

DUT_FLAT_KEYS: dict[str, str] = {
    "host_ref": "DUT_HOST_REF",
    "host": "DUT_HOST",
    "ssh_port": "DUT_SSH_PORT",
    "credential_ref": "DUT_CREDENTIAL_REF",
    "username": "DUT_USERNAME",
    "password": "DUT_PASSWD",
}


def _require_bmc_endpoint(endpoint: Any, ctx: str = "endpoints.bmc") -> dict[str, Any]:
    if not isinstance(endpoint, dict):
        _fail(f"{ctx} must be an object")
    return endpoint


def flatten_bmc_place(
    endpoint: dict[str, Any], dut_endpoint: dict[str, Any] | None = None
) -> dict[str, Any]:
    """Flatten a BMC allocation endpoint to flat runtime config keys.

    The input is the ``endpoints.bmc`` object from a Board Farm-derived
    selected-transport artifact (or a raw BMC place). It is deliberately
    independent from ``flatten_place()``: Raspberry Pi and BMC control
    surfaces share no flat keys except the common place/token/transport
    trio. Missing fields fail closed rather than defaulting to an
    executable guess, because BMC real execution requires explicit
    allocation-derived refs.
    """
    endpoint = _require_bmc_endpoint(endpoint)
    result: dict[str, Any] = {}
    for source_key, flat_key in BMC_FLAT_KEYS.items():
        value = endpoint.get(source_key)
        if isinstance(value, str):
            result[flat_key] = value.strip()
        elif value is not None:
            result[flat_key] = str(value)
        else:
            result[flat_key] = ""
    result["BMC_HOST"] = _runtime_host(endpoint.get("host"), endpoint.get("bmc_host_ref"))
    result["BMC_USERNAME"] = _string(endpoint.get("username"))
    result["BMC_PASSWD"] = _string(endpoint.get("password"))
    dut = dut_endpoint if isinstance(dut_endpoint, dict) else {}
    for source_key, flat_key in DUT_FLAT_KEYS.items():
        result[flat_key] = _string(dut.get(source_key))
    result["DUT_HOST"] = _runtime_host(dut.get("host"), dut.get("host_ref"))
    result["TRANSPORT_TYPE"] = "bmc"
    result["BOARD_FARM_PLACE"] = result["BMC_PLACE_NAME"]
    return result


def _string(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, str):
        return value.strip()
    return str(value)


def _runtime_host(value: Any, reference: Any) -> str:
    host = _string(value)
    if host:
        return host
    candidate = _string(reference)
    if candidate.startswith(("board-farm:", "secret:")):
        return ""
    return candidate


def load_config_file(path: Path, *, board_farm_place: str | None = None) -> dict[str, Any]:
    """Load a JSON config file with optional board-farm place flattening."""

    resolved = path.expanduser().resolve()
    try:
        data = _load_json(resolved)
        tags = data.get("tags")
        if _looks_like_bmc_endpoint(data) or (
            isinstance(tags, dict) and _string(tags.get("transport_type")) == "bmc"
        ):
            endpoints = data.get("endpoints") if isinstance(data.get("endpoints"), dict) else {}
            endpoint = endpoints.get("bmc", data)
            flat = flatten_bmc_place(endpoint, endpoints.get("dut"))
            flat["BOARD_FARM_PLACE"] = _string(data.get("place_name") or flat["BOARD_FARM_PLACE"])
            for source, target in (
                ("reservation_token", "BOARD_FARM_RESERVATION_TOKEN"),
                ("requester_id", "BOARD_FARM_REQUESTER_ID"),
            ):
                if data.get(source):
                    flat[target] = data[source]
            if data.get("token") and not flat.get("BOARD_FARM_RESERVATION_TOKEN"):
                flat["BOARD_FARM_RESERVATION_TOKEN"] = data["token"]
            return flat
        if _looks_like_place_object(data):
            return flatten_place(data)
        if "board_farm" in data:
            return flatten_board_farm_config(data, board_farm_place=board_farm_place)
        return data
    except FileNotFoundError:
        _fail(f"missing file: {resolved}")
    except json.JSONDecodeError as exc:
        _fail(f"invalid json in {resolved}: {exc}")
    except ConfigLoadError:
        raise
    except Exception as exc:
        _fail(f"failed to load {resolved}: {exc}")


def resolve_config_file_path(
    script_dir: Path,
    *,
    runtime_config_path: str | None = None,
    board_farm_place: str | None = None,
    read_runtime_config_file_env: bool = True,
) -> Path:
    """Return the resolved config file path using repository precedence.

    Raises ConfigLoadError when an explicit env/param points to a missing file.
    Raises NoConfigFileFound when no candidate file can be found.

    script_dir is ONLY used for the config.json/config fallback levels.
    """

    # 1. RPI_SKILL_CONFIG env
    skill_config_path = os.environ.get("RPI_SKILL_CONFIG", "").strip()
    if skill_config_path:
        candidate = Path(skill_config_path).expanduser()
        if not candidate.is_file():
            _fail(f"RPI_SKILL_CONFIG does not exist: {candidate}")
        return candidate

    # 2. runtime_config_path param (strip() non-empty → explicit) or
    #    RUNTIME_CONFIG_FILE env (only when read_runtime_config_file_env=True)
    rc_path = runtime_config_path.strip() if runtime_config_path else ""
    if rc_path:
        candidate = Path(rc_path).expanduser()
        if not candidate.is_file():
            _fail(f"runtime config file does not exist: {candidate}")
        return candidate
    if read_runtime_config_file_env:
        runtime_env = os.environ.get("RUNTIME_CONFIG_FILE", "").strip()
        if runtime_env:
            candidate = Path(runtime_env).expanduser()
            if not candidate.is_file():
                _fail(f"RUNTIME_CONFIG_FILE does not exist: {candidate}")
            return candidate

    # 3. BOARD_FARM_PLACE_FILE env
    place_file_env = os.environ.get("BOARD_FARM_PLACE_FILE", "").strip()
    if place_file_env:
        place_path = Path(place_file_env).expanduser()
        if not place_path.is_file():
            _fail(f"BOARD_FARM_PLACE_FILE does not exist: {place_path}")
        return place_path

    # 4. script_dir fallbacks (local config) — checked before repo inventory
    # so per-script configs can override the shared inventory.
    for candidate in (script_dir / "config.json", script_dir / "config"):
        if candidate.is_file():
            return candidate

    # 5. No fallback: run-scoped place files are owned by Board Farm reserve.
    raise NoConfigFileFound(
        "no config file found; set RPI_SKILL_CONFIG, RUNTIME_CONFIG_FILE, "
        f"BOARD_FARM_PLACE_FILE, or provide {script_dir}/config.json"
    )


def resolve_base_config(
    script_dir: Path,
    *,
    runtime_config_path: str | None = None,
    board_farm_place: str | None = None,
) -> dict[str, Any]:
    """Resolve the base runtime config using the repository precedence rules."""
    try:
        file_path = resolve_config_file_path(
            script_dir,
            runtime_config_path=runtime_config_path,
            board_farm_place=board_farm_place,
            read_runtime_config_file_env=False,
        )
        return load_config_file(file_path, board_farm_place=board_farm_place)
    except NoConfigFileFound:
        return {}


def _flatten_one_place(place: dict[str, Any], *, ctx: str = "board_farm.place") -> dict[str, Any]:
    conn = _require_mapping(place.get("connection", {}), f"{ctx}.connection")
    test_board = _require_mapping(place.get("test_board", {}), f"{ctx}.test_board")
    firmware = _require_mapping(place.get("firmware", {}), f"{ctx}.firmware")
    paths = _require_mapping(place.get("paths", {}), f"{ctx}.paths")
    power = _require_mapping(place.get("power", {}), f"{ctx}.power")
    tags = _require_mapping(place.get("tags", {}), f"{ctx}.tags")

    def string(value: Any, default: str = "") -> str:
        if value is None:
            return default
        if isinstance(value, str):
            return value.strip()
        return str(value)

    masked_values = ("...", "***", "[redacted]", "<redacted>", "redacted", "masked")

    def secret(value: Any, path: str) -> str:
        text = string(value)
        lowered = text.lower()
        # Only reject a value that is entirely a mask/placeholder. A real
        # credential may legitimately contain characters such as "...".
        if lowered in masked_values or lowered.startswith("replace-with-real-"):
            _fail(f"{path} appears masked or truncated; refusing to use it as a credential")
        return text

    return {
        "BOARD_FARM_PLACE": string(place.get("place_name")),
        "BOARD_FARM_RESERVATION_TOKEN": string(
            place.get("reservation_token") or place.get("token") or place.get("_reservation_token")
        ),
        "BOARD_FARM_REQUESTER_ID": string(place.get("requester_id")),
        "TRANSPORT_TYPE": string(tags.get("transport_type"), "raspberry_pi"),
        "PI_HOST": string(conn.get("host")),
        "PI_PORT": string(conn.get("port"), "22"),
        "PI_USERNAME": string(conn.get("username")),
        "PI_PASSWD": secret(conn.get("password"), f"{ctx}.connection.password"),
        "SERVER_IP": string(test_board.get("host")),
        "SERVER_SSH_PORT": string(test_board.get("port"), "22"),
        "SERVER_USERNAME": string(test_board.get("username")),
        "SERVER_PASSWD": secret(test_board.get("password"), f"{ctx}.test_board.password"),
        "TEST_BOARD_IP": string(test_board.get("host")),
        "TEST_BOARD_SSH_PORT": string(test_board.get("port"), "22"),
        "TEST_BOARD_USERNAME": string(test_board.get("username")),
        "TEST_BOARD_PASSWD": secret(test_board.get("password"), f"{ctx}.test_board.password"),
        "SERIAL_PORT": string(firmware.get("serial_port")),
        "SERIAL_BAUD": string(firmware.get("baud_rate"), "115200"),
        "FLASH_COMMAND": string(firmware.get("flash_command")),
        "REMOTE_FIRMWARE_DIR": string(paths.get("remote_firmware_dir")),
        "REMOTE_SCRIPTS_DIR": string(paths.get("remote_scripts_dir")),
        "REMOTE_LOGS_DIR": string(paths.get("remote_logs_dir")),
        "POWER_ON_COMMAND": string(power.get("power_on_command")),
        "POWER_OFF_SERIAL_COMMAND": string(power.get("power_off_serial_command")),
        "FORCE_POWER_OFF_COMMAND": string(power.get("force_power_off_command")),
        "POWER_CYCLE_COMMAND": string(power.get("power_cycle_command")),
        "SERIAL_NO_RESPONSE_ROUNDS": string(power.get("serial_no_response_rounds"), "5"),
        "LOGIN_PROMPT": "ft login:",
        "LOGIN_SUCCESS_KEYWORD": "Welcome",
        "SERIAL_MAX_WAIT": "600",
        "DDR_START_VIA_PYSERIAL": "",
        "DDR_SERIAL_MAX_WAIT": "3600",
        "SSH_STRICT_HOST_KEY_CHECKING": "no",
        "SSH_KNOWN_HOSTS_FILE": os.path.expanduser("~/.ssh/known_hosts"),
    }


def flatten_place(place: dict[str, Any]) -> dict[str, Any]:
    """Flatten a single board-farm place object to runtime config keys."""

    return _flatten_one_place(place, ctx="place")


def flatten_board_farm_config(
    payload: dict[str, Any],
    *,
    board_farm_place: str | None = None,
) -> dict[str, Any]:
    """Select one board-farm place and flatten it to the runtime config shape."""

    board_farm = _require_mapping(payload.get("board_farm", {}), "board_farm")
    places = board_farm.get("places", [])
    if not isinstance(places, list):
        _fail("board_farm.places must be an array")

    place = select_board_farm_place(places, board_farm_place=board_farm_place)
    if place is None:
        return {}

    place = dict(place)
    if payload.get("token"):
        place.setdefault("reservation_token", payload.get("token"))
        place.setdefault("token", payload.get("token"))
    if payload.get("requester_id"):
        place.setdefault("requester_id", payload.get("requester_id"))
    if _looks_like_bmc_endpoint(place) or (
        isinstance(place.get("tags"), dict)
        and str(place["tags"].get("transport_type", "")).strip() == "bmc"
    ):
        endpoints = place.get("endpoints") if isinstance(place.get("endpoints"), dict) else {}
        endpoint = endpoints.get("bmc", place)
        flat = flatten_bmc_place(endpoint, endpoints.get("dut"))
        flat["BOARD_FARM_PLACE"] = str(place.get("place_name") or "").strip()
        if place.get("reservation_token") or place.get("token"):
            flat.setdefault(
                "BOARD_FARM_RESERVATION_TOKEN",
                place.get("reservation_token") or place.get("token"),
            )
        if place.get("requester_id"):
            flat.setdefault("BOARD_FARM_REQUESTER_ID", place.get("requester_id"))
        return flat
    return _flatten_one_place(place)


def select_board_farm_place(
    places: list[Any],
    *,
    board_farm_place: str | None = None,
    transport_type: str | None = None,
) -> dict[str, Any] | None:
    selected_name = (board_farm_place or os.environ.get("BOARD_FARM_PLACE") or "").strip()
    normalized_places = [item for item in places if isinstance(item, dict)]

    def place_transport(place: dict[str, Any]) -> str:
        tags = place.get("tags")
        if isinstance(tags, dict):
            return str(tags.get("transport_type", "")).strip()
        return ""

    if selected_name:
        for place in normalized_places:
            if str(place.get("place_name", "")).strip() == selected_name:
                if transport_type and place_transport(place) != transport_type:
                    _fail(
                        f"BOARD_FARM_PLACE {selected_name} transport mismatch: "
                        f"expected {transport_type}, got {place_transport(place) or 'unknown'}"
                    )
                return place
        _fail(f"BOARD_FARM_PLACE does not match any available place: {selected_name}")

    if transport_type:
        candidates = [place for place in normalized_places if place_transport(place) == transport_type]
        if candidates:
            return candidates[0]
        return None

    candidates = [
        place
        for place in normalized_places
        if isinstance(place.get("tags"), dict)
        and str(place["tags"].get("transport_type", "")).strip() == "raspberry_pi"
    ]
    if candidates:
        return candidates[0]
    if normalized_places:
        return normalized_places[0]
    return None
