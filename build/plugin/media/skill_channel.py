#!/usr/bin/env python3
"""Fetch immutable public Skill tags and prepare isolated, verified runtimes."""
import argparse
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

REMOTE = 'https://github.com/14kkkkkk/firmware-test-release.git'
TAG = re.compile(r'v\d+(?:\.\d+){1,2}')


def git(root, *args):
    return subprocess.check_output(
        ['git', '-C', str(root), '-c', 'core.hooksPath=/dev/null', *args],
        stderr=subprocess.PIPE, timeout=40,
        env={**os.environ, 'GIT_TERMINAL_PROMPT': '0'},
    ).decode().strip()


def read_json(path):
    return json.loads(path.read_text())


def write_json(path, data):
    temporary = path.with_suffix('.new')
    temporary.write_text(json.dumps(data, ensure_ascii=False, indent=2) + '\n')
    temporary.replace(path)


def metadata(cache, tag):
    if not TAG.fullmatch(tag):
        raise ValueError('invalid Skill tag')
    ref = 'refs/tags/skill-' + tag
    data = json.loads(git(cache / 'git', 'show', ref + ':skill-version.json'))
    if data['tag'] != tag or not re.fullmatch('[0-9a-f]{40}', data['commit']):
        raise ValueError('invalid Skill source identity')
    data['snapshot'] = git(cache / 'git', 'rev-parse', ref + '^{commit}')
    data['cached'] = (cache / 'versions' / data['snapshot']).is_dir()
    return data


def versions(cache, refresh=True, remote=REMOTE):
    bare = cache / 'git'
    cache.mkdir(parents=True, exist_ok=True)
    if not bare.exists():
        git(cache, 'init', '--bare', str(bare))
    status_path = cache / 'fetch.json'
    status = read_json(status_path) if status_path.exists() else {}
    error = None
    if refresh:
        try:
            # No force: previously seen tags may never be moved by an update.
            git(bare, 'fetch', '--atomic', '--no-tags', remote,
                'refs/tags/skill-v*:refs/tags/skill-v*')
            status = {'checkedAt': datetime.datetime.now(datetime.timezone.utc).isoformat()}
            write_json(status_path, status)
        except (OSError, subprocess.SubprocessError):
            error = '无法刷新远端 tag，显示本地版本。'
    tags = git(bare, 'tag', '--list', 'skill-v*').splitlines()
    entries = [metadata(cache, name[len('skill-'):]) for name in tags]
    entries.sort(key=lambda x: tuple(int(n) for n in x['tag'][1:].split('.')), reverse=True)
    return {**status, 'error': error, 'versions': entries}


def verify(root, snapshot):
    if git(root, 'rev-parse', 'HEAD') != snapshot or git(root, 'status', '--porcelain', '--untracked-files=no'):
        raise ValueError('Skill 缓存中的受控文件已更改，请恢复文件后重试。')
    tracked = set(git(root, 'ls-files').splitlines())
    checked = set()
    for line in (root / 'SHA256SUMS').read_text().splitlines():
        digest, name = line.split('  ', 1)
        file = root / name
        if (Path(name).is_absolute() or '..' in Path(name).parts or name in checked
                or file.is_symlink() or not file.is_file()
                or not file.resolve().is_relative_to(root.resolve())
                or hashlib.sha256(file.read_bytes()).hexdigest() != digest):
            raise ValueError('Skill 文件校验失败')
        checked.add(name)
    if tracked != checked | {'SHA256SUMS'}:
        raise ValueError('Skill 校验清单不完整')
    for name in ('scripts/firmware-test-task.sh', 'scripts/procedure-runner.py', 'OPENCODE.md'):
        if name not in checked:
            raise ValueError('Skill 缺少必要运行文件')


def link_inputs(root, anchor):
    # User files stay at their original paths. Each runtime owns its outputs.
    for name in ('.mcp.json', '.venv', 'firmware', 'config', 'inputs'):
        source = anchor / name
        target = root / name
        if name == 'inputs':
            source = anchor
        if (source.exists() or name == 'firmware') and not target.exists() and not target.is_symlink():
            target.symlink_to(source, target_is_directory=source.is_dir() or name == 'firmware')
    # Copy native config so relative Skill discovery resolves inside this version.
    # Refresh it from the user's original file before each run, preserving permissions.
    for name in ('opencode.json', 'opencode.jsonc'):
        source = anchor / name
        target = root / name
        if source.is_file():
            text = source.read_text().replace('".claude/skills"', json.dumps(str(root / '.claude/skills')))
            temporary = root / (name + '.new')
            descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(descriptor, 'w') as handle:
                handle.write(text)
            temporary.replace(target)
        elif target.is_file() or target.is_symlink():
            target.unlink()
    source_dir = anchor / 'ddr_testfile' 
    if source_dir.is_dir():
        for source in source_dir.iterdir():
            target = root / 'ddr_testfile' / source.name
            if not target.exists() and not target.is_symlink():
                target.symlink_to(source, target_is_directory=source.is_dir())


def prepare(cache, tag, anchor):
    info = metadata(cache, tag)
    destination = cache / 'versions' / info['snapshot']
    destination.parent.mkdir(exist_ok=True)
    if not destination.exists():
        with tempfile.TemporaryDirectory(prefix='.prepare-', dir=destination.parent) as temporary:
            root = Path(temporary) / 'runtime'
            git(cache, 'clone', '--no-checkout', '--no-hardlinks', str(cache / 'git'), str(root))
            git(root, 'checkout', '--detach', info['snapshot'])
            verify(root, info['snapshot'])
            root.rename(destination)
    verify(destination, info['snapshot'])
    link_inputs(destination, anchor)
    result = subprocess.run(['python3', str(destination / 'scripts/procedure-runner.py'), 'catalog'],
                            cwd=destination, capture_output=True, text=True, timeout=20, check=True)
    actual = sorted(p['id'] for p in json.loads(result.stdout))
    if actual != info['procedures']:
        raise ValueError('Skill 流程清单与发布信息不一致')
    return {**info, 'root': str(destination), 'cached': True}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['list', 'prepare'])
    parser.add_argument('--cache', type=Path, required=True)
    parser.add_argument('--anchor', type=Path)
    parser.add_argument('--tag')
    parser.add_argument('--offline', action='store_true')
    args = parser.parse_args()
    cache = args.cache.resolve()
    cache.mkdir(parents=True, exist_ok=True)
    with (cache / 'operation.lock').open('w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.command == 'list':
            result = versions(cache, not args.offline)
        else:
            if not args.anchor or not args.tag:
                parser.error('prepare requires --anchor and --tag')
            result = prepare(cache, args.tag, args.anchor.resolve())
        print(json.dumps(result, ensure_ascii=False))


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        raise SystemExit(str(error))
