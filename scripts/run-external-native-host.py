#!/usr/bin/env python3
"""Launch the opt-in native XCTest through LaunchServices in its own QA app.

A plain command-line xctest can remain in another/noninteractive Space. Keep
the real activity/occlusion inputs; never bypass the app's visibility governor.
Build the requested test configuration first. Sources are read only.
"""
import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--configuration', choices=('debug', 'release'), default='release')
    parser.add_argument('--minimum-files', type=int, default=50000)
    parser.add_argument('--return-input-check', action='store_true', help='Post an immediate native arrow during overview return')
    parser.add_argument('--validation-on-main', action='store_true', help='Retain v1 full-list oracle on the main thread for comparison')
    parser.add_argument('--test-case', choices=('large-photo', 'deep-layout'), default='large-photo')
    parser.add_argument('--source', type=Path, default=os.environ.get('IMAGEVIEWER_EXTERNAL_SOURCE'))
    parser.add_argument('--output', type=Path, default=os.environ.get('IMAGEVIEWER_EXTERNAL_OUTPUT'))
    args = parser.parse_args()
    if not args.source or not args.output:
        parser.error('Explicit source and output directories are required')
    root = Path(__file__).resolve().parent.parent
    source, output = args.source.resolve(), args.output.resolve()
    if not source.is_dir() or output == source or source in output.parents or output in source.parents:
        parser.error('Use a mounted source and a separate output directory')
    report_directory = output / 'native'
    report = report_directory / 'native-report.json'
    if report_directory.exists():
        parser.error('Preserve the previous native result; use a fresh output directory')
    report_directory.mkdir(parents=True)
    platform = Path(subprocess.check_output(['xcrun', '--show-sdk-platform-path'], text=True).strip())
    runner = Path(subprocess.check_output(['xcrun', '--find', 'xctest'], text=True).strip())
    binary = Path(subprocess.check_output(['swift', 'build', '--disable-sandbox', '-c',
        args.configuration, '--show-bin-path'], cwd=root, text=True).strip())
    bundle = binary / 'ImageViewerPackageTests.xctest'
    if not bundle.is_dir():
        parser.error('Build the test bundle before launching the native host')
    app = output / 'qa-host' / 'NativeQA.app'
    contents = app / 'Contents'
    (contents / 'MacOS').mkdir(parents=True)
    shutil.copy2(runner, contents / 'MacOS/Runner')
    info = plistlib.loads((root / 'Packaging/Info.plist').read_bytes())
    (contents / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'org.openimageviewer.ExternalNativeQA',
        'CFBundleExecutable': 'Runner', 'CFBundlePackageType': 'APPL',
        'CFBundleName': '알맹Re 품질 검사', 'CFBundleDevelopmentRegion': 'ko',
        'CFBundleVersion': info['CFBundleVersion'],
        'CFBundleShortVersionString': info['CFBundleShortVersionString'],
        'CFBundleLocalizations': info['CFBundleLocalizations'],
        'LSUIElement': False, 'NSPrincipalClass': 'NSApplication',
    }))
    shutil.copytree(root / 'Sources/ImageViewer/Resources', contents / 'Resources')
    # Snapshot the test bundle before launching: XCTest's bundle discovery must
    # not walk a live SwiftPM build directory or race a subsequent compilation.
    private_bundle = contents / 'PlugIns' / bundle.name
    shutil.copytree(bundle, private_bundle)
    bundle = private_bundle
    subprocess.run(['codesign', '--force', '--deep', '--sign', '-', str(app)], check=True)
    variables = {
        'IMAGEVIEWER_NATIVE_MIN_FILES': str(args.minimum_files),
        'IMAGEVIEWER_QA_RETURN_INPUT': '1' if args.return_input_check else '0',
        'IMAGEVIEWER_QA_VALIDATE_ON_MAIN': '1' if args.validation_on_main else '0',
        'IMAGEVIEWER_EXTERNAL_NATIVE': '1', 'IMAGEVIEWER_EXTERNAL_SOURCE': str(source),
        'IMAGEVIEWER_EXTERNAL_OUTPUT': str(report_directory),
        'IMAGEVIEWER_QUERY_PROFILE': '1',
        'IMAGEVIEWER_QA_TEST_CASE': args.test_case,
        'DYLD_FRAMEWORK_PATH': ':'.join(str(platform / 'Developer/Library' / p)
            for p in ('Frameworks', 'PrivateFrameworks')),
        'DYLD_LIBRARY_PATH': str(platform / 'Developer/usr/lib'),
    }
    log = output / 'native.log'
    command = ['/usr/bin/open', '-n', '-W', '--stdout', str(log), '--stderr', str(log)]
    for key, value in variables.items():
        command += ['--env', key + '=' + value]
    selector = ('ImageViewerTests.ExternalLargePhotoNativeHostTests/testLargeFolderNativeRoundtrip'
        if args.test_case == 'large-photo' else
        'ImageViewerTests.OverviewFilterRevealTimingTests/testNaturalDeepFilterResizeKeepsNativeImagesAdmitted')
    command += [str(app), '--args', '-XCTest', selector, str(bundle)]
    subprocess.run(command, cwd=root, check=True)
    if args.test_case == 'large-photo':
        passed = report.exists() and json.loads(report.read_text()).get('status') == 'completed'
    else:
        events = []
        text = log.read_text()
        for line in text.splitlines():
            if line.startswith('FILTER_REVEAL_TIMING '):
                events.append(json.loads(line.removeprefix('FILTER_REVEAL_TIMING ')))
        complete = [event for event in events if event.get('phase') == 'complete']
        passed = bool(complete) and all(event.get('failureCount') == 0 for event in complete) and 'failed (' not in text
        report = report_directory / 'deep-layout-report.json'
        report.write_text(json.dumps({'status': 'completed' if passed else 'failed',
            'scope': 'real_RootView_729_synthetic_JPEG_metadata_filter_deep_scroll_resize',
            'events': events}, indent=2) + '\n')
    print(json.dumps({'passed': passed, 'report': str(report)}, ensure_ascii=False))
    return 0 if passed else 1


if __name__ == '__main__':
    sys.exit(main())
