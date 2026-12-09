"""Integration checks against a separately retained original 1.130 executable.

Run with SIMS_130_ORIGINAL_MAIN pointing to the verified original main binary.
The repository supplies the independently captured decoded __text section.
"""

import hashlib
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "ResourceAssets/MacModes/scripts"))

from native130_reconstruct import (  # noqa: E402
    SOURCE_SHA256,
    TEXT_OFFSET,
    TEXT_SIZE,
    reconstruct,
)
from patch_native import arm64_slice  # noqa: E402
import native130_candidate  # noqa: E402


CAPTURE = ROOT / "ResourceAssets/MacModes/versions/1.130.60.1230/native/mac-original-text.bin"
SOURCE = Path(os.environ.get("SIMS_130_ORIGINAL_MAIN", "/nonexistent/Sims130-original-main"))
EXPECTED_CALLS = (
    (0x13fc4cc, "38523094", "1dcb3b94"),
    (0x1385ef8, "1d150094", "92a43d94"),
    (0x13862c8, "5d1a0094", "9ea33d94"),
    (0x161bac0, "2c6cf997", "a04d3394"),
    (0x2222afc, "03170094", "91310394"),
)
EXPECTED_OFFLINE = (
    (0x12d44a8, "ff8303d1f85f0aa9f6570ba9", "1fa800b920008052c0035fd6"),
    (0x12642b0, "80000037", "1f2003d5"),
    (0x222a2a8, "68170037", "04000014"),
)


@unittest.skipUnless(SOURCE.is_file(), "Set SIMS_130_ORIGINAL_MAIN to a retained original")
class ReconstructionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.original = SOURCE.read_bytes()
        assert hashlib.sha256(cls.original).hexdigest() == SOURCE_SHA256
        cls.thin = arm64_slice(cls.original)
        cls.clear = CAPTURE.read_bytes()

    def test_both_modes_have_exact_byte_diffs(self):
        with tempfile.TemporaryDirectory() as temp:
            online = Path(temp) / "online"
            offline = Path(temp) / "offline"
            online_report = reconstruct(SOURCE, CAPTURE, online, "online-local")
            offline_report = reconstruct(SOURCE, CAPTURE, offline, "offline-local")
            online_bytes = online.read_bytes()
            offline_bytes = offline.read_bytes()
            self.assertEqual(len(online_bytes), len(self.thin))
            self.assertEqual(len(offline_bytes), len(self.thin))
            self.assertEqual(len(online_report["patches"]), 5)
            self.assertEqual(len(offline_report["patches"]), 8)
            self.assertEqual([(int(p["offset"], 16), p["before"], p["after"])
                              for p in online_report["patches"]], list(EXPECTED_CALLS))
            self.assertEqual([(int(p["offset"], 16), p["before"], p["after"])
                              for p in offline_report["patches"][5:]], list(EXPECTED_OFFLINE))
            self.assertEqual(online_report["unsigned_sha256"], hashlib.sha256(online_bytes).hexdigest())
            self.assertEqual(offline_report["unsigned_sha256"], hashlib.sha256(offline_bytes).hexdigest())

            # The entire decoded section must differ from the capture at only five calls.
            expected_online_text = bytearray(self.clear)
            for offset, before, after in EXPECTED_CALLS:
                self.assertEqual(self.clear[offset - TEXT_OFFSET:offset - TEXT_OFFSET + 4], bytes.fromhex(before))
                expected_online_text[offset - TEXT_OFFSET:offset - TEXT_OFFSET + 4] = bytes.fromhex(after)
            self.assertEqual(online_bytes[TEXT_OFFSET:TEXT_OFFSET + TEXT_SIZE], expected_online_text)

            # Offline must change exactly the three separately established guards.
            expected_offline = bytearray(online_bytes)
            for offset, before, after in EXPECTED_OFFLINE:
                old, new = bytes.fromhex(before), bytes.fromhex(after)
                self.assertEqual(online_bytes[offset:offset + len(old)], old)
                expected_offline[offset:offset + len(new)] = new
            self.assertEqual(offline_bytes, expected_offline)

            # Outside decoded code only the dependency command and guard binding may change.
            other_diffs = [i for i in range(len(self.thin))
                           if not TEXT_OFFSET <= i < TEXT_OFFSET + TEXT_SIZE
                           and self.thin[i] != online_bytes[i]]
            dependency = range(0xd4c, 0xd4c + 80)
            self.assertTrue(any(index in dependency for index in other_diffs))
            self.assertIn(0x29ee058, other_diffs)
            self.assertIn(0x2a1b5f7, other_diffs)
            self.assertTrue(all(index in dependency or index in (0x29ee058, 0x2a1b5f7)
                                for index in other_diffs))

    def test_rejects_bad_inputs_without_publishing(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            output = directory / "result"
            bad_source = directory / "bad-source"
            bad_source.write_bytes(self.original[:-1] + bytes([self.original[-1] ^ 1]))
            with self.assertRaisesRegex(ValueError, "Source executable"):
                reconstruct(bad_source, CAPTURE, output)
            self.assertFalse(output.exists())

            bad_capture = directory / "bad-capture"
            bad_capture.write_bytes(self.clear[:-1] + bytes([self.clear[-1] ^ 1]))
            with self.assertRaisesRegex(ValueError, "Verified decoded text"):
                reconstruct(SOURCE, bad_capture, output)
            self.assertFalse(output.exists())

            output.write_bytes(b"sentinel")
            with self.assertRaisesRegex(ValueError, "new isolated output"):
                reconstruct(SOURCE, CAPTURE, output)
            self.assertEqual(output.read_bytes(), b"sentinel")


class CandidateSafetyTests(unittest.TestCase):
    def test_refuses_output_inside_app_even_through_symlink(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp) / "Game.app"
            app.mkdir()
            alias = Path(temp) / "alias"
            alias.symlink_to(app, target_is_directory=True)
            for output in (app / "payload", alias / "payload"):
                with self.assertRaisesRegex(ValueError, "outside the source app"):
                    native130_candidate.prepare(app, CAPTURE, output, ROOT)
                self.assertFalse(output.exists())

    def test_failure_removes_only_a_new_output(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp) / "Game.app"
            app.mkdir()
            output = Path(temp) / "payload"
            with patch.object(native130_candidate, "run", return_value=""):
                with self.assertRaises(FileNotFoundError):
                    native130_candidate.prepare(app, CAPTURE, output, ROOT)
            self.assertFalse(output.exists())

            output.mkdir()
            sentinel = output / "user-file"
            sentinel.write_text("keep")
            with self.assertRaisesRegex(ValueError, "new payload directory"):
                native130_candidate.prepare(app, CAPTURE, output, ROOT)
            self.assertEqual(sentinel.read_text(), "keep")


@unittest.skipUnless(SOURCE.is_file(), "Set SIMS_130_ORIGINAL_MAIN to a retained original")
class CandidateExtractionTests(unittest.TestCase):
    def test_extracts_only_expected_files_and_rejects_signer_extras(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            app = base / "Game.app"
            for relative in native130_candidate.CHANGED:
                destination = app / relative
                destination.parent.mkdir(parents=True, exist_ok=True)
                if relative == native130_candidate.CHANGED[0]:
                    shutil.copy2(SOURCE, destination)
                else:
                    destination.write_bytes(b"original signature")
            (app / "Contents/Frameworks").mkdir()
            (app / "Contents/Resources").mkdir()
            ui = app / native130_candidate.OFFLINE_CHANGED[0]
            ui.parent.mkdir(parents=True)
            ui.write_bytes(b"original UI fixture")
            source_inventory = native130_candidate.inventory(app)

            def simulated_artwork(source, destination, asset_root):
                self.assertEqual(source, ui.resolve())
                self.assertEqual(source.read_bytes(), b"original UI fixture")
                self.assertFalse(destination.exists())
                self.assertEqual(asset_root.name, "artwork")
                destination.write_bytes(b"offline UI fixture")
                return {"fixture": True}

            def simulated_tool(*args):
                if args[:2] == ("/bin/cp", "-cRp"):
                    shutil.copytree(args[2], args[3], copy_function=shutil.copy2)
                elif args[0] == "/usr/bin/codesign" and "--force" in args:
                    candidate = Path(args[-1])
                    (candidate / native130_candidate.CHANGED[1]).write_bytes(b"signed signature")
                    if add_unexpected[0]:
                        (candidate / "Contents/Resources/unexpected.txt").write_text("unexpected")
                return ""

            add_unexpected = [True]
            rejected = base / "rejected"
            with patch.object(native130_candidate, "run", side_effect=simulated_tool):
                with self.assertRaisesRegex(ValueError, "Signing changed unexpected paths"):
                    native130_candidate.prepare(app, CAPTURE, rejected,
                                                ROOT / "ResourceAssets/MacModes/versions/1.130.60.1230")
            self.assertFalse(rejected.exists())
            self.assertEqual(native130_candidate.inventory(app), source_inventory)

            add_unexpected[0] = False
            accepted = base / "accepted"
            with patch.object(native130_candidate, "run", side_effect=simulated_tool), \
                    patch.object(native130_candidate, "patch_artwork", side_effect=simulated_artwork):
                report = native130_candidate.prepare(app, CAPTURE, accepted,
                                                     ROOT / "ResourceAssets/MacModes/versions/1.130.60.1230",
                                                     "offline-local", "  Bu\u0308rak  ")
            self.assertTrue(report["signed_candidate_verified"])
            self.assertEqual(report["mode"], "offline-local")
            self.assertEqual(report["display_name"], "Bürak")
            import json
            marker = json.loads((accepted / native130_candidate.ADDED[2]).read_text())
            self.assertEqual(marker["display_name"], "Bürak")
            self.assertEqual({entry["relative"] for entry in report["changes"]},
                             {native130_candidate.CHANGED[0], native130_candidate.CHANGED[1],
                              *native130_candidate.ADDED, *native130_candidate.OFFLINE_CHANGED})
            self.assertEqual(native130_candidate.inventory(app), source_inventory)
            self.assertEqual({str(path.relative_to(accepted)) for path in accepted.rglob("*") if path.is_file()},
                             {native130_candidate.CHANGED[0], native130_candidate.CHANGED[1],
                              *native130_candidate.ADDED, *native130_candidate.OFFLINE_CHANGED, "preparation.json"})

            online = base / "online"
            with patch.object(native130_candidate, "run", side_effect=simulated_tool):
                online_report = native130_candidate.prepare(
                    app, CAPTURE, online,
                    ROOT / "ResourceAssets/MacModes/versions/1.130.60.1230", "online-local", "ignored")
            self.assertNotIn("display_name", online_report)
            self.assertNotIn("display_name", json.loads((online / native130_candidate.ADDED[2]).read_text()))


if __name__ == "__main__":
    unittest.main()
