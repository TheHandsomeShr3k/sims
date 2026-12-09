"""Reversible, journaled file swaps on macOS.

The caller supplies an exact path allowlist, source hashes and an optional
quiescence guard. Keep the application and competing writers stopped for the
whole operation. The application can have a mixed file set until the journal
reaches a stable phase. A private, same-volume state directory holds only the
journal and the transaction's file slots.
"""
from __future__ import annotations

import contextlib
import ctypes
from dataclasses import dataclass
import errno
import fcntl
import functools
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import unicodedata
import uuid


class FileTransactionError(RuntimeError):
    """The transaction could not verify its files or proceed safely."""


@dataclass(frozen=True)
class FileChange:
    relative: str
    original_sha256: str | None
    source: str | Path | None = None
    source_sha256: str | None = None


_DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
_FILE_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
_RENAME_SWAP = 0x02
_RENAME_EXCL = 0x04
_COPYFILE_ALL = 0x0F
_JOURNAL = "journal.json"
_JOURNAL_TEMP = "journal.next"
_JOURNAL_LIMIT = 4 * 1024 * 1024
_PHASES = {"prepared", "applying", "applied", "restoring", "restored"}
_SHA256 = re.compile(r"[0-9a-f]{64}")
_LEGACY_JOURNAL = "journal.schema1.json"


class _AttrList(ctypes.Structure):
    _fields_ = [("bitmapcount", ctypes.c_uint16), ("reserved", ctypes.c_uint16),
                ("commonattr", ctypes.c_uint32), ("volattr", ctypes.c_uint32),
                ("dirattr", ctypes.c_uint32), ("fileattr", ctypes.c_uint32),
                ("forkattr", ctypes.c_uint32)]


@functools.lru_cache(maxsize=1)
def _darwin():
    if sys.platform != "darwin":
        raise FileTransactionError("File transactions require macOS")
    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    lib.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int,
                               ctypes.c_char_p, ctypes.c_uint]
    lib.renameatx_np.restype = ctypes.c_int
    lib.fcopyfile.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p, ctypes.c_uint]
    lib.fcopyfile.restype = ctypes.c_int
    lib.flistxattr.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
    lib.flistxattr.restype = ctypes.c_ssize_t
    lib.fgetxattr.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p,
                             ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
    lib.fgetxattr.restype = ctypes.c_ssize_t
    lib.acl_get_fd_np.argtypes = [ctypes.c_int, ctypes.c_int]
    lib.acl_get_fd_np.restype = ctypes.c_void_p
    lib.acl_to_text.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_ssize_t)]
    lib.acl_to_text.restype = ctypes.c_void_p
    lib.acl_free.argtypes = [ctypes.c_void_p]
    lib.acl_free.restype = ctypes.c_int
    lib.fgetattrlist.argtypes = [ctypes.c_int, ctypes.POINTER(_AttrList), ctypes.c_void_p,
                                 ctypes.c_size_t, ctypes.c_ulong]
    lib.fgetattrlist.restype = ctypes.c_int
    return lib


def _os_error(name):
    error = ctypes.get_errno()
    return OSError(error, os.strerror(error), name)


def _rename(source_fd, source, target_fd, target, flag):
    if _darwin().renameatx_np(source_fd, os.fsencode(source), target_fd, os.fsencode(target), flag):
        raise _os_error(f"{source} → {target}")


def _xattrs(fd):
    lib = _darwin()
    size = lib.flistxattr(fd, None, 0, 0)
    if not 0 <= size <= 1024 * 1024:
        raise FileTransactionError("Cannot safely list extended attributes")
    names = ctypes.create_string_buffer(max(1, size))
    if lib.flistxattr(fd, names, size, 0) != size:
        raise FileTransactionError("Extended attribute names changed during inspection")
    result = {}
    for key in sorted(part for part in names.raw[:size].split(b"\0") if part):
        size = lib.fgetxattr(fd, key, None, 0, 0, 0)
        if not 0 <= size <= 64 * 1024 * 1024:
            raise FileTransactionError("Cannot safely read an extended attribute")
        value = ctypes.create_string_buffer(max(1, size))
        if lib.fgetxattr(fd, key, value, size, 0, 0) != size:
            raise FileTransactionError("Extended attribute value changed during inspection")
        result[os.fsdecode(key)] = hashlib.sha256(value.raw[:size]).hexdigest()
    return result


def _acl(fd):
    lib = _darwin()
    ctypes.set_errno(0)
    acl = lib.acl_get_fd_np(fd, 0x100)  # ACL_TYPE_EXTENDED
    if not acl:
        if ctypes.get_errno() in (0, errno.ENOENT, errno.ENOATTR):
            return None
        raise _os_error("file ACL")
    try:
        length = ctypes.c_ssize_t()
        value = lib.acl_to_text(acl, ctypes.byref(length))
        if not value:
            raise _os_error("file ACL")
        try:
            return hashlib.sha256(ctypes.string_at(value, length.value)).hexdigest()
        finally:
            lib.acl_free(value)
    finally:
        lib.acl_free(acl)


def _identity(result):
    return [result.st_dev, result.st_ino]


def _volume_uuid(fd):
    request = _AttrList(bitmapcount=5, volattr=0x00040000)  # ATTR_VOL_UUID
    value = ctypes.create_string_buffer(20)  # uint32 length, uuid_t bytes
    if _darwin().fgetattrlist(fd, ctypes.byref(request), value, len(value), 0):
        raise _os_error("volume UUID")
    if int.from_bytes(value.raw[:4], "little") != 20:
        raise FileTransactionError("Unexpected volume UUID response")
    return str(uuid.UUID(bytes=value.raw[4:20]))


def _durable_identity(fd):
    return [_volume_uuid(fd), os.fstat(fd).st_ino]


def _fence(result):
    # A rename may alter ctime. Use it to detect races during a read or before a
    # rename, and keep it out of the durable snapshot used after a rename.
    return (_identity(result), result.st_mode, result.st_nlink, result.st_size,
            result.st_mtime_ns, result.st_ctime_ns, result.st_uid, result.st_gid,
            result.st_flags)


def _lstat(parent_fd, name):
    try:
        return os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        return None


def _check_file(result, name):
    if not stat.S_ISREG(result.st_mode) or result.st_nlink != 1:
        raise FileTransactionError(f"Expected a regular file with one link: {name}")


@contextlib.contextmanager
def _regular_file(parent_fd, name):
    entry = _lstat(parent_fd, name)
    if entry is None:
        yield None
        return
    _check_file(entry, name)
    fd = os.open(name, _FILE_FLAGS, dir_fd=parent_fd)
    try:
        if _fence(entry) != _fence(os.fstat(fd)):
            raise FileTransactionError(f"File changed while opening: {name}")
        yield fd
    finally:
        os.close(fd)


@dataclass(frozen=True)
class _Observation:
    snapshot: dict | None
    fence: tuple | None

    def check_entry(self, parent_fd, name):
        current = _lstat(parent_fd, name)
        if (None if current is None else _fence(current)) != self.fence:
            raise FileTransactionError(f"File changed since inspection: {name}")


def _observe_fd(fd, name):
    if fd is None:
        return _Observation(None, None)
    before = os.fstat(fd)
    _check_file(before, name)
    os.lseek(fd, 0, os.SEEK_SET)
    digest = hashlib.sha256()
    for block in iter(lambda: os.read(fd, 4 * 1024 * 1024), b""):
        digest.update(block)
    snapshot = {
        "identity": _durable_identity(fd),
        "bytes": before.st_size,
        "sha256": digest.hexdigest(),
        "metadata": {
            "mode": stat.S_IMODE(before.st_mode),
            "uid": before.st_uid,
            "gid": before.st_gid,
            "mtime_ns": before.st_mtime_ns,
            "flags": before.st_flags,
            "xattrs": _xattrs(fd),
            "acl_sha256": _acl(fd),
        },
    }
    fence = _fence(before)
    if _fence(os.fstat(fd)) != fence:
        raise FileTransactionError(f"File changed during inspection: {name}")
    return _Observation(snapshot, fence)


def _observe(parent_fd, name):
    with _regular_file(parent_fd, name) as fd:
        observed = _observe_fd(fd, name)
        observed.check_entry(parent_fd, name)
        return observed


def _absolute_path(value):
    path = Path(value).absolute()
    if ".." in path.parts or path.anchor != "/":
        raise FileTransactionError(f"Expected a normalized absolute path: {value}")
    return path


def _relative_parts(value):
    if not isinstance(value, str) or "\0" in value or "\\" in value:
        raise FileTransactionError(f"Invalid relative file path: {value!r}")
    parts = value.split("/")
    if any(part in {"", ".", ".."} for part in parts):
        raise FileTransactionError(f"Invalid relative file path: {value!r}")
    return tuple(parts)


def _path_key(parts):
    return tuple(unicodedata.normalize("NFD", part).casefold() for part in parts)


def _validate_paths(paths):
    keys = sorted(_path_key(_relative_parts(path)) for path in paths)
    if any(right[:len(left)] == left for left, right in zip(keys, keys[1:])):
        raise FileTransactionError("The transaction has overlapping or aliased paths")


def _within(child, ancestor):
    child_key = _path_key(child.parts)
    ancestor_key = _path_key(ancestor.parts)
    return child_key[:len(ancestor_key)] == ancestor_key


@contextlib.contextmanager
def _directory(root_fd, parts):
    fd = os.dup(root_fd)
    try:
        for part in parts:
            child = os.open(part, _DIRECTORY_FLAGS, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


@contextlib.contextmanager
def _absolute_directory(path):
    root_fd = os.open("/", _DIRECTORY_FLAGS)
    try:
        with _directory(root_fd, path.parts[1:]) as fd:
            yield fd
    finally:
        os.close(root_fd)


def _contains(ancestor_fd, child_fd):
    ancestor = _identity(os.fstat(ancestor_fd))
    child = os.dup(child_fd)
    try:
        while True:
            identity = _identity(os.fstat(child))
            if identity == ancestor:
                return True
            parent = os.open("..", _DIRECTORY_FLAGS, dir_fd=child)
            if _identity(os.fstat(parent)) == identity:
                os.close(parent)
                return False
            os.close(child)
            child = parent
    finally:
        os.close(child)


def _check_disjoint(app_fd, state_fd):
    # APFS firmlinks can expose a directory at different absolute paths.
    if _contains(app_fd, state_fd) or _contains(state_fd, app_fd):
        raise FileTransactionError("Application and transaction state directories must be disjoint")


def _lock(fd):
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError as error:
        raise FileTransactionError("Another file transaction holds the application or state lock") from error


def _sync(fd):
    os.fsync(fd)
    fcntl.fcntl(fd, getattr(fcntl, "F_FULLFSYNC", 51))


def _private_directory(fd):
    result = os.fstat(fd)
    if (result.st_uid != os.geteuid() or stat.S_IMODE(result.st_mode) != 0o700
            or _acl(fd) is not None):
        raise FileTransactionError("The transaction state requires a private mode-0700 directory")


def _journal_stat(fd):
    result = os.fstat(fd)
    if result.st_uid != os.geteuid() or stat.S_IMODE(result.st_mode) != 0o600 or _acl(fd) is not None:
        raise FileTransactionError("The transaction journal requires a private mode-0600 file")
    return result


def _write_journal(state_fd, journal):
    data = (json.dumps(journal, sort_keys=True, ensure_ascii=True) + "\n").encode()
    if len(data) > _JOURNAL_LIMIT:
        raise FileTransactionError("Transaction journal exceeds its size limit")
    # A crash can leave an unpublished next phase. Only the atomically published
    # journal governs recovery. Unlinking this fixed name never follows a link.
    try:
        os.unlink(_JOURNAL_TEMP, dir_fd=state_fd)
    except FileNotFoundError:
        pass
    fd = os.open(_JOURNAL_TEMP, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                 0o600, dir_fd=state_fd)
    try:
        _journal_stat(fd)
        with os.fdopen(os.dup(fd), "wb") as stream:
            stream.write(data)
        _sync(fd)
        os.replace(_JOURNAL_TEMP, _JOURNAL, src_dir_fd=state_fd, dst_dir_fd=state_fd)
        _sync(state_fd)
    finally:
        os.close(fd)


def _read_journal(state_fd):
    with _regular_file(state_fd, _JOURNAL) as fd:
        if fd is None:
            raise FileTransactionError("The transaction journal is missing")
        before = _journal_stat(fd)
        if before.st_size > _JOURNAL_LIMIT:
            raise FileTransactionError("Transaction journal exceeds its size limit")
        try:
            with os.fdopen(os.dup(fd), "rb") as stream:
                data = json.loads(stream.read(_JOURNAL_LIMIT + 1))
        except (ValueError, RecursionError) as error:
            raise FileTransactionError("Invalid transaction journal") from error
        after = _lstat(state_fd, _JOURNAL)
        if after is None or _fence(before) != _fence(after):
            raise FileTransactionError("Transaction journal changed during inspection")
    return data


def _check_hash(snapshot, expected, name):
    if (None if snapshot is None else snapshot["sha256"]) != expected:
        raise FileTransactionError(f"Unexpected file hash or presence: {name}")


def _copy_source(path, source_sha256, state_fd, slot):
    with _absolute_directory(path.parent) as source_parent:
        with _regular_file(source_parent, path.name) as source_fd:
            source = _observe_fd(source_fd, str(path))
            _check_hash(source.snapshot, source_sha256, path)
            destination_fd = os.open(slot, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                                     0o600, dir_fd=state_fd)
            try:
                os.lseek(source_fd, 0, os.SEEK_SET)
                if _darwin().fcopyfile(source_fd, destination_fd, None, _COPYFILE_ALL):
                    raise _os_error(str(path))
                staged = _observe_fd(destination_fd, slot)
                source.check_entry(source_parent, path.name)
                staged.check_entry(state_fd, slot)
                if {**staged.snapshot, "identity": source.snapshot["identity"]} != source.snapshot:
                    raise FileTransactionError(f"Staged file differs from its source: {path}")
                _sync(destination_fd)
            finally:
                os.close(destination_fd)
    return source.snapshot, staged.snapshot


class FileTransaction:
    """Prepare a bounded patch and toggle it with the original inodes intact.

    The state directory must initially be absent, with an existing parent on the
    application's volume. Both roots and all target parents must be directories
    accessible without traversing links. Status and mutations verify the entire
    planned file set. Methods return the journal phase as a string.
    """

    def __init__(self, app, state_dir, allowed_paths, *, guard=None):
        self.app = _absolute_path(app)
        self.state_dir = _absolute_path(state_dir)
        if _within(self.app, self.state_dir) or _within(self.state_dir, self.app):
            raise FileTransactionError("Application and transaction state directories must be disjoint")
        allowed_paths = tuple(allowed_paths)
        _validate_paths(allowed_paths)
        self.allowed_paths = frozenset(allowed_paths)
        self.guard = guard

    def _plan(self, changes):
        changes = tuple(changes)
        if not changes:
            raise FileTransactionError("The file transaction is empty")
        paths = [change.relative for change in changes]
        _validate_paths(paths)
        if not set(paths) <= self.allowed_paths:
            raise FileTransactionError("File transaction contains a path outside the allowlist")
        for change in changes:
            if (change.source is None) != (change.source_sha256 is None):
                raise FileTransactionError(f"Source and source hash must be paired: {change.relative}")
            for digest in (change.original_sha256, change.source_sha256):
                if digest is not None and (not isinstance(digest, str) or not _SHA256.fullmatch(digest)):
                    raise FileTransactionError(f"Invalid SHA-256 digest: {change.relative}")
            if change.original_sha256 is None and change.source is None:
                raise FileTransactionError(f"No file change specified: {change.relative}")
        return changes

    @contextlib.contextmanager
    def _app(self):
        _darwin()
        with _absolute_directory(self.app) as app_fd:
            _lock(app_fd)
            yield app_fd

    @contextlib.contextmanager
    def _session(self):
        with self._app() as app_fd, _absolute_directory(self.state_dir) as state_fd:
            _check_disjoint(app_fd, state_fd)
            _private_directory(state_fd)
            _lock(state_fd)
            journal = _read_journal(state_fd)
            if journal.get("schema") == 1:
                journal = self._migrate_legacy(app_fd, state_fd, journal)
            self._validate_journal(app_fd, state_fd, journal)
            yield app_fd, state_fd, journal

    def _migrate_legacy(self, app_fd, state_fd, journal):
        """Audit a schema-1 journal before replacing transient device IDs."""
        if (journal.get("app") != str(self.app) or
                journal.get("app_identity", [None, None])[1] != os.fstat(app_fd).st_ino or
                journal.get("state_identity", [None, None])[1] != os.fstat(state_fd).st_ino or
                os.fstat(app_fd).st_dev != os.fstat(state_fd).st_dev):
            raise FileTransactionError("Legacy journal roots cannot be identified for migration")
        old_device = journal["app_identity"][0]
        if journal["state_identity"][0] != old_device:
            raise FileTransactionError("Legacy journal has conflicting volume IDs")
        converted = json.loads(json.dumps(journal))
        volume = _volume_uuid(app_fd)
        converted["schema"] = 2
        converted["volume_uuid"] = volume
        for key in ("app_identity", "state_identity"):
            converted[key] = [volume, journal[key][1]]
        for row in converted.get("rows", []):
            if row["parent"][0] != old_device:
                raise FileTransactionError("Legacy target parent is on another volume")
            row["parent"] = [volume, row["parent"][1]]
            for kind in ("original", "incoming"):
                if row[kind] is not None:
                    if row[kind]["identity"][0] != old_device:
                        raise FileTransactionError("Legacy file is on another volume")
                    row[kind]["identity"] = [volume, row[kind]["identity"][1]]
            # Source files may have come from another volume and no longer
            # exist. Their recorded identity is provenance, not a live slot.
        if _volume_uuid(state_fd) != volume:
            raise FileTransactionError("Legacy transaction is no longer on the application volume")
        self._validate_journal(app_fd, state_fd, converted)
        phase = converted["phase"]
        expected = True if phase == "applied" else False if phase in {"prepared", "restored"} else None
        self._inspect(app_fd, state_fd, converted, expected)
        with _regular_file(state_fd, _JOURNAL) as original_fd:
            raw = os.read(original_fd, _JOURNAL_LIMIT + 1)
        try:
            archive = os.open(_LEGACY_JOURNAL, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                              0o600, dir_fd=state_fd)
        except FileExistsError:
            with _regular_file(state_fd, _LEGACY_JOURNAL) as archive_fd:
                if archive_fd is None or os.read(archive_fd, _JOURNAL_LIMIT + 1) != raw:
                    raise FileTransactionError("Existing legacy journal archive does not match")
        else:
            try:
                os.write(archive, raw)
                _sync(archive)
            finally:
                os.close(archive)
            _sync(state_fd)
        _write_journal(state_fd, converted)
        return converted

    def _check_roots(self, app_fd, state_fd):
        with _absolute_directory(self.app) as app, _absolute_directory(self.state_dir) as state:
            if (_identity(os.fstat(app)) != _identity(os.fstat(app_fd)) or
                    _identity(os.fstat(state)) != _identity(os.fstat(state_fd))):
                raise FileTransactionError("Application or state directory moved during the transaction")

    def _validate_journal(self, app_fd, state_fd, journal):
        try:
            if (journal["schema"] != 2 or journal["phase"] not in _PHASES
                    or journal["app"] != str(self.app)
                    or journal["volume_uuid"] != _volume_uuid(app_fd)
                    or journal["app_identity"] != _durable_identity(app_fd)
                    or journal["state_identity"] != _durable_identity(state_fd)
                    or os.fstat(app_fd).st_dev != os.fstat(state_fd).st_dev
                    or not isinstance(journal["rows"], list) or not journal["rows"]):
                raise FileTransactionError("Journal does not match this transaction")
            paths = [row["relative"] for row in journal["rows"]]
            _validate_paths(paths)
            if not set(paths) <= self.allowed_paths:
                raise FileTransactionError("Journal contains a path outside the allowlist")
            for row in journal["rows"]:
                original, incoming, source = row["original"], row["incoming"], row["source"]
                if ((original is None and incoming is None) or
                        (incoming is None) != (source is None) or
                        (original is not None and incoming is not None
                         and original["identity"] == incoming["identity"])):
                    raise FileTransactionError("Invalid journal file identities")
        except (KeyError, TypeError) as error:
            raise FileTransactionError("Invalid transaction journal") from error

    def _prepare_rows(self, app_fd, state_fd, changes):
        rows = []
        for index, change in enumerate(changes):
            *parents, name = _relative_parts(change.relative)
            with _directory(app_fd, parents) as parent_fd:
                parent = os.fstat(parent_fd)
                if parent.st_dev != os.fstat(state_fd).st_dev:
                    raise FileTransactionError(f"Target parent is on a different volume: {change.relative}")
                original = _observe(parent_fd, name).snapshot
                parent_identity = _durable_identity(parent_fd)
            _check_hash(original, change.original_sha256, change.relative)
            source = incoming = None
            if change.source is not None:
                source, incoming = _copy_source(_absolute_path(change.source), change.source_sha256,
                                                state_fd, _slot(index))
            rows.append({"relative": change.relative, "parent": parent_identity,
                         "original": original, "source": source, "incoming": incoming})
        return rows

    def prepare(self, changes):
        """Stage and verify the specified files without mutating the application."""
        changes = self._plan(changes)
        with self._app() as app_fd, _absolute_directory(self.state_dir.parent) as state_parent:
            if os.fstat(state_parent).st_dev != os.fstat(app_fd).st_dev:
                raise FileTransactionError("Application and transaction state must be on the same volume")
            if _contains(app_fd, state_parent):
                raise FileTransactionError("Application and transaction state directories must be disjoint")
            if _lstat(state_parent, self.state_dir.name) is not None:
                raise FileTransactionError("A transaction state directory already exists")
            temporary = f".file-transaction-{uuid.uuid4().hex}.preparing"
            os.mkdir(temporary, 0o700, dir_fd=state_parent)
            published = False
            try:
                with _directory(state_parent, (temporary,)) as state_fd:
                    _private_directory(state_fd)
                    rows = self._prepare_rows(app_fd, state_fd, changes)
                    journal = {"schema": 2, "phase": "prepared", "app": str(self.app),
                               "volume_uuid": _volume_uuid(app_fd),
                               "app_identity": _durable_identity(app_fd),
                               "state_identity": _durable_identity(state_fd), "rows": rows}
                    self._inspect(app_fd, state_fd, journal, expected=False)
                    with _absolute_directory(self.app) as app:
                        if _durable_identity(app) != journal["app_identity"]:
                            raise FileTransactionError("Application directory moved during preparation")
                    _write_journal(state_fd, journal)
                    with _absolute_directory(self.state_dir.parent) as current:
                        if (_identity(os.fstat(current)) != _identity(os.fstat(state_parent))
                                or _contains(app_fd, current)):
                            raise FileTransactionError("Transaction state parent moved during preparation")
                    _rename(state_parent, temporary, state_parent, self.state_dir.name, _RENAME_EXCL)
                    published = True
                    _sync(state_parent)
            finally:
                if not published:
                    self._remove_preparation(state_parent, temporary, len(changes))
        return "prepared"

    @staticmethod
    def _remove_preparation(state_parent, temporary, count):
        try:
            with _directory(state_parent, (temporary,)) as fd:
                for name in [_JOURNAL, _JOURNAL_TEMP, *(_slot(index) for index in range(count))]:
                    try:
                        os.unlink(name, dir_fd=fd)
                    except FileNotFoundError:
                        pass
            os.rmdir(temporary, dir_fd=state_parent)
        except FileNotFoundError:
            # Publication may have completed just before an interruption.
            pass

    @contextlib.contextmanager
    def _row(self, app_fd, state_fd, index, row):
        *parents, name = _relative_parts(row["relative"])
        slot = _slot(index)
        with _directory(app_fd, parents) as parent_fd:
            if row["parent"] != _durable_identity(parent_fd):
                raise FileTransactionError(f"Target parent directory changed: {row['relative']}")
            live = _observe(parent_fd, name)
            held = _observe(state_fd, slot)
            pair = (live.snapshot, held.snapshot)
            before = (row["original"], row["incoming"])
            if pair == before:
                applied = False
            elif pair == before[::-1]:
                applied = True
            else:
                raise FileTransactionError(f"Original, staged, or installed file changed: {row['relative']}")
            yield parent_fd, parents, name, live, slot, held, applied

    def _inspect(self, app_fd, state_fd, journal, expected=None):
        entries = []
        for index, row in enumerate(journal["rows"]):
            with self._row(app_fd, state_fd, index, row) as observed:
                _, parents, name, live, slot, held, applied = observed
                if expected is not None and applied != expected:
                    raise FileTransactionError(f"File placement conflicts with journal: {row['relative']}")
                entries.append((row["parent"], parents, name, live, slot, held))
        return entries

    def _change_row(self, app_fd, state_fd, index, row, apply):
        with self._row(app_fd, state_fd, index, row) as observed:
            parent_fd, parents, name, live, slot, held, applied = observed
            if applied == apply:
                return
            if self.guard is not None:
                self.guard()
            self._check_roots(app_fd, state_fd)
            with _directory(app_fd, parents) as current:
                if row["parent"] != _durable_identity(current):
                    raise FileTransactionError(f"Target parent directory moved: {row['relative']}")
            live.check_entry(parent_fd, name)
            held.check_entry(state_fd, slot)
            if live.snapshot is None:
                _rename(state_fd, slot, parent_fd, name, _RENAME_EXCL)
            elif held.snapshot is None:
                _rename(parent_fd, name, state_fd, slot, _RENAME_EXCL)
            else:
                _rename(state_fd, slot, parent_fd, name, _RENAME_SWAP)
            os.fsync(parent_fd)
            _sync(state_fd)

    def _transition(self, app_fd, state_fd, journal, *, apply):
        phase = journal["phase"]
        expected = True if phase == "applied" else False if phase in {"prepared", "restored"} else None
        self._inspect(app_fd, state_fd, journal, expected)
        self._check_roots(app_fd, state_fd)
        if self.guard is not None:
            self.guard()
        _write_journal(state_fd, {**journal, "phase": "applying" if apply else "restoring"})
        rows = list(enumerate(journal["rows"]))
        for index, row in rows if apply else reversed(rows):
            self._change_row(app_fd, state_fd, index, row, apply)
        verified = self._inspect(app_fd, state_fd, journal, expected=apply)
        if self.guard is not None:
            self.guard()
        self._check_roots(app_fd, state_fd)
        # Reflush target parents before commit. Recovery may have skipped a
        # rename whose last attempt was interrupted before syncing its parent.
        for parent, parents, name, live, slot, held in verified:
            with _directory(app_fd, parents) as parent_fd:
                if parent != _durable_identity(parent_fd):
                    raise FileTransactionError(f"Target parent directory changed: {name}")
                live.check_entry(parent_fd, name)
                held.check_entry(state_fd, slot)
                os.fsync(parent_fd)
        final = "applied" if apply else "restored"
        _write_journal(state_fd, {**journal, "phase": final})
        return final

    def apply(self):
        """Apply a prepared or restored patch. Recover interrupted work first."""
        with self._session() as (app_fd, state_fd, journal):
            if journal["phase"] == "applied":
                self._inspect(app_fd, state_fd, journal, expected=True)
                return "applied"
            if journal["phase"] not in {"prepared", "restored"}:
                raise FileTransactionError("Recover the interrupted transaction before applying again")
            return self._transition(app_fd, state_fd, journal, apply=True)

    def restore(self):
        """Restore the verified originals, including after an interrupted apply."""
        with self._session() as (app_fd, state_fd, journal):
            if journal["phase"] in {"prepared", "restored"}:
                self._inspect(app_fd, state_fd, journal, expected=False)
                return journal["phase"]
            return self._transition(app_fd, state_fd, journal, apply=False)

    def recover(self):
        """Roll back an interrupted apply or finish an interrupted restore."""
        with self._session() as (app_fd, state_fd, journal):
            phase = journal["phase"]
            if phase in {"applying", "restoring"}:
                return self._transition(app_fd, state_fd, journal, apply=False)
            self._inspect(app_fd, state_fd, journal, expected=phase == "applied")
            return phase

    def status(self):
        """Verify the recorded file placements and report the current phase."""
        with self._session() as (app_fd, state_fd, journal):
            phase = journal["phase"]
            expected = True if phase == "applied" else False if phase in {"prepared", "restored"} else None
            self._inspect(app_fd, state_fd, journal, expected)
            return phase

    def discard(self):
        """Remove a verified inactive transaction before preparing a new one.

        Original files must be back in the app. No slot can be discarded while
        an apply or restore is incomplete, or while patched files are live.
        """
        with self._session() as (app_fd, state_fd, journal):
            if journal["phase"] not in {"prepared", "restored"}:
                raise FileTransactionError("Restore the original files before discarding the transaction")
            self._inspect(app_fd, state_fd, journal, expected=False)
            if self.guard is not None:
                self.guard()
            self._check_roots(app_fd, state_fd)
            with _absolute_directory(self.state_dir.parent) as parent_fd:
                entry = _lstat(parent_fd, self.state_dir.name)
                if entry is None or _identity(os.fstat(state_fd)) != _identity(entry):
                    raise FileTransactionError("Transaction directory moved before discard")
                retired = ".file-transaction-" + uuid.uuid4().hex + ".discarding"
                _rename(parent_fd, self.state_dir.name, parent_fd, retired, _RENAME_EXCL)
                _sync(parent_fd)
                # The public transaction path is now free. A crash during
                # cleanup leaves only an inert private orphan, not a damaged
                # journal that could govern live files.
                for index in range(len(journal["rows"])):
                    try:
                        os.unlink(_slot(index), dir_fd=state_fd)
                    except FileNotFoundError:
                        pass  # A removal-only change has no held file.
                for name in (_JOURNAL_TEMP, _JOURNAL, _LEGACY_JOURNAL):
                    try:
                        os.unlink(name, dir_fd=state_fd)
                    except FileNotFoundError:
                        pass
                _sync(state_fd)
                os.rmdir(retired, dir_fd=parent_fd)
                _sync(parent_fd)
        return "discarded"


def _slot(index):
    return f"file-{index:04d}"
