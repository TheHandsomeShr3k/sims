"""Build an isolated 1.130 offline Collection UI.package from pinned GFX assets.

The small stored GFX candidate supplies the offline Collection methods 622/625.
The current 1.130 Store methods 681/1117 and movie metadata are transplanted
from the verified source before one DBPF resource is replaced. No source file
or installed app is modified.
"""

import hashlib
import os
from pathlib import Path
import stat
import struct
import uuid
import zlib


HERE = Path(__file__).resolve().parent
SOURCE_SHA256 = "f6b105ad6d8e63b10a8cca6d71f955b0afa927b64eef5169c6482ef16eab8ac7"
SOURCE_SIZE = 181768726
SOURCE_STORE_SHA256 = "35c669883ab2708ee8e4a49ee75bbbfbc76d24ed50f583b169531cde565f8b8f"
PREVIOUS_STORE_SHA256 = "c0496eebababe9547ab29e255225b19904fe2a40a217d58c7e297e22b405e369"
PATCH_STORE_SHA256 = "d31f3fbd6a0a81fea9a00948731e76387a8e29ed36587ef8f404084d10cf70f1"
REBASED_STORE_SHA256 = "434dadc192dc3e79db25b20701f69443fb45773307a22540098aa52e289e6543"
OUTPUT_SHA256 = "3b7dea38cd15bd1d561d2229a6681b29a35ee15dd33311bfeb14052a12bdb28d"
STORE_TGI = (0x62ecc59a, 0, 0x5a079a2f9797da68)
INDEX_OFFSET, INDEX_COUNT, INDEX_SIZE = 96, 1455, 46564
STORE_INDEX, STORE_START, STORE_STORED, STORE_EXPANDED = 1017, 164063712, 128391, 281654
MOVIE_TAG_OFFSET = 58800
CHUNK = 1024 * 1024


def sha(data):
    return hashlib.sha256(data).hexdigest()


def _read_store(source):
    with source.open("rb") as stream:
        identity = os.fstat(stream.fileno())
        if not stat.S_ISREG(identity.st_mode) or identity.st_size != SOURCE_SIZE:
            raise ValueError("Unknown original UI.package size")
        header = stream.read(96)
        if header[:12] != b"DBPF\x02\0\0\0\x01\0\0\0":
            raise ValueError("Unknown DBPF header")
        count, low, size = struct.unpack_from("<III", header, 36)
        high = struct.unpack_from("<Q", header, 64)[0]
        if (high or low, count, size) != (INDEX_OFFSET, INDEX_COUNT, INDEX_SIZE):
            raise ValueError("Unknown DBPF index layout")
        stream.seek(INDEX_OFFSET)
        index = stream.read(INDEX_SIZE)
        if len(index) != INDEX_SIZE or index[:4] != b"\0" * 4:
            raise ValueError("Invalid DBPF index")
        seen = set()
        match = None
        for i in range(count):
            row = struct.unpack_from("<7I2H", index, 4 + 32 * i)
            kind, group, hi, lo, start, stored, expanded, compression, committed = row
            tgi = kind, group, (hi << 32) | lo
            if tgi in seen or not stored & 0x80000000 or start < INDEX_OFFSET + INDEX_SIZE or start + (stored & 0x7fffffff) > SOURCE_SIZE:
                raise ValueError("Invalid or duplicated DBPF resource")
            seen.add(tgi)
            if tgi == STORE_TGI:
                if (i, start, stored & 0x7fffffff, expanded, compression, committed) != (STORE_INDEX, STORE_START, STORE_STORED, STORE_EXPANDED, 0x5a42, 1):
                    raise ValueError("Unknown Store GFX locator")
                match = (INDEX_OFFSET + 4 + 32 * i, row)
        if match is None:
            raise ValueError("Store GFX resource missing")
        stream.seek(STORE_START)
        compressed = stream.read(STORE_STORED)
    movie = zlib.decompress(compressed)
    if len(movie) != STORE_EXPANDED or sha(movie) != SOURCE_STORE_SHA256:
        raise ValueError("Current Store GFX changed")
    return identity, match[0], movie


def _movie_lengths(movie, expected_tag):
    if movie[:3] != b"GFX" or struct.unpack_from("<I", movie, 4)[0] != len(movie):
        raise ValueError("Invalid GFX size")
    tag = struct.unpack_from("<H", movie, MOVIE_TAG_OFFSET)[0]
    length = struct.unpack_from("<I", movie, MOVIE_TAG_OFFSET + 2)[0]
    if tag >> 6 != 82 or tag & 63 != 63 or length != expected_tag:
        raise ValueError("Unknown GFX DoABC tag")


def _transplant(base, current, edits, tag_length):
    result = bytearray(base)
    for (begin, end), (source_begin, source_end) in sorted(edits, reverse=True):
        result[begin:end] = current[source_begin:source_end]
    # 1.130 also changed the original movie metadata from "Oct 14" to "Nov 10".
    result[0x21d:0x223] = current[0x21d:0x223]
    struct.pack_into("<I", result, 4, len(result))
    struct.pack_into("<I", result, MOVIE_TAG_OFFSET + 2, tag_length)
    return bytes(result)


def _rebased_movie(current, asset_root):
    old = (asset_root / "store-previous.gfx").read_bytes()
    patched = (asset_root / "store-offline-artwork-info.gfx").read_bytes()
    if sha(old) != PREVIOUS_STORE_SHA256 or sha(patched) != PATCH_STORE_SHA256:
        raise ValueError("Offline Store GFX assets changed")
    _movie_lengths(old, 219201)
    _movie_lengths(current, 219218)
    _movie_lengths(patched, 223399)
    # Exact whole-movie proof: 1.130 added only these two method records and
    # the six-byte timestamp field. All other original Store bytes agree.
    current_records = ((216814, 216925), (249482, 249732))
    old_records = ((216814, 216912), (249469, 249715))
    proof = _transplant(old, current, zip(old_records, current_records), 219218)
    if proof != current:
        raise ValueError("1.130 Store change exceeds verified method records")
    patch_records = ((221012, 221110), (253667, 253913))
    rebased = _transplant(patched, current, zip(patch_records, current_records), 223416)
    if len(rebased) != 285852 or sha(rebased) != REBASED_STORE_SHA256:
        raise ValueError("Offline Store rebase differs from verified result")
    return rebased


def patch(source, output, asset_root=None):
    """Publish a new UI.package; return source/output hashes and the GFX identity.

    ``source`` must be the exact original 1.130 UI.package. ``output`` must be
    absent and distinct. The caller places the result into a signing clone.
    """
    source, output = Path(source), Path(output)
    asset_root = Path(asset_root) if asset_root is not None else HERE
    if source.resolve() == output.resolve() or output.exists() or output.is_symlink():
        raise ValueError("New isolated UI.package output required")
    identity, entry_offset, current = _read_store(source)
    rebased = _rebased_movie(current, asset_root)
    compressed = zlib.compress(rebased, 9)
    if zlib.decompress(compressed) != rebased:
        raise ValueError("Recompressed Store GFX differs")
    locator = struct.pack("<III", SOURCE_SIZE, len(compressed) | 0x80000000, len(rebased))
    locator_offset = entry_offset + 16
    temporary = output.with_name(output.name + ".partial-" + uuid.uuid4().hex)
    temporary_identity = None
    published = complete = False
    try:
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "wb") as destination, source.open("rb") as incoming:
            current_identity = os.fstat(incoming.fileno())
            if (current_identity.st_dev, current_identity.st_ino, current_identity.st_size, current_identity.st_mtime_ns) != (identity.st_dev, identity.st_ino, identity.st_size, identity.st_mtime_ns):
                raise ValueError("UI.package source changed before copy")
            temporary_identity = os.fstat(destination.fileno())
            digest = hashlib.sha256()
            while block := incoming.read(CHUNK):
                digest.update(block)
                destination.write(block)
            if digest.hexdigest() != SOURCE_SHA256:
                raise ValueError("Unknown original UI.package digest")
            after = os.fstat(incoming.fileno())
            if (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns) != (identity.st_dev, identity.st_ino, identity.st_size, identity.st_mtime_ns):
                raise ValueError("UI.package source changed during copy")
            destination.write(compressed)
            destination.seek(locator_offset)
            destination.write(locator)
            destination.flush()
            os.fsync(destination.fileno())
            os.fchmod(destination.fileno(), stat.S_IMODE(identity.st_mode))
        # Every original byte except the twelve Store locator bytes is retained.
        with source.open("rb") as original, temporary.open("rb") as built:
            cursor = 0
            output_digest = hashlib.sha256()
            while block := original.read(CHUNK):
                expected = bytearray(block)
                left, right = max(cursor, locator_offset), min(cursor + len(block), locator_offset + 12)
                if left < right:
                    expected[left - cursor:right - cursor] = locator[left - locator_offset:right - locator_offset]
                actual = built.read(len(block))
                if actual != expected:
                    raise ValueError("Unexpected change in another DBPF resource")
                output_digest.update(actual)
                cursor += len(block)
            if built.read() != compressed:
                raise ValueError("Appended Store resource differs")
            output_digest.update(compressed)
            built.seek(SOURCE_SIZE)
            if zlib.decompress(built.read(len(compressed))) != rebased:
                raise ValueError("Reopened Store resource differs")
        if output_digest.hexdigest() != OUTPUT_SHA256:
            raise ValueError("Offline UI.package digest differs from verified result")
        if (temporary.lstat().st_dev, temporary.lstat().st_ino) != (temporary_identity.st_dev, temporary_identity.st_ino):
            raise ValueError("Temporary UI.package identity changed")
        os.link(temporary, output, follow_symlinks=False)  # Exclusive publication.
        published = True
        if (output.lstat().st_dev, output.lstat().st_ino) != (temporary_identity.st_dev, temporary_identity.st_ino):
            raise ValueError("Published UI.package identity changed")
        complete = True
        return {"source_sha256": SOURCE_SHA256, "original_ui_sha256": SOURCE_SHA256,
                "unsigned_ui_sha256": OUTPUT_SHA256,
                "original_store_sha256": SOURCE_STORE_SHA256,
                "previous_store_asset_sha256": PREVIOUS_STORE_SHA256,
                "artwork_asset_sha256": PATCH_STORE_SHA256,
                "rebased_store_sha256": REBASED_STORE_SHA256, "stored_bytes": len(compressed),
                "changed_resource": "62ecc59a:00000000:5a079a2f9797da68",
                "other_resources_byte_identical": True, "runtime_verified": False}
    finally:
        if published and not complete and temporary_identity is not None:
            try:
                found = output.lstat()
                if (found.st_dev, found.st_ino) == (temporary_identity.st_dev, temporary_identity.st_ino):
                    output.unlink()
            except FileNotFoundError:
                pass
        if temporary_identity is not None:
            try:
                found = temporary.lstat()
                if (found.st_dev, found.st_ino) == (temporary_identity.st_dev, temporary_identity.st_ino):
                    temporary.unlink()
            except FileNotFoundError:
                pass
