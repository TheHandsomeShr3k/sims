#!/usr/bin/env python3
"""Stage the 1.130 game engine for the iOS port without touching the Mac game.

This builds the native foundation only. The new SimsCompat library and its
version-specific guards are built separately before the runtime is releasable.
All inputs are pinned to the measured 1.130 Mac executable and decoded text.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import sys
import zipfile

ROOT = Path(__file__).resolve().parents[1]
NATIVE = ROOT / "ResourceAssets/MacModes/versions/1.130.60.1230/native"
CONTROLLER = ROOT / "ResourceAssets/MacModes/scripts"
sys.path.insert(0, str(CONTROLLER))
from native130_reconstruct import (  # noqa: E402
    SOURCE_SHA256, TEXT_OFFSET, TEXT_SIZE, TEXT_SHA256, STUB, SYMBOL, SYMBOL_INDEX,
    branch, reconstruct,
)
from patch_native import arm64_slice  # noqa: E402
from macho_dedup import LOADS, commands, deduplicate, dependency  # noqa: E402

GAME_VERSION = "1.130.60.1230"
DEFAULT_INI_SHA256 = "4bedeb59f6356cfe82fd8bed9b43178cc5c523cfbb0d3a5964bbc7c287b90c15"
GAME_APP = Path("/Applications/EA Games/The Sims 4.app")
BASE_ARCHIVE = ROOT / "ProfileAssets/Sims4/runtime.zip"
DEFAULT_OUTPUT = ROOT / ".build/ios-1.130/new-runtime/TheSims4.app"
GAME_LIBRARIES = (
    "Simulation.dylib", "libpython370.dylib",
    "lib-dynload/select.dylib", "lib-dynload/_socket.dylib",
    "lib-dynload/_scproxy.dylib", "lib-dynload/_posixsubprocess.dylib",
    "lib-dynload/cython_utils.dylib", "lib-dynload/pyexpat.dylib",
    "lib-dynload/unicodedata.dylib",
)
EXTSN = ((b"_getgroups$DARWIN_EXTSN", b"_getgroups"),
         (b"_realpath$DARWIN_EXTSN", b"_realpath"),
         (b"_select$DARWIN_EXTSN", b"_select"),
         (b"_syslog$DARWIN_EXTSN", b"_syslog"))
RPATH_OLD = b"@executable_path/../Frameworks"
RPATH_NEW = b"@executable_path/Frameworks"
PICK_ALIASES = (
    (0x1E926EC, "49201194", 0x22DA810, "pick-submit-seven-argument"),
    (0x1E931C8, "17ffff97", 0x1E92E24, "pick-update"),
    (0x1E9324C, "030080d2", None, "pick-dispatch-zero-x3"),
)
PICK_COMPLETION_RETURN = (0x1E93258, "80001fd6", "c0035fd6")
WINDOWED_FULLSCREEN_SENTINEL = (0x12445FC, "7f0200f9", "1f2003d5")


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def run(*args):
    result = subprocess.run(args, check=True, text=True, capture_output=True)
    return result.stdout + result.stderr


def command_name(data, pos, size):
    start = struct.unpack_from("<I", data, pos + 8)[0]
    if not 12 <= start < size:
        raise ValueError("Invalid Mach-O load-command string")
    return bytes(data[pos + start:pos + size]).split(b"\0", 1)[0]


def replace_command_name(data, pos, size, replacement):
    start = pos + struct.unpack_from("<I", data, pos + 8)[0]
    old = bytes(data[start:pos + size]).split(b"\0", 1)[0]
    if len(replacement) > len(old):
        raise ValueError(f"Replacement does not fit Mach-O load command: {old!r}")
    data[start:start + len(old)] = replacement.ljust(len(old), b"\0")
    return old.decode(), replacement.decode()


def new_dependency(name, exe):
    if name == "@executable_path/../Frameworks/SimsMacLocal.dylib":
        return "@executable_path/Frameworks/SimsCompat.dylib"
    if name.startswith("@executable_path/../Frameworks/"):
        name = "@executable_path/Frameworks/" + name.split("/../Frameworks/", 1)[1]
    if "/IOKit.framework/" in name:
        return name
    for framework in ("AppKit", "Cocoa", "CoreAudio", "CoreGraphics", "CoreServices"):
        if f"/{framework}.framework/" in name:
            return ("@executable_path/Frameworks/" if exe else "@loader_path/") + "SimsCompat.dylib"
    if "/AudioUnit.framework/" in name:
        return "/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox"
    for prefix in ("/System/Library/Frameworks/", "/System/Library/PrivateFrameworks/"):
        if name.startswith(prefix) and ".framework/Versions/" in name:
            framework = name[len(prefix):].split(".framework/", 1)[0]
            return f"{prefix}{framework}.framework/{framework}"
    return name


def rewrite_load_commands(path, exe):
    data = bytearray(path.read_bytes())
    changes = []
    for cmd, pos, size in commands(data):
        if cmd in LOADS:
            old = dependency(data, pos, size)
            new = new_dependency(old, exe)
            if old != new:
                changes.append(replace_command_name(data, pos, size, new.encode()))
                if new.endswith("/SimsCompat.dylib"):
                    # Several distinct Mac frameworks collapse to the one
                    # compatibility library. Their Mac framework version
                    # fields differ; the replacement image uses version 1.
                    struct.pack_into("<III", data, pos + 12, 0, 0x10000, 0x10000)
        elif cmd == 0x8000001C and exe:
            old = command_name(data, pos, size)
            if old == RPATH_OLD:
                changes.append(replace_command_name(data, pos, size, RPATH_NEW))
    path.write_bytes(data)
    return changes


def patch_extsn(path):
    data = bytearray(path.read_bytes())
    counts = {}
    for old, new in EXTSN:
        count = data.count(old)
        if count:
            data[:] = data.replace(old, new.ljust(len(old), b"\0"))
        counts[old.decode()] = count
    path.write_bytes(data)
    return counts


def macho_identity(path):
    data = path.read_bytes()
    sections = []
    uuid = None
    platform = None
    for cmd, pos, size in commands(data):
        if cmd == 0x1B:
            uuid = data[pos + 8:pos + 24].hex()
        if cmd == 0x32:
            platform = struct.unpack_from("<I", data, pos + 8)[0]
        if cmd == 0x19:
            segment = data[pos + 8:pos + 24].split(b"\0", 1)[0].decode()
            for index in range(struct.unpack_from("<I", data, pos + 64)[0]):
                q = pos + 72 + 80 * index
                section = data[q:q + 16].split(b"\0", 1)[0].decode()
                length, offset = struct.unpack_from("<QI", data, q + 40)
                if section == "__text" and segment == "__TEXT":
                    sections.append(dict(offset=offset, size=length,
                                         sha256=hashlib.sha256(data[offset:offset + length]).hexdigest()))
    return dict(uuid=uuid, platform=platform, text=sections, sha256=sha(path), bytes=len(data))


def restore_cpp_guard_import(path):
    """Keep the real C++ guard import on libc++; the shim rebinds its GOT.

    The Mac local-mode reconstruction routes this import to SimsMacLocal's
    ordinal one. The iOS shim exports no guard_release symbol, so carrying
    that routing into an iOS image would fail before the shim can initialize.
    """
    data = bytearray(path.read_bytes())
    symtab = dyld = None
    for cmd, pos, size in commands(data):
        if cmd == 2:
            symtab = struct.unpack_from("<4I", data, pos + 8)
        if cmd in (0x22, 0x80000022):
            dyld = struct.unpack_from("<10I", data, pos + 8)
    if symtab is None or dyld is None:
        raise ValueError("Guard import metadata missing")
    symbol_offset, symbol_count, string_offset, string_size = symtab
    if SYMBOL_INDEX >= symbol_count:
        raise ValueError("Guard symbol index changed")
    slot = symbol_offset + 16 * SYMBOL_INDEX
    string_index = struct.unpack_from("<I", data, slot)[0]
    name = bytes(data[string_offset + string_index:string_offset + string_size]).split(b"\0", 1)[0]
    if name != SYMBOL.encode() or struct.unpack_from("<H", data, slot + 6)[0] != 1 << 8:
        raise ValueError("Mac adapter guard symbol identity changed")
    lazy_offset, lazy_size = dyld[6:8]
    needle = SYMBOL.encode() + b"\0"
    lazy = bytes(data[lazy_offset:lazy_offset + lazy_size])
    if lazy.count(needle) != 1:
        raise ValueError("Guard lazy bind record ambiguous")
    position = lazy_offset + lazy.index(needle)
    if data[position - 2:position] != b"\x11\x40":
        raise ValueError("Guard lazy bind ordinal changed")
    data[position - 2] = 0x1E  # original libc++ dependency ordinal 14
    struct.pack_into("<H", data, slot + 6, 14 << 8)
    path.write_bytes(data)
    return dict(symbol=SYMBOL, symbol_index=SYMBOL_INDEX,
                original_dependency_ordinal=14, ios_binding="libc++",
                lazy_opcode_offset=position - 2, nlist_descriptor_offset=slot + 6)


def convert_image(source, target, exe=False):
    target.parent.mkdir(parents=True, exist_ok=True)
    if exe:
        shutil.copy2(source, target)
    else:
        run("lipo", str(source), "-thin", "arm64", "-output", str(target))
    before = macho_identity(target)
    changes = rewrite_load_commands(target, exe)
    temporary = target.with_name(target.name + ".ios")
    try:
        run("vtool", "-set-build-version", "ios", "14.0", "17.0", "-replace",
            "-output", str(temporary), str(target))
        os.replace(temporary, target)
    finally:
        temporary.unlink(missing_ok=True)
    extsn = patch_extsn(target)
    # The historical v1.28.1 fix preserves bind ordinals when rewritten
    # dependencies collapse to the same shim/framework install name.
    run("codesign", "--remove-signature", str(target))
    data, dedup = deduplicate(target.read_bytes())
    if dedup["changed"]:
        target.write_bytes(data)
    after = macho_identity(target)
    if after["platform"] != 2 or after["uuid"] != before["uuid"] or after["text"] != before["text"]:
        raise ValueError(f"Platform/UUID/text invariant failed: {target}")
    run("xcrun", "dyld_info", "-validate_only", str(target))
    return dict(source=str(source), source_sha256=sha(source), before=before,
                output=str(target), after=after, dependency_changes=changes,
                extsn=extsn, dedup_changed=dedup["changed"],
                dedup_mapping=dedup.get("mapping"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--main", type=Path, required=True, help="Pristine 1.130 Mac executable")
    parser.add_argument("--mac-app", type=Path, default=GAME_APP)
    parser.add_argument("--base-archive", type=Path, default=BASE_ARCHIVE)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    args = parser.parse_args()
    source_main = args.main.resolve(strict=True)
    mac_app = args.mac_app.resolve(strict=True)
    archive = args.base_archive.resolve(strict=True)
    output = args.output.absolute()
    if output.exists() or output.is_symlink():
        raise ValueError(f"Output already exists: {output}")
    if sha(source_main) != SOURCE_SHA256:
        raise ValueError("Unrecognized original 1.130 executable")
    original_ini = mac_app / "Contents/Resources/Default.ini"
    if sha(original_ini) != DEFAULT_INI_SHA256:
        raise ValueError("Mac resources are not the matching 1.130 version")
    capture = NATIVE / "mac-original-text.bin"
    if capture.stat().st_size != TEXT_SIZE or sha(capture) != TEXT_SHA256:
        raise ValueError("Decoded 1.130 text identity failed")
    parent = output.parent
    if parent.exists() and any(parent.iterdir()):
        raise ValueError(f"A fresh staging directory is required: {parent}")
    parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(archive) as source:
        if source.testzip() is not None:
            raise ValueError("Base runtime archive is corrupt")
    run("ditto", "-x", "-k", "--norsrc", "--noextattr", str(archive), str(parent))
    base = parent / "Payload/TheSims4.app"
    if not base.is_dir():
        raise ValueError("Base archive has no iOS app")
    base.rename(output)
    shutil.rmtree(parent / "Payload")
    # The base archive carries the prior port's generated brand. The profile
    # packer injects the current ResourceAssets/Brand into this staging app.
    staged_brand = output / "Brand"
    if staged_brand.exists() or staged_brand.is_symlink():
        if not staged_brand.is_dir() or staged_brand.is_symlink():
            raise ValueError("Unexpected staged Brand layout")
        shutil.rmtree(staged_brand)
    # Only small engine resources are staged. Game Data/Delta/packs are never
    # copied from the installed game by this builder.
    resource_changes = {}
    for name in ("Resources", "Python", "res", "Support"):
        source = mac_app / "Contents" / name
        if not source.is_dir():
            continue
        target = output / "GameData" / name
        if target.exists():
            shutil.rmtree(target)
        shutil.copytree(source, target, symlinks=True)
        resource_changes[name] = len([p for p in target.rglob("*") if p.is_file()])
    for mac_only in ("SimsMacMode.json", "SimsPackManifest.json"):
        (output / "GameData/Resources" / mac_only).unlink(missing_ok=True)
    graphics = output / "GameData/Resources/GraphicsRules.sgr"
    rules = graphics.read_bytes()
    anchor = b'set ConfigGroup Config\ninclude "Ts4CommonRules.sgr"\n'
    minimum = b"setProp $ConfigGroup RenderMinWidth 512\nsetProp $ConfigGroup RenderMinHeight 360\n"
    if rules.count(anchor) != 1 or minimum in rules:
        raise ValueError("Unrecognized 1.130 graphics rules")
    graphics.write_bytes(rules.replace(anchor, anchor + minimum, 1))
    resource_changes["ios_graphics_minimum"] = sha(graphics)
    # Recompile the current game's 333 AIR modules for iOS. The older port's
    # iOS metallib was built from 1.129 and must not accompany 1.130 shaders.
    metal_source = output / "GameData/res/Metal.metallib"
    metal_build = parent / "metal-build"
    run(sys.executable, str(ROOT / "scripts/recompile-ios-metallib.py"),
        str(metal_source), str(metal_build))
    metal_ios = output / "GameData/res/Metal.ios.metallib"
    shutil.copy2(metal_build / "Metal.recompiled.metallib", metal_ios)
    resource_changes["metal_source_sha256"] = sha(metal_source)
    resource_changes["metal_ios_sha256"] = sha(metal_ios)
    decoded_main = bytearray(arm64_slice(source_main.read_bytes()))
    decoded_main[TEXT_OFFSET:TEXT_OFFSET + TEXT_SIZE] = capture.read_bytes()
    decoded_sha = hashlib.sha256(decoded_main).hexdigest()
    if decoded_sha != "207e352646e459c6b0b32e5215e750e09df7786f6ad9283fe96392718efb0caa":
        raise ValueError("Reconstructed decoded 1.130 Main identity failed")
    report = dict(schema=1, game_version=GAME_VERSION, stage="native-foundation", complete=False,
                  runtime_tested=False, source_main_sha256=sha(source_main),
                  analysis_main_sha256=decoded_sha, default_ini_sha256=sha(original_ini),
                  base_archive_sha256=sha(archive), resources=resource_changes, images={},
                  pending=["SimsCompat 1.130 build and complete guard rebase",
                           "32 legacy input guards require 1.130 mapping (test-native-130.py)"],
                  device_validation_pending=["1.130 iOS shader load and pipeline validation",
                                             "iOS gameplay and save/reload validation"])
    mac_candidate = parent / "Main.mac-candidate"
    native_report = reconstruct(source_main, capture, mac_candidate, "offline-local")
    data = bytearray(mac_candidate.read_bytes())
    welcome_site = 0x1386DFC
    welcome_original = branch(welcome_site, 0x164110C)
    if data[welcome_site:welcome_site + 4] != welcome_original:
        raise ValueError("Welcome persistence call guard failed")
    welcome_patch = branch(welcome_site, STUB)
    data[welcome_site:welcome_site + 4] = welcome_patch
    mac_candidate.write_bytes(data)
    native_report["patches"].append(dict(offset=hex(welcome_site),
                                         before=welcome_original.hex(), after=welcome_patch.hex(),
                                         purpose="welcome-persistence-adapter"))
    for site, expected, callee, purpose in PICK_ALIASES:
        before = bytes.fromhex(expected)
        if data[site:site + 4] != before:
            raise ValueError(f"Pick alias instruction guard failed at {site:#x}")
        if callee is not None and branch(site, callee) != before:
            raise ValueError(f"Pick alias callee guard failed at {site:#x}")
        after = branch(site, STUB)
        data[site:site + 4] = after
        native_report["patches"].append(dict(offset=hex(site), before=expected,
                                             after=after.hex(), purpose=purpose,
                                             return_pc=hex(site + 4)))
    site, expected, replacement = PICK_COMPLETION_RETURN
    if data[site:site + 4] != bytes.fromhex(expected):
        raise ValueError("Pick completion tail-branch guard failed")
    data[site:site + 4] = bytes.fromhex(replacement)
    native_report["patches"].append(dict(offset=hex(site), before=expected,
                                         after=replacement, purpose="prevent-duplicate-pick-dispatch"))
    # On macOS, WindowedFullScreen turns the configured resolution into a
    # zero-size auto-mode sentinel. The iOS host is already fullscreen, while
    # the next native mode selector rejects zero width or height. Preserve
    # the loaded ResolutionWidth/Height and every user option/flag instead.
    site, expected, replacement = WINDOWED_FULLSCREEN_SENTINEL
    if data[site:site + 4] != bytes.fromhex(expected):
        raise ValueError("WindowedFullScreen sentinel instruction guard failed")
    data[site:site + 4] = bytes.fromhex(replacement)
    native_report["patches"].append(dict(offset=hex(site), before=expected,
                                         after=replacement,
                                         purpose="ios-windowed-fullscreen-use-configured-resolution"))
    mac_candidate.write_bytes(data)
    report["native_patch_report"] = native_report
    report["ios_guard_import"] = restore_cpp_guard_import(mac_candidate)
    report["images"]["TheSims4"] = convert_image(mac_candidate, output / "TheSims4", exe=True)
    for relative in GAME_LIBRARIES:
        source = mac_app / "Contents/Frameworks" / relative
        if not source.is_file():
            raise ValueError(f"Missing original framework: {source}")
        report["images"][relative] = convert_image(source, output / "Frameworks" / relative)
    mac_candidate.unlink()
    report["files"] = {(key if key == "TheSims4" else "Frameworks/" + key):
                       item["after"]["sha256"] for key, item in report["images"].items()}
    plist = plistlib.loads((output / "Info.plist").read_bytes())
    plist["CFBundleVersion"] = plist["CFBundleShortVersionString"] = "1.37"
    (output / "Info.plist").write_bytes(plistlib.dumps(plist, fmt=plistlib.FMT_XML, sort_keys=False))
    (parent / "native-build-report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps({"output": str(output), "images": len(report["images"]),
                      "native_report": str(parent / "native-build-report.json"),
                      "pending": report["pending"]}, indent=2))


if __name__ == "__main__":
    main()
