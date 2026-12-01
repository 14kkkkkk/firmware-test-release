from __future__ import annotations

from pathlib import Path
from typing import Any

from .model import PackageValidationError, load_package


def discover_procedures(root: str | Path) -> dict[str, dict[str, Any]]:
    catalog: dict[str, dict[str, Any]] = {}
    procedure_root = Path(root)
    if not procedure_root.is_dir():
        return catalog
    for package_path in sorted(procedure_root.glob("*/procedure.json")):
        package = load_package(package_path)
        package_id = package["id"]
        if package_id in catalog:
            raise PackageValidationError(f"duplicate procedure id: {package_id}")
        catalog[package_id] = {
            "id": package_id,
            "workflow": package["workflow"],
            "test_name": package["test_name"],
            "description": package.get("description", ""),
            "path": str(package_path.resolve()),
            "requires": package.get("requires", []),
            "parameters": package.get("parameters", {}),
        }
    return catalog
