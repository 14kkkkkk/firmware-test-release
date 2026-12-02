#!/usr/bin/env python3
"""Show or install the VS Code extension paired with this tester checkout."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import zipfile

PLUGIN_REPO = '14kkkkkk/firmware-test-plugin'
PLUGIN_ID = 'firmware-team.firmware-test-agent'
# The immutable test-v0.2 manifest predates plugin tag metadata.
LEGACY = ('test-v0.2', '21690619c530898d0fe13eca08d5121545b4562c')


def target(root):
    release = json.loads((root / 'RELEASE.json').read_text())
    suite = release['version']
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', suite):
        raise ValueError('invalid workspace tag')
    plugin = release.get('plugin')
    if plugin is None and (suite, release.get('sources', {}).get('plugins/firmware-agent-vscode')) == LEGACY:
        plugin = {'repository': PLUGIN_REPO, 'tag': 'v2.0.0', 'version': '2.0.0'}
    if not plugin or plugin['repository'] != PLUGIN_REPO:
        raise ValueError('missing plugin release information')
    version = plugin['version']
    if plugin['tag'] != 'v' + version:
        raise ValueError('plugin tag and extension version disagree')
    path = root / 'dist' / f'firmware-test-agent-{suite}.vsix'
    checksum = hashlib.sha256(path.read_bytes()).hexdigest()
    if f'{checksum}  dist/{path.name}' not in (root / 'SHA256SUMS').read_text().splitlines():
        raise ValueError(f'VSIX checksum mismatch: {path.name}')
    with zipfile.ZipFile(path) as archive:
        manifest = json.loads(archive.read('extension/package.json'))
    if manifest['publisher'] + '.' + manifest['name'] != PLUGIN_ID or manifest['version'] != version:
        raise ValueError('VSIX does not match the selected plugin release')
    return suite, plugin, path


def installed_version(code):
    output = subprocess.check_output([code, '--list-extensions', '--show-versions'], text=True)
    for line in output.splitlines():
        name, sep, version = line.strip().partition('@')
        if sep and name.lower() == PLUGIN_ID:
            return version
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--status', action='store_true', help='仅显示配套版本和安装状态')
    parser.add_argument('--force', action='store_true', help='重新安装同版本的 VSIX')
    args = parser.parse_args()
    # Reading the script from Git also works on older tags that lack this file.
    root = Path.cwd() if __file__ == '<stdin>' else Path(__file__).resolve().parents[1]
    suite, plugin, vsix = target(root)
    print(f"工作区 {suite} · 插件仓 {plugin['repository']} · 插件 tag {plugin['tag']}", flush=True)
    code = shutil.which('code')
    if not code:
        raise ValueError('找不到 code。请在目标 VS Code 窗口的终端运行，Remote-SSH 请使用远端窗口。')
    installed = installed_version(code)
    print(f"当前已安装 {installed or '无'} · 需要 {plugin['version']}", flush=True)
    if installed == plugin['version'] and not args.force:
        print('插件版本匹配，可以继续使用当前工作区。')
        return
    if args.status:
        print('需要安装当前 tag 配套的 VSIX。')
        return
    subprocess.run([code, '--install-extension', str(vsix), '--force'], check=True)
    if installed_version(code) != plugin['version']:
        raise ValueError('VS Code 报告的版本与目标不一致，请检查目标扩展主机。')
    print('插件安装完成，请在目标窗口执行 Developer: Reload Window。')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, zipfile.BadZipFile, subprocess.CalledProcessError) as exc:
        sys.exit(f'error: {exc}')
