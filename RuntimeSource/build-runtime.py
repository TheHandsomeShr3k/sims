#!/usr/bin/env python3
"""Compile the PortToIos compatibility runtime without installing or launching it."""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
import subprocess


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    source = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path, default=source / "build")
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    library = output / "SimsCompat.dylib"
    command = ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "arm64", "-dynamiclib",
               "-fobjc-arc", "-fexceptions", "-Werror", "-install_name", "@rpath/SimsCompat.dylib",
               "-miphoneos-version-min=14.0", f"-ffile-prefix-map={source}=/src/sims/RuntimeSource",
               f"-fdebug-prefix-map={source}=/src/sims/RuntimeSource"]
    for framework in ["UIKit", "Foundation", "QuartzCore", "CoreGraphics", "AudioToolbox",
                      "AVFoundation", "GameController"]:
        command.extend(["-framework", framework])
    command.extend(["-Wl,-reexport_framework,CoreServices", "-o", str(library), str(source / "SimsCompat.m")])
    build = subprocess.run(command, capture_output=True, text=True)
    log = build.stdout + build.stderr
    (output / "build-output.log").write_text(log)
    report = {
        "version": "1.33", "base_version": "1.32",
        "at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "source_sha256": sha(source / "SimsCompat.m"),
        "content_root_header_sha256": sha(source / "PortContentRoot.h"),
        "headers_sha256": {name:sha(source / name) for name in ["PortContentRoot.h","PortContentNamespace.h","PortDataValidation.h","PortContentGuide.h","PortPackDiscovery.h","PortPackCatalog.h"]},
        "command": command, "exit_code": build.returncode,
        "warnings": log.count("warning:"), "device_tested": False,
        "scope": "Per-pack bundled/external descriptor validation and atomic generated full/Delta namespaces; complete base Data manifest readiness gate; persistent UIKit import tutorial. Native-supported unlisted packs receive structural/version discovery; pinned complete packs remain exact. Unknown IDs block with profile-update guidance. Existing native publisher, authentication and health-reference schema retained."
    }
    if build.returncode == 0:
        validation = subprocess.run(["xcrun", "dyld_info", "-validate_only", str(library)],
                                    capture_output=True, text=True)
        (output / "dyld-validation.log").write_text(validation.stdout + validation.stderr)
        report.update(dylib_sha256=sha(library), dyld_validation_exit_code=validation.returncode)
    (output / "build-report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))
    return build.returncode or report.get("dyld_validation_exit_code", 1)


if __name__ == "__main__":
    raise SystemExit(main())
