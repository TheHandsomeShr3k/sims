"""Synthetic controller checks; never touches a real game installation."""
import hashlib
import contextlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[3] / "ResourceAssets/MacModes/scripts"
sys.path.insert(0, str(SCRIPTS))
import manager130
import sims4_modes as base


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


@unittest.skipUnless(sys.platform == "darwin", "Requires macOS file swaps")
class Manager130Tests(unittest.TestCase):
    MAIN = "Contents/MacOS/The Sims 4"

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.app = self.root / "Synthetic Sims.app"
        self.main = self.app / self.MAIN
        self.main.parent.mkdir(parents=True)
        self.main.write_bytes(b"synthetic original")
        self.state_root = self.root / "state"
        self.state_root.mkdir(mode=0o700)
        (self.state_root / "state.json").write_text('{"legacy":"keep"}\n')
        self.manager = manager130.Manager130(self.app, self.state_root, None, base)
        self.manager.profile = {**self.manager.profile, "main_sha256": sha(self.main),
                                "critical": {}, "original_resources": {}, "assets": {},
                                "allowed_changes": [self.MAIN],
                                "mode_allowed_changes": {"offline-local": [self.MAIN], "online-local": [self.MAIN]}}
        self.patches = [patch.object(self.manager, "require_platform"),
                        patch.object(base, "require_idle"), patch.object(base, "processes", return_value=[]),
                        patch.object(base, "run", return_value="")]
        for item in self.patches:
            item.start()
            self.addCleanup(item.stop)
        # The production marker check is exercised by the native candidate;
        # this one-file fixture isolates the transaction controller.
        self.current_patch = patch.object(self.manager, "current", side_effect=self.current)
        self.current_patch.start()
        self.addCleanup(self.current_patch.stop)

    def current(self, phase):
        if phase == "applied":
            return self.manager.operation()["mode"]
        if phase in (None, "prepared", "restored"):
            self.manager.original_identity()
            return "online-original"
        return "unknown"

    def prepare_payload(self, mode):
        folder = self.manager.prepared_dir / (mode + "-" + "a" * 32)
        source = folder / self.MAIN
        source.parent.mkdir(parents=True)
        source.write_bytes(mode.encode())
        report = {"mode": mode, "native_patch_revision": self.manager.profile["native_patch_revision"],
                  "changes": [{"relative": self.MAIN, "original_sha256": sha(self.main),
                               "source_sha256": sha(source)}]}
        if mode == "offline-local":
            report["display_name"] = "Spieler"
        (folder / "preparation.json").write_text(json.dumps(report) + "\n")
        index = self.manager.index()
        index["modes"][mode] = {"id": folder.name, "sha256": sha(folder / "preparation.json")}
        base.atomic_json(self.manager.index_path, index)

    def test_versioned_state_keeps_legacy_data_and_switches_both_ways(self):
        with self.manager.locked():
            self.prepare_payload("online-local")
            self.prepare_payload("offline-local")
            self.assertEqual(self.manager.apply("online-local")["current_mode"], "online-local")
            self.assertEqual(self.main.read_bytes(), b"online-local")
            self.assertEqual(self.manager.apply("offline-local")["current_mode"], "offline-local")
            self.assertEqual(self.main.read_bytes(), b"offline-local")
            self.assertEqual(self.manager.apply("online-local")["current_mode"], "online-local")
            self.assertEqual(self.manager.restore()["current_mode"], "online-original")
        self.assertEqual(self.main.read_bytes(), b"synthetic original")
        self.assertEqual((self.state_root / "state.json").read_text(), '{"legacy":"keep"}\n')

    def test_apply_rolls_back_after_final_signature_failure(self):
        with self.manager.locked():
            self.prepare_payload("offline-local")
            calls = 0

            def signature(*args, **kwargs):
                nonlocal calls
                calls += 1
                if calls == 2:
                    raise base.Refused("bad final signature")
                return ""

            with patch.object(base, "run", side_effect=signature):
                with self.assertRaisesRegex(base.Refused, "bad final signature"):
                    self.manager.apply("offline-local")
            self.assertEqual(self.manager.transaction().status(), "restored")
            self.assertEqual(self.main.read_bytes(), b"synthetic original")

    def test_prepare_refuses_interrupted_transaction(self):
        with self.manager.locked():
            self.prepare_payload("offline-local")
            self.manager.transaction().prepare([manager130.FileChange(
                self.MAIN, sha(self.main), self.manager.prepared_dir /
                ("offline-local-" + "a" * 32) / self.MAIN, hashlib.sha256(b"offline-local").hexdigest())])
            journal_path = self.manager.transaction_dir / "journal.json"
            journal = json.loads(journal_path.read_text())
            journal["phase"] = "applying"
            journal_path.write_text(json.dumps(journal) + "\n")
            with self.assertRaisesRegex(base.Refused, "unterbrochene Transaktion"):
                self.manager.prepare("offline-local")
            self.assertEqual(self.main.read_bytes(), b"synthetic original")

    def test_preparation_index_rejects_traversal(self):
        with self.manager.locked():
            base.atomic_json(self.manager.index_path, {"schema": 1, "modes": {
                "online-local": {"id": "online-local-../../other", "sha256": "0" * 64}}})
            with self.assertRaisesRegex(base.Refused, "Vorbereitungspfad"):
                self.manager.preparation("online-local")

    def test_offline_preparation_is_bound_to_normalized_name(self):
        with self.manager.locked():
            self.prepare_payload("offline-local")
            with self.assertRaisesRegex(base.Refused, "anderem lokalen Spielnamen"):
                self.manager.apply("offline-local", "Alex")
            self.assertFalse(self.manager.transaction_dir.exists())
            self.assertEqual(self.main.read_bytes(), b"synthetic original")
            with patch.object(manager130, "prepare_candidate") as candidate:
                def prepare(*args, **kwargs):
                    output = args[2]
                    output.mkdir()
                    source = output / self.MAIN
                    source.parent.mkdir(parents=True)
                    source.write_bytes(b"new named payload")
                    report = {"mode": "offline-local", "native_patch_revision": self.manager.profile["native_patch_revision"],
                              "display_name": "Alex", "changes": [{"relative": self.MAIN,
                              "original_sha256": sha(self.main), "source_sha256": sha(source)}]}
                    (output / "preparation.json").write_text(json.dumps(report) + "\n")
                    return report
                candidate.side_effect = prepare
                result = self.manager.prepare("offline-local", "  Alex  ")
                self.assertEqual(result["prepared_display_names"]["offline-local"], "Alex")
                with self.assertRaisesRegex(base.Refused, "anderem lokalen Spielnamen"):
                    self.manager.apply("offline-local", "Spieler")
                self.assertEqual(self.manager.apply("offline-local", "Alex")["active_display_name"], "Alex")

    def test_restore_lock_uses_nonlocal_preflight(self):
        with patch.object(self.manager, "preflight", side_effect=lambda local=True: {
                "ok": not local, "errors": ["Pack path unavailable"] if local else []}):
            with self.manager.locked(False):
                self.assertTrue(self.manager.directory.is_dir())

    def test_patch_update_allows_new_preparation_and_preserves_old_cache(self):
        with self.manager.locked():
            self.prepare_payload("offline-local")
            old_folder, old_report = self.manager.preparation("offline-local")
            old_bytes = (old_folder / "preparation.json").read_bytes()
            self.manager.profile["native_patch_revision"] += "-next"
            status = self.manager.status()
            self.assertTrue(status["preflight"]["prepare"]["ok"])
            self.assertNotIn("offline-local", status["prepared_modes"])

            def rebuild(app, capture, output, asset_root, mode, local_display_name):
                source = output / self.MAIN
                source.parent.mkdir(parents=True)
                source.write_bytes(b"new revision")
                report = {**old_report, "native_patch_revision": self.manager.profile["native_patch_revision"],
                          "changes": [{"relative": self.MAIN, "original_sha256": sha(self.main),
                                       "source_sha256": sha(source)}]}
                (output / "preparation.json").write_text(json.dumps(report) + "\n")
                return report

            with patch.object(manager130, "prepare_candidate", side_effect=rebuild):
                result = self.manager.prepare("offline-local", "Spieler")
            self.assertIn("offline-local", result["prepared_modes"])
            self.assertNotEqual(self.manager.preparation("offline-local")[0], old_folder)
            self.assertEqual((old_folder / "preparation.json").read_bytes(), old_bytes)
            self.assertEqual(self.main.read_bytes(), b"synthetic original")

    def test_cli_status_keeps_json_contract_and_versioned_selection(self):
        self.manager.directory.mkdir(mode=0o700)
        output = io.StringIO()
        arguments = ["sims4_modes.py", "--app", str(self.app), "--state-dir", str(self.state_root),
                     "status", "--json"]
        with patch.object(sys, "argv", arguments), contextlib.redirect_stdout(output), patch.object(base, "JSON_OUTPUT", False):
            self.assertEqual(base.main(), 0)
        events = [json.loads(line) for line in output.getvalue().splitlines()]
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]["type"], "result")
        self.assertEqual(events[0]["version"], manager130.VERSION)
        for key in ("current_mode", "supported", "blockers", "preflight", "prepared_modes", "modes", "can_restore", "can_recover"):
            self.assertIn(key, events[0])

    def test_cli_rejects_an_explicit_empty_name(self):
        self.manager.directory.mkdir(mode=0o700)
        arguments = ["sims4_modes.py", "--app", str(self.app), "--state-dir", str(self.state_root),
                     "prepare", "--mode", "offline-local", "--display-name", "", "--json"]
        output = io.StringIO()
        with patch.object(sys, "argv", arguments), contextlib.redirect_stdout(output), \
                patch.object(base, "Manager130", return_value=self.manager), \
                patch.object(base, "JSON_OUTPUT", False), patch.object(manager130, "prepare_candidate") as candidate:
            self.assertEqual(base.main(), 1)
            candidate.assert_not_called()
        result = json.loads(output.getvalue())
        self.assertFalse(result["ok"])
        self.assertIn("1–40", result["error"])


if __name__ == "__main__":
    unittest.main()
