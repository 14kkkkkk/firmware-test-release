#!/usr/bin/env python3
"""Validate and assemble downloads in the independent release repository."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]


def validate():
    with tempfile.TemporaryDirectory(prefix="release-ci-") as directory:
        temporary = Path(directory)
        runtime = temporary / "runtime"
        shutil.copytree(ROOT / "firmware-agent-skills", runtime)
        shutil.copytree(ROOT / "build/runtime-tests", runtime / "tests")
        # Synthetic fixture only: no historical workbook or test data is shipped.
        with zipfile.ZipFile(runtime / "ddr_testfile/addr_map_get_results.xlsx", "w") as workbook:
            for sheet in range(1, 4):
                workbook.writestr(f"xl/worksheets/sheet{sheet}.xml",
                                  '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData/></worksheet>')
        environment = {"PATH": "/usr/bin:/bin", "HOME": str(temporary),
                       "LANG": "C.UTF-8", "PYTHONDONTWRITEBYTECODE": "1"}
        runner = (
            "import socket,sys,unittest; "
            "socket.socket.connect=lambda *a,**k: (_ for _ in ()).throw(RuntimeError('offline gate')); "
            "s=unittest.defaultTestLoader.discover(sys.argv[1]); "
            "r=unittest.TextTestRunner(verbosity=1).run(s); "
            "sys.exit(not r.wasSuccessful() or bool(r.skipped))"
        )
        subprocess.run(["/usr/bin/python3", "-c", runner, str(runtime / "tests")],
                       cwd=temporary, env=environment, check=True, timeout=600)
        for script in runtime.rglob("*.sh"):
            subprocess.run(["bash", "-n", str(script)], check=True)


def package(version):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", version):
        raise ValueError("invalid release tag")
    spec = importlib.util.spec_from_file_location("guard", ROOT / "build/source_guard.py")
    guard = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(guard)
    assets = ROOT / "release-assets"
    vsix = assets / f"firmware-test-agent-{version}.vsix"
    with zipfile.ZipFile(vsix) as archive:
        if "extension/out/extension.js" not in archive.namelist():
            raise ValueError("missing VSIX entrypoint")
        for name in archive.namelist():
            if name.startswith(("extension/src/", "extension/.git/", "extension/.claude/")):
                raise ValueError("development files in VSIX")
            if guard.SECRET.search(archive.read(name)):
                raise ValueError(f"possible credential in VSIX member: {name}")
    with tempfile.TemporaryDirectory(prefix="release-package-") as directory:
        delivery = Path(directory) / f"firmware-test-{version}"
        delivery.mkdir()
        shutil.copytree(ROOT / "firmware-agent-skills", delivery / "firmware-agent-skills")
        (delivery / "scripts").mkdir()
        shutil.copyfile(ROOT / "scripts/release_user_setup.py", delivery / "scripts/release_user_setup.py")
        shutil.copy2(ROOT / "scripts/install_plugin.py", delivery / "scripts/install_plugin.py")
        shutil.copy2(ROOT / "scripts/release_channel.py", delivery / "scripts/release_channel.py")
        (delivery / "dist").mkdir()
        shutil.copyfile(vsix, delivery / "dist" / vsix.name)
        for name in ("README.md", "USER_GUIDE.zh-CN.md", ".gitignore"):
            shutil.copyfile(ROOT / name, delivery / name)
        audit = json.loads((assets / "npm-audit.json").read_text())
        if audit.get("error") or audit["metadata"]["vulnerabilities"]["high"] or audit["metadata"]["vulnerabilities"]["critical"]:
            raise ValueError("production dependency audit did not pass")
        source = json.loads((ROOT / "RELEASE.json").read_text())
        receipt = {"version": version, "source_commit": os.environ.get("GITHUB_SHA"),
                   "original_source_commits": source["sources"], "plugin": source["plugin"],
                   "workflow_run": os.environ.get("GITHUB_RUN_ID"),
                   "validation": {"runtime": "full offline suite passed with synthetic fixture",
                                  "plugin": "TypeScript, regression checks and fresh VSIX build passed",
                                  "npm_audit": audit},
                   "hardware_validation": "not performed"}
        (delivery / "RELEASE.json").write_text(json.dumps(receipt, indent=2) + "\n")
        guard.scan(delivery)
        sums = [f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.relative_to(delivery).as_posix()}"
                for p in sorted(delivery.rglob("*")) if p.is_file()]
        (delivery / "SHA256SUMS").write_text("\n".join(sums) + "\n")
        bundle = assets / f"firmware-test-{version}-linux.tar.gz"
        with tarfile.open(bundle, "w:gz") as archive:
            archive.add(delivery, arcname=delivery.name)
        shutil.copyfile(delivery / "RELEASE.json", assets / "RELEASE.json")
    downloads = [vsix, bundle, assets / "RELEASE.json"]
    (assets / "SHA256SUMS").write_text("".join(
        f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n" for p in downloads))


if __name__ == "__main__":
    if sys.argv[1:] == ["validate"]:
        validate()
    elif len(sys.argv) == 3 and sys.argv[1] == "package":
        package(sys.argv[2])
    else:
        raise SystemExit("usage: tester_release_ci.py validate | package TAG")
