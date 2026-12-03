#!/usr/bin/env python3
"""Resolve and verify the latest stable VSIX from the official release channel."""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import urllib.request
import zipfile

REPOSITORY = '14kkkkkk/firmware-test-release'
PLUGIN_ID = 'firmware-team.firmware-test-agent'


def version(value):
    if not re.fullmatch(r'\d+\.\d+\.\d+', value):
        raise ValueError('invalid stable plugin version')
    return tuple(int(part) for part in value.split('.'))


def download(url):
    if not url.startswith(('https://api.github.com/repos/' + REPOSITORY + '/',
                           'https://github.com/' + REPOSITORY + '/releases/download/')):
        raise ValueError('unexpected release URL')
    request = urllib.request.Request(url, headers={'User-Agent': 'firmware-test-agent'})
    with urllib.request.urlopen(request, timeout=30) as response:
        return response.read(100 * 1024 * 1024)


def checked(data, name, sums):
    expected = f'{hashlib.sha256(data).hexdigest()}  {name}'
    if expected not in sums.splitlines():
        raise ValueError('release checksum mismatch: ' + name)
    return data


def stable(cache, installed, fetch=download):
    cache.mkdir(parents=True, exist_ok=True)
    release = json.loads(fetch(f'https://api.github.com/repos/{REPOSITORY}/releases/latest'))
    if release['draft'] or release['prerelease']:
        raise ValueError('expected stable release')
    assets = {entry['name']: entry['browser_download_url'] for entry in release['assets']}
    sums = fetch(assets['SHA256SUMS']).decode()
    manifest = json.loads(checked(fetch(assets['RELEASE.json']), 'RELEASE.json', sums))
    plugin = manifest['plugin']
    if plugin['repository'] != '14kkkkkk/firmware-test-plugin' or plugin['tag'] != 'v' + plugin['version']:
        raise ValueError('unexpected plugin identity')
    version(plugin['version'])
    result = {'version': plugin['version'], 'tag': plugin['tag'], 'release': release['tag_name'],
              'checkedAt': datetime.datetime.now(datetime.timezone.utc).isoformat(), 'update': False}
    if installed and version(installed) >= version(plugin['version']):
        return result
    names = [name for name in assets if name.endswith('.vsix')]
    if len(names) != 1:
        raise ValueError('expected exactly one VSIX')
    name = names[0]
    if Path(name).name != name:
        raise ValueError('unsafe VSIX filename')
    data = checked(fetch(assets[name]), name, sums)
    with tempfile.NamedTemporaryFile(dir=cache, suffix='.vsix') as temporary:
        temporary.write(data)
        temporary.flush()
        with zipfile.ZipFile(temporary.name) as archive:
            package = json.loads(archive.read('extension/package.json'))
        if (package['publisher'] + '.' + package['name'] != PLUGIN_ID
                or package['version'] != plugin['version']):
            raise ValueError('VSIX manifest differs from release')
        destination = cache / name
        shutil.copyfile(temporary.name, destination)
    return {**result, 'update': True, 'path': str(destination.resolve())}


def installed_version(code):
    output = subprocess.check_output([code, '--list-extensions', '--show-versions'], text=True)
    for line in output.splitlines():
        name, _, current = line.partition('@')
        if name.lower() == PLUGIN_ID:
            return current.strip()
    return ''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cache', type=Path, default=Path.home() / '.cache/firmware-test-plugin')
    parser.add_argument('--installed', default='')
    parser.add_argument('--json', action='store_true')
    parser.add_argument('--status', action='store_true')
    args = parser.parse_args()
    code = None if args.json else shutil.which('code')
    if not args.json and not code:
        raise ValueError('请在目标 VS Code 窗口终端运行；Remote-SSH 使用远端窗口。')
    current = args.installed if args.json else installed_version(code)
    result = stable(args.cache, current)
    if args.json:
        print(json.dumps(result))
        return
    print(f"已安装 {current or '无'} · 最新稳定插件 {result['tag']} · 发布 {result['release']}")
    if result['update'] and not args.status:
        subprocess.run([code, '--install-extension', result['path'], '--force'], check=True)
        if installed_version(code) != result['version']:
            raise ValueError('目标扩展主机报告的安装版本不一致')
        print('安装完成，请在目标窗口执行 Developer: Reload Window。')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, zipfile.BadZipFile, subprocess.SubprocessError) as error:
        raise SystemExit(str(error))
