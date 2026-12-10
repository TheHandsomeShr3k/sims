#!/usr/bin/env python3
"""Rebase four 1.129 pick helper byte guards to verified 1.130 functions.

Each old guard must match the shipped 1.129 runtime before replacement. New
spans use the measured 1.130 decoded Main, preserving the original helper ABI.
"""

import argparse
import hashlib
import json
from pathlib import Path
import re
import zipfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "RuntimeSource/SimsCompat.m"
REPORT = ROOT / ".build/ios-1.130/four-pick-helpers.json"
# Ends are independently checked against the next function's entry point.
MAPPING = (
    (0x1D15F0, 1168, 0x1C5498, 1152, 0x1C5918),
    (0x1D1A80, 144, 0x1C5918, 136, 0x1C59A0),
    (0x19D1A1C, 388, 0x16BA970, 392, 0x16BAAF8),
    (0x19D1BA0, 572, 0x16BAAF8, 656, 0x16BAD88),
)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--old-runtime", type=Path, required=True, help="Frozen 1.129 runtime ZIP")
    parser.add_argument("--new-main", type=Path, required=True, help="Verified 1.130 iOS Main")
    args = parser.parse_args()
    text = SOURCE.read_text()
    with zipfile.ZipFile(args.old_runtime) as archive:
        old_image = archive.read("Payload/TheSims4.app/TheSims4")
    new_image = args.new_main.read_bytes()
    evidence = []
    for old_offset, old_size, new_offset, new_size, next_entry in MAPPING:
        assert new_offset + new_size == next_entry
        old_name = f"sc_pick_guard_{old_offset:x}"
        new_name = f"sc_pick_guard_{new_offset:x}"
        expression = rf"static const unsigned char {old_name}\[\]=\{{([^}}]*)\}};"
        matches = list(re.finditer(expression, text))
        if len(matches) != 1:
            raise ValueError(f"Expected exactly one old guard: {old_name}")
        original_guard = bytes(int(value, 16) for value in re.findall(r"0x([0-9a-fA-F]{2})", matches[0].group(1)))
        if len(original_guard) != old_size or old_image[old_offset:old_offset + old_size] != original_guard:
            raise ValueError(f"Old guard/source mismatch: {old_name}")
        replacement = new_image[new_offset:new_offset + new_size]
        if len(replacement) != new_size:
            raise ValueError(f"New function truncated: {new_name}")
        encoded = ",".join(f"0x{byte:02x}" for byte in replacement)
        text = text[:matches[0].start()] + f"static const unsigned char {new_name}[]={{" + encoded + "};" + text[matches[0].end():]
        old_entry = f"{{0x{old_offset:x},{old_size},{old_name}}}"
        new_entry = f"{{0x{new_offset:x},{new_size},{new_name}}}"
        if text.count(old_entry) != 1:
            raise ValueError(f"Old guard table entry ambiguous: {old_name}")
        text = text.replace(old_entry, new_entry, 1)
        evidence.append(dict(old_offset=hex(old_offset), old_bytes=old_size,
                             new_offset=hex(new_offset), new_bytes=new_size,
                             next_function=hex(next_entry), old_sha256=sha(original_guard),
                             new_sha256=sha(replacement)))
    old_target = "a4!=sc_pick_base+0x1d1a80"
    new_target = "a4!=sc_pick_base+0x1c5918"
    if text.count(old_target) != 1:
        raise ValueError("Old completion-dispatch helper reference is missing")
    text = text.replace(old_target, new_target, 1)
    SOURCE.write_text(text)
    REPORT.write_text(json.dumps({"game_version": "1.130.60.1230",
                                  "basis": "matched instruction and helper call graph",
                                  "new_main_sha256": sha(new_image), "helpers": evidence}, indent=2) + "\n")
    print(json.dumps({"rebased": len(evidence), "report": str(REPORT)}))


if __name__ == "__main__":
    main()
