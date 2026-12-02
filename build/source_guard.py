#!/usr/bin/env python3
"""Build and validate a tester repository from pinned Git commits; never push.

Usage: python3 scripts/build_tester_release.py --version test-v0.2
Output defaults to ignored _delivery/firmware-test-release. Existing output is
never overwritten. Failure leaves the previous release untouched.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
SKILL = "skills/firmware-test-skill"
PLUGIN = "plugins/firmware-agent-vscode"
RUNTIME_SKILLS = {
    "firmware-test-orchestrator", "ddr-stream-test", "auto-reboot-test",
    "board-farm-resource", "raspberry-pi-firmware-test", "bmc-firmware-test", "vega",
}
ENV = {"PATH": "/usr/bin:/bin", "PYTHONDONTWRITEBYTECODE": "1", "LANG": "C.UTF-8", "npm_config_registry": "https://registry.npmjs.org"}
SECRET = re.compile(
    rb"-----BEGIN (?:[A-Z]+ )?PRIVATE KEY-----|AKIA[0-9A-Z]{16}|"
    rb"(?:gh[pousr]_[A-Za-z0-9]{30,}|sk-[A-Za-z0-9_-]{32,})|"
    rb"https?://[^\s/\"<>]+:[^\s/\"<>]+@|"
    rb"(?i:(?:password|api_key|apiKey|access_token)\s*[\"']?\s*[:=]\s*[\"'][^\"'\s$<{]{12,}[\"'])"
)


def run(argv, cwd, env=None):
    result = subprocess.run(argv, cwd=cwd, env=env, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=600)
    if result.returncode:
        # Do not echo arbitrary build output (it may contain a credential).
        with tempfile.NamedTemporaryFile(prefix="release-gate-", suffix=".log", delete=False) as log:
            log.write(result.stdout)
        raise RuntimeError(f"gate failed: {' '.join(map(str, argv[:4]))} (exit {result.returncode}); private log: {log.name}")
    return result.stdout


def git(repo, *args):
    return run(["git", "-C", str(repo), *args], ROOT).decode().strip()


def pins():
    result = {"parent": git(ROOT, "rev-parse", "HEAD")}
    for name in (SKILL, PLUGIN):
        if git(ROOT / name, "diff", "HEAD", "--"):
            raise ValueError(f"commit tracked changes before release: {name}")
        head = git(ROOT / name, "rev-parse", "HEAD")
        if git(ROOT, "rev-parse", f"HEAD:{name}") != head:
            raise ValueError(f"parent commit must pin component HEAD: {name}")
        result[name] = head
    if git(ROOT, "diff", "HEAD", "--", ".", ":(exclude)skills/firmware-test-skill"):
        raise ValueError("commit parent changes before release")
    for name in ("build_tester_release.py", "release_user_setup.py"):
        committed = run(["git", "show", f"HEAD:scripts/{name}"], ROOT)
        if committed != (ROOT / "scripts" / name).read_bytes():
            raise ValueError(f"release tooling must be committed: {name}")
    return result


def export(repo, commit, target, select):
    """Only regular blobs selected from the exact Git tree, never the worktree."""
    tree = run(["git", "ls-tree", "-rz", "--full-tree", commit], repo)
    paths = []
    for entry in tree.split(b"\0"):
        if not entry:
            continue
        meta, raw = entry.split(b"\t", 1)
        name = raw.decode()
        if not select(name):
            continue
        mode = meta.split()[0]
        if mode not in (b"100644", b"100755"):
            raise ValueError(f"non-regular export entry: {name}")
        path = target / name
        if Path(name).is_absolute() or ".." in Path(name).parts:
            raise ValueError("unsafe Git tree path")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(run(["git", "show", f"{commit}:{name}"], repo))
        path.chmod(0o755 if mode == b"100755" else 0o644)
        paths.append(name)
    return paths


def runtime_file(name):
    p = Path(name)
    if name in {"AGENTS.md", "OPENCODE.md", "opencode.json", "requirements.txt",
                "ddr_testfile/ddr-einj.sh", "ddr_testfile/stream-test.elf"}:
        return True
    if p.parts[0] in {"scripts", "procedures", "schemas"}:
        return True
    if name.startswith(".claude/agents/"):
        return p.name in {"requirement-planner.md", "runtime-contract-planner.md",
                          "hardware-runtime-operator.md", "contract-qa.md"}
    if name.startswith(".claude/skills/") and len(p.parts) >= 4:
        return p.parts[2] in RUNTIME_SKILLS and (
            p.name == "SKILL.md" or p.name.endswith(".example.json") or p.suffix == ".md")
    return False


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n")


def scan(directory):
    count = 0
    for path in directory.rglob("*"):
        name = path.relative_to(directory).as_posix()
        if path.is_symlink():
            raise ValueError(f"symlink in release: {name}")
        if not path.is_file():
            continue
        if any(part in {".git", ".swarm", ".claude-flow", "__pycache__", "firmware", "runs"}
               for part in Path(name).parts) or "/xlsx/" in name:
            raise ValueError(f"forbidden release path: {name}")
        if path.suffix in {".bin", ".log", ".jsonl", ".xlsx", ".db", ".pyc"} or path.name == ".mcp.json":
            raise ValueError(f"runtime data/config in release: {name}")
        if SECRET.search(path.read_bytes()):
            raise ValueError(f"possible credential in release: {name} (value withheld)")
        count += 1
    return count


def seed_npm_cache(lockfile, cache):
    """Copy only integrity-addressed tarballs; never mutate the user's cache."""
    source = Path.home() / ".npm/_cacache/content-v2"
    for package in json.loads(lockfile.read_text())["packages"].values():
        integrity = package.get("integrity", "").split()[0:1]
        if not integrity:
            continue
        algorithm, encoded = integrity[0].split("-", 1)
        digest = base64.b64decode(encoded).hex()
        relative = Path(algorithm) / digest[:2] / digest[2:4] / digest[4:]
        src = source / relative
        if src.is_file():
            dst = cache / "_cacache/content-v2" / relative
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src, dst)


def validate_runtime(runtime, tests, workbook, home):
    shutil.copytree(tests, runtime / "tests")
    # Historical workbook is used solely as an isolated regression fixture.
    shutil.copyfile(workbook, runtime / "ddr_testfile/addr_map_get_results.xlsx")
    env = {**ENV, "HOME": str(home)}
    runner = (
        "import socket,sys,unittest; "
        "socket.socket.connect=lambda *a,**k: (_ for _ in ()).throw(RuntimeError('offline gate')); "
        "s=unittest.defaultTestLoader.discover(sys.argv[1]); "
        "r=unittest.TextTestRunner(verbosity=1).run(s); "
        "sys.exit(not r.wasSuccessful() or bool(r.skipped))"
    )
    output = run(["/usr/bin/python3", "-c", runner, str(runtime / "tests")], home, env)
    shutil.rmtree(runtime / "tests")
    (runtime / "ddr_testfile/addr_map_get_results.xlsx").unlink()
    return output.decode()


def plugin_info(commit):
    manifest = json.loads(run(["git", "show", f"{commit}:package.json"], ROOT / PLUGIN))
    plugin_version = manifest["version"]
    plugin_tag = "v" + plugin_version
    if plugin_tag not in git(ROOT / PLUGIN, "tag", "--points-at", commit).splitlines():
        raise ValueError(f"plugin tag {plugin_tag} must point to the pinned plugin commit")
    return {"repository": "14kkkkkk/firmware-test-plugin", "tag": plugin_tag,
                      "version": plugin_version, "commit": commit}


def build(version, destination):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", version):
        raise ValueError("version must be a simple tag/file label")
    destination = destination.absolute()
    if destination.exists() or destination.is_symlink():
        raise ValueError("output already exists; use a new directory")
    sources = pins()
    plugin_release = plugin_info(sources[PLUGIN])
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="tester-build-") as tmp, \
            tempfile.TemporaryDirectory(prefix=".release-", dir=destination.parent) as staging:
        work, release = Path(tmp), Path(staging) / "repository"
        release.mkdir()
        home = work / "home"
        home.mkdir()
        runtime, plugin, fixture = release / "firmware-agent-skills", work / "plugin", work / "fixtures"
        print("Exporting pinned source trees", flush=True)
        exported = export(ROOT / SKILL, sources[SKILL], runtime, runtime_file)
        export(ROOT / SKILL, sources[SKILL], fixture,
               lambda n: n.startswith("tests/") or n == "ddr_testfile/addr_map_get_results.xlsx")
        export(ROOT / PLUGIN, sources[PLUGIN], plugin,
               lambda n: n.startswith(("src/", "scripts/", "media/")) or n in {
                   "package.json", "package-lock.json", "tsconfig.json", ".vscodeignore", "README.md", "USER_GUIDE.zh-CN.md"})
        export(ROOT, sources["parent"], release, lambda n: n in {"scripts/release_user_setup.py", "scripts/install_plugin.py"})
        config = json.loads((runtime / "opencode.json").read_text())
        config["permission"]["skill"].pop("xlsx", None)
        (runtime / "opencode.json").unlink()
        write_json(runtime / "opencode.json.example", config)
        package = json.loads((runtime / "procedures/einj-addr-map/procedure.json").read_text())
        package["parameters"]["xlsx_path"] = {"type": "path", "required": True}
        write_json(runtime / "procedures/einj-addr-map/procedure.json", package)
        (runtime / "requirements.txt").write_text("PyYAML>=6.0,<7\npyserial>=3.5,<4\n")
        (release / ".gitignore").write_text(
            "firmware-agent-skills/opencode.json\nfirmware-agent-skills/.mcp.json\n"
            "**/.venv/\n**/__pycache__/\n**/tmp/\n**/ret/\n**/runs/\n**/reports/\n"
            "**/firmware/\n**/*.log\n**/*.jsonl\n**/*.xlsx\n**/place.json\n")
        export(ROOT / PLUGIN, sources[PLUGIN], release / "build/plugin",
               lambda n: n.startswith(("src/", "scripts/", "media/")) or n in {
                   "package.json", "package-lock.json", "tsconfig.json", ".vscodeignore", "README.md", "USER_GUIDE.zh-CN.md"})
        export(ROOT / SKILL, sources[SKILL], release / "build/runtime-source",
               lambda n: n.startswith("tests/"))
        (release / "build/runtime-source/tests").rename(release / "build/runtime-tests")
        (release / "build/runtime-source").rmdir()
        for original, target in (("scripts/tester_release_ci.py", "build/tester_release_ci.py"),
                                 ("scripts/build_tester_release.py", "build/source_guard.py"),
                                 ("config/tester-release-workflow.yml", ".github/workflows/release.yml")):
            output = release / target
            output.parent.mkdir(parents=True, exist_ok=True)
            output.write_bytes(run(["git", "show", f"{sources['parent']}:{original}"], ROOT))
        shutil.copyfile(plugin / "USER_GUIDE.zh-CN.md", release / "USER_GUIDE.zh-CN.md")
        developer_readme = run(["git", "show", f"{sources['parent']}:README.md"], ROOT).decode()
        flowchart = developer_readme.split("## 开发、使用与版本回退", 1)[1].split("```mermaid", 1)[1].split("```", 1)[0]
        (release / "README.md").write_text(user_readme(version, plugin_release) + "\n```mermaid" + flowchart + "```\n")
        checks = {}
        npm, node = shutil.which("npm"), shutil.which("node")
        if not npm or not node:
            raise ValueError("Node.js and npm required for isolated VSIX build")
        env = {**ENV, "PATH": str(Path(node).parent) + ":" + ENV["PATH"],
               "HOME": str(home), "npm_config_cache": str(work / "npm-cache")}
        print("Installing locked npm dependencies in temporary directory", flush=True)
        seed_npm_cache(plugin / "package-lock.json", work / "npm-cache")
        run([npm, "ci", "--prefer-offline", "--ignore-scripts", "--no-audit", "--no-fund"], plugin, env)
        checks["npm_ci"] = "locked dependencies; lifecycle scripts disabled"
        for script in ("check-prompt-presets.js", "check-mcp-cleanup.js"):
            run([node, "scripts/" + script], plugin, env)
        run([str(plugin / "node_modules/.bin/tsc"), "--noEmit", "-p", "."], plugin, env)
        run([npm, "run", "compile"], plugin, env)
        checks["plugin"] = "TypeScript, prompt persistence, MCP cleanup and compile passed"
        # Production dependency audit is a separate gate and requires registry access.
        print("Auditing production dependencies", flush=True)
        audit = run([npm, "audit", "--omit=dev", "--audit-level=high", "--json"], plugin, env)
        checks["npm_audit"] = json.loads(audit)
        dist = release / "dist"
        dist.mkdir()
        vsix = dist / f"firmware-test-agent-{version}.vsix"
        run([str(plugin / "node_modules/.bin/vsce"), "package", "--allow-missing-repository",
             "--skip-license", "--out", str(vsix)], plugin, env)
        with zipfile.ZipFile(vsix) as archive:
            names = archive.namelist()
            if "extension/out/extension.js" not in names or any(
                    n.startswith(("extension/src/", "extension/.git/", "extension/.claude/")) for n in names):
                raise ValueError("invalid VSIX contents")
            for name in names:
                if SECRET.search(archive.read(name)):
                    raise ValueError(f"possible credential in VSIX member: {name}")
        checks["vsix"] = {"files": len(names), "bytes": vsix.stat().st_size}
        print("Checking extracted runtime (mock hardware only)", flush=True)
        checks["runtime"] = validate_runtime(runtime, fixture / "tests",
                  fixture / "ddr_testfile/addr_map_get_results.xlsx", home)
        tooling = work / "tooling"
        export(ROOT, sources["parent"], tooling, lambda n: n.startswith(("scripts/", "tests/")))
        run(["/usr/bin/python3", "-m", "unittest", "discover", "-s", "tests", "-v"], tooling,
            {**ENV, "HOME": str(home)})
        run(["/usr/bin/python3", "scripts/board-farm-mcp.py", "--dry-run-tool-request", "preview",
             "--selector-json", '{"transport_type":"raspberry_pi","board":"example"}'], runtime,
            {**ENV, "HOME": str(home)})
        checks["setup_and_dry_run"] = "release-tool tests and offline MCP request passed"
        for shell in runtime.rglob("*.sh"):
            run(["bash", "-n", str(shell)], home, ENV)
        checks["shell_syntax"] = "passed"
        run(["/usr/bin/python3", "build/tester_release_ci.py", "validate"], release,
            {**ENV, "HOME": str(home)})
        checks["independent_ci_runtime"] = "full suite passed with synthetic workbook"
        checks["credential_scan_files"] = scan(release)
        write_json(release / "RELEASE.json", {
            "version": version, "sources": sources, "plugin": plugin_release,
            "runtime_export_paths": exported,
            "transformations": ["remove restricted xlsx skill permission", "generate endpoint-free config example",
                                "EINJ requires user-supplied workbook", "declare PyYAML and pyserial"],
            "excluded": ["firmware", "credentials", "run outputs", "historical workbook", "restricted xlsx skill"],
            "validation": checks, "hardware_validation": "not performed; offline mocks only",
            "release_workflow": ".github/workflows/release.yml",
        })
        scan(release)  # Include the provenance and captured test evidence in the scan.
        checksums = []
        for path in sorted(p for p in release.rglob("*") if p.is_file()):
            checksums.append(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.relative_to(release).as_posix()}")
        (release / "SHA256SUMS").write_text("\n".join(checksums) + "\n")
        # Git metadata is created only after every gate passed. No remote is set.
        git(release, "init", "-b", "main")
        git(release, "add", "--all")
        git(release, "-c", "user.name=Firmware Release", "-c", "user.email=release@localhost",
            "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "commit", "-m", f"Release {version}")
        git(release, "-c", "tag.gpgSign=false", "tag", version)
        # Rename on the same filesystem: failed candidates never replace an old release.
        release.rename(destination)
    print(f"Validated local release: {destination}\nTag: {version}\nNo remote configured or pushed.")


def user_readme(version, plugin_release):
    return f"""# Firmware Test 用户版 {version}

本工作区 tag 为 `{version}`，配套插件仓 `{plugin_release['repository']}` 的 tag 为 `{plugin_release['tag']}`（VS Code 扩展版本 `{plugin_release['version']}`）。在目标 VS Code 窗口的终端操作，Remote-SSH 用户在远端窗口运行。

第一次使用时 clone 一次，已有 clone 从 `git fetch --tags` 开始。安装脚本会显示插件 tag 和已安装版本，校验仓内 VSIX，按需安装、升级或降级。只查看状态可加 `--status`。若过去手动安装过相同版本号的其他构建，可加 `--force` 重装。

```bash
git clone https://github.com/14kkkkkk/firmware-test-release.git
cd firmware-test-release
git fetch --tags
git tag --list 'test-v*' --sort=-v:refname
git switch --detach {version}
python3 scripts/install_plugin.py
```

升级或回退时先结束当前测试并确认资源已释放，再切到目标 tag，运行同一安装命令。若插件已更换，按提示重新加载窗口。历史 tag `test-v0.2` 早于安装脚本，在仓库根目录执行以下命令，可使用新版脚本读取旧 tag 的配套信息并安装旧版插件。

```bash
git switch --detach test-v0.2
git show test-v0.3:scripts/install_plugin.py | python3 -
```

首次配置测试环境时执行下面的命令。
安装 VS Code >=1.85、OpenCode CLI 并完成 provider 登录；本地需要 Python >=3.10、
Bash、OpenSSH、setsid、timeout，以及 sshpass 或 expect。

```bash
sha256sum -c SHA256SUMS
python3 -m venv firmware-agent-skills/.venv
firmware-agent-skills/.venv/bin/pip install -r firmware-agent-skills/requirements.txt
python3 scripts/release_user_setup.py configure --board-farm-url https://board-farm.example.com/sse
firmware-agent-skills/.venv/bin/python scripts/release_user_setup.py check
```

将示例 MCP 地址替换为管理员提供的地址。配置脚本同时生成执行和资源释放配置；
两者均为本地文件，不提交。打开本仓目录，插件会识别 `firmware-agent-skills/`。
使用教程见 USER_GUIDE.zh-CN.md；硬件流程以 firmware-agent-skills/OPENCODE.md 为准。

请自行提供固件、当前拓扑和本次测试参数。未附带固件、凭据、历史测试数据或预确认文件。
EINJ 需要通过 `xlsx_path` 参数提供自己的 sheet3 工作簿；不含通用 xlsx Skill
或 LibreOffice 重算功能。DDR 默认附带 stream-test.elf 工作负载，架构兼容性须在 DUT 上核实。
树莓派/控制服务器还需按所选流程具备串口、刷写和传输工具；离线检查不验证远端条件。

先生成方案，经用户确认后才允许申请板卡和操作硬件。连接信息来自本次 Board Farm
reserve 响应。停止或清空后应核对关机和资源释放结果。实际硬件尚未在本版本验收。

RELEASE.json 记录源码提交和离线验证；SHA256SUMS 覆盖用户文件。
工作区 tag 和插件 tag 的对应关系记录在 RELEASE.json 的 plugin 字段。
仓库 main 分支自动测试；推送 test-v* 或 v* tag 后，GitHub Actions 从源码运行完整离线回归、
编译插件、审计依赖并构建全新的安装包，全部通过才创建 Release。测试用户无需自行打包。
第三方依赖许可保留在 VSIX 内。
"""


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True)
    parser.add_argument("--output", type=Path, default=ROOT / "_delivery/firmware-test-release")
    args = parser.parse_args()
    try:
        build(args.version, args.output)
    except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as exc:
        parser.exit(2, f"error: {exc}\n")
