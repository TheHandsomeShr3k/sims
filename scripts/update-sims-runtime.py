#!/usr/bin/env python3
"""Update only the compatibility library and Info.plist of a verified 1.130 profile.

Keeps the published native binaries, content inventory and iPad configuration.
Does not use game data, sign an application or build a full IPA.
"""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
MAIN_130 = '43a6ea85b917ee2d93b4952f7ee895a2d257fa86e64e9d16f8f5a84d0491c0dd'


def sha(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--profile', type=Path, default=ROOT / 'ProfileAssets/Sims4')
    parser.add_argument('--shim', required=True, type=Path)
    args = parser.parse_args()
    profile, shim = args.profile.resolve(), args.shim.resolve()
    metadata = json.loads((profile / 'profile.json').read_text())
    provenance = json.loads((profile / 'provenance.json').read_text())
    build = json.loads((shim.parent / 'build-report.json').read_text())
    archive = profile / 'runtime.zip'
    assert metadata['supportedGameVersion'] == '1.130.60.1230'
    assert metadata['runtimeVersion'] in ('1.37', '1.38'), 'Expected published 1.37 input'
    assert sha(archive) == metadata['runtimeArchiveSHA256'] == provenance['runtime_archive_sha256']
    assert build['version'] == '1.38' and build['exit_code'] == build['warnings'] == build['dyld_validation_exit_code'] == 0
    assert build['source_sha256'] == sha(ROOT / 'RuntimeSource/SimsCompat.m')
    assert build['dylib_sha256'] == sha(shim)
    assert 'PortCompanion.h' in build['headers_sha256']
    for name, digest in build['headers_sha256'].items():
        assert Path(name).name == name and sha(ROOT / 'RuntimeSource' / name) == digest
    with tempfile.TemporaryDirectory(prefix='sims-profile-', dir=profile.parent) as temp:
        stage = Path(temp)
        with zipfile.ZipFile(archive) as source:
            assert source.testzip() is None
            names = source.namelist()
            assert len(names) == len(set(names))
            assert all(not Path(name).is_absolute() and '..' not in Path(name).parts and '\\' not in name for name in names)
            source.extractall(stage)
        app = stage / 'Payload/TheSims4.app'
        assert sha(app / 'TheSims4') == MAIN_130
        for name, digest in provenance['native_files'].items():
            expected = provenance['shim_sha256'] if name == 'Frameworks/SimsCompat.dylib' else digest
            assert sha(app / name) == expected, f'Native input changed: {name}'
        validation = stage / 'native-validation.json'
        subprocess.run([sys.executable, str(ROOT / 'RuntimeSource/test-native-130.py'), '--main', str(app / 'TheSims4'), '--report', str(validation)], check=True, stdout=subprocess.DEVNULL)
        report = json.loads(validation.read_text())
        assert report['static_validation_passed'] is True
        new_archive = stage / 'runtime.zip'
        with zipfile.ZipFile(archive) as source, zipfile.ZipFile(new_archive, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=6) as target:
            for entry in source.infolist():
                data = source.read(entry)
                if entry.filename == 'Payload/TheSims4.app/Info.plist':
                    info = plistlib.loads(data)
                    assert info['UIDeviceFamily'] == [1, 2]
                    info.update(CFBundleShortVersionString='1.38', CFBundleVersion='1.38', SimsCompanionSettings=True)
                    data = plistlib.dumps(info, fmt=plistlib.FMT_XML, sort_keys=False)
                elif entry.filename == 'Payload/TheSims4.app/Frameworks/SimsCompat.dylib':
                    data = shim.read_bytes()
                target.writestr(entry, data)
        with zipfile.ZipFile(new_archive) as result:
            assert result.testzip() is None
            size = sum(item.file_size for item in result.infolist() if not item.is_dir())
        previous = dict(runtime=metadata['runtimeVersion'], archive_sha256=metadata['runtimeArchiveSHA256'], provenance_sha256=sha(profile / 'provenance.json'))
        metadata.update(runtimeVersion='1.38', runtimeArchiveSHA256=sha(new_archive), runtimeUncompressedBytes=size)
        provenance.update(runtime_version='1.38', previous_profile=previous, runtime_archive_sha256=sha(new_archive), shim_sha256=sha(shim),
                          shim_build_sha256=sha(shim.parent / 'build-report.json'), native_validation_sha256=sha(validation), device_test=False)
        provenance['native_files']['Frameworks/SimsCompat.dylib'] = sha(shim)
        # Build outputs are published only after validation; these are repository
        # assets, never a live game installation or user data.
        new_archive.replace(archive)
        (profile / 'profile.json').write_text(json.dumps(metadata, indent=2) + '\n')
        (profile / 'provenance.json').write_text(json.dumps(provenance, indent=2) + '\n')
        print(json.dumps(dict(runtime='1.38', archive_bytes=archive.stat().st_size, guards=report['guards'], changed=['Info.plist', 'Frameworks/SimsCompat.dylib']), indent=2))


if __name__ == '__main__':
    main()
