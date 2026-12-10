#!/usr/bin/env python3
"""Package the built app and a bounded source tree without local metadata."""
import argparse
import os
from pathlib import Path
import plistlib
import stat
import zipfile

ROOT = Path(__file__).resolve().parents[1]

def add_path(archive, path, name):
    info = path.lstat()
    if stat.S_ISLNK(info.st_mode):
        entry = zipfile.ZipInfo(name)
        entry.create_system = 3
        entry.external_attr = (stat.S_IFLNK | 0o777) << 16
        archive.writestr(entry, os.readlink(path).encode('utf-8'))
    elif path.is_dir():
        archive.write(path, name.rstrip('/') + '/')
        for child in sorted(path.iterdir()):
            if child.name in {'.DS_Store', '__pycache__'}:
                continue
            add_path(archive, child, name.rstrip('/') + '/' + child.name)
    else:
        archive.write(path, name)

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, default=ROOT / 'dist/sims.app')
    parser.add_argument('--output', type=Path, default=ROOT.parent)
    parser.add_argument('--source-only', action='store_true', help='Package source after generating the release manifest')
    args = parser.parse_args()
    app = args.app.resolve()
    with (app / 'Contents/Info.plist').open('rb') as stream:
        info = plistlib.load(stream)
    if info.get('CFBundleIdentifier') != 'dev.porttoios.mac':
        raise SystemExit('Not a sims. application bundle')
    version = info['CFBundleShortVersionString']
    args.output.mkdir(parents=True, exist_ok=True)
    app_zip = args.output / f'sims-{version}-macOS.zip'
    source_zip = args.output / 'sims-Quellcode.zip'
    outputs = (source_zip,) if args.source_only else (app_zip, source_zip)
    for path in outputs:
        if path.exists():
            raise SystemExit(f'Output already exists: {path.name}')
    if not args.source_only:
        with zipfile.ZipFile(app_zip, 'x', compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
            add_path(archive, app, 'sims.app')
    with zipfile.ZipFile(source_zip, 'x', compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
        for item in [ROOT / 'Package.swift', ROOT / 'CURRENT_STATUS.md', *sorted(ROOT.glob('README*.md'))]:
            add_path(archive, item, 'sims-source/' + item.name)
        for folder in ('Sources', 'Tests', 'ProfileAssets', 'ResourceAssets', 'Release', 'docs'):
            add_path(archive, ROOT / folder, 'sims-source/' + folder)
        for folder, suffixes in [('scripts', {'.py', '.sh', '.swift'}), ('RuntimeSource', {'.py', '.h', '.m', '.patch', '.md'})]:
            for item in sorted((ROOT / folder).iterdir()):
                if item.is_file() and item.suffix in suffixes:
                    add_path(archive, item, 'sims-source/' + folder + '/' + item.name)
        add_path(archive, ROOT / 'scripts/controller-runtime', 'sims-source/scripts/controller-runtime')
        add_path(archive, ROOT / 'RuntimeSource/Frozen-1.31/SimsCompat.m', 'sims-source/RuntimeSource/Frozen-1.31/SimsCompat.m')
    for path in outputs:
        with zipfile.ZipFile(path) as archive:
            if archive.testzip() is not None:
                raise SystemExit(f'Invalid archive: {path.name}')
        print(f'{path.name}: {path.stat().st_size} bytes')

if __name__ == '__main__':
    main()
