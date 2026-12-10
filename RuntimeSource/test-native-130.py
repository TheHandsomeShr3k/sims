#!/usr/bin/env python3
"""Check compiled-in native ABI guards against the actual 1.130 iOS main.

This checks artifact bytes and linkage metadata, not on-device execution.
It deliberately fails against a 1.129 image or an incomplete native rebase.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import struct
import subprocess

ROOT = Path(__file__).resolve().parent
UUID = bytes.fromhex("7eb25478eef23a1d9469bfa4a6cb3176")


def integers(text):
    text = re.sub(r"/\*.*?\*/|//[^\n]*", "", text, flags=re.S)
    return [int(value, 0) for value in re.findall(r"0x[0-9a-fA-F]+|\b[0-9]+\b", text)]


def native_image(path):
    image = path.read_bytes()
    assert image[:8] == bytes.fromhex("cffaedfe0c000001"), "Expected thin ARM64 Mach-O"
    segments, uuids, platforms = [], [], []
    position = 32
    for _ in range(struct.unpack_from("<I", image, 16)[0]):
        command, length = struct.unpack_from("<II", image, position)
        assert 8 <= length <= len(image) - position
        if command == 0x19:
            name, address, size, offset, file_size = struct.unpack_from("<16s4Q", image, position + 8)
            segments.append((name.rstrip(b"\0"), address, size, offset, file_size))
        elif command == 0x1B:
            uuids.append(image[position + 8:position + 24])
        elif command == 0x32:
            platforms.append(struct.unpack_from("<I", image, position + 8)[0])
        position += length
    assert platforms == [2], "Not an iOS device image"
    base = next(row[1] for row in segments if row[0] == b"__TEXT")

    def read(offset, length):
        address = base + offset
        for _, vm, _, file_offset, file_size in segments:
            if vm <= address and address + length <= vm + file_size:
                start = file_offset + address - vm
                return image[start:start + length]
        raise ValueError(f"Unbacked image range {offset:#x}+{length:#x}")

    return image, base, uuids, read


def inspect(main, source):
    image, base, uuids, read = native_image(main)
    assert uuids == [UUID], "Wrong native game identity"

    arrays = {}
    pattern = r"static const (uint32_t|uint8_t|unsigned char) (sc_(?:dlc_guard|ui_guard|pick_guard|ui_contact_guard|scroll_guard)\w*)\[\s*\d*\s*\]\s*=\s*\{(.*?)\};"
    for kind, name, body in re.findall(pattern, source, re.S):
        values = integers(body)
        arrays[name] = b"".join(struct.pack("<I", value) for value in values) if kind == "uint32_t" else bytes(values)
    guards = []
    for table in ("sc_ui_dlc_guards", "sc_pick_code_guards", "sc_ui_contact_guards", "sc_scroll_code_guards"):
        match = re.search(r"\b" + table + r"\[\]\s*=\s*\{(.*?)\};", source, re.S)
        assert match, f"Missing guard table {table}"
        for offset, middle, last in re.findall(r"\{\s*(0x[0-9a-fA-F]+)[uU]?,\s*([^,{}]+),\s*([^{}]+)\}", match[1]):
            if middle.strip() in arrays:
                name = middle.strip()
                assert last.strip() == "sizeof " + name
                size = len(arrays[name])
            else:
                name = last.strip()
                size = int(middle.strip(), 0)
            assert name in arrays and size == len(arrays[name]), f"Guard length mismatch {name}"
            guards.append((int(offset, 16), name, arrays[name]))
    for offset, name in re.findall(r"sc_dlc_native_words_match\(base\s*\+\s*(0x[0-9a-fA-F]+)[uU]?,\s*(sc_dlc_guard_\w+),", source):
        guards.append((int(offset, 16), name, arrays[name]))
    assert len(guards) >= 68, "Guard inventory unexpectedly incomplete"
    # These adapters keep short ABI checks local to their function. Check them
    # too: a correct guard table alone would miss a stale CAS or profile offset.
    for function in ("sc_input_trace_cas", "sc_offline_frontend_capture",
                     "sc_profile_try_adapter", "sc_dlc_require_guard_binding"):
        match = re.search(r"\b" + function + r"\([^;{}]*\)\s*\{(.*?)^\}", source, re.S | re.M)
        assert match, f"Missing adapter {function}"
        body = match[1]
        local = {name: bytes(integers(values)) for name, values in re.findall(
            r"const (?:uint8_t|unsigned char) (\w+)\[\s*\d*\s*\]\s*=\s*\{(.*?)\};", body, re.S)}
        reads = re.findall(
            r"sc_(?:input_trace_read|offline_frontend_read|profile_read|safe_read)"
            r"\(base\s*\+\s*(0x[0-9a-fA-F]+),\s*(\w+),\s*([^)]*)\)"
            r"(?:\s*!=\s*KERN_SUCCESS)?\s*\|\|\s*memcmp\(\2,\s*(\w+),", body)
        assert reads, f"No inline ABI checks found in {function}"
        for offset, _, size, name in reads:
            assert name in local, f"Missing inline bytes {function}:{name}"
            if size.strip().isdigit():
                assert int(size) == len(local[name])
            guards.append((int(offset, 16), function + ":" + name, local[name]))
    pointer_table = re.search(r"sc_contact_ui_pointer_guards\[\]\s*=\s*\{(.*?)\};", source, re.S)
    assert pointer_table, "Missing UI pointer ABI checks"

    def constant(expression):
        expression = expression.replace("(uintptr_t)", "").replace(" ", "")
        atom = r"(?:0x[0-9a-fA-F]+|[0-9]+)"
        assert re.fullmatch(r"[+-]?" + atom + r"(?:[+-]" + atom + r")*", expression)
        return sum(int(part, 0) for part in re.findall(r"[+-]?" + atom, expression))

    for index, (offset, value, relative) in enumerate(re.findall(
            r"\{([^,{}]+),([^,{}]+),(YES|NO)\}", pointer_table[1])):
        value = constant(value) + (base if relative == "YES" else 0)
        guards.append((constant(offset), f"ui_pointer_{index}", struct.pack("<Q", value & ((1 << 64) - 1))))
    failures = []
    # WindowedFullScreen's desktop zero-size sentinel is incompatible with
    # this iOS host. Keep the configured resolution while preserving the
    # native mode selector's strict rejection of zero dimensions.
    for offset, expected, description in (
            (0x12445F4, "60860039", "WindowedFullScreen flag store changed"),
            (0x12445F8, "c0000034", "WindowedFullScreen branch changed"),
            (0x12445FC, "1f2003d5", "iOS fullscreen resolution adaptation missing"),
            (0x126DEA8, "21070034", "Native zero-width rejection changed"),
            (0x126DEAC, "02070034", "Native zero-height rejection changed")):
        if read(offset, 4) != bytes.fromhex(expected):
            failures.append({"offset": hex(offset), "error": description})
    # The completion adapter invokes the native callback itself. Leaving the
    # original tail branch in place would dispatch it twice after returning.
    if read(0x1E93258, 4) != bytes.fromhex("c0035fd6"):
        failures.append({"offset": "0x1e93258", "error": "Pick completion must return after the adapter dispatch"})
    for offset in (0x1E926EC, 0x1E931C8, 0x1E9324C):
        word = struct.unpack("<I", read(offset, 4))[0]
        displacement = word & 0x03FFFFFF
        if displacement & 0x02000000:
            displacement -= 0x04000000
        if word >> 26 != 0x25 or offset + displacement * 4 != 0x22EF140:
            failures.append({"offset": hex(offset), "error": "Pick call is not routed to the compatibility adapter"})
    callback = re.search(r"a4\s*!=\s*sc_pick_base\s*\+\s*(0x[0-9a-fA-F]+)", source)
    if not callback or int(callback[1], 16) != 0x1C5918:
        failures.append({"error": "Pick completion callback does not match the guarded native helper"})
    for offset, name, expected in guards:
        try:
            actual = read(offset, len(expected))
        except ValueError as error:
            failures.append({"guard": name, "offset": hex(offset), "error": str(error)})
            continue
        if actual != expected:
            failures.append({"guard": name, "offset": hex(offset), "length": len(expected),
                             "expected_sha256": hashlib.sha256(expected).hexdigest(),
                             "actual_sha256": hashlib.sha256(actual).hexdigest()})
    import_text = subprocess.check_output(["xcrun", "dyld_info", "-imports", str(main)], text=True)
    imports = dict(re.findall(r"^\s+(\S+)\s+\(from ([^)]+)\)", import_text, re.M))
    # The macOS reconstruction routes this import to SimsMacLocal. The iOS
    # shim rebinds the standard libc++ import instead; it does not export it.
    for symbol, provider in (("___cxa_guard_release", "libc++"), ("_syslog", "libSystem")):
        if imports.get(symbol) != provider:
            failures.append({"import": symbol, "expected_provider": provider,
                             "actual_provider": imports.get(symbol)})
    for symbol in imports:
        if "$DARWIN_EXTSN" in symbol:
            failures.append({"import": symbol, "error": "macOS-only symbol variant remains"})
    table = re.search(r"static const uintptr_t tableOffsets\[54\]\s*=\s*\{(.*?)\};", source, re.S)
    assert table, "Missing local-profile ABI table"
    offsets = integers(table[1])
    assert len(offsets) == 54
    actual = struct.unpack("<54Q", read(0x28EDFF0, 54 * 8))
    assert actual == tuple(base + x if x else 0 for x in offsets), "Local-profile vtable differs from native image"
    return {"schema": 1, "game_version": "1.130.60.1230", "main_sha256": hashlib.sha256(image).hexdigest(),
            "source_sha256": hashlib.sha256(source.encode()).hexdigest(), "guards": len(guards),
            "guard_bytes": sum(len(data) for _, _, data in guards), "failures": failures,
            "profile_slots": 54, "static_validation_passed": not failures, "device_execution_tested": False}


def inspect_simulation(path, source):
    image, _, uuids, read = native_image(path)
    body = re.search(r"sc_dlc_simulation_identity\([^;{}]*\)\s*\{(.*?)^\}", source, re.S | re.M)[1]
    arrays = {name: bytes(integers(values)) for name, values in re.findall(
        r"static const uint8_t (uuid|getter)\[\d+\]\s*=\s*\{(.*?)\};", body, re.S)}
    offset = int(re.search(r"sc_offline_frontend_read\(base\s*\+\s*(0x[0-9a-f]+),", body)[1], 16)
    valid = uuids == [arrays["uuid"]] and read(offset, len(arrays["getter"])) == arrays["getter"]
    return {"sha256": hashlib.sha256(image).hexdigest(), "getter_offset": hex(offset),
            "identity_and_getter_valid": valid}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--main", type=Path, required=True)
    parser.add_argument("--simulation", type=Path, help="Defaults to Frameworks/Simulation.dylib beside Main")
    parser.add_argument("--source", type=Path, default=ROOT / "SimsCompat.m")
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    source = args.source.read_text()
    report = inspect(args.main, source)
    report["simulation"] = inspect_simulation(
        args.simulation or args.main.parent / "Frameworks/Simulation.dylib", source)
    if not report["simulation"]["identity_and_getter_valid"]:
        report["failures"].append({"simulation": "Identity or registry getter mismatch"})
        report["static_validation_passed"] = False
    encoded = json.dumps(report, indent=2) + "\n"
    if args.report:
        args.report.write_text(encoded)
    print(encoded)
    return 0 if report["static_validation_passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
