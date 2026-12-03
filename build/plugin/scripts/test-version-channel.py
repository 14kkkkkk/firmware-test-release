"""Offline integrity and independent plugin update regression checks."""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
import zipfile

MEDIA = Path(__file__).resolve().parents[1] / 'media'


def load(name):
    spec = importlib.util.spec_from_file_location(name, MEDIA / (name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


skill = load('skill_channel')
release = load('release_channel')


class ChannelTests(unittest.TestCase):
    def test_upgrade_checksum_and_never_downgrade(self):
        payload = io.BytesIO()
        with zipfile.ZipFile(payload, 'w') as archive:
            archive.writestr('extension/package.json', json.dumps({
                'publisher': 'firmware-team', 'name': 'firmware-test-agent', 'version': '2.1.0'}))
        files = {'plugin.vsix': payload.getvalue(), 'RELEASE.json': json.dumps({'plugin': {
            'repository': '14kkkkkk/firmware-test-plugin', 'tag': 'v2.1.0', 'version': '2.1.0'}}).encode()}
        files['SHA256SUMS'] = ''.join(f'{hashlib.sha256(data).hexdigest()}  {name}\n'
                                     for name, data in files.items()).encode()
        info = {'draft': False, 'prerelease': False, 'tag_name': 'test-v0.4', 'assets': [
            {'name': name, 'browser_download_url': name} for name in files]}
        def fetch(url):
            return json.dumps(info).encode() if url.endswith('/latest') else files[url]
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp)
            result = release.stable(cache, '2.0.0', fetch)
            self.assertTrue(result['update'])
            self.assertEqual(Path(result['path']).read_bytes(), payload.getvalue())
            for installed in ('2.1.0', '2.2.0'):
                self.assertFalse(release.stable(cache, installed, fetch)['update'])
            files['plugin.vsix'] += b'corrupt'
            with self.assertRaisesRegex(ValueError, 'checksum'):
                release.stable(cache, '2.0.0', fetch)
            self.assertEqual(Path(result['path']).read_bytes(), payload.getvalue())
            info['prerelease'] = True
            with self.assertRaises(ValueError):
                release.stable(cache, '', fetch)

    def test_git_cache_offline_tamper_and_workspace_isolation(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            repo = base / 'remote'
            repo.mkdir()
            skill.git(repo, 'init', '-q')
            for tag, commit in [('v0.3', 'a' * 40), ('v0.4', 'b' * 40)]:
                (repo / 'scripts').mkdir(exist_ok=True)
                (repo / 'scripts/firmware-test-task.sh').write_text('#!/bin/sh\n')
                (repo / 'scripts/procedure-runner.py').write_text('print(\'[ {"id": "' + tag + '"} ]\')\n')
                (repo / 'OPENCODE.md').write_text(tag)
                (repo / '.gitignore').write_text('tmp/\n')
                (repo / 'skill-version.json').write_text(json.dumps({
                    'tag': tag, 'commit': commit, 'procedures': [tag]}))
                files = [p for p in repo.rglob('*') if p.is_file() and '.git' not in p.parts and p.name != 'SHA256SUMS']
                (repo / 'SHA256SUMS').write_text(''.join(
                    f'{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.relative_to(repo)}\n' for p in sorted(files)))
                skill.git(repo, 'add', '.')
                skill.git(repo, '-c', 'user.name=test', '-c', 'user.email=test@localhost', 'commit', '-qm', tag)
                skill.git(repo, 'tag', 'skill-' + tag)
            anchor = base / 'inputs'
            anchor.mkdir()
            (anchor / '.mcp.json').write_text('{}')
            cache = base / 'cache'
            entries = skill.versions(cache, remote=str(repo))['versions']
            self.assertEqual(len(entries), 2)
            old = skill.prepare(cache, 'v0.3', anchor)
            new = skill.prepare(cache, 'v0.4', anchor)
            self.assertNotEqual(old['root'], new['root'])
            run = Path(old['root']) / 'tmp'
            run.mkdir()
            (run / 'evidence').write_text('retained')
            self.assertEqual(skill.prepare(cache, 'v0.3', anchor)['root'], old['root'])
            self.assertEqual((run / 'evidence').read_text(), 'retained')
            self.assertTrue(skill.versions(cache, remote=str(base / 'absent'))['error'])
            other = base / 'another-workspace'
            skill.versions(other, remote=str(repo))
            self.assertNotEqual(skill.prepare(other, 'v0.3', anchor)['root'], old['root'])
            (Path(new['root']) / 'scripts/firmware-test-task.sh').write_text('modified')
            with self.assertRaises(ValueError):
                skill.prepare(cache, 'v0.4', anchor)
            self.assertEqual(skill.prepare(cache, 'v0.3', anchor)['commit'], 'a' * 40)


if __name__ == '__main__':
    unittest.main()
