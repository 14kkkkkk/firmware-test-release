#!/usr/bin/env python3
"""Board Farm MCP client used by the Harness adapter boundary."""

from __future__ import annotations

import argparse
import json
import os
import queue
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any


class ClientError(ValueError):
    """Raised when the MCP client cannot build or complete a request."""


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        tool, arguments = command_to_tool_and_args(args)
        if args.dry_run_tool_request:
            print(json.dumps({"tool": tool, "arguments": arguments}, ensure_ascii=False, indent=2))
            return 0

        url = load_mcp_sse_url(Path(args.mcp_config).resolve() if args.mcp_config else find_mcp_config(Path.cwd()))
        timeout = float(os.environ.get("BOARD_FARM_MCP_TIMEOUT_SECONDS", "30"))
        tool_timeout = max(timeout, float(getattr(args, "wait_timeout_seconds", 0) or 0) + 30)
        with SseMcpClient(url, timeout_seconds=timeout) as client:
            client.initialize()
            result = client.call_tool(tool, arguments, timeout_seconds=tool_timeout)
        success, message, payload = parse_tool_result(result)
        if not success:
            raise ClientError(message or f"{tool} failed")
        if args.command in {"heartbeat", "release"} and payload is not None and payload.get("success") is not True:
            raise ClientError(message or str(payload.get("message") or f"{tool} failed"))
        if args.command == "reserve":
            status = _string((payload or {}).get("status")).lower()
            if payload and status and status != "acquired":
                raise ClientError(message or json.dumps(payload, ensure_ascii=False))
        if args.command == "status":
            status = _string((payload or {}).get("status")).lower()
            # Inspection succeeds for known inactive states too; it does not acquire a lease.
            if status not in {"acquired", "queued", "released", "expired"}:
                raise ClientError(message or f"{tool} returned invalid reservation status: {status or 'missing'}")
        if payload is not None:
            print(json.dumps(payload, ensure_ascii=False, indent=2))
        elif message:
            print(message)
        return 0
    except (ClientError, OSError, json.JSONDecodeError, ValueError) as exc:
        print(json.dumps({"ok": False, "reason": str(exc)}, ensure_ascii=False, indent=2), file=sys.stderr)
        return 2


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mcp-config", default="", help="Path to .mcp.json; defaults to searching upward.")
    parser.add_argument(
        "--dry-run-tool-request",
        action="store_true",
        help="Print the MCP tool request without connecting to Board Farm.",
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    preview = subparsers.add_parser("preview")
    preview.add_argument("--selector-json", required=True)

    reserve = subparsers.add_parser("reserve")
    reserve.add_argument("--selector-json", required=True)
    reserve.add_argument("--requester-id", required=True)
    reserve.add_argument("--wait-timeout-seconds", type=int, default=28800)

    status = subparsers.add_parser("status")
    status.add_argument("--token", required=True)

    heartbeat = subparsers.add_parser("heartbeat")
    heartbeat_token = heartbeat.add_mutually_exclusive_group(required=True)
    heartbeat_token.add_argument("--token")
    heartbeat_token.add_argument("--place-file", help="Read reservation token from the run-scoped place file")

    release = subparsers.add_parser("release")
    release.add_argument("release_request")
    return parser


def command_to_tool_and_args(args: argparse.Namespace) -> tuple[str, dict[str, Any]]:
    if args.command == "preview":
        return "preview_board_farm_resources", {
            "selector": load_selector(args.selector_json, require_transport=True)
        }
    if args.command == "reserve":
        return (
            "reserve_board_farm_resource",
            {
                "selector": load_selector(args.selector_json, require_transport=True),
                "requester_id": _required_string(args.requester_id, "requester_id"),
                "wait_timeout_seconds": args.wait_timeout_seconds,
            },
        )
    if args.command == "status":
        return "get_board_farm_reservation_status", {"token": _required_string(args.token, "token")}
    if args.command == "heartbeat":
        token = _required_string(args.token, "token") if args.token else reservation_token_from_place(Path(args.place_file))
        return "heartbeat_board_farm_resource", {"token": token}
    if args.command == "release":
        return "release_board_farm_resource", release_arguments(load_json_object(Path(args.release_request)))
    raise ClientError(f"unknown command {args.command}")


def load_selector(selector_json: str, *, require_transport: bool = False) -> dict[str, Any]:
    payload = json.loads(selector_json)
    if not isinstance(payload, dict):
        raise ClientError("selector must be a JSON object")
    return normalize_selector(payload, require_transport=require_transport)


def normalize_selector(selector: dict[str, Any], *, require_transport: bool = False) -> dict[str, Any]:
    normalized = dict(selector)
    tags = normalized.pop("tags", None)
    if tags is None:
        if require_transport:
            validate_transport_type(normalized)
        return normalized
    if not isinstance(tags, list):
        raise ClientError("selector.tags must be an array")
    passthrough_tags: list[str] = []
    for raw_tag in tags:
        tag = _string(raw_tag)
        if not tag:
            continue
        parsed = split_tag_expression(tag) or infer_selector_field(tag)
        if parsed is None:
            passthrough_tags.append(tag)
            continue
        key, value = parsed
        set_selector_field(normalized, key, value)
    if passthrough_tags:
        normalized["tags"] = passthrough_tags
    if require_transport:
        validate_transport_type(normalized)
    return normalized


def split_tag_expression(tag: str) -> tuple[str, str] | None:
    for separator in (":", "="):
        key, found, value = tag.partition(separator)
        if found and key.strip().replace("_", "").isalnum() and value.strip():
            return key.strip(), value.strip()
    return None


def infer_selector_field(tag: str) -> tuple[str, str] | None:
    value = tag.strip()
    if value in {"raspberry_pi", "bmc"}:
        return "transport_type", value
    if value in {"ddr4", "ddr5"}:
        return "memory", value
    if value in {"emmc", "sata"}:
        return "storage", value
    if value.startswith(("d", "s")) and any(char.isdigit() for char in value):
        return "board", value
    return None


def validate_transport_type(selector: dict[str, Any]) -> None:
    transport_type = _string(selector.get("transport_type"))
    if not transport_type:
        raise ClientError(
            "selector.transport_type is required; do not infer it from board, "
            "history, inventory, profiles, or examples"
        )
    if transport_type not in {"raspberry_pi", "bmc"}:
        raise ClientError("selector.transport_type must be one of: raspberry_pi, bmc")
    selector["transport_type"] = transport_type


def set_selector_field(selector: dict[str, Any], key: str, value: str) -> None:
    current = _string(selector.get(key))
    if current and current != value:
        raise ClientError(f"selector field conflict: {key}={current} vs {key}:{value}")
    selector[key] = value


def reservation_token_from_place(path: Path) -> str:
    payload = load_json_object(path)
    token = _string(
        payload.get("reservation_token") or payload.get("token") or payload.get("_reservation_token")
    )
    if not token:
        raise ClientError("reservation token missing from place file")
    return token


def release_arguments(request: dict[str, Any]) -> dict[str, Any]:
    token = _string(request.get("reservation_token") or request.get("token") or request.get("_reservation_token"))
    if token:
        return {"token": token}
    requester_id = _string(request.get("requester_id"))
    tags = request.get("board_farm_tags")
    selector_unique = _truthy(request.get("selector_unique"))
    if requester_id and isinstance(tags, list) and tags and selector_unique:
        selector_tags = [_string(tag) for tag in tags if _string(tag)]
        if selector_tags:
            return {
                "requester_id": requester_id,
                "selector": normalize_selector({"tags": selector_tags}, require_transport=True),
            }
    raise ClientError("release request requires reservation_token or unique requester_id plus board_farm_tags")


def find_mcp_config(start: Path) -> Path | None:
    for directory in (start.resolve(), *start.resolve().parents):
        candidate = directory / ".mcp.json"
        if candidate.is_file():
            return candidate
    return None


def load_mcp_sse_url(config_path: Path | None) -> str:
    env_url = _string(os.environ.get("BOARD_FARM_MCP_SSE_URL") or os.environ.get("OMX_BOARD_FARM_MCP_SSE_URL"))
    if env_url:
        return env_url
    if config_path is None:
        raise ClientError("BOARD_FARM_MCP_SSE_URL or .mcp.json is required")
    config = load_json_object(config_path)
    servers = config.get("mcpServers")
    if not isinstance(servers, dict) or not servers:
        raise ClientError(f"{config_path} missing mcpServers")
    server_name = os.environ.get("BOARD_FARM_MCP_SERVER", "firmware-test-agent")
    server = servers.get(server_name)
    if not isinstance(server, dict):
        server = next((item for item in servers.values() if isinstance(item, dict)), None)
    if not isinstance(server, dict):
        raise ClientError(f"{config_path} has no usable MCP server")
    url = _string(server.get("url"))
    if not url:
        raise ClientError(f"{config_path} MCP server missing url")
    return url


class SseMcpClient:
    def __init__(self, sse_url: str, timeout_seconds: float) -> None:
        self.sse_url = sse_url
        self.timeout_seconds = timeout_seconds
        self.endpoint_url = ""
        self.endpoint_ready = threading.Event()
        self.messages: queue.Queue[dict[str, Any]] = queue.Queue()
        self.errors: queue.Queue[str] = queue.Queue()
        self._response = None
        self._reader_thread: threading.Thread | None = None
        self._next_id = 1

    def __enter__(self) -> "SseMcpClient":
        self._connect()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()

    def _connect(self) -> None:
        request = urllib.request.Request(
            self.sse_url,
            headers={"Accept": "text/event-stream", "Cache-Control": "no-cache"},
        )
        self._response = urllib.request.urlopen(request, timeout=self.timeout_seconds)
        self._reader_thread = threading.Thread(target=self._reader_loop, name="board-farm-mcp-sse", daemon=True)
        self._reader_thread.start()
        if not self.endpoint_ready.wait(timeout=self.timeout_seconds):
            raise ClientError("MCP SSE endpoint event was not received")

    def close(self) -> None:
        response = self._response
        self._response = None
        if response is not None:
            response.close()
        if self._reader_thread is not None:
            self._reader_thread.join(timeout=0.2)
            self._reader_thread = None

    def initialize(self) -> None:
        response = self._call(
            "initialize",
            {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": {"name": "harness-board-farm-mcp", "version": "1"},
            },
        )
        if "error" in response:
            raise ClientError(f"MCP initialize failed: {response['error']}")
        self._post_json({"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}})

    def call_tool(self, tool_name: str, arguments: dict[str, Any], timeout_seconds: float | None = None) -> dict[str, Any]:
        response = self._call(
            "tools/call",
            {"name": tool_name, "arguments": arguments},
            timeout_seconds=timeout_seconds,
        )
        if "error" in response:
            raise ClientError(f"MCP tools/call failed: {response['error']}")
        result = response.get("result")
        if not isinstance(result, dict):
            raise ClientError("MCP tools/call result must be an object")
        return result

    def _call(self, method: str, params: dict[str, Any], timeout_seconds: float | None = None) -> dict[str, Any]:
        request_id = self._next_id
        self._next_id += 1
        timeout = timeout_seconds if timeout_seconds is not None else self.timeout_seconds
        deadline = time.monotonic() + timeout
        self._post_json({"jsonrpc": "2.0", "id": request_id, "method": method, "params": params}, timeout)
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ClientError(f"MCP request timed out: {method}")
            if not self.errors.empty():
                raise ClientError(self.errors.get_nowait())
            try:
                payload = self.messages.get(timeout=min(1.0, remaining))
            except queue.Empty:
                continue
            if payload.get("id") == request_id:
                return payload

    def _post_json(self, payload: dict[str, Any], timeout_seconds: float | None = None) -> None:
        if not self.endpoint_url:
            raise ClientError("MCP endpoint is not initialized")
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        request = urllib.request.Request(
            self.endpoint_url,
            data=body,
            headers={"Content-Type": "application/json", "Accept": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(request, timeout=timeout_seconds or self.timeout_seconds) as response:
            response.read()

    def _reader_loop(self) -> None:
        assert self._response is not None
        event_type = "message"
        data_lines: list[str] = []
        try:
            for raw_line in self._response:
                line = raw_line.decode("utf-8", errors="replace").rstrip("\r\n")
                if not line:
                    self._dispatch_event(event_type, data_lines)
                    event_type = "message"
                    data_lines = []
                    continue
                if line.startswith(":"):
                    continue
                field, _, value = line.partition(":")
                value = value.lstrip(" ")
                if field == "event":
                    event_type = value or "message"
                elif field == "data":
                    data_lines.append(value)
            self._dispatch_event(event_type, data_lines)
        except Exception as exc:
            self.errors.put(f"MCP SSE read failed: {exc}")
            self.endpoint_ready.set()

    def _dispatch_event(self, event_type: str, data_lines: list[str]) -> None:
        if not data_lines:
            return
        data = "\n".join(data_lines)
        if event_type == "endpoint":
            self.endpoint_url = urllib.parse.urljoin(self.sse_url, data)
            self.endpoint_ready.set()
            return
        try:
            payload = json.loads(data)
        except json.JSONDecodeError:
            return
        if isinstance(payload, dict):
            self.messages.put(payload)


def parse_tool_result(result: dict[str, Any]) -> tuple[bool, str, dict[str, Any] | None]:
    texts: list[str] = []
    payload_object: dict[str, Any] | None = None
    for item in result.get("content", []):
        if not isinstance(item, dict):
            continue
        text = item.get("text")
        if isinstance(text, str):
            texts.append(text)
            try:
                payload = json.loads(text)
            except json.JSONDecodeError:
                continue
            if isinstance(payload, dict):
                payload_object = payload
                if payload.get("success") is False:
                    return False, _string(payload.get("message") or payload.get("error")) or text, payload_object
                if payload.get("success") is True:
                    return True, _string(payload.get("message")) or text, payload_object
    if result.get("isError") is True:
        return False, "\n".join(texts) or "MCP tool returned isError=true", payload_object
    return True, "\n".join(texts), payload_object


def load_json_object(path: Path) -> dict[str, Any]:
    payload = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(payload, dict):
        raise ClientError(f"{path} must contain a JSON object")
    return payload


def _required_string(value: Any, field_name: str) -> str:
    text = _string(value)
    if not text:
        raise ClientError(f"{field_name} is required")
    return text


def _string(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, str):
        return value.strip()
    return str(value).strip()


def _truthy(value: Any) -> bool:
    if isinstance(value, bool):
        return value
    return _string(value).lower() in {"1", "true", "yes", "on"}


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
