#!/usr/bin/env python3
"""Validate runtime output paths without requiring a Git checkout."""
from pathlib import Path
import sys


def validate(project: Path, target: Path) -> None:
    project = project.resolve(strict=True)
    if ".." in target.parts:
        raise ValueError("runtime path must not contain '..'")
    absolute = target.absolute()
    resolved = target.resolve()
    for name in ("tmp", "ret"):
        root = project / name
        if root.is_symlink():
            continue
        if (absolute.is_relative_to(root) and resolved.is_relative_to(root)
                and resolved != root and not target.is_symlink()):
            return
    raise ValueError("runtime path must be below project tmp/ or ret/ (no escaping symlinks)")


if __name__ == "__main__":
    try:
        validate(Path(sys.argv[1]), Path(sys.argv[2]))
    except (ValueError, OSError, RuntimeError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        raise SystemExit(1)
