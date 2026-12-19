#!/usr/bin/env python3
"""Exercise every photo mark at four overview sizes in a foreground AppKit window.

Run swift test -c release first to prepare the testable Swift module. Supply one
or more read-only media directories, each with at least 12 stills. Video files
are optional. The report lists counts and formats without original filenames.
"""
import argparse
import collections
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def build_host(host):
    release = (ROOT / '.build/release').resolve()
    manifest = release / 'ImageViewer.product/Objects.LinkFileList'
    if not manifest.exists() or not (release / 'ImageViewerPackageTests.xctest').exists():
        raise SystemExit('Run swift test -c release first')
    objects = shlex.split(manifest.read_text())
    frameworks = re.findall(r'\.linkedFramework\("([^"]+)"', (ROOT / 'Package.swift').read_text())
    subprocess.run([
        'xcrun', 'swiftc', '-parse-as-library', '-O', '-I', release / 'Modules',
        '-Xcc', f'-fmodule-map-file={release}/CAlmaengCore.build/module.modulemap',
        '-I', ROOT / 'Sources/CAlmaengCore/include', ROOT / 'scripts/overview-classification-host.swift',
        *objects, '-L', ROOT / '.build/rust/lib', '-lalmeng_core',
        *(item for name in frameworks for item in ('-framework', name)), '-o', host
    ], cwd=ROOT, check=True)


def inventory(source):
    return collections.Counter(p.suffix.lower() for p in source.iterdir() if not p.name.startswith('.'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folders', type=Path, nargs='+')
    parser.add_argument('--output', type=Path, required=True, help='Fresh directory inside output/')
    args = parser.parse_args()
    output = args.output.resolve()
    sources = [p.resolve() for p in args.folders]
    if ROOT / 'output' not in output.parents or output.exists():
        parser.error('Use a fresh directory inside output/')
    for source in sources:
        if not source.is_dir() or source in output.parents:
            parser.error('Use mounted sources separate from the output directory')
    output.mkdir(parents=True)
    with tempfile.TemporaryDirectory(prefix='overview-qa-') as temp:
        host = Path(temp) / 'OverviewChecks'
        build_host(host)
        for index, source in enumerate(sources):
            folder = output / str(index)
            folder.mkdir()
            counts = inventory(source)
            (folder / 'counts.json').write_text(json.dumps(counts, sort_keys=True))
            print(index, 'directory entries', sum(counts.values()), flush=True)
            subprocess.run([host], cwd=ROOT, check=True, timeout=360, env=dict(
                os.environ, IMAGEVIEWER_EXTERNAL_SOURCE=str(source), IMAGEVIEWER_EXTERNAL_OUTPUT=str(folder)))
            if inventory(source) != counts:
                raise RuntimeError('Directory counts changed while testing')
            rows = json.loads((folder / 'grid.json').read_text())
            sizes = {row['size'] for row in rows if row['tag'] == 'start'}
            covered = {(row['tag'].lower(), row['size']) for row in rows if 'formats' in row}
            if len(sizes) != 4 or covered != {(key, size) for size in sizes for key in '1234qwerasdf'}:
                raise RuntimeError('Incomplete classification and size coverage')
            print(index, len(covered), 'mark/size pairs passed', flush=True)


if __name__ == '__main__':
    main()
