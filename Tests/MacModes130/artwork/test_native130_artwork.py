"""Read-only source checks and isolated output tests for the 1.130 Store rebase."""

import hashlib
import os
from pathlib import Path
import re
import struct
import sys
import tempfile
import unittest
import zlib


ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "ResourceAssets/MacModes/scripts"))
sys.path.insert(0, str(Path(__file__).parent))
from native130_artwork import patch  # noqa: E402
import gfx_abc  # noqa: E402

ASSETS = ROOT / "ResourceAssets/MacModes/versions/1.130.60.1230/artwork"
SOURCE = Path(os.environ.get("SIMS_130_UI_PACKAGE", "/nonexistent/Sims130-UI.package"))
EXPECTED_ORIGINAL = "f6b105ad6d8e63b10a8cca6d71f955b0afa927b64eef5169c6482ef16eab8ac7"
EXPECTED_OUTPUT = "3b7dea38cd15bd1d561d2229a6681b29a35ee15dd33311bfeb14052a12bdb28d"


def store_movie(path):
    with path.open("rb") as stream:
        stream.seek(96 + 4 + 32 * 1017)
        kind, group, hi, lo, offset, stored, expanded, compression, committed = struct.unpack(
            "<7I2H", stream.read(32))
        assert (kind, group, (hi << 32) | lo, compression, committed) == (
            0x62ecc59a, 0, 0x5a079a2f9797da68, 0x5a42, 1)
        stream.seek(offset)
        movie = zlib.decompress(stream.read(stored & 0x7fffffff))
        assert len(movie) == expanded
        return movie


class StoredPatchScopeTests(unittest.TestCase):
    def test_only_collection_methods_and_appended_identity_pools_change(self):
        old = (ASSETS / "store-previous.gfx").read_bytes()
        candidate = (ASSETS / "store-offline-artwork-info.gfx").read_bytes()
        old_abc = gfx_abc.parse(*list(gfx_abc.script_chunks(old))[0][::-1])
        patched_abc = gfx_abc.parse(*list(gfx_abc.script_chunks(candidate))[0][::-1])
        self.assertEqual(len(old_abc["methods"]), 1610)
        self.assertEqual(len(old_abc["classes"]), 132)
        self.assertEqual(old_abc["methods"], patched_abc["methods"])
        self.assertEqual(old_abc["classes"], patched_abc["classes"])
        for pool in ("ints", "uints", "doubles", "strings", "names"):
            self.assertEqual(old_abc[pool], patched_abc[pool][:len(old_abc[pool])])
        self.assertEqual([len(patched_abc[p]) - len(old_abc[p]) for p in
                          ("ints", "uints", "doubles", "strings", "names")],
                         [113, 0, 0, 5, 4])
        self.assertEqual(patched_abc["strings"][len(old_abc["strings"]):],
                         ["SharedIcons", "GetPackIcon", "icon128", "GetPackContentData", "images"])
        native = (ROOT / "ResourceAssets/MacModes/versions/1.130.60.1230/native/SCUIEntitlementGuards.inc").read_text()
        product_ids = {int(value) for value in re.findall(r"UINT64_C\((\d+)\)", native)}
        self.assertEqual(set(patched_abc["ints"][len(old_abc["ints"]):]), product_ids)
        changed = [(before["method"], len(before["code"]), len(after["code"]))
                   for before, after in zip(old_abc["bodies"], patched_abc["bodies"])
                   if before["code"] != after["code"]]
        self.assertEqual(changed, [(622, 191, 2186), (625, 70, 1858)])
        self.assertTrue(all(before["exceptions"] == after["exceptions"]
                            for before, after in zip(old_abc["bodies"], patched_abc["bodies"])))


@unittest.skipUnless(SOURCE.is_file(), "Set SIMS_130_UI_PACKAGE to the original 1.130 UI.package")
class ArtworkRebaseTests(unittest.TestCase):
    def test_isolated_rebase_retains_current_methods_and_all_other_resource_bytes(self):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / "UI.package"
            report = patch(SOURCE, output, ASSETS)
            self.assertEqual(report["source_sha256"], EXPECTED_ORIGINAL)
            self.assertEqual(report["unsigned_ui_sha256"], EXPECTED_OUTPUT)
            self.assertEqual(hashlib.sha256(output.read_bytes()).hexdigest(), EXPECTED_OUTPUT)

            source_movie, rebased = store_movie(SOURCE), store_movie(output)
            candidate = (ASSETS / "store-offline-artwork-info.gfx").read_bytes()
            self.assertEqual(rebased[214126:216320], candidate[214126:216320])  # method 622
            self.assertEqual(rebased[216404:218270], candidate[216404:218270])  # method 625
            self.assertEqual(rebased[221012:221123], source_movie[216814:216925])  # 1.130 method 681
            self.assertEqual(rebased[253680:253930], source_movie[249482:249732])  # 1.130 method 1117

            original = SOURCE.read_bytes()
            built = output.read_bytes()
            self.assertEqual(len(built) - len(original), report["stored_bytes"])
            locator = 96 + 4 + 32 * 1017 + 16
            self.assertEqual(built[:locator], original[:locator])
            self.assertEqual(built[locator + 12:len(original)], original[locator + 12:])

    def test_rejects_bad_source_asset_and_existing_output(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            output = directory / "UI.package"
            bad_source = directory / "bad.package"
            bad_source.write_bytes(b"not a UI package")
            with self.assertRaises(ValueError):
                patch(bad_source, output, ASSETS)
            self.assertFalse(output.exists())

            bad_assets = directory / "assets"
            bad_assets.mkdir()
            (bad_assets / "store-previous.gfx").write_bytes((ASSETS / "store-previous.gfx").read_bytes())
            modified = bytearray((ASSETS / "store-offline-artwork-info.gfx").read_bytes())
            modified[-1] ^= 1
            (bad_assets / "store-offline-artwork-info.gfx").write_bytes(modified)
            with self.assertRaisesRegex(ValueError, "assets changed"):
                patch(SOURCE, output, bad_assets)
            self.assertFalse(output.exists())

            output.write_bytes(b"sentinel")
            with self.assertRaisesRegex(ValueError, "New isolated"):
                patch(SOURCE, output, ASSETS)
            self.assertEqual(output.read_bytes(), b"sentinel")


if __name__ == "__main__":
    unittest.main()
