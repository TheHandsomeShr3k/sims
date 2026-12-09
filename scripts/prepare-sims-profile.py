#!/usr/bin/env python3
"""Build the private, version-pinned Sims profile from an existing owned port.

This is a build-time utility. PortToIos itself does not invoke Python or require
the original project. Inputs are read-only; the output contains no game Data or
pack payloads. Those are selected from the user's installation during export.
"""
import argparse
import hashlib
import json
import pathlib
import plistlib
import re
import shutil
import tempfile
import zipfile

GAME_VERSION = "1.129.39.1230"
RUNTIME_VERSION = "1.34"
INI_HASH = "fdf9d8e0fc03271feabdae499c7c6f6dcb79132d87d9172f733cf9f1c50f9c0b"
MANIFEST_HASH = "ac6e6f6202d90a437ae257025e387844e0aff0d39154bf5c888e5f519a6e6f15"
PREVIOUS_SHIM_HASH = "d51fa5eacf10bb652cbb514878a361f7fc91e80797be6a1ab24dbdece2255f63"
MAC_HASHES = [
    "8c48af71e1433c297657eaab90a5809b918bc6e4aa6ec21b5924d2cd03e566b3",
    "d823676080118582d8ad00da60dc702a51d3e8598982c2866b21cb28511e83cd",
    "6c04fcecc3c0b6afce50e8b034391f31e41e98a10b1affdde138ed70a8a0aa79",
]


def sha256(path):
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def regular_tree(root):
    for path in sorted(root.rglob("*")):
        if path.is_symlink() or not (path.is_dir() or path.is_file()):
            raise ValueError(f"Unsupported source entry: {path}")
        if path.is_file():
            yield path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime-app", required=True, type=pathlib.Path)
    parser.add_argument("--mac-app", required=True, type=pathlib.Path)
    parser.add_argument("--shim", required=True, type=pathlib.Path)
    parser.add_argument("--output", type=pathlib.Path,
                        default=pathlib.Path(__file__).resolve().parents[1] / "ProfileAssets/Sims4")
    args = parser.parse_args()
    runtime = args.runtime_app.resolve(strict=True)
    mac = args.mac_app.resolve(strict=True)
    shim = args.shim.resolve(strict=True)
    assert runtime.suffix == ".app" and mac.suffix == ".app"
    assert sha256(mac / "Contents/Resources/Default.ini") == INI_HASH, "Unsupported game version"
    assert sha256(mac / "Contents/MacOS/The Sims 4") in MAC_HASHES, "Unsupported source executable"
    assert sha256(runtime / "Frameworks/SimsCompat.dylib") == PREVIOUS_SHIM_HASH, "Expected frozen 1.30 runtime"
    manifest = runtime / "GameData/SimsPackManifest.json"
    assert sha256(manifest) == MANIFEST_HASH, "Unexpected original pack manifest"
    previous_info = plistlib.loads((runtime / "Info.plist").read_bytes())
    assert previous_info["CFBundleShortVersionString"] == "1.30"
    assert previous_info["CFBundleIdentifier"] == "com.ea.sims4.ipadport"
    source_files = list(regular_tree(runtime))
    assert len(source_files) == 114, "Unexpected frozen runtime inventory"
    assert not (runtime / "GameData/Content").exists(), "Template must not include external game content"
    with shim.open("rb") as handle:
        assert handle.read(4) == bytes.fromhex("cffaedfe"), "Shim is not a Mach-O binary"
    build_report = json.loads((shim.parent / "build-report.json").read_text())
    assert build_report["version"] == RUNTIME_VERSION, "Runtime version does not match this profile builder"
    assert build_report["dylib_sha256"] == sha256(shim), "Runtime differs from its build report"
    assert build_report["exit_code"] == build_report["warnings"] == build_report["dyld_validation_exit_code"] == 0

    base_files = []
    data_root = mac / "Contents/Data"
    for path in regular_tree(data_root):
        item = {"path": path.relative_to(data_root).as_posix(), "bytes": path.stat().st_size}
        with path.open("rb") as handle:
            header = handle.read(12)
        if path.suffix.lower() in (".package", ".world"):
            assert len(header) == 12 and header[:4] == b"DBPF", f"Invalid DBPF: {path}"
            item["header12"] = header.hex()
        else:
            item["sha256"] = sha256(path)
        base_files.append(item)
    assert len(base_files) == 74, "Unexpected base data inventory"

    frozen_source = pathlib.Path(__file__).resolve().parents[1] / "RuntimeSource/SimsCompat-1.30.m"
    assert sha256(frozen_source) == "74a529745211717710fad847c2cd8a147a539aaf5a57083570556ff61fe39266"
    table = re.search(r'static const char sc_dlc_native_pack_ids\[149\]\[6\] = \{(.*?)\};',
                      frozen_source.read_text(), re.S)
    assert table is not None, "Missing native pack table"
    native_ids = re.findall(r'"([A-Z]{2}[0-9]{2,3})"', table.group(1))
    assert len(native_ids) == len(set(native_ids)) == 149
    native_pack_ids = {name: index + 1 for index, name in enumerate(native_ids)}
    manifest_object = json.loads(manifest.read_text())
    assert all(native_pack_ids[pack["id"]] == pack["enum"] for pack in manifest_object["packs"])

    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="porttoios-profile-", dir=args.output.parent) as temp:
        staging = pathlib.Path(temp)
        app = staging / "Payload/TheSims4.app"
        shutil.copytree(runtime, app)
        shutil.copy2(shim, app / "Frameworks/SimsCompat.dylib")
        info = dict(previous_info)
        info.update(CFBundleShortVersionString=RUNTIME_VERSION, CFBundleVersion=RUNTIME_VERSION,
                    PortToIosBundledContent=True, PortToIosDynamicPacks=True, SimsLocalProfileSeed=True)
        (app / "Info.plist").write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_XML, sort_keys=False))
        data_manifest = dict(schema=1, baseGameVersion=GAME_VERSION, files=base_files)
        (app / "GameData/PortToIosDataManifest.json").write_text(json.dumps(data_manifest, indent=2) + "\n")
        all_files = list(regular_tree(app))
        archive = staging / "runtime.zip"
        with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as target:
            target.write(staging / "Payload", "Payload/")
            target.write(app, "Payload/TheSims4.app/")
            for path in sorted(app.rglob("*")):
                target.write(path, path.relative_to(staging).as_posix())
        with zipfile.ZipFile(archive) as check:
            assert check.testzip() is None
            names = check.namelist()
            assert len(names) == len(set(names))
            for source in source_files:
                relative = source.relative_to(runtime).as_posix()
                if relative not in ("Info.plist", "Frameworks/SimsCompat.dylib"):
                    assert hashlib.sha256(check.read("Payload/TheSims4.app/" + relative)).hexdigest() == sha256(source)

        profile = dict(schema=1, supportedGameVersion=GAME_VERSION, runtimeVersion=RUNTIME_VERSION,
                       defaultINIHash=INI_HASH, macExecutableSHA256=MAC_HASHES,
                       runtimeArchiveSHA256=sha256(archive), manifestSHA256=MANIFEST_HASH,
                       runtimeUncompressedBytes=sum(path.stat().st_size for path in all_files),
                       baseDataFiles=base_files, nativePackIDs=native_pack_ids)
        shutil.copy2(archive, args.output / "runtime.zip")
        shutil.copy2(manifest, args.output / "SimsPackManifest.json")
        (args.output / "profile.json").write_text(json.dumps(profile, indent=2) + "\n")
        proof = dict(runtime_version=RUNTIME_VERSION, game_version=GAME_VERSION,
                     original_files_preserved=112, original_files=114,
                     changed_files=["Info.plist", "Frameworks/SimsCompat.dylib"],
                     added_files=["GameData/PortToIosDataManifest.json"],
                     shim_sha256=sha256(shim), runtime_archive_sha256=profile["runtimeArchiveSHA256"],
                     base_data_files=len(base_files), base_data_bytes=sum(x["bytes"] for x in base_files),
                     native_pack_ids=len(native_pack_ids), dynamic_pack_discovery=True,
                     game_data_embedded_in_template=False, device_test=False)
        (args.output / "provenance.json").write_text(json.dumps(proof, indent=2) + "\n")
        print(json.dumps(proof, indent=2))


if __name__ == "__main__":
    main()
