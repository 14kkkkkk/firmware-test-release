#!/usr/bin/env python3
"""Configure a tester checkout without storing credentials in tracked files."""
from __future__ import annotations

import argparse
import json
import os
import shutil
from pathlib import Path
from urllib.parse import urlsplit


def checked_url(value: str) -> str:
    parsed = urlsplit(value)
    parsed.port  # Validate malformed/out-of-range ports before writing configuration.
    if (parsed.scheme not in {"http", "https"} or not parsed.hostname
            or parsed.username or parsed.password or parsed.query or parsed.fragment
            or not parsed.path.rstrip("/").endswith("/sse")):
        raise ValueError("use an http(s) /sse URL without credentials, query or fragment")
    return value.rstrip("/")


def configure(root: Path, url: str) -> None:
    url = checked_url(url)
    runtime = root / "firmware-agent-skills"
    native_path, legacy_path = runtime / "opencode.json", runtime / ".mcp.json"
    example = runtime / "opencode.json.example"
    if not example.is_file():
        raise ValueError("not a tester release checkout: opencode.json.example is missing")
    if any(p.exists() or p.is_symlink() for p in (native_path, legacy_path)):
        raise ValueError("configuration already exists; back up and remove both files first")
    config = json.loads(example.read_text(encoding="utf-8"))
    config["mcp"] = {"board-farm": {"type": "remote", "url": url, "enabled": True}}
    legacy = {"mcpServers": {"board-farm": {"type": "sse", "url": url}}}
    # Exclusive creation prevents overwriting local configuration or a symlink.
    created = []
    try:
        for path, data in ((native_path, config), (legacy_path, legacy)):
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            created.append(path)
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                json.dump(data, handle, ensure_ascii=False, indent=2)
                handle.write("\n")
    except BaseException:
        for path in created:
            path.unlink(missing_ok=True)
        raise


def check(root: Path) -> dict:
    runtime = root / "firmware-agent-skills"
    errors = []
    required = ("bash", "python3", "opencode", "ssh", "scp", "setsid", "timeout")
    missing = [name for name in required if shutil.which(name) is None]
    if missing:
        errors.append("missing local commands: " + ", ".join(missing))
    try:
        native = json.loads((runtime / "opencode.json").read_text())
        legacy = json.loads((runtime / ".mcp.json").read_text())
        a = checked_url(native["mcp"]["board-farm"]["url"])
        b = checked_url(legacy["mcpServers"]["board-farm"]["url"])
        if a != b:
            errors.append("execution and cleanup MCP endpoints differ")
        if native["mcp"]["board-farm"].get("enabled") is not True:
            errors.append("native Board Farm MCP is not enabled")
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        errors.append("missing or invalid configuration; run configure first")
    for module in ("yaml", "serial"):
        import importlib.util
        if importlib.util.find_spec(module) is None:
            errors.append("missing local Python module: " + module)
    return {"ok": not errors, "errors": errors, "network_requests": 0,
            "note": "Offline preflight only; does not verify provider login, MCP or remote/DUT prerequisites."}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["configure", "check"])
    parser.add_argument("--board-farm-url")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    args = parser.parse_args()
    try:
        if args.command == "configure":
            if not args.board_farm_url:
                parser.error("configure requires --board-farm-url")
            configure(args.root.resolve(), args.board_farm_url)
            print("Created matching local OpenCode and cleanup MCP configurations (0600).")
            return 0
        result = check(args.root.resolve())
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0 if result["ok"] else 2
    except (OSError, ValueError) as exc:
        parser.exit(2, f"error: {exc}\n")


if __name__ == "__main__":
    raise SystemExit(main())
