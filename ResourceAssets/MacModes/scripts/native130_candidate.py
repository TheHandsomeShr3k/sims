"""Sign a temporary APFS clone and retain only the files needed for a swap.

This command never writes to the installed application. The temporary full
bundle is removed after signature validation and extraction of changed files.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import tempfile
import unicodedata

from native130_reconstruct import reconstruct, SOURCE_SHA256
from native130_artwork import patch as patch_artwork

HERE = Path(__file__).resolve().parents[1] / "versions/1.130.60.1230" if not getattr(__import__("sys"), "frozen", False) else None
CHANGED = ("Contents/MacOS/The Sims 4", "Contents/_CodeSignature/CodeResources", "Contents/CodeResources")
ADDED = ("Contents/Frameworks/SimsMacLocal.dylib", "Contents/Resources/SimsPackManifest.json", "Contents/Resources/SimsMacMode.json")
OFFLINE_CHANGED = ("Contents/Data/Client/UI.package",)


def display_name(value):
    value = unicodedata.normalize("NFC", value.strip())
    if not 1 <= len(value) <= 40 or len(value.encode("utf-8")) > 160 or any(
        unicodedata.category(character) in ("Cc", "Cf", "Cs") for character in value
    ):
        raise ValueError("Local display name must have 1–40 Unicode codepoints, at most 160 UTF-8 bytes and no control/format/surrogate characters")
    return value


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def run(*args):
    result = subprocess.run(list(map(str, args)), capture_output=True, text=True, check=True)
    return result.stdout.strip()


def inventory(root):
    entries = {}
    for parent, directories, files in os.walk(root, followlinks=False):
        for name in sorted(directories + files):
            path = Path(parent) / name
            data = path.lstat()
            kind = stat.S_IFMT(data.st_mode)
            if kind not in (stat.S_IFREG, stat.S_IFDIR, stat.S_IFLNK):
                raise ValueError("Unsupported bundle item: " + str(path))
            entries[str(path.relative_to(root))] = {
                "kind": kind, "bytes": data.st_size if kind == stat.S_IFREG else None,
                "mtime": data.st_mtime_ns if kind == stat.S_IFREG else None,
                "target": os.readlink(path) if kind == stat.S_IFLNK else None}
    return entries


class _OwnedOutput:
    """Record only entries this invocation created, for conservative rollback."""

    def __init__(self, root):
        self.root = root
        self.entries = [(root, self._identity(root))]

    @staticmethod
    def _identity(path):
        item = path.lstat()
        return item.st_dev, item.st_ino

    def _destination(self, relative):
        relative = Path(relative)
        directory = self.root
        for component in relative.parts[:-1]:
            directory = directory / component
            if not directory.exists() and not directory.is_symlink():
                directory.mkdir()
                self.entries.append((directory, self._identity(directory)))
            elif not directory.is_dir() or directory.is_symlink():
                raise ValueError("Payload parent is not an owned directory")
        return self.root / relative

    def copy(self, source, relative):
        destination = self._destination(relative)
        fd = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        self.entries.append((destination, self._identity(destination)))
        os.close(fd)
        shutil.copy2(source, destination)
        return destination

    def write_text(self, relative, content):
        destination = self._destination(relative)
        fd = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        self.entries.append((destination, self._identity(destination)))
        with os.fdopen(fd, "w") as stream:
            stream.write(content)
        return destination

    def rollback(self):
        for path, identity in reversed(self.entries):
            try:
                if self._identity(path) != identity:
                    continue
                if path.is_dir() and not path.is_symlink():
                    path.rmdir()  # Leaves any foreign content in place.
                else:
                    path.unlink()
            except (FileNotFoundError, OSError):
                pass


def prepare(app, capture, output, asset_root, mode="online-local", local_display_name="Spieler"):
    asset_root = Path(asset_root)
    app = app.resolve(strict=True)
    name = display_name(local_display_name) if mode == "offline-local" else None
    output = Path(output)
    if output.exists() or output.is_symlink():
        raise ValueError("A new payload directory is required")
    resolved_output = output.resolve(strict=False)
    # APFS firmlinks can expose one inode at paths that Path.resolve() does not
    # collapse (for example /Applications and /System/Volumes/Data/Applications).
    inside_app = resolved_output == app or app in resolved_output.parents
    for ancestor in output.parents:
        try:
            inside_app |= ancestor.samefile(app)
        except FileNotFoundError:
            pass
    if inside_app:
        raise ValueError("Payload output must be outside the source app")
    output.mkdir(mode=0o700)
    owned = _OwnedOutput(output)
    try:
        return _prepare_into(app, capture, output, asset_root, mode, name, owned)
    except BaseException:
        owned.rollback()
        raise


def _prepare_into(app, capture, output, asset_root, mode, name, owned):
    changed_paths = CHANGED + (OFFLINE_CHANGED if mode == "offline-local" else ())
    for relative in ADDED:
        if (app / relative).exists() or (app / relative).is_symlink():
            raise ValueError("Source is not an unmodified installation")
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", app)
    source_inventory = inventory(app)
    original_hashes = {relative: sha(app / relative) for relative in changed_paths}
    if original_hashes[CHANGED[0]] != SOURCE_SHA256:
        raise ValueError("Unknown installed source")
    with tempfile.TemporaryDirectory(prefix="sims-signing-", dir=output.parent) as temp:
        candidate = Path(temp) / "The Sims 4.app"
        run("/bin/cp", "-cRp", app, candidate)
        if inventory(candidate) != source_inventory:
            raise ValueError("APFS clone inventory differs from source")
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", candidate)
        main = candidate / CHANGED[0]
        generated = main.with_name("The Sims 4.candidate")
        report = reconstruct(app / CHANGED[0], capture, generated, mode)
        os.replace(generated, main)
        if mode == "offline-local":
            ui = candidate / OFFLINE_CHANGED[0]
            generated_ui = ui.with_name("UI.candidate.package")
            report["offline_artwork"] = patch_artwork(app / OFFLINE_CHANGED[0], generated_ui, asset_root / "artwork")
            os.replace(generated_ui, ui)
        shutil.copy2(asset_root / "native/build/SimsMacLocal.dylib", candidate / ADDED[0])
        shutil.copy2(asset_root / "catalog/SimsPackManifest.json", candidate / ADDED[1])
        marker = {"schema": 1, "mode": mode, "version": "1.130.60.1230",
                  "runtime_verified": False, "original_main_sha256": SOURCE_SHA256,
                  "packs_root": str(app.parent / "The Sims 4 Packs")}
        if name is not None:
            marker["display_name"] = name
        (candidate / ADDED[2]).write_text(json.dumps(marker, indent=2) + "\n")
        entitlements = Path(temp) / "entitlements.plist"
        entitlements.write_bytes(plistlib.dumps({"com.apple.security.cs.disable-executable-page-protection": True,
                                                "com.apple.security.cs.disable-library-validation": True}))
        run("/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", "--options", "runtime",
            "--entitlements", entitlements, candidate)
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", candidate)
        candidate_inventory = inventory(candidate)
        changed = {p for p in set(source_inventory) | set(candidate_inventory)
                   if source_inventory.get(p) != candidate_inventory.get(p)}
        if not changed <= set(changed_paths + ADDED):
            raise ValueError("Signing changed unexpected paths: " + repr(sorted(changed - set(changed_paths + ADDED))))
        changes = []
        for relative in changed_paths + ADDED:
            expected = original_hashes.get(relative)
            updated = sha(candidate / relative)
            if expected == updated:
                continue
            destination = owned.copy(candidate / relative, relative)
            if sha(destination) != updated:
                raise ValueError("Extracted payload differs from signed candidate")
            changes.append({"relative": relative, "original_sha256": expected, "source_sha256": updated})
        if inventory(app) != source_inventory or any(sha(app / p) != digest for p, digest in original_hashes.items()):
            raise ValueError("Installed original changed during preparation")
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", app)
        report.update(app=str(app), changes=changes, signed_candidate_verified=True,
                      installed_original_unchanged=True, full_bundle_retained=False)
        if name is not None:
            report["display_name"] = name
        owned.write_text("preparation.json", json.dumps(report, indent=2) + "\n")
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--capture", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--mode", default="online-local", choices=("online-local", "offline-local"))
    parser.add_argument("--display-name", default="Spieler")
    args = parser.parse_args()
    print(json.dumps(prepare(args.app, args.capture, args.output, HERE, args.mode, args.display_name), indent=2))
