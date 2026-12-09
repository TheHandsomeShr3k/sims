#!/usr/bin/env python3
"""Create the public whole-app release manifest; never publish or contact GitHub."""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import stat
import subprocess
import zipfile

ROOT = Path(__file__).resolve().parents[1]
REQUIRED = [
    'Contents/Info.plist', 'Contents/MacOS/sims', 'Contents/MacOS/SimsUpdateInstaller',
    'Contents/Resources/MacModes/controller/sims4_modes',
    'Contents/Resources/Sims4/profile.json', 'Contents/Resources/Sims4/runtime.zip',
    'Contents/Resources/Sims4/SimsPackManifest.json',
]

def sha(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()

def safe_name(name):
    return (bool(name) and len(name.encode('utf-8')) < 4096 and not name.startswith('/')
            and '\\' not in name and ':' not in name
            and all(part not in ('', '.', '..') for part in name.split('/'))
            and all(ord(c) >= 32 and ord(c) != 127 for c in name))

def inventory(app):
    result = {}
    folded = set()
    total = 0
    for directory, folders, files in os.walk(app, followlinks=False):
        for name in sorted(folders + files):
            path = Path(directory) / name
            relative = path.relative_to(app).as_posix()
            if not safe_name(relative) or relative.lower() in folded:
                raise ValueError('Unsafe or ambiguous bundle path')
            folded.add(relative)
            item = path.lstat()
            if stat.S_ISLNK(item.st_mode):
                target = os.readlink(path)
                if (not target or target.startswith('/') or '\\' in target or ':' in target
                        or any(ord(c) < 32 or ord(c) == 127 for c in target)):
                    raise ValueError('Unsafe bundle link')
                resolved = path.resolve(strict=True)
                if not resolved.is_relative_to(app):
                    raise ValueError('Bundle link leaves the app')
                payload = target.encode('utf-8')
                if len(payload) > 1024:
                    raise ValueError('Oversized bundle link')
                result[relative] = (item.st_mode, len(payload), hashlib.sha256(payload).hexdigest())
            elif stat.S_ISREG(item.st_mode):
                result[relative] = (item.st_mode, item.st_size, sha(path))
                total += item.st_size
            elif stat.S_ISDIR(item.st_mode):
                result[relative] = (item.st_mode, 0, None)
            else:
                raise ValueError('Unsupported bundle entry')
    if len(result) > 50010 or total > 4_294_967_296:
        raise ValueError('Bundle exceeds updater bounds')
    return result

def create_zip(app, archive, records):
    with zipfile.ZipFile(archive, 'x', compression=zipfile.ZIP_DEFLATED, compresslevel=6, allowZip64=False) as output:
        output.write(app, app.name + '/')
        for relative, (mode, _, _) in sorted(records.items()):
            name = app.name + '/' + relative
            path = app / relative
            if stat.S_ISLNK(mode):
                entry = zipfile.ZipInfo(name)
                entry.create_system = 3
                entry.external_attr = (stat.S_IFLNK | stat.S_IMODE(mode)) << 16
                entry.compress_type = zipfile.ZIP_DEFLATED
                output.writestr(entry, os.readlink(path).encode('utf-8'))
            else:
                output.write(path, name + ('/' if stat.S_ISDIR(mode) else ''))

def verify_zip(app, archive, records):
    if archive.is_symlink() or not archive.is_file() or archive.stat().st_size > 1_073_741_824:
        raise ValueError('Archive is not a bounded regular file')
    found = set()
    with zipfile.ZipFile(archive) as source:
        for entry in source.infolist():
            name = entry.filename.rstrip('/')
            if name == app.name and entry.is_dir():
                continue
            prefix = app.name + '/'
            if not name.startswith(prefix):
                raise ValueError('Archive must contain exactly the supplied app')
            relative = name[len(prefix):]
            if not safe_name(relative) or relative in found or relative not in records:
                raise ValueError('Archive inventory mismatch')
            found.add(relative)
            mode, size, expected = records[relative]
            kind = stat.S_IFMT(entry.external_attr >> 16)
            if kind != stat.S_IFMT(mode) or entry.file_size != size:
                raise ValueError('Archive type or size mismatch')
            if expected is not None:
                with source.open(entry) as stream:
                    actual = hashlib.file_digest(stream, 'sha256').hexdigest()
                if actual != expected:
                    raise ValueError('Archive content mismatch')
        if found != set(records):
            raise ValueError('Archive omits app files')

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, default=ROOT / 'dist/sims.app')
    parser.add_argument('--output', type=Path, required=True, help='Directory for sims-update.json and optionally the ZIP')
    parser.add_argument('--archive', type=Path, help='Verify an existing matching app ZIP instead of creating one')
    args = parser.parse_args()
    app = args.app.resolve(strict=True)
    if not app.is_dir() or app.suffix != '.app':
        raise ValueError('App bundle required')
    with (app / 'Contents/Info.plist').open('rb') as stream:
        info = plistlib.load(stream)
    version, minimum = info['CFBundleShortVersionString'], info['LSMinimumSystemVersion']
    build = int(info['CFBundleVersion'])
    if (info.get('CFBundleIdentifier') != 'dev.porttoios.mac' or info.get('CFBundleExecutable') != 'sims'
            or not re.fullmatch(r'[0-9]{1,9}(\.[0-9]{1,9}){0,3}', version)
            or not re.fullmatch(r'[0-9]{1,9}(\.[0-9]{1,9}){0,3}', minimum) or build <= 0):
        raise ValueError('Unsupported app identity or version')
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)], check=True)
    subprocess.run(['/usr/bin/lipo', '-verify_arch', 'arm64', str(app / 'Contents/MacOS/sims')], check=True)
    records = inventory(app)
    required = REQUIRED + sorted(p for p in records if p.startswith('Contents/Resources/MacModes/profiles/') and p.endswith('.json'))
    required += sorted(p for p, (mode, _, _) in records.items() if p.startswith('Contents/Resources/Brand/') and stat.S_ISREG(mode))
    if len(required) > 512 or not any('/MacModes/profiles/' in p for p in required):
        raise ValueError('Missing Mac profile or excessive required-file count')
    if any(p not in records or not stat.S_ISREG(records[p][0]) for p in required):
        raise ValueError('Missing required app component')
    for executable in REQUIRED[1:4]:
        if not records[executable][0] & 0o111:
            raise ValueError('Required executable lacks execution permission')
    profile_path = app / 'Contents/Resources/Sims4/profile.json'
    profile = json.loads(profile_path.read_text(encoding='utf-8'))
    runtime = str(profile['runtimeVersion'])
    if (sha(app / 'Contents/Resources/Sims4/runtime.zip') != profile['runtimeArchiveSHA256']
            or sha(app / 'Contents/Resources/Sims4/SimsPackManifest.json') != profile['manifestSHA256']):
        raise ValueError('Runtime/profile content hash mismatch')
    args.output.mkdir(parents=True, exist_ok=True)
    manifest_path = args.output / 'sims-update.json'
    if manifest_path.exists():
        raise ValueError('Refusing to overwrite an existing manifest')
    archive = args.archive if args.archive is not None else args.output / f'sims-{version}-macOS.zip'
    if args.archive is None:
        create_zip(app, archive, records)
    if not safe_name(archive.name) or not archive.name.endswith('.zip'):
        raise ValueError('Unsupported archive filename')
    verify_zip(app, archive, records)
    # Detect a source change while hashing/packaging, before emitting the descriptor.
    if inventory(app) != records:
        raise ValueError('App changed while packaging')
    component_profiles = {p: records[p][2] for p in required if '/profiles/' in p or p.endswith('/Sims4/profile.json')}
    profile_hash = hashlib.sha256(json.dumps(component_profiles, sort_keys=True, separators=(',', ':')).encode('utf-8')).hexdigest()
    manifest = dict(schema=1, version=version, build=build, bundleIdentifier='dev.porttoios.mac',
                    minimumMacOS=minimum, architecture='arm64', asset=archive.name, sha256=sha(archive),
                    components=dict(app=version, runtime=runtime, profiles='sha256:' + profile_hash,
                                    tools='sha256:' + records['Contents/Resources/MacModes/controller/sims4_modes'][2], fixes=runtime),
                    requiredFiles=sorted(required))
    with manifest_path.open('x', encoding='utf-8', newline='\n') as stream:
        json.dump(manifest, stream, ensure_ascii=False, sort_keys=True, indent=2)
        stream.write('\n')
    print(f'{archive.name}: SHA-256 {manifest["sha256"]}')
    print(f'{manifest_path.name}: build {build}, app {version}, runtime {runtime}')

if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        raise SystemExit(f'Update release preparation failed: {error}')
