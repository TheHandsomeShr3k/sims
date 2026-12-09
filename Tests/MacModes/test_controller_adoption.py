"""Synthetic APFS fixtures only. Never reads or changes an installed game."""
import contextlib
import copy
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

RESOURCE_ROOT=Path(__file__).resolve().parents[2]/'ResourceAssets/MacModes'
sys.path.insert(0,str(RESOURCE_ROOT/'scripts'))
import sims4_modes as sm


class OriginalAdoption(unittest.TestCase):
    def setUp(self):
        self.tmp=Path(tempfile.mkdtemp(prefix='sims-mode-adoption-',dir=Path(tempfile.gettempdir()).resolve()))
        self.stack=contextlib.ExitStack()
        self.stack.enter_context(patch.object(sm,'emit',lambda *a,**k:None))
        self.processes=self.stack.enter_context(patch.object(sm,'processes',return_value=[]))
        self.source=self.tmp/'Original.app'
        self.app=self.tmp/'The Sims 4.app'
        for name,value in {
            'Contents/MacOS/The Sims 4':b'original synthetic executable, never run',
            'Contents/Info.plist':b'original synthetic info',
            'Contents/Resources/Default.ini':b'original synthetic version',
            'Contents/_CodeSignature/CodeResources':b'original synthetic seal',
            'Contents/Resources/untouched.dat':b'complete original contents',
        }.items():
            target=self.source/name;target.parent.mkdir(parents=True,exist_ok=True);target.write_bytes(value)
        self.assets=self.tmp/'Assets'
        for name,value in {'native/build/SimsMacLocal.dylib':b'synthetic helper',
                           'catalog/SimsPackManifest.json':b'synthetic catalog'}.items():
            target=self.assets/name;target.parent.mkdir(parents=True,exist_ok=True);target.write_bytes(value)
        self.manager=sm.Manager(self.app,self.tmp/'state')
        self.profile=copy.deepcopy(self.manager.profile)
        self.profile['main_sha256']=sm.file_digest(self.source/self.profile['main_rel'])
        self.profile['critical']={name:sm.file_digest(self.source/name)for name in self.profile['critical']}
        self.profile['assets']={name:sm.file_digest(self.assets/name)for name in (
            'native/build/SimsMacLocal.dylib','catalog/SimsPackManifest.json')}
        sm.clone_bundle(self.source,self.app)
        (self.app/self.profile['main_rel']).write_bytes(b'known synthetic local executable, never run')
        (self.app/'Contents/_CodeSignature/CodeResources').write_bytes(b'known synthetic local seal')
        (self.app/'Contents/Frameworks').mkdir()
        shutil.copy2(self.assets/'native/build/SimsMacLocal.dylib',self.app/'Contents/Frameworks/SimsMacLocal.dylib')
        shutil.copy2(self.assets/'catalog/SimsPackManifest.json',self.app/'Contents/Resources/SimsPackManifest.json')
        self.marker_path=self.app/'Contents/Resources/SimsMacMode.json'
        self.marker=sm.local_mode_marker('online-local',self.profile,self.manager.packs)
        self.marker_path.write_text(json.dumps(self.marker))
        self.profile['known_local_states']=[{
            'mode':'online-local','main_sha256':sm.file_digest(self.app/self.profile['main_rel']),
            'code_resources_sha256':sm.file_digest(self.app/'Contents/_CodeSignature/CodeResources')}]
        self.manager.profile=self.profile
        self.stack.enter_context(patch.object(sm,'ROOT',self.assets))
        real_run=sm.run
        self.signature_calls=[]
        def utility(command,*args,**kwargs):
            if str(command[0])=='/usr/bin/codesign':
                self.signature_calls.append(command)
                return ''
            return real_run(command,*args,**kwargs)
        self.stack.enter_context(patch.object(sm,'run',side_effect=utility))

    def tearDown(self):
        self.stack.close();shutil.rmtree(self.tmp)

    def adopt(self):
        # Match the CLI's read-only qualification before lock/manager creation.
        self.manager.adoption_source(self.source)
        with self.manager.locked():return self.manager.adopt_original(self.source)

    def test_recognized_status_is_read_only_and_never_qualifies_as_original(self):
        before=sm.tree_manifest(self.tmp)
        result=self.manager.status()
        self.assertEqual(result['current_mode'],'online-local')
        self.assertEqual(result['state_health'],'unmanaged-local')
        self.assertFalse(result['supported']);self.assertFalse(result['original_identity_verified'])
        self.assertTrue(result['can_adopt_original']);self.assertFalse(result['can_restore'])
        self.assertTrue(all(not mode['available']for mode in result['modes'].values()))
        self.assertIn(sm.UNMANAGED_LOCAL_MESSAGE,result['blockers'])
        self.assertTrue(sm.same_manifest(before,sm.tree_manifest(self.tmp)))
        self.assertFalse(self.manager.directory.exists());self.assertFalse(self.manager.installation_lock.exists())
        with self.assertRaises(sm.Refused):self.manager.original_identity(self.app)

    def test_every_required_fingerprint_must_match(self):
        names=[self.profile['main_rel'],*self.profile['critical'],
               'Contents/Frameworks/SimsMacLocal.dylib','Contents/Resources/SimsPackManifest.json']
        for name in names:
            with self.subTest(name=name):
                target=self.app/name;before=target.read_bytes();target.write_bytes(before+b'changed')
                result=self.manager.status()
                self.assertEqual(result['current_mode'],'unknown');self.assertFalse(result['can_adopt_original'])
                self.assertFalse(result['supported']);target.write_bytes(before)
        self.assertFalse(self.manager.directory.exists())

    def test_marker_requires_exact_fields_types_and_selected_packs(self):
        changes=[{'schema':True},{'schema':2},{'mode':'offline-local'},{'version':'other'},
                 {'runtime_verified':0},{'runtime_verified':True},{'original_main_sha256':'0'*64},
                 {'packs_root':str(self.tmp/'Other Packs')},{'unexpected':'field'}]
        for change in changes:
            with self.subTest(change=change):
                self.marker_path.write_text(json.dumps(dict(self.marker,**change)))
                self.assertFalse(self.manager.status()['can_adopt_original'])
        self.marker_path.write_text(json.dumps(self.marker))
        self.assertTrue(self.manager.status()['can_adopt_original'])

    def test_capability_requires_idle_assets_platform_and_preflight(self):
        self.processes.return_value=[{'pid':123,'name':'Synthetic updater'}]
        self.assertFalse(self.manager.status()['can_adopt_original']);self.processes.return_value=[]
        with patch.object(self.manager,'assets',side_effect=sm.Refused('changed assets')):
            self.assertFalse(self.manager.status()['can_adopt_original'])
        with patch.object(self.manager,'require_platform',side_effect=sm.Refused('unsupported platform')):
            self.assertFalse(self.manager.status()['can_adopt_original'])
        with patch.object(self.manager,'preflight',return_value={'ok':False,'errors':['blocked']}):
            self.assertFalse(self.manager.status()['can_adopt_original'])

    def test_malformed_known_build_profile_cannot_enable_adoption(self):
        for value in (None,{},[None],[{}],[{'mode':'online-local'}],
                      [self.profile['known_local_states'][0],None],
                      [dict(self.profile['known_local_states'][0],main_sha256='invalid')]):
            with self.subTest(value=value):
                with patch.dict(self.profile,{'known_local_states':value}):
                    result=self.manager.status()
                    self.assertFalse(result['supported']);self.assertFalse(result['can_adopt_original'])
                    with self.assertRaises(sm.Refused):self.manager.adoption_source(self.source)

    def test_later_matching_known_variant_is_recognized(self):
        known=self.profile['known_local_states'][0]
        variants=[dict(known,main_sha256='0'*64),known]
        with patch.dict(self.profile,{'known_local_states':variants}):
            result=self.manager.status()
            self.assertEqual(result['current_mode'],'online-local')
            self.assertTrue(result['can_adopt_original'])

    def test_existing_even_empty_state_or_pending_journal_disables_adoption(self):
        self.manager.initialize()
        for path in (self.manager.state_path,self.manager.journal_path):
            with self.subTest(path=path.name):
                path.write_text('{}')
                self.assertFalse(self.manager.status()['can_adopt_original'])
                with self.assertRaises(sm.Refused):self.manager.adoption_source(self.source)
                path.unlink()

    def test_import_preserves_both_inputs_and_saves_complete_backup(self):
        installed=sm.tree_manifest(self.app);external=sm.tree_manifest(self.source)
        result=self.adopt();state=self.manager.state();backup=Path(state['original_path'])
        self.assertTrue(result['supported']);self.assertTrue(result['can_restore'])
        self.assertFalse(result['can_adopt_original']);self.assertEqual(result['state_health'],'managed')
        self.assertEqual(state['current_mode'],'online-local');self.assertNotEqual(backup,self.source)
        self.assertTrue(backup.is_relative_to(self.manager.directory/'candidates'))
        self.assertEqual(sm.content_rows(external),sm.content_rows(sm.tree_manifest(backup)))
        self.assertTrue(sm.same_manifest(installed,sm.tree_manifest(self.app)))
        self.assertTrue(sm.same_manifest(external,sm.tree_manifest(self.source)))
        self.assertTrue(sm.same_manifest(installed,self.manager.manifest(state['current_manifest'])))
        self.assertTrue(sm.same_manifest(sm.tree_manifest(backup),self.manager.manifest(state['original_manifest'])))
        self.assertEqual(state['current_critical'],self.manager.known_local_identity()[1])
        self.assertTrue(state['history'][0]['installed_app_unchanged'])
        self.assertTrue(any(Path(call[-1])==backup for call in self.signature_calls))
        # Re-importing cannot replace a managed backup or revise its baseline.
        with self.assertRaises(sm.Refused):self.manager.adoption_source(self.source)

    def test_modified_or_unsigned_original_is_rejected_without_state(self):
        installed=sm.tree_manifest(self.app)
        (self.source/self.profile['main_rel']).write_bytes(b'modified original')
        with self.assertRaises(sm.Refused):self.adopt()
        self.assertFalse(self.manager.directory.exists())
        self.assertTrue(sm.same_manifest(installed,sm.tree_manifest(self.app)))
        (self.source/self.profile['main_rel']).write_bytes(b'original synthetic executable, never run')
        with patch.object(sm,'run',side_effect=sm.Refused('invalid signature')):
            with self.assertRaises(sm.Refused):self.adopt()
        self.assertFalse(self.manager.directory.exists())

    def test_invalid_installed_signature_rejects_import_before_state_creation(self):
        real_run=sm.run
        def verify(command,*args,**kwargs):
            if str(command[0])=='/usr/bin/codesign' and Path(command[-1])==self.app:
                raise sm.Refused('invalid installed signature')
            return real_run(command,*args,**kwargs)
        installed=sm.tree_manifest(self.app);external=sm.tree_manifest(self.source)
        with patch.object(sm,'run',side_effect=verify):
            with self.assertRaisesRegex(sm.Refused,'installed signature'):self.adopt()
        self.assertFalse(self.manager.directory.exists())
        self.assertTrue(sm.same_manifest(installed,sm.tree_manifest(self.app)))
        self.assertTrue(sm.same_manifest(external,sm.tree_manifest(self.source)))

    def test_source_links_overlap_and_changed_current_are_rejected(self):
        link=self.tmp/'Linked.app';link.symlink_to(self.source)
        for source in (link,self.app,self.tmp):
            with self.subTest(source=source):
                with self.assertRaises(sm.Refused):self.manager.adoption_source(source)
        (self.app/self.profile['main_rel']).write_bytes(b'unknown modified local build')
        with self.assertRaises(sm.Refused):self.manager.adoption_source(self.source)
        self.assertFalse(self.manager.directory.exists())

    def test_changed_current_or_source_during_import_never_commits(self):
        real_clone=sm.clone_bundle
        for target in (self.app/'Contents/Resources/untouched.dat',self.source/'Contents/Resources/untouched.dat'):
            with self.subTest(target=target):
                before=target.read_bytes()
                def tamper(source,dest):
                    real_clone(source,dest);target.write_bytes(b'concurrent edit')
                with patch.object(sm,'clone_bundle',side_effect=tamper):
                    with self.assertRaises(sm.Refused):self.adopt()
                self.assertFalse(self.manager.state_path.exists())
                target.write_bytes(before)

    def test_incomplete_or_corrupt_import_copy_never_commits(self):
        real_clone=sm.clone_bundle
        def corrupt(source,dest):
            real_clone(source,dest);(dest/'Contents/Resources/untouched.dat').unlink()
        with patch.object(sm,'clone_bundle',side_effect=corrupt):
            with self.assertRaises(sm.Refused):self.adopt()
        self.assertFalse(self.manager.state_path.exists())

    def test_missing_managed_original_or_manifest_blocks_actions(self):
        self.adopt();state=self.manager.state();backup=Path(state['original_path'])
        held=backup.with_name('held.app');backup.rename(held)
        result=self.manager.status()
        self.assertEqual(result['state_health'],'missing-original');self.assertFalse(result['supported'])
        self.assertFalse(result['can_restore']);self.assertFalse(result['can_adopt_original'])
        with self.assertRaisesRegex(sm.Refused,'Originalsicherung'):self.manager.prepare('offline-local')
        state['prepared']['offline-local']={'path':str(self.tmp/'unused.app'),'packs_root':str(self.manager.packs),
            'native_patch_revision':sm.NATIVE_PATCH_REVISION,
            'critical':{'Contents/Frameworks/SimsMacLocal.dylib':self.profile['assets']['native/build/SimsMacLocal.dylib']}}
        sm.atomic_json(self.manager.state_path,state)
        with self.assertRaisesRegex(sm.Refused,'Originalsicherung'):self.manager.apply('offline-local')
        held.rename(backup)
        (self.manager.directory/'manifests'/state['original_manifest']).write_text('{}')
        result=self.manager.status()
        self.assertFalse(result['supported']);self.assertFalse(result['can_restore'])

    def test_corrupt_backup_is_never_restored(self):
        self.adopt();state=self.manager.state();installed=sm.tree_manifest(self.app)
        (Path(state['original_path'])/'Contents/Resources/untouched.dat').write_bytes(b'corrupt saved backup')
        with self.assertRaises(sm.Refused):self.manager.restore()
        self.assertTrue(sm.same_manifest(installed,sm.tree_manifest(self.app)))

    def test_import_then_restore_keeps_external_original_and_outgoing_local_bundle(self):
        external=sm.tree_manifest(self.source);local=sm.tree_manifest(self.app)
        self.adopt();state=self.manager.state();backup=Path(state['original_path'])
        expected=self.manager.manifest(state['original_manifest'])
        with self.manager.locked():result=self.manager.restore()
        self.assertEqual(result['current_mode'],'online-original');self.assertTrue(result['supported'])
        self.assertTrue(sm.same_manifest(expected,sm.tree_manifest(self.app)))
        self.assertEqual(sm.content_rows(external),sm.content_rows(sm.tree_manifest(self.app)))
        self.assertTrue(sm.same_manifest(local,sm.tree_manifest(backup)))
        self.assertTrue(sm.same_manifest(external,sm.tree_manifest(self.source)))
        self.assertFalse(self.manager.journal_path.exists())
        state=self.manager.state();self.assertEqual(state['original_path'],str(self.app))
        self.assertEqual(state['history'][-1]['retained_outgoing_path'],str(backup))
        with self.manager.read_locked():validated=self.manager.validate()
        self.assertEqual(validated['validated_digest'],expected['digest'])
        self.assertTrue(validated['original_identity_verified'])

    def test_validate_recognizes_unmanaged_local_without_claiming_original_backup(self):
        before=sm.tree_manifest(self.tmp)
        with self.manager.read_locked():result=self.manager.validate()
        self.assertEqual(result['current_mode'],'online-local')
        self.assertEqual(result['state_health'],'unmanaged-local')
        self.assertFalse(result['supported']);self.assertFalse(result['original_backup_verified'])
        self.assertEqual(result['validated_digest'],sm.tree_manifest(self.app)['digest'])
        self.assertTrue(any(Path(call[-1])==self.app for call in self.signature_calls))
        self.assertTrue(sm.same_manifest(before,sm.tree_manifest(self.tmp)))


if __name__=='__main__':unittest.main()
