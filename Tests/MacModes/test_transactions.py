"""Real APFS swaps on tiny private fixtures; never touches installed game."""
import contextlib
import ctypes
import json
import os
from pathlib import Path
import runpy
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT=Path(__file__).resolve().parents[2]/"ResourceAssets/MacModes"
sys.path.insert(0,str(ROOT/'scripts'))
import sims4_modes as sm

def setxattr(path,name,value):
    lib=sm.libc();lib.setxattr.argtypes=[ctypes.c_char_p,ctypes.c_char_p,ctypes.c_void_p,ctypes.c_size_t,ctypes.c_uint32,ctypes.c_int];lib.setxattr.restype=ctypes.c_int
    if lib.setxattr(os.fsencode(path),name.encode(),value,len(value),0,1):raise OSError(ctypes.get_errno(),'fixture xattr write failed')

class Transactions(unittest.TestCase):
    def setUp(self):
        # Keep rapidly swapped test apps away from Desktop indexing/sync. Resolve
        # the system temp root because macOS /var is itself a symbolic link.
        parent=Path(tempfile.gettempdir()).resolve()
        self.tmp=Path(tempfile.mkdtemp(prefix='fixture-',dir=parent))
        self.app=self.tmp/'The Sims 4.app';self.app.mkdir()
        (self.app/'Contents/MacOS').mkdir(parents=True)
        (self.app/'Contents/Resources').mkdir()
        (self.app/'Contents/_CodeSignature').mkdir()
        (self.app/'Contents/MacOS/The Sims 4').write_bytes(b'original fixture, never executable\n')
        (self.app/'Contents/Resources/Default.ini').write_bytes(b'[Version]\ngameversion=fixture\n')
        (self.app/'Contents/Info.plist').write_bytes(b'fixture plist\n')
        (self.app/'Contents/_CodeSignature/CodeResources').write_bytes(b'original signature fixture\n')
        (self.app/'Contents/CodeResources').symlink_to('_CodeSignature/CodeResources')
        setxattr(self.app/'Contents/MacOS/The Sims 4','com.sims4modes.fixture',b'exact original xattr\x00\xff')
        os.chmod(self.app/'Contents/MacOS/The Sims 4',0o751)
        os.utime(self.app/'Contents/MacOS/The Sims 4',ns=(1700000000000000000,1700000000123456789))
        self.manager=sm.Manager(self.app,self.tmp/'manager');self.manager.initialize()
        self.stack=contextlib.ExitStack();self.stack.enter_context(patch.object(sm,'emit',lambda *a,**k:None))
        # Version selection precedes Manager construction: every CLI invocation
        # must inspect this fixture even when the constructor is mocked below.
        self.stack.enter_context(patch.object(sm,'DEFAULT_APP',self.app))
        self.stack.enter_context(patch.object(sm,'DEFAULT_STATE',self.manager.directory))
        self.idle=self.stack.enter_context(patch.object(sm,'processes',return_value=[]))
        self.manager.profile=dict(self.manager.profile)
        self.manager.profile['main_sha256']=sm.file_digest(self.app/self.manager.profile['main_rel'])
        self.manager.profile['critical']={x:sm.file_digest(self.app/x)for x in self.manager.profile['critical']}
        self.original=sm.tree_manifest(self.app)
        self.state={'schema':1,'app_path':str(self.app),'original_path':str(self.app),
            'original_manifest':self.manager.store_manifest(self.original),
            'current_manifest':self.manager.store_manifest(self.original),'current_mode':'online-original',
            'prepared':{},'history':[]}
        sm.atomic_json(self.manager.state_path,self.state)

    def tearDown(self):
        self.stack.close();shutil.rmtree(self.tmp)

    def candidate(self,mode):
        folder=self.manager.directory/'candidates'/mode;folder.mkdir()
        path=folder/'The Sims 4.app';sm.clone_bundle(self.app,path)
        (path/'Contents/MacOS/The Sims 4').write_bytes((mode+' fixture\n').encode())
        (path/'Contents/_CodeSignature/CodeResources').write_bytes((mode+' signature fixture\n').encode())
        manifest=sm.tree_manifest(path)
        critical={r:sm.file_digest(path/r)for r in [self.manager.profile['main_rel'],*self.manager.profile['critical']]}
        self.state['prepared'][mode]={'path':str(path),'manifest':self.manager.store_manifest(manifest),'critical':critical}
        sm.atomic_json(self.manager.state_path,self.state)
        return path,manifest,critical

    def journal(self,path,manifest):
        j={'schema':1,'app_path':str(self.app),'candidate':str(path),'before_inode':sm.inode(self.app),
           'candidate_inode':sm.inode(path),'before_manifest':self.manager.store_manifest(self.original),
           'candidate_manifest':self.manager.store_manifest(manifest),'before_state':self.state}
        sm.atomic_json(self.manager.journal_path,j);return j

    def test_three_modes_exact_original_roundtrip(self):
        original_inode=sm.inode(self.app)
        offline,om,oc=self.candidate('offline-local')
        online,lm,lc=self.candidate('online-local')
        self.manager.transact(self.state,offline,'offline-local',om,oc)
        self.assertEqual(sm.inode(offline),original_inode)
        self.assertTrue(sm.same_manifest(sm.tree_manifest(offline),self.original))
        state=self.manager.state();self.manager.transact(state,online,'online-local',lm,lc)
        state=self.manager.state();self.manager.transact(state,offline,'online-original',self.original,{})
        self.assertEqual(sm.inode(self.app),original_inode)
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))
        self.assertEqual(self.manager.state()['current_mode'],'online-original')
        self.assertEqual(sm.xattrs(self.app/'Contents/MacOS/The Sims 4')['com.sims4modes.fixture'],sm.digest_bytes(b'exact original xattr\x00\xff'))

    def test_changed_prepared_file_refused(self):
        path,m,c=self.candidate('offline-local');(path/'Contents/Resources/Default.ini').write_text('changed')
        with self.assertRaises(sm.Refused):self.manager.transact(self.state,path,'offline-local',m,c)
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

    def test_changed_current_file_refused(self):
        path,m,c=self.candidate('offline-local');(self.app/'Contents/Resources/Default.ini').write_text('updated by outside process')
        with self.assertRaises(sm.Refused):self.manager.transact(self.state,path,'offline-local',m,c)
        self.assertFalse(self.manager.journal_path.exists())

    def test_changed_xattr_refused(self):
        path,m,c=self.candidate('offline-local');setxattr(self.app/'Contents/MacOS/The Sims 4','com.sims4modes.fixture',b'changed')
        with self.assertRaises(sm.Refused):self.manager.transact(self.state,path,'offline-local',m,c)

    def test_busy_process_refused(self):
        path,m,c=self.candidate('offline-local');self.idle.return_value=[{'pid':12,'name':'EAUpdater'}]
        with self.assertRaises(sm.Refused):self.manager.transact(self.state,path,'offline-local',m,c)
        self.assertFalse(self.manager.journal_path.exists())

    def test_busy_at_final_guard_refused(self):
        path,m,c=self.candidate('offline-local')
        with patch.object(sm,'require_idle',side_effect=[None,sm.Refused('updater started')]):
            with self.assertRaises(sm.Refused):self.manager.transact(self.state,path,'offline-local',m,c)
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

    def test_swap_failure_preserves_original(self):
        path,m,c=self.candidate('offline-local')
        with patch.object(sm,'atomic_swap',side_effect=OSError('simulated rename failure')):
            with self.assertRaises(OSError):self.manager.transact(self.state,path,'offline-local',m,c)
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

    def test_state_commit_failure_rolls_back(self):
        path,m,c=self.candidate('offline-local');real=sm.atomic_json;failed=False
        def write(p,data):
            nonlocal failed
            if p==self.manager.state_path and not failed:
                failed=True;raise OSError('simulated disk full during commit')
            return real(p,data)
        with patch.object(sm,'atomic_json',side_effect=write):
            with self.assertRaises(OSError):self.manager.transact(self.state,path,'offline-local',m,c)
        self.assertFalse(self.manager.journal_path.exists())
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

    def test_rename_then_fsync_failure_journal_recovers(self):
        path,m,c=self.candidate('offline-local');real=sm.atomic_swap
        def fail_after(a,b):
            real(a,b);raise OSError('simulated fsync failure after successful rename')
        with patch.object(sm,'atomic_swap',side_effect=fail_after):
            with self.assertRaises(OSError):self.manager.transact(self.state,path,'offline-local',m,c)
        self.assertTrue(self.manager.journal_path.exists())
        self.manager.recover()
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))
        self.assertFalse(self.manager.journal_path.exists())

    def test_cleanup_fsync_fault_after_commit_never_rolls_back_without_journal(self):
        path,m,c=self.candidate('offline-local');real_sync=sm.sync_dir;real_write=sm.atomic_json;old_state_writes=[]
        def sync(p):
            if p==self.manager.directory and not self.manager.journal_path.exists() and self.manager.state().get('current_mode')=='offline-local':
                raise OSError('simulated directory sync failure after journal unlink')
            return real_sync(p)
        def write(p,data):
            if p==self.manager.state_path and data.get('current_mode')=='online-original':
                old_state_writes.append(True);raise OSError('rollback state write would fail too')
            return real_write(p,data)
        with patch.object(sm,'sync_dir',side_effect=sync),patch.object(sm,'atomic_json',side_effect=write):
            with self.assertRaises(OSError):self.manager.transact(self.state,path,'offline-local',m,c)
        self.assertEqual(old_state_writes,[])
        self.assertEqual(self.manager.state()['current_mode'],'offline-local')
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),m))
        self.assertTrue(sm.same_manifest(sm.tree_manifest(path),self.original))
        self.assertFalse(self.manager.journal_path.exists())

    def test_keyboard_interrupt_during_commit_rolls_back(self):
        path,m,c=self.candidate('offline-local');real=sm.atomic_json;interrupted=False
        def write(p,data):
            nonlocal interrupted
            if p==self.manager.state_path and not interrupted:
                interrupted=True;raise KeyboardInterrupt()
            return real(p,data)
        with patch.object(sm,'atomic_json',side_effect=write):
            with self.assertRaises(KeyboardInterrupt):self.manager.transact(self.state,path,'offline-local',m,c)
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))
        self.assertFalse(self.manager.journal_path.exists())

    def test_original_acl_survives_roundtrip(self):
        sm.run(['/bin/chmod','+a','everyone allow read',self.app/'Contents/MacOS/The Sims 4'])
        self.original=sm.tree_manifest(self.app)
        self.state.update(original_manifest=self.manager.store_manifest(self.original),current_manifest=self.manager.store_manifest(self.original))
        sm.atomic_json(self.manager.state_path,self.state)
        path,m,c=self.candidate('offline-local');self.manager.transact(self.state,path,'offline-local',m,c)
        self.manager.transact(self.manager.state(),path,'online-original',self.original,{})
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

    def test_power_loss_before_swap_recovers(self):
        path,m,c=self.candidate('offline-local');self.journal(path,m);self.manager.recover()
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

    def test_power_loss_after_swap_recovers(self):
        path,m,c=self.candidate('offline-local');self.journal(path,m);sm.atomic_swap(self.app,path);self.manager.recover()
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

    def test_damaged_incoming_preserved_while_original_recovers(self):
        path,m,c=self.candidate('offline-local');self.journal(path,m);sm.atomic_swap(self.app,path)
        (self.app/'Contents/MacOS/The Sims 4').write_bytes(b'torn incoming data retained')
        self.manager.recover()
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))
        self.assertEqual((path/'Contents/MacOS/The Sims 4').read_bytes(),b'torn incoming data retained')
        self.assertNotIn('offline-local',self.manager.state()['prepared'])

    def test_damaged_original_refuses_recovery(self):
        path,m,c=self.candidate('offline-local');self.journal(path,m);sm.atomic_swap(self.app,path)
        (path/'Contents/MacOS/The Sims 4').write_bytes(b'damaged original')
        with self.assertRaises(sm.Refused):self.manager.recover()
        self.assertTrue(self.manager.journal_path.exists())

    def test_external_inode_replacement_refuses_recovery(self):
        path,m,c=self.candidate('offline-local');self.journal(path,m)
        old=self.app.with_name('retained.app');self.app.rename(old);shutil.copytree(old,self.app,symlinks=True)
        with self.assertRaises(sm.Refused):self.manager.recover()

    def test_recovery_rechecks_idle_after_hashing(self):
        path,m,c=self.candidate('offline-local');self.journal(path,m);sm.atomic_swap(self.app,path)
        with patch.object(sm,'require_idle',side_effect=[None,sm.Refused('updater started')]):
            with self.assertRaises(sm.Refused):self.manager.recover()
        self.assertTrue(self.manager.journal_path.exists())
        self.assertTrue(sm.same_manifest(sm.tree_manifest(path),self.original))

    def test_second_operation_lock_refused(self):
        with self.manager.locked():
            with self.assertRaises(sm.Refused):
                with self.manager.locked():pass

    def test_symlink_target_rejected(self):
        path=self.tmp/'linked.app';path.symlink_to(self.app)
        with self.assertRaises(sm.Refused):sm.Manager(path,self.tmp/'other-state')

    def test_state_and_app_cannot_contain_each_other(self):
        for directory in (self.app,self.app/'state',self.tmp):
            with self.assertRaises(sm.Refused):sm.Manager(self.app,directory)

    def test_case_aliases_cannot_bypass_containment_or_installation_lock(self):
        alias=self.app.with_name(self.app.name.upper())
        if not alias.exists():self.skipTest('Case-sensitive fixture volume')
        other=sm.Manager(alias,self.tmp/'other state')
        self.assertEqual(other.installation_lock,self.manager.installation_lock)
        with self.assertRaises(sm.Refused):sm.Manager(alias,self.app)

    def test_frozen_controller_and_patcher_find_external_resources(self):
        resources=self.tmp/'Sims 4 Modi.app/Contents/Resources'
        executable=resources/'controller/sims4_modes'
        with patch.object(sys,'frozen',True,create=True),patch.object(sys,'executable',str(executable)):
            for source in ('sims4_modes.py','patch_native.py'):
                loaded=runpy.run_path(str(ROOT/'scripts'/source))
                self.assertEqual(loaded['ROOT'],resources)

    def test_spaces_and_unicode_installation_preflight(self):
        app=self.tmp/'Jeux é 日本語'/'Die Sims 4.app';app.parent.mkdir();self.app.rename(app)
        manager=sm.Manager(app,self.tmp/'État des jeux'/'installation')
        self.assertEqual(manager.packs,app.parent/'The Sims 4 Packs')
        self.assertTrue(manager.preflight()['ok'])
        self.assertFalse(manager.directory.exists())

    def test_status_preflight_does_not_create_state_or_lock(self):
        manager=sm.Manager(self.app,self.tmp/'new state')
        result=manager.status()
        self.assertTrue(result['preflight']['prepare']['ok'])
        self.assertEqual(result['packs_path'],str(self.app.parent/'The Sims 4 Packs'))
        self.assertIn('machine',result['platform'])
        self.assertFalse(manager.directory.exists());self.assertFalse(manager.installation_lock.exists())

    def test_readonly_installation_allows_status_timing_and_validate_without_installation_writes(self):
        real_run=sm.run
        def utility(command,*args,**kwargs):
            return '' if str(command[0])=='/usr/bin/codesign' else real_run(command,*args,**kwargs)
        os.chmod(self.tmp,0o555)
        try:
            with patch.object(sm,'Manager',return_value=self.manager),patch.object(sm,'run',side_effect=utility),patch.object(self.manager,'assets'):
                for command in (['status'],['timing-add','--mode','online-original','--stage','menu','--seconds','12.5'],['validate']):
                    with patch.object(sys,'argv',['sims4_modes.py',*command,'--json']):
                        self.assertEqual(sm.main(),0)
            self.assertEqual(len(self.manager.timings()),1)
            self.assertFalse(self.manager.installation_lock.exists())
            self.assertFalse(self.manager.installation_registry.exists())
            self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))
        finally:os.chmod(self.tmp,0o755)

    def test_validate_with_uninitialized_state_creates_no_directories(self):
        manager=sm.Manager(self.app,self.tmp/'new state');manager.profile=self.manager.profile
        real_run=sm.run
        def utility(command,*args,**kwargs):
            return '' if str(command[0])=='/usr/bin/codesign' else real_run(command,*args,**kwargs)
        with patch.object(sm,'Manager',return_value=manager),patch.object(sm,'run',side_effect=utility),patch.object(manager,'assets'):
            with patch.object(sys,'argv',['sims4_modes.py','validate','--json']):self.assertEqual(sm.main(),0)
        self.assertFalse(manager.directory.exists())
        self.assertFalse(manager.installation_lock.exists());self.assertFalse(manager.installation_registry.exists())

    def test_invalid_timing_cli_creates_no_state_or_installation_metadata(self):
        manager=sm.Manager(self.app,self.tmp/'new state')
        with patch.object(sm,'Manager',return_value=manager):
            for value in ('nan','0','86401'):
                with patch.object(sys,'argv',['sims4_modes.py','timing-add','--mode','online-original','--stage','menu','--seconds',value,'--json']):
                    self.assertEqual(sm.main(),1)
        self.assertFalse(manager.directory.exists())
        self.assertFalse(manager.installation_lock.exists());self.assertFalse(manager.installation_registry.exists())

    def test_readonly_validate_refuses_existing_exclusive_installation_lock(self):
        with self.manager.locked():
            before=self.manager.installation_registry.read_bytes()
            with self.assertRaises(sm.Refused):
                with self.manager.read_locked():pass
            self.assertEqual(self.manager.installation_registry.read_bytes(),before)

    def test_readonly_validate_detects_new_installation_lock_during_query(self):
        with self.assertRaisesRegex(sm.Refused,'Während der Prüfung'):
            with self.manager.read_locked():
                with self.manager.locked():pass

    def test_nondefault_pack_root_is_explicitly_unsupported(self):
        manager=sm.Manager(self.app,self.tmp/'other state',self.tmp/'Mes packs é')
        self.assertFalse(manager.preflight()['ok'])
        self.assertIn('noch nicht unterstützt','; '.join(manager.preflight()['errors']))
        self.assertTrue(manager.preflight(local=False)['ok'])

    def test_missing_default_packs_valid_for_base_game(self):
        self.assertFalse(self.manager.packs.exists())
        self.assertTrue(self.manager.preflight()['ok'])

    def test_linked_pack_ancestor_blocks_local_only(self):
        linked=self.tmp/'linked';linked.symlink_to(self.tmp,target_is_directory=True)
        manager=sm.Manager(self.app,self.tmp/'other state',linked/'Packs')
        self.assertFalse(manager.preflight()['ok'])
        self.assertIn('Verknüpfte Pfade','; '.join(manager.preflight()['errors']))
        self.assertTrue(manager.preflight(local=False)['ok'])

    def test_same_installation_different_state_uses_one_lock(self):
        other=sm.Manager(self.app,self.tmp/'other state')
        with self.manager.locked():
            with self.assertRaises(sm.Refused):
                with other.locked():pass
        self.assertFalse(other.directory.exists())

    def test_foreign_active_state_blocks_alternate_registry(self):
        path,m,c=self.candidate('offline-local')
        with self.manager.locked():self.manager.transact(self.state,path,'offline-local',m,c)
        other=sm.Manager(self.app,self.tmp/'other state')
        self.assertFalse(other.preflight(local=False)['ok'])
        with self.assertRaises(sm.Refused):
            with other.locked():pass
        self.assertFalse(other.directory.exists())
        with self.manager.locked():self.manager.transact(self.manager.state(),path,'online-original',self.original,{})
        with other.locked():pass

    def test_foreign_pending_journal_blocks_alternate_registry(self):
        path,m,c=self.candidate('offline-local')
        with self.manager.locked():self.journal(path,m)
        other=sm.Manager(self.app,self.tmp/'other state')
        with self.assertRaises(sm.Refused):
            with other.locked():pass

    def test_different_device_preflight_refuses_before_candidate(self):
        real_stat=Path.stat
        def device(path,*args,**kwargs):
            value=real_stat(path,*args,**kwargs)
            if path==self.manager.directory:
                fields=list(value);fields[2]+=1;return os.stat_result(fields)
            return value
        with patch.object(Path,'stat',device):
            result=self.manager.preflight()
            self.assertFalse(result['ok']);self.assertIn('demselben APFS-Volume','; '.join(result['errors']))
            with self.assertRaises(sm.Refused):self.manager.require_preflight()
        self.assertEqual(list((self.manager.directory/'candidates').iterdir()),[])
        self.assertFalse(self.manager.journal_path.exists())

    def test_non_apfs_preflight_refuses(self):
        with patch.object(sm,'filesystem_name',return_value='exfat'):
            self.assertFalse(self.manager.preflight()['ok'])

    def test_restore_ignores_missing_or_linked_configured_packs(self):
        path,m,c=self.candidate('offline-local');self.manager.transact(self.state,path,'offline-local',m,c)
        linked=self.tmp/'unavailable packs';linked.symlink_to(self.tmp/'missing')
        self.manager.packs=linked
        real_run=sm.run
        def utility(command,*args,**kwargs):
            return '' if str(command[0])=='/usr/bin/codesign' else real_run(command,*args,**kwargs)
        with patch.object(sm,'run',side_effect=utility):result=self.manager.restore()
        self.assertEqual(result['current_mode'],'online-original')
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

    def test_recovery_ignores_unavailable_configured_packs(self):
        path,m,c=self.candidate('offline-local');self.journal(path,m);sm.atomic_swap(self.app,path)
        self.manager.packs=self.tmp/'missing nondefault packs'
        self.manager.recover()
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

    def test_apply_rejects_preparation_for_other_packs(self):
        self.candidate('offline-local')
        self.state['prepared']['offline-local']['packs_root']=str(self.tmp/'old packs')
        sm.atomic_json(self.manager.state_path,self.state)
        with patch.object(self.manager,'assets'):
            with self.assertRaisesRegex(sm.Refused,'anderen Pack-Pfad'):self.manager.apply('offline-local')
        self.assertFalse(self.manager.journal_path.exists())

    def test_apply_rejects_preparation_with_old_or_missing_helper(self):
        self.candidate('offline-local')
        prepared=self.state['prepared']['offline-local']
        prepared['packs_root']=str(self.manager.packs)
        for old in (None,'0'*64):
            if old is None:prepared['critical'].pop('Contents/Frameworks/SimsMacLocal.dylib',None)
            else:prepared['critical']['Contents/Frameworks/SimsMacLocal.dylib']=old
            sm.atomic_json(self.manager.state_path,self.state)
            with patch.object(self.manager,'assets'):
                with self.assertRaisesRegex(sm.Refused,'älteren Werkzeugversion'):self.manager.apply('offline-local')
            self.assertNotIn('offline-local',self.manager.status()['prepared_modes'])
        self.assertFalse(self.manager.journal_path.exists())
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

    def test_preparation_binds_packs_root_in_marker_and_report(self):
        (self.app/'Contents/Frameworks').mkdir()
        self.original=sm.tree_manifest(self.app)
        self.state.update(original_manifest=self.manager.store_manifest(self.original),
                          current_manifest=self.manager.store_manifest(self.original))
        sm.atomic_json(self.manager.state_path,self.state)
        real_run=sm.run
        def utility(command,*args,**kwargs):
            return '' if str(command[0])=='/usr/bin/codesign' else real_run(command,*args,**kwargs)
        def fixture_patch(source,output,mode,profile):
            output.write_bytes(b'prepared fixture, never executable\n');return {'mode':mode,'native_patch_revision':sm.NATIVE_PATCH_REVISION}
        with patch.object(self.manager,'assets'),patch.object(sm,'run',side_effect=utility),patch.object(sm,'patch',side_effect=fixture_patch):
            result=self.manager.prepare('offline-local')
        report=result['preparation'];marker=sm.read_json(Path(report['path'])/'Contents/Resources/SimsMacMode.json')
        self.assertEqual(report['packs_root'],str(self.manager.packs))
        self.assertEqual(marker['packs_root'],str(self.manager.packs))
        self.assertEqual(report['native_patch_revision'],sm.NATIVE_PATCH_REVISION)
        self.assertNotIn('native_patch_revision',marker)
        self.assertEqual(marker,sm.local_mode_marker('offline-local',self.manager.profile,self.manager.packs))
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

    def test_old_native_patch_rejected_even_with_current_helper(self):
        self.candidate('offline-local')
        prepared=self.state['prepared']['offline-local']
        prepared['packs_root']=str(self.manager.packs)
        prepared['critical']['Contents/Frameworks/SimsMacLocal.dylib']=self.manager.profile['assets']['native/build/SimsMacLocal.dylib']
        for revision in (None,'previous-patch'):
            if revision is None:prepared.pop('native_patch_revision',None)
            else:prepared['native_patch_revision']=revision
            sm.atomic_json(self.manager.state_path,self.state)
            with patch.object(self.manager,'assets'):
                with self.assertRaisesRegex(sm.Refused,'älteren Programmfix'):
                    self.manager.apply('offline-local')
            self.assertNotIn('offline-local',self.manager.status()['prepared_modes'])
        self.assertFalse(self.manager.journal_path.exists())
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

    def test_manifest_tampering_refused(self):
        name=self.state['original_manifest'];p=self.manager.directory/'manifests'/name
        data=json.loads(p.read_text());data['entries'][0]['mode']=0
        p.write_text(json.dumps(data))
        with self.assertRaises(sm.Refused):self.manager.manifest(name)

    def test_manual_time_rejects_nonfinite_or_out_of_range(self):
        for value in [float('nan'),float('inf'),0,-1,86401]:
            with self.assertRaises(sm.Refused):self.manager.timing_add('offline-local','menu',value,'')
        self.manager.timing_add('online-original','menu',12.5,'same save, warm run')
        self.assertEqual(self.manager.timings()[0]['seconds'],12.5)

    def test_candidate_durability_failure_never_swaps(self):
        path,m,c=self.candidate('offline-local')
        with patch.object(sm,'durable_tree',side_effect=OSError('simulated flush failure')):
            with self.assertRaises(OSError):self.manager.transact(self.state,path,'offline-local',m,c)
        self.assertFalse(self.manager.journal_path.exists())
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

    def test_unreadable_tree_failure_never_qualifies_or_swaps(self):
        path,m,c=self.candidate('offline-local')
        def denied(*args,**kwargs):
            self.assertIsNotNone(kwargs.get('onerror'))
            kwargs['onerror'](PermissionError('simulated unreadable child directory'))
            yield None
        with patch.object(sm.os,'walk',side_effect=denied):
            with self.assertRaises(PermissionError):self.manager.transact(self.state,path,'offline-local',m,c)
            with self.assertRaises(PermissionError):sm.durable_tree(path)
        self.assertFalse(self.manager.journal_path.exists())
        self.assertTrue(sm.same_manifest(sm.tree_manifest(self.app),self.original))

if __name__=='__main__':
    suite=unittest.defaultTestLoader.loadTestsFromTestCase(Transactions)
    result=unittest.TextTestRunner(verbosity=2).run(suite)
    (ROOT/'tests/transaction-results.json').write_text(json.dumps({'tests':result.testsRun,'failures':len(result.failures),
        'errors':len(result.errors),'passed':result.wasSuccessful(),'original_game_modified':False,
        'game_executed':False,'tests_use_real_apfs_swaps':True},indent=2)+'\n')
    sys.exit(not result.wasSuccessful())
