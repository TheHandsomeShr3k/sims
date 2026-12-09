"""Reversible file transactions on private, synthetic macOS fixtures."""
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[2] / "ResourceAssets/MacModes/scripts"
sys.path.insert(0, str(SCRIPTS))
import file_transaction as ft


def digest(data):
    return hashlib.sha256(data).hexdigest()


def set_xattr(path, name, value):
    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    lib.setxattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p,
                             ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
    lib.setxattr.restype = ctypes.c_int
    if lib.setxattr(os.fsencode(path), name, value, len(value), 0, 1):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))


@unittest.skipUnless(sys.platform == "darwin", "Requires macOS RENAME_SWAP")
class FileTransactionTests(unittest.TestCase):
    MAIN = "Contents/MacOS/Fixture"
    SIGNATURE = "Contents/_CodeSignature/CodeResources"
    ADDED = "Contents/new-marker"
    REMOVED = "Contents/old-marker"
    ALLOWED = (MAIN, SIGNATURE, ADDED, REMOVED)

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.app = self.root / "Fixture.app"
        self.state = self.root / "fixture-state"
        self.main = self.app / self.MAIN
        self.signature = self.app / self.SIGNATURE
        self.added = self.app / self.ADDED
        self.removed = self.app / self.REMOVED
        for path, data in (
            (self.main, b"original executable"),
            (self.signature, b"original signature"),
            (self.removed, b"original marker"),
        ):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        self.sources = self.root / "signed-payloads"
        self.sources.mkdir()
        self.main_source = self.sources / "signed executable"
        self.signature_source = self.sources / "signed resource manifest"
        self.marker_source = self.sources / "marker"
        self.main_source.write_bytes(b"signed executable")
        self.signature_source.write_bytes(b"signed resource manifest")
        self.marker_source.write_bytes(b"added marker")
        self.transaction = ft.FileTransaction(self.app, self.state, self.ALLOWED)

    def plan(self):
        return [
            ft.FileChange(self.MAIN, digest(b"original executable"),
                          self.main_source, digest(b"signed executable")),
            ft.FileChange(self.SIGNATURE, digest(b"original signature"),
                          self.signature_source, digest(b"signed resource manifest")),
            ft.FileChange(self.ADDED, None, self.marker_source, digest(b"added marker")),
            ft.FileChange(self.REMOVED, digest(b"original marker")),
        ]

    def recorded_phase(self):
        return json.loads((self.state / "journal.json").read_text())["phase"]

    def assert_original(self, main_inode=None):
        self.assertEqual(self.main.read_bytes(), b"original executable")
        self.assertEqual(self.signature.read_bytes(), b"original signature")
        self.assertFalse(self.added.exists())
        self.assertEqual(self.removed.read_bytes(), b"original marker")
        if main_inode is not None:
            self.assertEqual(self.main.stat().st_ino, main_inode)

    def test_round_trip_preserves_original_inodes_and_metadata(self):
        os.chmod(self.main, 0o751)
        os.chmod(self.main_source, 0o755)
        os.utime(self.main, ns=(1700000000000000000, 1700000000100000000))
        set_xattr(self.main, b"com.example.fixture", b"original xattr")
        set_xattr(self.main_source, b"com.example.fixture", b"payload xattr")
        subprocess.run(["/bin/chmod", "+a", "everyone allow read", self.main], check=True)
        with ft._absolute_directory(self.main.parent) as parent:
            before = ft._observe(parent, self.main.name).snapshot
        old_inode = self.main.stat().st_ino
        removed_inode = self.removed.stat().st_ino
        self.assertEqual(self.transaction.prepare(self.plan()), "prepared")
        shutil.rmtree(self.sources)
        self.assert_original(old_inode)
        self.assertEqual(self.transaction.apply(), "applied")
        self.assertEqual(self.transaction.apply(), "applied")
        self.assertEqual(self.main.read_bytes(), b"signed executable")
        self.assertEqual(stat.S_IMODE(self.main.stat().st_mode), 0o755)
        self.assertEqual(self.signature.read_bytes(), b"signed resource manifest")
        self.assertEqual(self.added.read_bytes(), b"added marker")
        self.assertFalse(self.removed.exists())
        self.assertEqual((self.state / "file-0000").stat().st_ino, old_inode)
        self.assertEqual((self.state / "file-0003").stat().st_ino, removed_inode)
        self.assertEqual(self.transaction.restore(), "restored")
        self.assertEqual(self.transaction.restore(), "restored")
        self.assert_original(old_inode)
        self.assertEqual(self.removed.stat().st_ino, removed_inode)
        with ft._absolute_directory(self.main.parent) as parent:
            self.assertEqual(ft._observe(parent, self.main.name).snapshot, before)
        self.assertEqual(self.transaction.apply(), "applied")
        self.assertEqual(self.transaction.restore(), "restored")
        self.assert_original(old_inode)

    def test_journal_uses_volume_uuid_and_survives_device_number_change(self):
        self.transaction.prepare(self.plan())
        journal = json.loads((self.state / "journal.json").read_text())
        self.assertEqual(journal["schema"], 2)
        self.assertEqual(journal["app_identity"][0], journal["volume_uuid"])
        self.transaction.apply()
        identity = ft._identity
        with patch.object(ft, "_identity", side_effect=lambda result: [identity(result)[0] + 2, identity(result)[1]]):
            self.assertEqual(self.transaction.status(), "applied")
            self.assertEqual(self.transaction.restore(), "restored")
        self.assert_original()

    def test_legacy_journal_is_audited_archived_and_migrated(self):
        self.transaction.prepare(self.plan())
        self.transaction.apply()
        path = self.state / "journal.json"
        journal = json.loads(path.read_text())
        old_device = self.app.stat().st_dev + 2
        journal["schema"] = 1
        journal.pop("volume_uuid")
        for key in ("app_identity", "state_identity"):
            journal[key][0] = old_device
        for row in journal["rows"]:
            row["parent"][0] = old_device
            for kind in ("original", "incoming"):
                if row[kind] is not None:
                    row[kind]["identity"][0] = old_device
        path.write_text(json.dumps(journal) + "\n")
        self.assertEqual(self.transaction.status(), "applied")
        migrated = json.loads(path.read_text())
        self.assertEqual(migrated["schema"], 2)
        self.assertEqual(json.loads((self.state / "journal.schema1.json").read_text()), journal)
        self.assertEqual(self.transaction.restore(), "restored")
        self.assert_original()

    def test_different_volume_uuid_refuses_journal(self):
        self.transaction.prepare(self.plan())
        path = self.state / "journal.json"
        journal = json.loads(path.read_text())
        journal["volume_uuid"] = "00000000-0000-0000-0000-000000000000"
        path.write_text(json.dumps(journal) + "\n")
        with self.assertRaisesRegex(ft.FileTransactionError, "Journal does not match"):
            self.transaction.apply()
        self.assert_original()

    def test_discard_handles_removal_and_interrupted_cleanup(self):
        self.transaction.prepare(self.plan())
        self.transaction.apply()
        self.transaction.restore()
        self.assertEqual(self.transaction.discard(), "discarded")
        self.assertFalse(self.state.exists())
        self.assert_original()
        self.transaction.prepare(self.plan())
        rename = ft._rename

        def rename_then_interrupt(source_fd, source, target_fd, target, flag):
            rename(source_fd, source, target_fd, target, flag)
            if source == self.state.name and target.endswith(".discarding"):
                raise KeyboardInterrupt

        with patch.object(ft, "_rename", side_effect=rename_then_interrupt):
            with self.assertRaises(KeyboardInterrupt):
                self.transaction.discard()
        self.assertFalse(self.state.exists())
        self.assert_original()
        self.assertEqual(len(list(self.root.glob(".file-transaction-*.discarding"))), 1)

    def test_wrong_input_hash_and_wrong_source_hash_do_not_publish_journal(self):
        original_inode = self.main.stat().st_ino
        good_change = self.plan()[0]
        bad_changes = (
            ft.FileChange(self.MAIN, digest(b"unexpected original"),
                          good_change.source, good_change.source_sha256),
            ft.FileChange(self.MAIN, good_change.original_sha256,
                          good_change.source, digest(b"unexpected source")),
        )
        for change in bad_changes:
            with self.subTest(change=change):
                with self.assertRaisesRegex(ft.FileTransactionError, "Unexpected file hash"):
                    self.transaction.prepare([change])
                self.assert_original(original_inode)
                self.assertFalse(self.state.exists())
                self.assertEqual(list(self.root.glob(".file-transaction-*.preparing")), [])

    def test_damaged_stage_is_refused_before_any_application_change(self):
        old_inode = self.main.stat().st_ino
        self.transaction.prepare(self.plan())
        (self.state / "file-0001").write_bytes(b"corrupt signature")
        with self.assertRaisesRegex(ft.FileTransactionError, "staged, or installed file changed"):
            self.transaction.apply()
        self.assertEqual(self.recorded_phase(), "prepared")
        self.assert_original(old_inode)

    def test_same_bytes_with_a_different_inode_are_refused(self):
        self.transaction.prepare(self.plan())
        self.main.rename(self.main.with_suffix(".original"))
        self.main.write_bytes(b"original executable")
        with self.assertRaisesRegex(ft.FileTransactionError, "staged, or installed file changed"):
            self.transaction.apply()
        self.assert_original()
        self.assertEqual(self.recorded_phase(), "prepared")

    def test_changed_metadata_is_refused(self):
        self.transaction.prepare(self.plan())
        set_xattr(self.main, b"com.example.fixture", b"changed")
        with self.assertRaisesRegex(ft.FileTransactionError, "staged, or installed file changed"):
            self.transaction.apply()
        self.assert_original()

    def test_symlink_and_hardlink_rejected(self):
        target = self.root / "unrelated"
        target.write_bytes(self.main.read_bytes())
        self.main.unlink()
        self.main.symlink_to(target)
        with self.assertRaisesRegex(ft.FileTransactionError, "Expected a regular file"):
            self.transaction.prepare(self.plan())
        self.main.unlink()
        self.main.hardlink_to(target)
        with self.assertRaisesRegex(ft.FileTransactionError, "Expected a regular file"):
            self.transaction.prepare(self.plan())
        self.assertEqual(target.read_bytes(), b"original executable")
        self.assertFalse(self.state.exists())

    def test_symlink_in_source_or_target_parent_rejected(self):
        renamed_sources = self.sources.with_name("real-sources")
        self.sources.rename(renamed_sources)
        self.sources.symlink_to(renamed_sources, target_is_directory=True)
        with self.assertRaises(OSError):
            self.transaction.prepare(self.plan())
        self.sources.unlink()
        renamed_sources.rename(self.sources)
        parent = self.main.parent
        renamed_parent = parent.with_name("real-MacOS")
        parent.rename(renamed_parent)
        parent.symlink_to(renamed_parent, target_is_directory=True)
        with self.assertRaises(OSError):
            self.transaction.prepare(self.plan())
        self.assertFalse(self.state.exists())
        self.assert_original()

    def test_allowlist_rejects_traversal_duplicates_aliases_and_other_files(self):
        for relative in ("../outside", "/absolute", "Contents/./a", "Contents//b"):
            with self.subTest(relative=relative):
                with self.assertRaisesRegex(ft.FileTransactionError, "Invalid relative file path"):
                    ft.FileTransaction(self.app, self.state, [relative])
        with self.assertRaisesRegex(ft.FileTransactionError, "overlapping or aliased"):
            ft.FileTransaction(self.app, self.state, [self.MAIN, self.MAIN.lower()])
        with self.assertRaisesRegex(ft.FileTransactionError, "overlapping or aliased"):
            self.transaction.prepare([self.plan()[0], self.plan()[0]])
        with self.assertRaisesRegex(ft.FileTransactionError, "outside the allowlist"):
            self.transaction.prepare([ft.FileChange("Contents/unrelated", digest(b"unknown"))])
        self.assertFalse(self.state.exists())

    def test_data_volume_alias_cannot_put_state_inside_the_application(self):
        alias = Path("/System/Volumes/Data") / self.app.relative_to("/")
        if not alias.is_dir() or not alias.samefile(self.app):
            self.skipTest("No Data volume alias for this fixture")
        transaction = ft.FileTransaction(self.app, alias / "hidden-state", self.ALLOWED)
        with self.assertRaisesRegex(ft.FileTransactionError, "must be disjoint"):
            transaction.prepare(self.plan())
        self.assertFalse((self.app / "hidden-state").exists())
        self.assert_original()

    def test_competing_transactions_fail_the_application_lock(self):
        fd = os.open(self.app, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(ft.FileTransactionError, "holds the application or state lock"):
                self.transaction.prepare(self.plan())
        finally:
            os.close(fd)
        self.assertFalse(self.state.exists())

    def test_failed_rename_can_recover_from_durable_intent(self):
        inode = self.main.stat().st_ino
        self.transaction.prepare(self.plan())
        with patch.object(ft, "_rename", side_effect=OSError("simulated rename error")):
            with self.assertRaisesRegex(OSError, "simulated rename error"):
                self.transaction.apply()
        self.assertEqual(self.transaction.status(), "applying")
        self.assert_original(inode)
        self.assertEqual(self.transaction.recover(), "restored")
        self.assert_original(inode)

    def test_interruption_after_rename_preserves_journal_and_recovers(self):
        inode = self.main.stat().st_ino
        self.transaction.prepare(self.plan())
        rename = ft._rename

        def rename_then_interrupt(*arguments):
            rename(*arguments)
            raise KeyboardInterrupt

        with patch.object(ft, "_rename", side_effect=rename_then_interrupt):
            with self.assertRaises(KeyboardInterrupt):
                self.transaction.apply()
        self.assertEqual(self.transaction.status(), "applying")
        self.assertEqual(self.main.read_bytes(), b"signed executable")
        self.assertEqual(self.signature.read_bytes(), b"original signature")
        self.assertEqual((self.state / "file-0000").stat().st_ino, inode)
        with self.assertRaisesRegex(ft.FileTransactionError, "Recover"):
            self.transaction.apply()
        self.assertEqual(self.transaction.recover(), "restored")
        self.assert_original(inode)

    def test_interruption_before_commit_recovers_replacements_additions_and_removals(self):
        inode = self.main.stat().st_ino
        removed = self.removed.stat().st_ino
        self.transaction.prepare(self.plan())
        write = ft._write_journal

        def interrupt_commit(state_fd, journal):
            if journal["phase"] == "applied":
                raise OSError("simulated commit failure")
            write(state_fd, journal)

        with patch.object(ft, "_write_journal", side_effect=interrupt_commit):
            with self.assertRaisesRegex(OSError, "simulated commit failure"):
                self.transaction.apply()
        self.assertEqual(self.transaction.status(), "applying")
        self.assertTrue(self.added.exists())
        self.assertFalse(self.removed.exists())
        self.assertEqual(self.transaction.recover(), "restored")
        self.assert_original(inode)
        self.assertEqual(self.removed.stat().st_ino, removed)

    def test_interrupted_restore_resumes_in_original_direction(self):
        inode = self.main.stat().st_ino
        self.transaction.prepare(self.plan())
        self.transaction.apply()
        rename = ft._rename

        def rename_then_interrupt(*arguments):
            rename(*arguments)
            raise KeyboardInterrupt

        with patch.object(ft, "_rename", side_effect=rename_then_interrupt):
            with self.assertRaises(KeyboardInterrupt):
                self.transaction.restore()
        self.assertEqual(self.transaction.status(), "restoring")
        self.assertTrue(self.removed.exists())
        self.assertEqual(self.transaction.recover(), "restored")
        self.assert_original(inode)

    def test_restore_refuses_external_change_and_preserves_every_original(self):
        original_inode = self.main.stat().st_ino
        self.transaction.prepare(self.plan())
        self.transaction.apply()
        self.signature.write_bytes(b"externally changed signature")
        with self.assertRaisesRegex(ft.FileTransactionError, "staged, or installed file changed"):
            self.transaction.restore()
        self.assertEqual(self.recorded_phase(), "applied")
        self.assertEqual(self.main.read_bytes(), b"signed executable")
        self.assertEqual((self.state / "file-0000").stat().st_ino, original_inode)
        self.assertEqual((self.state / "file-0001").read_bytes(), b"original signature")
        self.assertEqual(self.signature.read_bytes(), b"externally changed signature")

    def test_interrupted_recovery_refuses_a_damaged_original(self):
        self.transaction.prepare(self.plan())
        rename = ft._rename

        def rename_then_interrupt(*arguments):
            rename(*arguments)
            raise KeyboardInterrupt

        with patch.object(ft, "_rename", side_effect=rename_then_interrupt):
            with self.assertRaises(KeyboardInterrupt):
                self.transaction.apply()
        (self.state / "file-0000").write_bytes(b"damaged original")
        with self.assertRaisesRegex(ft.FileTransactionError, "staged, or installed file changed"):
            self.transaction.recover()
        self.assertEqual(self.recorded_phase(), "applying")
        self.assertEqual(self.main.read_bytes(), b"signed executable")
        self.assertEqual((self.state / "file-0000").read_bytes(), b"damaged original")

    def test_guard_detects_parent_replacement_before_swap(self):
        calls = 0

        def replace_parent():
            nonlocal calls
            calls += 1
            if calls == 2:
                parent = self.main.parent
                parent.rename(parent.with_name("displaced"))
                parent.mkdir()
                self.main.write_bytes(b"new external file")

        self.transaction.prepare(self.plan())
        guarded = ft.FileTransaction(self.app, self.state, self.ALLOWED, guard=replace_parent)
        with self.assertRaisesRegex(ft.FileTransactionError, "Target parent directory moved"):
            guarded.apply()
        self.assertEqual(self.recorded_phase(), "applying")
        self.assertEqual(self.main.read_bytes(), b"new external file")
        self.assertEqual((self.main.parent.with_name("displaced") / self.main.name).read_bytes(),
                         b"original executable")
        self.assertEqual((self.state / "file-0000").read_bytes(), b"signed executable")

    def test_late_external_file_change_prevents_commit(self):
        calls = 0

        def change_before_commit():
            nonlocal calls
            calls += 1
            if calls == 3:
                self.main.write_bytes(b"externally changed executable")

        self.transaction.prepare(self.plan()[:1])
        guarded = ft.FileTransaction(self.app, self.state, self.ALLOWED, guard=change_before_commit)
        with self.assertRaisesRegex(ft.FileTransactionError, "File changed since inspection"):
            guarded.apply()
        self.assertEqual(self.recorded_phase(), "applying")
        self.assertEqual(self.main.read_bytes(), b"externally changed executable")
        self.assertEqual((self.state / "file-0000").read_bytes(), b"original executable")

    def test_recovery_refuses_replaced_application_root(self):
        self.transaction.prepare(self.plan())
        self.transaction.apply()
        displaced = self.app.with_name("displaced.app")
        self.app.rename(displaced)
        shutil.copytree(displaced, self.app)
        with self.assertRaisesRegex(ft.FileTransactionError, "Journal does not match"):
            self.transaction.recover()
        self.assertEqual(self.recorded_phase(), "applied")
        self.assertEqual(self.main.read_bytes(), b"signed executable")

    def test_recovery_refuses_journal_paths_outside_the_allowlist(self):
        self.transaction.prepare(self.plan())
        journal_path = self.state / "journal.json"
        journal = json.loads(journal_path.read_text())
        journal["rows"][0]["relative"] = "Contents/unrelated"
        journal_path.write_text(json.dumps(journal))
        with self.assertRaisesRegex(ft.FileTransactionError, "outside the allowlist"):
            self.transaction.recover()
        self.assert_original()


if __name__ == "__main__":
    unittest.main()
