"""Regenerate 1.130 guards from the independently checked capture and mapping.

Usage: python3 generate_ui_guards.py CAPTURE UI_MAP_JSON
Only writes this version's guard header. The existing product/offer map is kept.
"""
import hashlib
import json
import re
import struct
import sys
from pathlib import Path

TEXT_OFFSET = 0x1478
TEXT_SHA256 = "2b3daf36bc65b5254ae696c74e9af7b3e1d7e11df550f057ecbadb6ac091c8b3"
STUB = 0x22ef140
ALIASES = (0x1385ef8, 0x13862c8, 0x161bac0, 0x2222afc)


def generate(capture, mapping, destination):
    code = capture.read_bytes()
    if hashlib.sha256(code).hexdigest() != TEXT_SHA256:
        raise ValueError("The verified 1.130 capture is required")
    sites = json.loads(mapping.read_text())["sites"]
    original = destination.read_text()
    keys = re.findall(r"\{0x[0-9a-f]+u,sc_ui_guard_(\w+),sizeof", original)
    if len(keys) != 17 or set(keys) != set(sites):
        raise ValueError("Unexpected UI guard inventory")
    product_map = original[original.index("typedef struct { uint32_t pack_enum;"):]
    arrays = []
    table = []
    for key in keys:
        site = sites[key]["new"]
        offset, size = int(site["offset"], 16), site["guard_span_bytes"]
        observed = code[offset - TEXT_OFFSET:offset - TEXT_OFFSET + size]
        if len(observed) != size or hashlib.sha256(observed).hexdigest() != site["original_guard_sha256"]:
            raise ValueError("Original guard mismatch: " + key)
        expected = bytearray(observed)
        for call in ALIASES:
            if offset <= call < offset + size:
                delta = STUB - call
                if delta % 4 or not -(1 << 27) <= delta < (1 << 27):
                    raise ValueError("ARM64 BL out of range")
                struct.pack_into("<I", expected, call - offset, 0x94000000 | ((delta // 4) & 0x3ffffff))
        rows = ["    " + ",".join(f"0x{v:02x}" for v in expected[i:i + 16]) + "," for i in range(0, size, 16)]
        arrays.append("static const unsigned char sc_ui_guard_" + key + "[] = {\n" + "\n".join(rows) + "\n};")
        table.append(f"{{0x{offset:x}u,sc_ui_guard_{key},sizeof sc_ui_guard_{key}}},")
    destination.write_text("// Generated from verified 1.130.60.1230 __text; expected adapter call aliases included.\n"
                           + "\n".join(arrays) + "\ntypedef struct { uintptr_t offset; const unsigned char *bytes; size_t length; } SCUIDLCGuard;\n"
                           + "static const SCUIDLCGuard sc_ui_dlc_guards[] = {\n"
                           + "\n".join(table) + "\n};\n" + product_map)


if __name__ == "__main__":
    generate(Path(sys.argv[1]), Path(sys.argv[2]), Path(__file__).parent / "native/SCUIEntitlementGuards.inc")
