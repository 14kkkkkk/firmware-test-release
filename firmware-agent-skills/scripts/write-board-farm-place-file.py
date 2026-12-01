#!/usr/bin/env python3
"""Write a run-scoped Board Farm place file from an MCP reserve response."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any


class PlaceFileError(ValueError):
    """Raised when the reserve response cannot produce one runnable place."""


MASKED_SECRET_VALUES = ("...", "***", "[redacted]", "<redacted>", "redacted", "masked")
SECRET_KEY_MARKERS = ("password", "passwd", "passphrase", "secret")


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        payload = load_json_object(Path(args.reserve_response))
        place = extract_place(payload, place_name=args.place_name)
        reject_placeholder_values(place)
        reject_masked_secrets(place)
        args.output_place.parent.mkdir(parents=True, exist_ok=True)
        args.output_place.write_text(
            json.dumps(place, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        print(str(args.output_place))
        return 0
    except (OSError, json.JSONDecodeError, PlaceFileError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reserve_response", help="JSON output from scripts/board-farm-mcp.py reserve")
    parser.add_argument("output_place", type=Path, help="Run-scoped place JSON to write")
    parser.add_argument("--place-name", default="", help="Required when reserve output contains multiple places")
    return parser


def load_json_object(path: Path) -> dict[str, Any]:
    with path.open(encoding="utf-8") as handle:
        payload = json.load(handle)
    if not isinstance(payload, dict):
        raise PlaceFileError("reserve response must be a JSON object")
    return payload


def extract_place(payload: dict[str, Any], *, place_name: str = "") -> dict[str, Any]:
    if looks_like_place(payload):
        selected = dict(payload)
        selected["control_binding"] = derive_control_binding(selected)
        return selected

    status = string(payload.get("status")).lower()
    if status and status != "acquired":
        raise PlaceFileError(f"reserve response status is not acquired: {status}")

    board_farm = payload.get("board_farm")
    if not isinstance(board_farm, dict):
        raise PlaceFileError("reserve response must contain board_farm object")
    places = board_farm.get("places")
    if not isinstance(places, list):
        raise PlaceFileError("reserve response board_farm.places must be an array")
    normalized_places = [place for place in places if isinstance(place, dict)]
    if not normalized_places:
        raise PlaceFileError("reserve response contains no place objects")

    selected_name = place_name.strip()
    if selected_name:
        for place in normalized_places:
            if string(place.get("place_name")) == selected_name:
                selected = dict(place)
                break
        else:
            raise PlaceFileError(f"place_name not found in reserve response: {selected_name}")
    elif len(normalized_places) == 1:
        selected = dict(normalized_places[0])
    else:
        raise PlaceFileError("reserve response contains multiple places; pass --place-name")

    token = string(payload.get("reservation_token") or payload.get("token") or payload.get("_reservation_token"))
    requester_id = string(payload.get("requester_id"))
    if token:
        selected.setdefault("reservation_token", token)
        selected.setdefault("token", token)
    if requester_id:
        selected.setdefault("requester_id", requester_id)
    selected["control_binding"] = derive_control_binding(selected)
    return selected


def looks_like_place(payload: dict[str, Any]) -> bool:
    return bool(
        payload.get("place_name")
        and (
            isinstance(payload.get("connection"), dict)
            or isinstance(payload.get("test_board"), dict)
            or isinstance(payload.get("firmware"), dict)
            or isinstance(payload.get("endpoints"), dict)
        )
    )


def reject_placeholder_values(place: dict[str, Any]) -> None:
    bad_paths = []
    for path, value in walk_scalars(place):
        text = string(value)
        if text.startswith("replace-with-real-"):
            bad_paths.append(path)
    if bad_paths:
        joined = ", ".join(bad_paths)
        raise PlaceFileError(f"placeholder Board Farm connection values are not executable: {joined}")


def reject_masked_secrets(place: dict[str, Any]) -> None:
    """Refuse credentials that were masked or truncated in the reserve result.

    A reserve response or a display/redaction step can shorten a secret to a
    value such as ``ft123...``. Sending that literal value causes a login
    failure and can lock the DUT account, so fail before any hardware action.
    """
    bad_paths = []
    for path, value in walk_scalars(place):
        key = path.rsplit(".", 1)[-1].lower()
        if not any(marker in key for marker in SECRET_KEY_MARKERS):
            continue
        # Only reject a value that is entirely a mask/placeholder. A real
        # credential may legitimately contain characters such as "...".
        text = string(value).strip().lower()
        if text in MASKED_SECRET_VALUES or text.startswith("replace-with-real-"):
            bad_paths.append(path)
    if bad_paths:
        joined = ", ".join(bad_paths)
        raise PlaceFileError(
            "Board Farm returned masked or truncated credentials; refusing to "
            f"create an executable place file: {joined}"
        )


def derive_control_binding(place: dict[str, Any]) -> dict[str, Any]:
    candidates: set[str] = set()
    tags = place.get("tags")
    if isinstance(tags, dict):
        transport_type = string(tags.get("transport_type"))
        if transport_type in {"raspberry_pi", "bmc"}:
            candidates.add(transport_type)
    if isinstance(place.get("control_binding"), dict):
        control_type = string(place["control_binding"].get("control_type"))
        if control_type in {"raspberry_pi", "bmc"}:
            candidates.add(control_type)
    if isinstance(place.get("bmc"), dict):
        candidates.add("bmc")
    endpoints = place.get("endpoints")
    if isinstance(endpoints, dict) and isinstance(endpoints.get("bmc"), dict):
        candidates.add("bmc")
    if any(isinstance(place.get(key), dict) for key in ("test_board", "firmware", "power")) and not (
        isinstance(tags, dict) and string(tags.get("transport_type")) == "bmc"
    ):
        candidates.add("raspberry_pi")

    if not candidates:
        raise PlaceFileError("place is missing DUT control binding")
    if len(candidates) > 1:
        joined = ", ".join(sorted(candidates))
        raise PlaceFileError(f"place contains multiple control bindings: {joined}")
    control_type = next(iter(candidates))
    return {
        "control_type": control_type,
        "source": "board_farm_reserve",
        "immutable_for_run": True,
    }


def walk_scalars(value: Any, *, prefix: str = ""):
    if isinstance(value, dict):
        for key, item in value.items():
            child = f"{prefix}.{key}" if prefix else str(key)
            yield from walk_scalars(item, prefix=child)
    elif isinstance(value, list):
        for index, item in enumerate(value):
            child = f"{prefix}[{index}]"
            yield from walk_scalars(item, prefix=child)
    else:
        yield prefix, value


def string(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, str):
        return value.strip()
    return str(value)


if __name__ == "__main__":
    raise SystemExit(main())
