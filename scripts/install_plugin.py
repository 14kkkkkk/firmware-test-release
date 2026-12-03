#!/usr/bin/env python3
"""Install the latest stable plugin independently of the selected Skill tag."""
import runpy
from pathlib import Path

root = Path(__file__).resolve().parent
helper = root / 'release_channel.py'
if not helper.exists():
    helper = root.parent / 'plugins/firmware-agent-vscode/media/release_channel.py'
runpy.run_path(str(helper), run_name='__main__')
