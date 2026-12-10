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

ROOT = pathlib.Path(__file__).resolve().parents[1]
GAME_VERSION = "1.130.60.1230"
RUNTIME_VERSION = "1.38"
INI_HASH = "4bedeb59f6356cfe82fd8bed9b43178cc5c523cfbb0d3a5964bbc7c287b90c15"
MANIFEST_HASH = "565cb1fcc8623712a14588617d162273e0f061722287fc5151281f2a7716703c"
ORIGINAL_UI_HASH = "f6b105ad6d8e63b10a8cca6d71f955b0afa927b64eef5169c6482ef16eab8ac7"
OFFLINE_UI_HASH = "3b7dea38cd15bd1d561d2229a6681b29a35ee15dd33311bfeb14052a12bdb28d"
MAC_HASHES = [
    "0dd2e32e5b1b2944332956bc2a1fb0009d403d368cfc855f832dd5fbcd1d5014",
    "26897e6d139c62216e9e1dd26668674955b525b1daf8f300e50da74a31e4c0e0",
    "939102ee9cb84c46d68a32bfcae217fa933ee7b418ef2a312b2d8c0b2df26005",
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
    parser.add_argument("--native-report", required=True, type=pathlib.Path)
    parser.add_argument("--original-ui", required=True, type=pathlib.Path)
    parser.add_argument("--output", type=pathlib.Path,
                        default=pathlib.Path(__file__).resolve().parents[1] / "ProfileAssets/Sims4")
    args = parser.parse_args()
    runtime = args.runtime_app.resolve(strict=True)
    mac = args.mac_app.resolve(strict=True)
    shim = args.shim.resolve(strict=True)
    assert runtime.suffix == ".app" and mac.suffix == ".app"
    assert sha256(mac / "Contents/Resources/Default.ini") == INI_HASH, "Unsupported game version"
    assert sha256(mac / "Contents/MacOS/The Sims 4") in MAC_HASHES, "Unsupported source executable"
    native_report = json.loads(args.native_report.read_text())
    assert native_report["schema"] == 1 and native_report["game_version"] == GAME_VERSION
    assert native_report["complete"] is True and not native_report["pending"], "Native rebase is incomplete"
    assert native_report["source_main_sha256"] == MAC_HASHES[0]
    assert native_report["analysis_main_sha256"] == "207e352646e459c6b0b32e5215e750e09df7786f6ad9283fe96392718efb0caa"
    for relative, expected in native_report["files"].items():
        path = pathlib.PurePosixPath(relative)
        assert not path.is_absolute() and ".." not in path.parts
        assert sha256(runtime / relative) == expected, f"Native runtime changed: {relative}"
    assert "TheSims4" in native_report["files"]
    for key, relative in {
        "metal_source_sha256": "GameData/res/Metal.metallib",
        "metal_ios_sha256": "GameData/res/Metal.ios.metallib",
        "ios_graphics_minimum": "GameData/Resources/GraphicsRules.sgr",
    }.items():
        assert sha256(runtime / relative) == native_report["resources"][key], f"Native graphics changed: {relative}"
    assert sha256(args.original_ui) == ORIGINAL_UI_HASH
    assert sha256(mac / "Contents/Data/Client/UI.package") in (ORIGINAL_UI_HASH, OFFLINE_UI_HASH)
    assert sha256(runtime / "GameData/Resources/Default.ini") == INI_HASH
    manifest = ROOT / "ResourceAssets/MacModes/versions" / GAME_VERSION / "catalog/SimsPackManifest.json"
    assert sha256(manifest) == MANIFEST_HASH, "Unexpected original pack manifest"
    previous_info = plistlib.loads((runtime / "Info.plist").read_bytes())
    assert previous_info["CFBundleIdentifier"] == "com.ea.sims4.ipadport"
    source_files = list(regular_tree(runtime))
    assert not (runtime / "GameData/Content").exists(), "Template must not include external game content"
    with shim.open("rb") as handle:
        assert handle.read(4) == bytes.fromhex("cffaedfe"), "Shim is not a Mach-O binary"
    build_report = json.loads((shim.parent / "build-report.json").read_text())
    assert build_report["version"] == RUNTIME_VERSION, "Runtime version does not match this profile builder"
    assert build_report["dylib_sha256"] == sha256(shim), "Runtime differs from its build report"
    assert build_report["source_sha256"] == sha256(ROOT / "RuntimeSource/SimsCompat.m"), "Runtime source changed after compilation"
    for name, digest in build_report["headers_sha256"].items():
        assert sha256(ROOT / "RuntimeSource" / name) == digest, f"Runtime header changed after compilation: {name}"
    assert build_report["exit_code"] == build_report["warnings"] == build_report["dyld_validation_exit_code"] == 0

    base_files = []
    data_root = mac / "Contents/Data"
    for path in regular_tree(data_root):
        relative = path.relative_to(data_root).as_posix()
        if relative == "Client/UI.package":
            path = args.original_ui
        item = {"path": relative, "bytes": path.stat().st_size}
        with path.open("rb") as handle:
            header = handle.read(12)
        if pathlib.PurePosixPath(relative).suffix.lower() in (".package", ".world"):
            assert len(header) == 12 and header[:4] == b"DBPF", f"Invalid DBPF: {path}"
            item["header12"] = header.hex()
        else:
            item["sha256"] = sha256(path)
        base_files.append(item)
    assert len(base_files) == 74, "Unexpected base data inventory"

    current_source = ROOT / "RuntimeSource/SimsCompat.m"
    table = re.search(r'static const char sc_dlc_native_pack_ids\[149\]\[6\] = \{(.*?)\};',
                      current_source.read_text(), re.S)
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
        brand_source = ROOT / "ResourceAssets/Brand"
        brand_files = list(regular_tree(brand_source))
        assert {path.name for path in brand_files} >= {
            "BobaBaloo2.ttf", "BobaBaloo2-OFL.txt",
            "sims-wordmark-light@3x.png", "sims-wordmark-dark@3x.png",
        }, "Missing guide brand assets"
        assert not (app / "Brand").exists(), "Runtime already contains a Brand directory"
        shutil.copytree(brand_source, app / "Brand")
        shutil.copy2(shim, app / "Frameworks/SimsCompat.dylib")
        shutil.copy2(manifest, app / "GameData/SimsPackManifest.json")
        info = dict(previous_info)
        info.update(CFBundleShortVersionString=RUNTIME_VERSION, CFBundleVersion=RUNTIME_VERSION,
                    PortToIosBundledContent=True, PortToIosDynamicPacks=True, SimsLocalProfileSeed=True, SimsCompanionSettings=True)
        info["UIAppFonts"] = sorted(set(info.get("UIAppFonts", [])) | {"Brand/BobaBaloo2.ttf"})
        (app / "Info.plist").write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_XML, sort_keys=False))
        runtime_files = [dict(item) for item in base_files]
        for item in runtime_files:
            if item["path"] == "Client/UI.package":
                item["variants"] = [dict(bytes=size, sha256=digest) for size, digest in
                                    [(181768726, ORIGINAL_UI_HASH), (181888241, OFFLINE_UI_HASH)]]
        data_manifest = dict(schema=1, baseGameVersion=GAME_VERSION, files=runtime_files)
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
                if relative not in ("Info.plist", "Frameworks/SimsCompat.dylib", "GameData/SimsPackManifest.json", "GameData/PortToIosDataManifest.json"):
                    assert hashlib.sha256(check.read("Payload/TheSims4.app/" + relative)).hexdigest() == sha256(source)

        profile = dict(schema=1, supportedGameVersion=GAME_VERSION, runtimeVersion=RUNTIME_VERSION,
                       defaultINIHash=INI_HASH, macExecutableSHA256=MAC_HASHES,
                       runtimeArchiveSHA256=sha256(archive), manifestSHA256=MANIFEST_HASH,
                       runtimeUncompressedBytes=sum(path.stat().st_size for path in all_files),
                       baseDataFiles=base_files, nativePackIDs=native_pack_ids,
                       baseDataFileVariants=[dict(path="Client/UI.package", bytes=size, sha256=digest,
                                                 header12="444250460200000001000000")
                                             for size, digest in [(181768726, ORIGINAL_UI_HASH), (181888241, OFFLINE_UI_HASH)]])
        shutil.copy2(archive, args.output / "runtime.zip")
        shutil.copy2(manifest, args.output / "SimsPackManifest.json")
        (args.output / "profile.json").write_text(json.dumps(profile, indent=2) + "\n")
        proof = dict(runtime_version=RUNTIME_VERSION, game_version=GAME_VERSION,
                     native_preparation_sha256=sha256(args.native_report),
                     source_main_sha256=native_report["source_main_sha256"],
                     native_files=native_report["files"],
                     changed_files=["Info.plist", "Frameworks/SimsCompat.dylib", "GameData/SimsPackManifest.json"],
                     added_files=["GameData/PortToIosDataManifest.json"] +
                                 ["Brand/" + path.relative_to(brand_source).as_posix() for path in brand_files],
                     shim_sha256=sha256(shim), runtime_archive_sha256=profile["runtimeArchiveSHA256"],
                     base_data_files=len(base_files), base_data_bytes=sum(x["bytes"] for x in base_files),
                     native_pack_ids=len(native_pack_ids), dynamic_pack_discovery=True,
                     game_data_embedded_in_template=False, device_test=False, local_profile_seed=True)
        (args.output / "provenance.json").write_text(json.dumps(proof, indent=2) + "\n")
        print(json.dumps(proof, indent=2))


if __name__ == "__main__":
    main()
