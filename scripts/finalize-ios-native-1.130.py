#!/usr/bin/env python3
"""Complete the staged 1.130 native runtime after its shim passes ABI checks."""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True, help="Native staging TheSims4.app")
    parser.add_argument("--shim", type=Path, required=True, help="Built SimsCompat.dylib")
    args = parser.parse_args()
    app = args.app.resolve(strict=True)
    shim = args.shim.resolve(strict=True)
    report_path = app.parent / "native-build-report.json"
    report = json.loads(report_path.read_text())
    if report.get("schema") != 1 or report.get("game_version") != "1.130.60.1230" or report.get("complete") is not False:
        raise ValueError("Expected an incomplete 1.130 native staging report")
    if report.get("files", {}).get("TheSims4") != sha(app / "TheSims4"):
        raise ValueError("Staged Main changed since preparation")
    for relative, digest in report["files"].items():
        if sha(app / relative) != digest:
            raise ValueError(f"Staged Mach-O changed: {relative}")
    for key, relative in (("metal_source_sha256", "GameData/res/Metal.metallib"),
                          ("metal_ios_sha256", "GameData/res/Metal.ios.metallib"),
                          ("ios_graphics_minimum", "GameData/Resources/GraphicsRules.sgr")):
        if sha(app / relative) != report["resources"][key]:
            raise ValueError(f"Staged resource changed: {relative}")
    build_path = shim.parent / "build-report.json"
    build = json.loads(build_path.read_text())
    source = ROOT / "RuntimeSource/SimsCompat.m"
    if build.get("version") != "1.38" or build.get("exit_code") != 0 or build.get("warnings") != 0 or build.get("dyld_validation_exit_code") != 0:
        raise ValueError("Shim build did not pass compiler and dyld checks")
    if build.get("source_sha256") != sha(source) or build.get("dylib_sha256") != sha(shim):
        raise ValueError("Shim/source changed since build")
    for header, digest in build.get("headers_sha256", {}).items():
        candidate = ROOT / "RuntimeSource" / header
        if candidate.name != header or sha(candidate) != digest:
            raise ValueError(f"Shim header changed since build: {header}")
    expected_headers = {"PortContentRoot.h", "PortContentNamespace.h", "PortDataValidation.h",
                        "PortContentGuide.h", "PortPackDiscovery.h", "PortPackCatalog.h", "PortUIScale.h", "PortCompanion.h"}
    if set(build.get("headers_sha256", {})) != expected_headers:
        raise ValueError("Incomplete shim header provenance")
    target = app / "Frameworks/SimsCompat.dylib"
    shutil.copy2(shim, target)
    validation_path = app.parent / "native-validation-report.json"
    result = subprocess.run([sys.executable, str(ROOT / "RuntimeSource/test-native-130.py"),
                             "--main", str(app / "TheSims4"), "--source", str(source),
                             "--report", str(validation_path)], text=True, capture_output=True)
    if result.returncode:
        details = json.loads(validation_path.read_text()) if validation_path.exists() else {}
        raise ValueError(f"Native static validation failed: {len(details.get('failures', []))} guards/imports")
    validation = json.loads(validation_path.read_text())
    if validation.get("static_validation_passed") is not True or validation.get("main_sha256") != sha(app / "TheSims4") or validation.get("source_sha256") != sha(source):
        raise ValueError("Native validation report identity mismatch")
    subprocess.run(["xcrun", "dyld_info", "-validate_only", str(target)], check=True,
                   capture_output=True, text=True)
    report["files"]["Frameworks/SimsCompat.dylib"] = sha(target)
    report["shim_build_report_sha256"] = sha(build_path)
    report["native_validation_report_sha256"] = sha(validation_path)
    report["source_sha256"] = sha(source)
    report["guard_count"] = validation["guards"]
    report["guard_bytes"] = validation["guard_bytes"]
    report["pending"] = []
    report["complete"] = True
    report["runtime_tested"] = False
    report_path.write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps({"app": str(app), "report": str(report_path),
                      "complete": report["complete"], "guards": report["guard_count"],
                      "device_validation_pending": report["device_validation_pending"]}, indent=2))


if __name__ == "__main__":
    main()
