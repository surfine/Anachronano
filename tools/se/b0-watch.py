# SPDX-License-Identifier: MIT
"""Collect a USB B0 run. Never launch under a debugger: it can change JIT access."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def watch(root, timeout=900, interval=8):
    helper = root / 'b0-usb'
    deadline = time.monotonic() + timeout
    previous = {}
    while time.monotonic() < deadline:
        with tempfile.TemporaryDirectory(dir=root) as folder:
            subprocess.run([helper, 'status'], cwd=folder, check=True, timeout=30)
            states = {}
            for engine in ('jit', 'tcti'):
                path = Path(folder) / f'b0-{engine}.json'
                if path.exists():
                    data = json.loads(path.read_bytes())
                    if data['backend'] != engine:
                        raise ValueError('wrong backend')
                    state = data['status']
                    if state not in ('boot', 'idle', 'swipe', 'review screenshots',
                                     'interrupted', 'home timeout', 'lost home',
                                     'settings not opened', 'gesture unconfirmed'):
                        raise ValueError('unexpected status')
                    states[engine] = state
        if states != previous:
            print(states, flush=True)
            previous = states
        if any(v not in ('boot', 'idle', 'swipe', 'review screenshots') for v in states.values()):
            break
        if states.get('tcti') == 'review screenshots':
            break
        time.sleep(interval)
    folder = tempfile.mkdtemp(prefix='results.', dir=root)
    print('output=' + folder, flush=True)
    subprocess.run([helper, 'collect'], cwd=folder, check=True, timeout=60)
    for engine in ('jit', 'tcti'):
        if previous.get(engine) != 'review screenshots':
            raise SystemExit('Incomplete B0 pair')
        for page in ('home', 'page2', 'settings', 'scrolled'):
            if not (Path(folder) / f'b0-{engine}-{page}.png').is_file():
                raise SystemExit('Missing screenshot')
    print('Both runs collected. Review screenshots before reporting.')


if __name__ == '__main__':
    watch(Path(sys.argv[1]).resolve())
