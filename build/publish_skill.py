"""Export one real Skill tag to a verified, standalone public Git tag."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

try:
    import build_tester_release as guard
except ModuleNotFoundError:  # release repository layout
    import source_guard as guard


def build(repo, tag, out):
    if not re.fullmatch(r'v\d+(?:\.\d+){1,2}', tag) or out.exists():
        raise ValueError('expected a numeric Skill tag and a new output directory')
    commit = guard.git(repo, 'rev-parse', '--verify', f'refs/tags/{tag}^{{commit}}')
    # Only publish runtime files previously reviewed in the current release inventory.
    inventory = set(json.loads((Path(__file__).parent / 'skill-files.json').read_text()))
    with tempfile.TemporaryDirectory(dir=out.parent) as tmp:
        export = Path(tmp) / 'snapshot'
        guard.export(repo, commit, export, inventory.__contains__)
        config = json.loads((export / 'opencode.json').read_text())
        config['permission']['skill'].pop('xlsx', None)
        (export / 'opencode.json').unlink()
        guard.write_json(export / 'opencode.json.example', config)
        einj = export / 'procedures/einj-addr-map/procedure.json'
        if einj.exists():
            package = json.loads(einj.read_text())
            package['parameters']['xlsx_path'] = {'type': 'path', 'required': True}
            guard.write_json(einj, package)
        # Export adapter: bind the tagged runtime's evidence to its source identity.
        runner = export / 'scripts/firmware-test-task.sh'
        code = runner.read_text()
        anchor = 'mkdir -p "$WORKDIR_LOCAL"'
        if code.count(anchor) != 1:
            raise ValueError('cannot bind run evidence for this Skill revision')
        runner.write_text(code.replace(anchor, anchor + '\ncp -- "$PROJECT_ROOT/skill-version.json" "$WORKDIR_LOCAL/skill-version.json" || exit 1\nif [[ -f "$PROJECT_ROOT/run-context.json" ]]; then cp -- "$PROJECT_ROOT/run-context.json" "$WORKDIR_LOCAL/run-context.json" || exit 1; fi'))
        for name in ('ssh-server.sh', 'scp-dir-from-server.sh', 'scp-dir-to-server.sh'):
            example = export / 'scripts' / name
            example.write_text(example.read_text().replace('10.31.31.42', '192.0.2.42').replace('/home/ft/ddr-test', '/home/tester/ddr-test'))
        (export / '.gitignore').write_text('tmp/\nret/\nruns/\n.venv/\n__pycache__/\n.mcp.json\nopencode.json\nopencode.jsonc\nrun-context.json\nfirmware/\n')
        python = '/usr/bin/python3'
        env = {**guard.ENV, 'HOME': tmp}
        procedures = json.loads(guard.run([python, 'scripts/procedure-runner.py', 'catalog'], export, env))
        info = {'tag': tag, 'commit': commit, 'date': guard.git(repo, 'log', '-1', '--format=%cs', commit),
                'procedures': sorted(p['id'] for p in procedures)}
        guard.write_json(export / 'skill-version.json', info)
        for script in export.rglob('*.sh'):
            guard.run(['bash', '-n', str(script)], export, env)
        # Exercise the selected package using its own offline mock tests, outside the delivery tree.
        fixture = Path(tmp) / 'verification'
        shutil.copytree(export, fixture)
        guard.export(repo, commit, fixture, lambda n: n.startswith('tests/') or n == 'ddr_testfile/addr_map_get_results.xlsx')
        output = guard.run([python, '-m', 'unittest', 'discover', '-s', str(fixture / 'tests')], fixture, env).decode()
        if not re.search(r'Ran [1-9]\d* tests?', output) or 'skipped=' in output:
            raise ValueError('incomplete offline suite')
        print(re.search(r'Ran [^\n]+', output)[0], flush=True)
        guard.scan(export)
        sums = [f'{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.relative_to(export)}'
                for p in sorted(export.rglob('*')) if p.is_file()]
        (export / 'SHA256SUMS').write_text('\n'.join(sums) + '\n')
        guard.git(export, 'init', '-qb', 'snapshot')
        # git add --force here covers only the checked export in the temporary directory.
        guard.git(export, 'add', '--force', '.')
        timestamp = guard.git(repo, 'log', '-1', '--format=%cI', commit)
        guard.run(['git', '-c', 'user.name=Firmware Release', '-c', 'user.email=release@localhost',
                   '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false', 'commit', '-qm',
                   f'Skill {tag} ({commit})'], export,
                  {**guard.ENV, 'GIT_AUTHOR_DATE': timestamp, 'GIT_COMMITTER_DATE': timestamp})
        guard.git(export, 'tag', 'skill-' + tag)
        export.rename(out)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('repo', type=Path)
    parser.add_argument('tag')
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    build(args.repo.resolve(), args.tag, args.output.resolve())
