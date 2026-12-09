"""Reconstruct the verified 1.130 native candidate into a new isolated file.

No installed file is changed. Each original instruction, import, UUID and input
digest must match before publishing any output. Online retains EA callbacks.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import struct
import sys
import tempfile

from binds import bindings
from macho import MachO
from patch_native import arm64_slice

SOURCE_SHA256 = "0dd2e32e5b1b2944332956bc2a1fb0009d403d368cfc855f832dd5fbcd1d5014"
ARM64_SHA256 = "a3ebfa36b0bb1b6bd45c8d02e199cb17001e468bffbb122b4ad775320a9b71c4"
TEXT_SHA256 = "2b3daf36bc65b5254ae696c74e9af7b3e1d7e11df550f057ecbadb6ac091c8b3"
UUID = "7eb25478eef23a1d9469bfa4a6cb3176"
TEXT_OFFSET, TEXT_SIZE = 0x1478, 36623172
SYMBOL, SYMBOL_INDEX, STUB = "___cxa_guard_release", 323, 0x22ef140
NATIVE_PATCH_REVISION = "local-collection-1.130-20261210-v3"
# Only these existing call instructions are redirected to the adapter.
CALLS = ((0x13fc4cc, "38523094", 0x2010dac),
         (0x1385ef8, "1d150094", 0x138b36c),
         (0x13862c8, "5d1a0094", 0x138cc3c),
         (0x161bac0, "2c6cf997", 0x1476b70),
         (0x2222afc, "03170094", 0x2228708))
OFFLINE = ((0x12d44a8, "ff8303d1f85f0aa9f6570ba9", "1fa800b920008052c0035fd6"),
           (0x12642b0, "80000037", "1f2003d5"),
           (0x222a2a8, "68170037", "04000014"))


def sha(data):
    return hashlib.sha256(data).hexdigest()


def branch(source, target, link=True):
    delta = target - source
    if delta % 4 or not -(1 << 27) <= delta < (1 << 27):
        raise ValueError("ARM64 branch target out of range")
    return struct.pack("<I", (0x94000000 if link else 0x14000000) | ((delta // 4) & 0x3ffffff))


def reconstruct(source, capture, output, mode="online-local"):
    if mode not in ("online-local", "offline-local"):
        raise ValueError("Unknown local mode")
    if output.exists() or output.is_symlink() or source.resolve() == output.resolve():
        raise ValueError("A new isolated output is required")
    original, clear = source.read_bytes(), capture.read_bytes()
    if sha(original) != SOURCE_SHA256:
        raise ValueError("Source executable does not match the measured original")
    thin = arm64_slice(original)
    if sha(thin) != ARM64_SHA256:
        raise ValueError("ARM64 source slice mismatch")
    if len(clear) != TEXT_SIZE or sha(clear) != TEXT_SHA256:
        raise ValueError("Verified decoded text is required")
    with tempfile.TemporaryDirectory(prefix="sims-native-") as temporary:
        inspection = Path(temporary) / "Main"
        inspection.write_bytes(thin)
        before = MachO(inspection)
        uuids = [before.data[c["offset"] + 8:c["offset"] + 24].hex() for c in before.commands if c["cmd"] == "0x1b"]
        text = [s for s in before.sections if s["section"] == "__text" and s["segment"] == "__TEXT"]
        if uuids != [UUID] or len(text) != 1 or (text[0]["offset"], text[0]["size"]) != (TEXT_OFFSET, TEXT_SIZE):
            raise ValueError("Native identity or code layout mismatch")
        if before.chained or not before.dyld:
            raise ValueError("Unexpected native binding format")
        before_bind = {kind: bindings(before, kind) for kind in ("bind", "weak_bind", "lazy_bind")}
        if any(b["ordinal"] == 1 for entries in before_bind.values() for b in entries):
            raise ValueError("Original first dependency has active bindings")
        symbols = before.symbols()
        if any(s["ordinal"] == 1 for s in symbols if s["type"] & 0xe == 0 and s["type"] & 1):
            raise ValueError("Original first dependency has an external symbol")
        symbol = [s for s in symbols if s["name"] == SYMBOL]
        bound = [b for entries in before_bind.values() for b in entries if b["name"] == SYMBOL]
        if len(symbol) != 1 or symbol[0]["index"] != SYMBOL_INDEX or symbol[0]["ordinal"] != 14 or len(bound) != 1:
            raise ValueError("Native guard import changed")
        if bound[0]["kind"] != "lazy_bind" or bound[0]["address"] != "0x10299d230":
            raise ValueError("Native guard slot changed")
        dependency = before.dylibs[0]
        if dependency["name"] != "@executable_path/../Frameworks/libActivation.dylib" or dependency["size"] != 80:
            raise ValueError("Native dependency command changed")
        out = bytearray(thin)
        out[TEXT_OFFSET:TEXT_OFFSET + TEXT_SIZE] = clear
        name = b"@executable_path/../Frameworks/SimsMacLocal.dylib\0"
        command = struct.pack("<6I", 0xc, 80, 24, 0, 0x10000, 0x10000) + name
        if len(command) > 80:
            raise ValueError("Helper dependency exceeds original command")
        out[dependency["offset"]:dependency["offset"] + 80] = command.ljust(80, b"\0")
        lazy_start = before.dyld["lazy_bind_off"]
        lazy_end = lazy_start + before.dyld["lazy_bind_size"]
        needle = SYMBOL.encode() + b"\0"
        if out[lazy_start:lazy_end].count(needle) != 1:
            raise ValueError("Unique lazy guard record required")
        position = out.index(needle, lazy_start, lazy_end)
        if out[position - 2:position] != b"\x1e\x40":
            raise ValueError("Native guard ordinal encoding changed")
        out[position - 2] = 0x11
        descriptor = before.symtab["symoff"] + 16 * SYMBOL_INDEX + 6
        if struct.unpack_from("<H", out, descriptor)[0] != 14 << 8:
            raise ValueError("Native guard symbol descriptor changed")
        struct.pack_into("<H", out, descriptor, 1 << 8)
        patches = []
        for offset, expected, target in CALLS:
            original_call = bytes.fromhex(expected)
            if out[offset:offset + 4] != original_call or branch(offset, target) != original_call:
                raise ValueError("Native instruction/callee mismatch at " + hex(offset))
            replacement = branch(offset, STUB)
            out[offset:offset + 4] = replacement
            patches.append({"offset": hex(offset), "before": expected, "after": replacement.hex()})
        if mode == "offline-local":
            for offset, expected, replacement in OFFLINE:
                before_bytes, after_bytes = bytes.fromhex(expected), bytes.fromhex(replacement)
                if out[offset:offset + len(before_bytes)] != before_bytes or len(before_bytes) != len(after_bytes):
                    raise ValueError("Offline instruction mismatch at " + hex(offset))
                out[offset:offset + len(before_bytes)] = after_bytes
                patches.append({"offset": hex(offset), "before": expected, "after": replacement})
        # Verify the full code section, including every byte outside the five calls.
        expected_text = bytearray(clear)
        for item in patches:
            at = int(item["offset"], 16) - TEXT_OFFSET
            replacement = bytes.fromhex(item["after"])
            expected_text[at:at + len(replacement)] = replacement
        if out[TEXT_OFFSET:TEXT_OFFSET + TEXT_SIZE] != expected_text:
            raise ValueError("Unexpected native code change")
        inspection.write_bytes(out)
        after = MachO(inspection)
        for kind, entries in before_bind.items():
            expected = [dict(b, ordinal=1) if b["name"] == SYMBOL else b for b in entries]
            if bindings(after, kind) != expected:
                raise ValueError("Unexpected binding change")
        if after.dylibs[1:] != before.dylibs[1:]:
            raise ValueError("Native framework dependencies changed")
        allowed = [(TEXT_OFFSET, TEXT_OFFSET + TEXT_SIZE),
                   (dependency["offset"], dependency["offset"] + 80),
                   (position - 2, position - 1), (descriptor, descriptor + 2)]
        last = 0
        for start, end in sorted(allowed):
            if out[last:start] != thin[last:start]:
                raise ValueError("Unexpected change outside bounded ranges")
            last = end
        if out[last:] != thin[last:]:
            raise ValueError("Unexpected native suffix change")
    # Exclusive publication after all validation; never overwrites an input.
    fd = os.open(output, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o755)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(out)
            stream.flush()
            os.fsync(stream.fileno())
    except BaseException:
        output.unlink()
        raise
    return {"game_version": "1.130.60.1230", "mode": mode,
            "native_patch_revision": NATIVE_PATCH_REVISION,
            "source_sha256": sha(original), "unsigned_sha256": sha(out),
            "native_arm64_only": True, "native_macos_frameworks_preserved": True,
            "runtime_verified": False, "patches": patches,
            "online_callbacks_unchanged": True, "inverse_setter_unchanged": True}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True, type=Path)
    parser.add_argument("--capture", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--mode", default="online-local", choices=("online-local", "offline-local"))
    args = parser.parse_args()
    print(json.dumps(reconstruct(args.source, args.capture, args.output, args.mode), indent=2))
