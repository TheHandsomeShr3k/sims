"""Build-time notices, provenance and native runtime verification; no game I/O."""
from __future__ import annotations
import hashlib
import importlib.metadata
import json
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import sysconfig


def run(*args):
    return subprocess.check_output([str(a) for a in args], text=True, stderr=subprocess.STDOUT).strip()


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def finalize(controller, project):
    notices = controller / 'LICENSES'
    notices.mkdir(exist_ok=True)
    stdlib = Path(sysconfig.get_path('stdlib'))
    shutil.copy2(stdlib / 'LICENSE.txt', notices / 'Python-LICENSE.txt')
    docs = Path(sys.base_prefix) / 'Resources/English.lproj/Documentation/license.html'
    if not docs.is_file():
        raise SystemExit('Python distribution third-party notices missing: ' + str(docs))
    shutil.copy2(docs, notices / 'Python-third-party-licenses.html')
    for package in ('pyinstaller', 'altgraph', 'macholib', 'packaging', 'pyinstaller-hooks-contrib', 'setuptools'):
        dist = importlib.metadata.distribution(package)
        for entry in dist.files or []:
            if any(x in entry.name.lower() for x in ('license', 'copying')) and dist.locate_file(entry).is_file():
                dest = notices / package / str(entry)
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(dist.locate_file(entry), dest)
    runtime = Path(__file__).resolve().parent
    for filename in ('requirements-build.lock', 'upstream-wheels.json'):
        shutil.copy2(runtime / filename, controller / filename)
    shutil.copytree(runtime / 'LICENSES', notices, dirs_exist_ok=True)
    provenance = {
        'schema': 1, 'python_version': platform.python_version(),
        'python_distribution': 'python.org framework installer',
        'python_framework_sha256': sha(Path(sys.base_prefix) / 'Python'),
        'python_source': 'https://www.python.org/downloads/release/python-3146/',
        'python_original_signer': 'Developer ID Application: Python Software Foundation (BMM5U3QVKW)',
        'pyinstaller_version': importlib.metadata.version('pyinstaller'),
        'architecture': 'arm64', 'build_os': run('/usr/bin/sw_vers', '-productVersion'),
        'deployment_target': '12.0',
        'compatibility_note': 'Mach-O targets are checked against 12.0. Runtime execution is verified only on the build OS; macOS 12 through 26 require separate device testing.',
        'reproduction': 'CPython 3.14.6 python.org framework; Xcode Command Line Tools; run scripts/build-controller.sh. Build dependencies are wheel-hash pinned. Signed binary hashes may vary across toolchain/host versions.',
        'controller_source_sha256': {str(p.relative_to(project)): sha(p) for p in sorted((project/'scripts').glob('*.py'))},
        'zstandard_license': {'source': 'https://raw.githubusercontent.com/facebook/zstd/v1.5.7/LICENSE',
                              'sha256': sha(runtime/'LICENSES/Zstandard-1.5.7-LICENSE.txt')},
        'liblzma_license': {'source': 'https://raw.githubusercontent.com/tukaani-project/xz/v5.2.3/COPYING',
                           'sha256': sha(runtime/'LICENSES/XZ-5.2.3-COPYING.txt')},
    }
    (controller / 'build-provenance.json').write_text(json.dumps(provenance, indent=2) + '\n')


def inspect(controller, report_path):
    rows = []
    for path in sorted(controller.rglob('*')):
        if not path.is_file() or path.is_symlink():
            continue
        with path.open('rb') as f:
            magic = f.read(4)
        if magic not in (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf'):
            continue
        architectures = run('/usr/bin/lipo', '-archs', path)
        if architectures != 'arm64':
            raise SystemExit('Non-arm64 runtime binary: ' + str(path))
        commands = run('/usr/bin/otool', '-l', path)
        minimums = []
        for chunk in commands.split('Load command '):
            if 'LC_BUILD_VERSION' in chunk:
                minimums.extend(re.findall(r'\bminos\s+(\d+(?:\.\d+)+)', chunk))
            elif 'LC_VERSION_MIN_MACOSX' in chunk:
                minimums.extend(re.findall(r'\bversion\s+(\d+(?:\.\d+)+)', chunk))
        if not minimums or any(tuple(int(x) for x in value.split('.')[:2]) > (12, 0) for value in minimums):
            raise SystemExit('Runtime deployment target exceeds macOS 12: ' + str(path) + ': ' + repr(minimums))
        dependencies = []
        for line in run('/usr/bin/otool', '-L', path).splitlines()[1:]:
            dependency = line.strip().split(' (', 1)[0]
            if dependency.startswith('/') and not dependency.startswith(('/usr/lib/', '/System/Library/')):
                raise SystemExit('External non-system runtime dependency: ' + dependency)
            dependencies.append(dependency)
        run('/usr/bin/codesign', '--verify', '--strict', path)
        rows.append({'path': str(path.relative_to(controller)), 'sha256': sha(path), 'architecture': architectures, 'minimum_os': minimums, 'dependencies': dependencies, 'signature_verified': True})
    if not rows:
        raise SystemExit('No native runtime binaries found')
    report = {'schema': 1, 'ok': True, 'runtime_path': controller.name, 'build_os': run('/usr/bin/sw_vers', '-productVersion'), 'binary_count': len(rows), 'binaries': rows}
    report_path.write_text(json.dumps(report, indent=2) + '\n')
    print(f'Verified {len(rows)} arm64 runtime binaries, signatures, deployment targets and system dependencies.')


def sign(controller):
    # Sign actual files first, then seal the framework directory. PyInstaller
    # signs its collected binaries but its reduced framework also needs its
    # final resource seal after collection.
    for path in sorted(controller.rglob('*')):
        if path.is_file() and not path.is_symlink():
            with path.open('rb') as f:
                magic = f.read(4)
            if magic in (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf'):
                run('/usr/bin/codesign', '--force', '--sign', '-', '--timestamp=none', path)
    for framework in sorted(controller.rglob('*.framework'), key=lambda p: len(p.parts), reverse=True):
        run('/usr/bin/codesign', '--force', '--sign', '-', '--timestamp=none', framework)


if __name__ == '__main__':
    command, first, *remaining = sys.argv[1:]
    if command == 'finalize':
        finalize(Path(first), Path(remaining[0]))
        sign(Path(first))
    elif command == 'inspect':
        inspect(Path(first), Path(remaining[0]))
    else:
        raise SystemExit('Unknown build operation')
