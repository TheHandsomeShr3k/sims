"""Measure local pack metadata for a reviewed native ID map; no account access."""
import hashlib
import json
import os
from pathlib import Path
import re
import stat

PACK = re.compile(r'(?:EP|GP|SP|FP)[0-9]{2,3}\Z')


def sha(data):
    return hashlib.sha256(data).hexdigest()


def identity(row):
    return row.st_dev, row.st_ino, row.st_size, row.st_mtime_ns, row.st_ctime_ns


def no_links(path):
    for parent in (path, *path.parents):
        if parent.is_symlink():
            raise ValueError('Symlink in content path: ' + str(parent))


def read_stable(path, header_only=False):
    no_links(path)
    with path.open('rb') as stream:
        before = os.fstat(stream.fileno())
        if not stat.S_ISREG(before.st_mode) or before.st_size <= 0:
            raise ValueError('Content must be a nonempty regular file: ' + str(path))
        if not header_only and before.st_size > 16384:
            raise ValueError('Metadata exceeds the native catalog limit: ' + str(path))
        data = stream.read(12 if header_only else before.st_size)
        after = os.fstat(stream.fileno())
    if identity(before) != identity(after) or identity(after) != identity(path.stat()):
        raise ValueError('Content changed during measurement: ' + str(path))
    if header_only and (len(data) != 12 or data[:4] != b'DBPF'):
        raise ValueError('Invalid DBPF header: ' + str(path))
    return data, after


def version(data):
    result, active = {}, False
    for line in data.split(b'#<', 1)[0].decode('utf-8-sig').splitlines():
        line = line.strip()
        if line.startswith('['):
            active = line.lower() == '[version]'
        elif active and '=' in line:
            key, value = (x.strip() for x in line.split('=', 1))
            key = key.lower()
            if key in result:
                raise ValueError('Duplicate version key: ' + key)
            result[key] = value
    return result


def inventory(root):
    no_links(root)
    files, directories = {}, {}
    for parent, dirs, names in os.walk(root, followlinks=False):
        parent = Path(parent)
        directories[str(parent.relative_to(root))] = identity(parent.stat())
        for name in dirs + names:
            if (parent / name).is_symlink():
                raise ValueError('Symlink in content inventory')
        for name in names:
            if name == '.DS_Store' or name.startswith('._'):
                continue
            path = parent / name
            relative = str(path.relative_to(root))
            if not relative.isascii() or any(c in relative for c in ('\\', '%')) or len(path.relative_to(root).parts) > 8:
                raise ValueError('Unsupported native content path: ' + relative)
            st = path.stat()
            if not stat.S_ISREG(st.st_mode):
                raise ValueError('Non-regular content file: ' + relative)
            files[relative] = identity(st)
    return files, directories


def measure(full_root, delta_root, base_ini, enum_map):
    roots = {'full': Path(full_root), 'delta': Path(delta_root)}
    ids = {}
    for kind, root in roots.items():
        no_links(root)
        ids[kind] = sorted(p.name for p in root.iterdir() if PACK.fullmatch(p.name) and p.is_dir())
    base_data, base_stat = read_stable(Path(base_ini))
    base = version(base_data)
    packs, bytes_read, file_count, fences = [], len(base_data), 0, []
    for pack_id in sorted(set(ids['full']) | set(ids['delta'])):
        if pack_id not in enum_map or not 1 <= enum_map[pack_id] <= 149:
            raise ValueError('Pack absent from the reviewed native map: ' + pack_id)
        row = {'id': pack_id, 'enum': enum_map[pack_id], 'full': None, 'delta': None}
        for kind, root in roots.items():
            if pack_id not in ids[kind]:
                continue
            pack = root / pack_id
            before = inventory(pack)
            files = []
            for relative in sorted(before[0]):
                path = pack / relative
                package = path.suffix in ('.package', '.world')
                if not package and path.suffix not in ('.cfg', '.ini'):
                    raise ValueError('Unreviewed content extension: ' + str(path))
                data, st = read_stable(path, package)
                if identity(st) != before[0][relative]:
                    raise ValueError('Content changed after inventory: ' + str(path))
                files.append({'path': relative, 'bytes': st.st_size, ('header12' if package else 'sha256'): data.hex() if package else sha(data)})
                bytes_read += len(data)
                file_count += 1
            fields = version(read_stable(pack / 'Version.ini')[0])
            required = {'Version.ini', 'ResourceClient.cfg', 'ResourceSimulation.cfg',
                        'Client' + ('Full' if kind == 'full' else 'Delta') + 'Build0.package',
                        'Simulation' + ('Full' if kind == 'full' else 'Delta') + 'Build0.package'}
            if not required <= before[0].keys():
                raise ValueError('Required content missing: ' + str(pack))
            keys = ('packversion', 'assetsversion', 'baseassetsversion') if kind == 'delta' else ('packversion', 'assetsversion')
            if any(not fields.get(key) for key in keys):
                raise ValueError('Required version field missing: ' + str(pack))
            if kind == 'delta' and fields['packversion'] != base['gameversion']:
                raise ValueError('Delta does not match the base game: ' + pack_id)
            row[kind] = {'version': {key: fields[key] for key in keys}, 'files': files}
            fences.append((pack, before))
        if row['full'] and row['delta'] and row['full']['version']['assetsversion'] != row['delta']['version']['baseassetsversion']:
            raise ValueError('Full/Delta asset versions differ: ' + pack_id)
        packs.append(row)
    if any(inventory(path) != before for path, before in fences) or identity(Path(base_ini).stat()) != identity(base_stat):
        raise ValueError('Source inventory changed during catalog measurement')
    for kind, root in roots.items():
        if sorted(p.name for p in root.iterdir() if PACK.fullmatch(p.name) and p.is_dir()) != ids[kind]:
            raise ValueError('Pack roots changed during measurement')
    manifest = {'schema_version': 1, 'content_only': True, 'base_game_version': base['gameversion'],
                'base_default_ini_sha256': sha(base_data), 'packs': packs}
    stats = {'full_count': len(ids['full']), 'delta_count': len(ids['delta']), 'file_count': file_count,
             'source_bytes_read': bytes_read, 'full_payload_hashes': False, 'stable_metadata_inventory': True,
             'account_data_read': False, 'game_files_modified': False}
    return manifest, stats
