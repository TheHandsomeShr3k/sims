#!/usr/bin/env python3
"""Exercise the shipped Foundation save/settings bridge using isolated fixtures."""
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
import uuid

ROOT = Path(__file__).resolve().parent
HARNESS = r'''
#include "PortCompanion.h"
int main(int argc, char **argv) { @autoreleasepool {
    if(argc!=6)return 2;
    sc_boba_prepare(@(argv[1]),@(argv[2]),atoi(argv[3]),atoi(argv[4]),atoi(argv[5]),@"1.38");
    return 0;
} }
'''


def record(path):
    return dict(path=path.name, bytes=path.stat().st_size, modified=path.stat().st_mtime,
                sha256=hashlib.sha256(path.read_bytes()).hexdigest())


class CompanionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory()
        source = Path(cls.build.name) / 'probe.m'
        source.write_text(HARNESS)
        cls.binary = source.with_suffix('')
        subprocess.run(['clang', '-fobjc-arc', '-Werror', '-fsanitize=address,undefined',
                        '-framework', 'Foundation', '-I', str(ROOT), str(source), '-o', str(cls.binary)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.build.cleanup()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name).resolve()
        self.docs = self.home / 'Documents'
        self.saves = self.docs / 'Electronic Arts/The Sims 4/saves'
        self.saves.mkdir(parents=True)
        self.bundle = self.home / 'bundle'
        self.bundle.mkdir()
        self.slot = self.saves / 'Slot_00000001.save'
        self.slot.write_text('old progress')

    def tearDown(self):
        self.tmp.cleanup()

    def run_bridge(self, width=932, height=430, pad=0):
        subprocess.run([str(self.binary), str(self.home), str(self.bundle), str(width), str(height), str(pad)], check=True)
        return json.loads((self.docs / 'BobaDevice.json').read_text())

    def stage(self):
        identifier = str(uuid.uuid4())
        folder = self.docs / 'BobaTransfers' / identifier / 'saves'
        folder.mkdir(parents=True)
        incoming = folder / self.slot.name
        incoming.write_text('new progress')
        manifest = dict(schema=1, id=identifier, expected=[record(self.slot)], incoming=[record(incoming)])
        ready = self.docs / 'BobaTransfers/ready.json'
        ready.write_text(json.dumps(manifest))
        return identifier, incoming, manifest, ready

    def config(self, **overrides):
        value = dict(schema=1, revision=str(uuid.uuid4()), displayRevision=str(uuid.uuid4()),
                     phoneSize=0, padSize=0, sensitivity=1, zoom=1, rotation=1, rightClick=True, holdSeconds=0.6)
        value.update(overrides)
        (self.docs / 'BobaSettings.json').write_text(json.dumps(value))
        return value

    def test_import_commits_with_exact_backup_and_idempotent_receipt(self):
        identifier, _, _, ready = self.stage()
        receipt = self.run_bridge()
        self.assertEqual(receipt['outcome'], 'applied')
        self.assertEqual(self.slot.read_text(), 'new progress')
        self.assertEqual((self.docs / 'BobaBackups' / identifier / self.slot.name).read_text(), 'old progress')
        self.assertFalse(ready.exists())
        self.assertEqual(self.run_bridge()['transferID'], identifier)

    def test_changed_target_cannot_be_overwritten(self):
        self.stage(); self.slot.write_text('played meanwhile')
        self.assertEqual(self.run_bridge()['outcome'], 'import-conflict-refresh-preview')
        self.assertEqual(self.slot.read_text(), 'played meanwhile')

    def test_incomplete_upload_is_not_applied(self):
        _, incoming, _, _ = self.stage(); incoming.write_text('truncated')
        self.assertEqual(self.run_bridge()['outcome'], 'import-incomplete')
        self.assertEqual(self.slot.read_text(), 'old progress')

    def test_escaping_manifest_path_is_rejected(self):
        _, _, manifest, ready = self.stage(); manifest['incoming'][0]['path'] = '../Options.ini'
        ready.write_text(json.dumps(manifest))
        self.assertEqual(self.run_bridge()['outcome'], 'import-manifest-invalid')

    def test_symlink_target_is_rejected(self):
        self.stage(); self.slot.unlink(); self.slot.symlink_to('/etc/hosts')
        self.assertEqual(self.run_bridge()['outcome'], 'import-conflict-refresh-preview')

    def test_settings_apply_once_and_preserve_unrelated_options(self):
        config = self.config()
        options = self.saves.parent / 'Options.ini'
        options.write_text('[options]\nuiscale = 100\nuseosdpi = 1\naudio = 42\n')
        self.assertEqual(self.run_bridge()['settings'], 'settings-applied')
        self.assertIn('uiscale = 179', options.read_text())
        self.assertIn('audio = 42', options.read_text())
        original = self.docs / ('BobaSettingsBackup-' + config['displayRevision'])
        self.assertIn('uiscale = 100', original.read_text())
        options.write_text(options.read_text().replace('179', '160'))
        self.assertEqual(self.run_bridge()['settings'], 'settings-current')
        self.assertIn('uiscale = 160', options.read_text())

    def test_ipad_sizes_use_logical_points_and_separate_selection(self):
        for width, height, target in [(1210,834,93),(1180,820,94),(1376,1032,75),(1366,1024,75)]:
            self.config(phoneSize=1.2, padSize=0)
            self.assertEqual(self.run_bridge(width,height,1)['settings'], 'settings-applied')
            self.assertIn(f'uiscale = {target}', (self.saves.parent / 'Options.ini').read_text())

    def test_untouched_display_defaults_preserve_manual_game_scale(self):
        self.config(displayRevision='00000000-0000-0000-0000-000000000000', zoom=1.5)
        options = self.saves.parent / 'Options.ini'
        options.write_text('[options]\nuiscale = 160\nuseosdpi = 0\n')
        self.assertEqual(self.run_bridge()['settings'], 'settings-display-default')
        self.assertIn('uiscale = 160', options.read_text())

    def test_invalid_settings_preserve_options(self):
        self.config(zoom=99)
        options = self.saves.parent / 'Options.ini'; options.write_text('keep unchanged')
        self.assertEqual(self.run_bridge()['settings'], 'settings-invalid')
        self.assertEqual(options.read_text(), 'keep unchanged')

    def test_receipt_reports_actual_runtime_and_available_storage(self):
        receipt = self.run_bridge()
        self.assertEqual(receipt['runtime'], '1.38')
        self.assertGreater(receipt['freeBytes'], 0)


if __name__ == '__main__':
    unittest.main()
