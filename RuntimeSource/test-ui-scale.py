#!/usr/bin/env python3
"""Host-only tests for the one-time Options.ini UI scale migration."""
import pathlib
import shutil
import subprocess
import tempfile
import unittest

HEADER_DIR = pathlib.Path(__file__).resolve().parent
DEVICE_V1 = HEADER_DIR.parent / ".build/ios-1.130/ui-fix/v1-device-settings"
HARNESS = r'''
#include "PortUIScale.h"
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    if (argc != 4) return 2;
    printf("%d\n", sc_port_ui_scale_prepare(argv[1],
        (unsigned)strtoul(argv[2], NULL, 10), (unsigned)strtoul(argv[3], NULL, 10)));
    return 0;
}
'''


class UIScaleTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory(prefix="ui-scale-build-")
        source = pathlib.Path(cls.build.name) / "harness.c"
        source.write_text(HARNESS)
        cls.binary = pathlib.Path(cls.build.name) / "harness"
        subprocess.run(["clang", "-std=c11", "-Wall", "-Wextra", "-Werror",
                        "-I", str(HEADER_DIR), str(source), "-o", str(cls.binary)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.build.cleanup()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="ui-scale-case-")
        self.home = pathlib.Path(self.tmp.name)
        self.game = self.home / "Documents" / "Electronic Arts" / "The Sims 4"
        self.game.mkdir(parents=True)
        self.options = self.game / "Options.ini"

    def tearDown(self):
        self.tmp.cleanup()

    def run_migration(self, width=932, height=430):
        run = subprocess.run([str(self.binary), str(self.home), str(width), str(height)],
                             check=True, capture_output=True, text=True)
        return int(run.stdout.strip())

    def test_logical_scale_ignores_render_resolution(self):
        self.assertEqual(self.run_migration(), 1)
        self.assertEqual(self.options.read_bytes(), b"[options]\nuseosdpi = 0\nuiscale = 179\n")
        self.options.unlink()
        (self.game / ".porttoios-uiscale-v2").unlink()
        self.options.write_bytes(b"[options]\nResolutionWidth = 1920\nResolutionHeight = 1080\n")
        self.assertEqual(self.run_migration(), 1)
        self.assertIn(b"uiscale = 179\n", self.options.read_bytes())
        self.assertEqual((self.game / "Options.ini.porttoios-original").read_bytes(),
                         b"[options]\nResolutionWidth = 1920\nResolutionHeight = 1080\n")

    def test_crlf_comments_sections_and_other_bytes_preserved(self):
        original = (b"; caf\xc3\xa9\r\n[options]\r\nResolutionWidth = 2796\r\n"
                    b"ResolutionHeight=1290\r\nUseOsDpi = 1  ; auto\r\n"
                    b"UiScale = 100 # default\r\ncustom = x\r\n[other]\r\nflag = 9\r\n")
        self.options.write_bytes(original)
        self.assertEqual(self.run_migration(), 1)
        expected = original.replace(b"UseOsDpi = 1  ;", b"UseOsDpi = 0  ;").replace(
            b"UiScale = 100 #", b"UiScale = 179 #")
        self.assertEqual(self.options.read_bytes(), expected)
        self.assertEqual((self.game / "Options.ini.porttoios-original").read_bytes(), original)

    def test_missing_keys_inserted_in_options_only(self):
        self.options.write_bytes(b"[options]\r\nfoo=bar\r\n[other]\r\nx=y\r\n")
        self.assertEqual(self.run_migration(), 1)
        self.assertEqual(self.options.read_bytes(),
                         b"[options]\r\nfoo=bar\r\nuseosdpi = 0\r\nuiscale = 179\r\n[other]\r\nx=y\r\n")

    def test_missing_options_section_preserves_existing_bytes(self):
        self.options.write_bytes(b"; note\n[graphics]\nquality = ultra")
        self.assertEqual(self.run_migration(), 1)
        self.assertEqual(self.options.read_bytes(),
                         b"; note\n[graphics]\nquality = ultra\n[options]\nuseosdpi = 0\nuiscale = 179\n")

    def test_manual_values_are_preserved(self):
        for original in (b"[options]\nuiscale = 80\nuseosdpi = 1\n",
                         b"[options]\nuiscale = 100\nuseosdpi = 0\n"):
            self.options.write_bytes(original)
            (self.game / ".porttoios-uiscale-v2").unlink(missing_ok=True)
            self.assertEqual(self.run_migration(), 0)
            self.assertEqual(self.options.read_bytes(), original)
            self.assertFalse((self.game / "Options.ini.porttoios-original").exists())

    def test_duplicate_or_ambiguous_values_skip(self):
        examples = (b"[options]\nuiscale=100\nuiscale=100\n",
                    b"[options]\nuseosdpi=1\n[options]\n",
                    b"[options]\nuseosdpi=maybe\n",
                    b"[options]\nuiscale=100\r\nuseosdpi=1\n",
                    b"\xef\xbb\xbf[options]\nuseosdpi=1\n")
        for original in examples:
            self.options.write_bytes(original)
            self.assertEqual(self.run_migration(), -1)
            self.assertEqual(self.options.read_bytes(), original)
            self.assertFalse((self.game / ".porttoios-uiscale-v2").exists())

    def test_symlinks_and_oversized_file_skip(self):
        target = self.home / "outside"
        target.write_bytes(b"[options]\nuseosdpi=1\n")
        self.options.symlink_to(target)
        self.assertEqual(self.run_migration(), -1)
        self.assertEqual(target.read_bytes(), b"[options]\nuseosdpi=1\n")
        self.options.unlink()
        self.options.write_bytes(b"x" * (256 * 1024 + 1))
        self.assertEqual(self.run_migration(), -1)
        self.options.unlink()
        (self.game / ".porttoios-uiscale-v2").symlink_to(target)
        self.assertEqual(self.run_migration(), -1)

    def test_symlinked_canonical_directory_is_rejected(self):
        self.game.rmdir()
        self.game.symlink_to(self.home)
        self.assertEqual(self.run_migration(), -1)
        self.assertFalse((self.home / "Options.ini").exists())

    def test_marker_idempotence_and_later_user_change(self):
        self.assertEqual(self.run_migration(), 1)
        original = self.options.read_bytes()
        self.assertEqual(self.run_migration(1920, 1080), 0)
        self.assertEqual(self.options.read_bytes(), original)
        self.options.write_bytes(b"[options]\nuseosdpi = 0\nuiscale = 75\n")
        self.assertEqual(self.run_migration(), 0)
        self.assertEqual(self.options.read_bytes(), b"[options]\nuseosdpi = 0\nuiscale = 75\n")

    def test_real_v1_device_files_repair_only_scale_and_keep_backup(self):
        if not DEVICE_V1.is_dir():
            self.skipTest("Private device settings capture is unavailable in this checkout")
        for name in ("Options.ini", "Options.ini.porttoios-original", ".porttoios-uiscale-v1"):
            shutil.copyfile(DEVICE_V1 / name, self.game / name)
        before = self.options.read_bytes()
        backup = (self.game / "Options.ini.porttoios-original").read_bytes()
        self.assertEqual(before.count(b"uiscale = 60"), 1)
        self.assertEqual(self.run_migration(), 1)
        self.assertEqual(self.options.read_bytes(), before.replace(b"uiscale = 60", b"uiscale = 179"))
        self.assertEqual((self.game / "Options.ini.porttoios-original").read_bytes(), backup)
        self.assertEqual((self.game / ".porttoios-uiscale-v1").read_bytes(), b"1\n")
        self.assertEqual((self.game / ".porttoios-uiscale-v2").read_bytes(), b"1\n")
        self.assertEqual(self.run_migration(1024, 768), 0)
        self.assertEqual(self.options.read_bytes(), before.replace(b"uiscale = 60", b"uiscale = 179"))

    def test_self_contained_v1_repair_changes_only_scale(self):
        original = (b"[options]\r\nuseosdpi = 1\r\nuiscale = 100 ; default\r\n"
                    b"resolutionwidth = 2796\r\nresolutionheight = 1290\r\nother = keep\r\n")
        current = original.replace(b"useosdpi = 1", b"useosdpi = 0").replace(b"uiscale = 100", b"uiscale = 60")
        self.options.write_bytes(current)
        (self.game / "Options.ini.porttoios-original").write_bytes(original)
        (self.game / ".porttoios-uiscale-v1").write_bytes(b"1\n")
        self.assertEqual(self.run_migration(), 1)
        self.assertEqual(self.options.read_bytes(), current.replace(b"uiscale = 60", b"uiscale = 179"))
        self.assertEqual((self.game / "Options.ini.porttoios-original").read_bytes(), original)

    def test_v1_manual_change_or_unproven_backup_is_preserved(self):
        for changed in (b"uiscale = 75", b"uiscale = 60"):
            self.options.write_bytes(b"[options]\nuseosdpi = 0\nresolutionwidth = 2796\nresolutionheight = 1290\n" + changed + b"\n")
            (self.game / ".porttoios-uiscale-v1").write_bytes(b"1\n")
            backup = self.game / "Options.ini.porttoios-original"
            backup.write_bytes(b"[options]\nuseosdpi = 1\nuiscale = 100\nresolutionwidth = 2796\nresolutionheight = 1290\n")
            if changed == b"uiscale = 60":
                backup.write_bytes(backup.read_bytes().replace(b"uiscale = 100", b"uiscale = 90"))
            original = self.options.read_bytes()
            self.assertEqual(self.run_migration(), 0)
            self.assertEqual(self.options.read_bytes(), original)
            self.assertEqual((self.game / ".porttoios-uiscale-v2").read_bytes(), b"1\n")
            (self.game / ".porttoios-uiscale-v2").unlink()

    def test_malformed_marker_does_not_silently_skip(self):
        marker = self.game / ".porttoios-uiscale-v2"
        marker.write_bytes(b"x\n")
        self.assertEqual(self.run_migration(), -1)
        self.assertFalse(self.options.exists())
        self.assertEqual(marker.read_bytes(), b"x\n")

    def test_invalid_fallback_pixels_do_not_create(self):
        self.assertEqual(self.run_migration(0, 0), -1)
        self.assertFalse(self.options.exists())


if __name__ == "__main__":
    unittest.main()
