#!/usr/bin/env python3
"""Sample only the isolated opt-in QA process when its own latency probe stalls."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import time
import unicodedata

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--configuration', choices=('debug', 'release'), default='debug')
parser.add_argument('--source', type=Path, required=True)
parser.add_argument('--output', type=Path, required=True)
parser.add_argument('--activate', action='store_true', help='Request foreground activation once the QA window exists')
args = parser.parse_args()
root = Path(__file__).resolve().parent.parent
output = args.output.resolve()
output.mkdir(parents=True, exist_ok=True)
assert not (output / 'native').exists(), 'Preserve the previous run; use fresh output'
expected = str(output / 'qa-host/NativeQA.app/Contents/MacOS/Runner')
normalize = lambda s: unicodedata.normalize('NFC', s)
records = []
seen = set()
activation = None

with (output / 'profile-launch.log').open('w') as stream:
    process = subprocess.Popen([sys.executable, str(root / 'scripts/run-external-native-host.py'),
        '--configuration', args.configuration, '--source', str(args.source), '--output', str(output)],
        cwd=root, stdout=stream, stderr=subprocess.STDOUT)
    while process.poll() is None:
        if args.activate and activation is None and (output / 'native/native-phase.json').exists():
            activation = subprocess.run(['/usr/bin/open', '-a', str(output / 'qa-host/NativeQA.app')]).returncode
        probes = []
        for filename, kind in [('native-stall.json', 'main_queue'), ('native-phase.json', 'directory_open')]:
            path = output / 'native' / filename
            try:
                value = json.loads(path.read_text())
            except (OSError, ValueError):
                continue
            if kind == 'directory_open':
                if value['phase'] != 'open_folder' or time.monotonic() - value['startedUptime'] < 2:
                    continue
                key = (kind, value['startedUptime'])
            else:
                if time.monotonic() - value['observedUptime'] > 1:
                    continue
                key = (kind, value['id'])
            if key not in seen:
                probes.append((key, kind, value))
        for key, kind, value in probes:
            seen.add(key)
            if len(records) >= 24:
                continue
            pid = int(value['pid'])
            try:
                command = subprocess.check_output(['ps', '-ww', '-p', str(pid), '-o', 'command='], text=True).strip()
            except subprocess.CalledProcessError:
                continue
            if not normalize(command).startswith(normalize(expected) + ' ') or ' -XCTest ' not in command:
                continue
            number = len(records) + 1
            target = output / f'stall-{number:02d}-{kind}.txt'
            with (output / f'stall-{number:02d}-sampler.log').open('w') as log:
                result = subprocess.run(['sample', str(pid), '1', '3', '-file', str(target)],
                    stdout=log, stderr=subprocess.STDOUT)
            records.append({'kind': kind, 'phase': value['phase'], 'signal': value,
                            'sample': target.name, 'sampleExitCode': result.returncode})
        time.sleep(0.02)
    code = process.wait()
(output / 'samples.json').write_text(json.dumps({'exitCode': code, 'activationRequestExitCode': activation,
    'samples': records}, indent=2) + '\n')
print(json.dumps({'exitCode': code, 'samples': len(records)}))
sys.exit(code)
