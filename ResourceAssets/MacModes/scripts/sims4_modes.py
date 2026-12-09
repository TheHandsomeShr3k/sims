#!/usr/bin/env python3
"""Reversible three-mode Mac manager. No game launch, network or account I/O."""
from __future__ import annotations
import argparse
import contextlib
import ctypes
import datetime
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import time
import unicodedata
import uuid
sys.dont_write_bytecode=True  # Runtime imports must not mutate the signed GUI bundle.
from patch_native import patch, NATIVE_PATCH_REVISION
from manager130 import Manager130, SUBDIRECTORY as VERSION130_STATE

ROOT=Path(sys.executable).resolve().parents[1] if getattr(sys,'frozen',False) else Path(__file__).resolve().parents[1]
DEFAULT_APP=Path('/Applications/EA Games/The Sims 4.app')
DEFAULT_STATE=Path.home()/'Library/Application Support/Sims4 Mac Modes'
MODES=('offline-local','online-original','online-local')
PROFILE=ROOT/'profiles/1.129.39.1230-arm64.json'
JSON_OUTPUT=False
UNMANAGED_LOCAL_MESSAGE=('Bekannter lokaler Modus erkannt. Verwaltungszustand und vollständige Originalsicherung fehlen. '
                         'Eine unveränderte Original-App importieren, um Moduswechsel wieder zu ermöglichen.')
MISSING_ORIGINAL_MESSAGE='Vollständige Originalsicherung oder Sicherungsmanifest fehlt; Moduswechsel sind gesperrt.'

class Refused(RuntimeError):
    pass

def local_mode_marker(mode,profile,packs_root):
    """Native schema1 is closed; controller revision belongs in state/report."""
    if mode not in ('offline-local','online-local'):
        raise Refused('Lokaler Modus für den Pack-Marker erforderlich')
    return {'schema':1,'mode':mode,'version':profile['game_version'],'runtime_verified':False,
            'original_main_sha256':profile['main_sha256'],'packs_root':str(packs_root)}

def stamp():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()

def digest_bytes(data):
    return hashlib.sha256(data).hexdigest()

def emit(kind,**fields):
    event=dict(type=kind,**fields)
    if JSON_OUTPUT:
        print(json.dumps(event,ensure_ascii=False),flush=True)
    elif kind=='progress':
        print(fields.get('message',fields.get('phase','')),flush=True)
    else:
        print(json.dumps(event,ensure_ascii=False,indent=2),flush=True)

def progress(phase,message,completed=0,total=0):
    emit('progress',phase=phase,message=message,completed=completed,total=total)

def read_json(path,default=None):
    if not path.exists():
        return default
    if path.is_symlink() or path.stat().st_size>32*1024*1024:
        raise Refused('Unsichere oder zu große Statusdatei: '+str(path))
    return json.loads(path.read_text())

def sync_dir(path):
    fd=os.open(path,os.O_RDONLY|os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)

def flush_device(path):
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
    try:
        os.fsync(fd)
        fcntl.fcntl(fd,51)  # macOS F_FULLFSYNC: include the storage-device cache.
    finally:
        os.close(fd)

def atomic_json(path,data):
    if path.is_symlink():
        raise Refused('Statusdatei ist ein Link')
    temporary=path.with_name(path.name+'.'+uuid.uuid4().hex+'.tmp')
    try:
        with open(temporary,'x',encoding='utf-8') as f:
            os.chmod(temporary,0o600)
            json.dump(data,f,ensure_ascii=False,indent=2)
            f.write('\n');f.flush();os.fsync(f.fileno())
        os.replace(temporary,path);sync_dir(path.parent);flush_device(path)
    finally:
        if temporary.exists():temporary.unlink()

def no_link_parents(path):
    for part in [path,*path.parents]:
        if part.is_symlink():
            raise Refused('Verknüpfte Pfade werden nicht geändert: '+str(part))

def file_digest(path):
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
    try:
        before=os.fstat(fd)
        if not stat.S_ISREG(before.st_mode):
            raise Refused('Keine normale Datei: '+str(path))
        h=hashlib.sha256()
        while True:
            chunk=os.read(fd,4*1024*1024)
            if not chunk:break
            h.update(chunk)
        after=os.fstat(fd)
        if (before.st_size,before.st_mtime_ns,before.st_ctime_ns)!=(after.st_size,after.st_mtime_ns,after.st_ctime_ns):
            raise Refused('Datei wurde während der Prüfung geändert: '+str(path))
        return h.hexdigest()
    finally:
        os.close(fd)

def run(command,timeout=600):
    result=subprocess.run([str(x)for x in command],capture_output=True,text=True,timeout=timeout)
    if result.returncode:
        # Only allowlisted system utilities are called; no account or credential output.
        detail=(result.stderr or result.stdout)[-4000:].strip()
        raise Refused(Path(str(command[0])).name+' fehlgeschlagen: '+detail)
    return result.stdout

def processes():
    result=[]
    text=run(['/bin/ps','-axo','pid=,comm='],30)
    pattern=re.compile(r'(?:The Sims 4(?:$|\.app/)|TheSims4$|EA app\.app/|EADesktop|EABackgroundService|EAUpdater|EALaunchHelper|EALocalHost|EACefSubProcess|Origin\.app/|OriginWebHelper|EACoreServer)',re.I)
    for line in text.splitlines():
        bits=line.strip().split(None,1)
        if len(bits)==2 and pattern.search(bits[1]):
            result.append({'pid':int(bits[0]),'name':Path(bits[1]).name})
    return result

def require_idle():
    busy=processes()
    if busy:
        raise Refused('Spiel und EA App einschließlich Hintergrund-/Update-Prozesse beenden: '+', '.join(x['name'] for x in busy))

_libc=None
def libc():
    global _libc
    if _libc is None:
        _libc=ctypes.CDLL('/usr/lib/libSystem.B.dylib',use_errno=True)
    return _libc

def acl_digest(path,is_link):
    if is_link:return None
    lib=libc()
    lib.acl_get_file.argtypes=[ctypes.c_char_p,ctypes.c_int];lib.acl_get_file.restype=ctypes.c_void_p
    lib.acl_to_text.argtypes=[ctypes.c_void_p,ctypes.POINTER(ctypes.c_ssize_t)];lib.acl_to_text.restype=ctypes.c_void_p
    lib.acl_free.argtypes=[ctypes.c_void_p];lib.acl_free.restype=ctypes.c_int
    acl=lib.acl_get_file(os.fsencode(path),0x100)  # ACL_TYPE_EXTENDED
    if not acl:
        err=ctypes.get_errno()
        if err in (0,2,93):return None
        raise OSError(err,os.strerror(err),str(path))
    try:
        length=ctypes.c_ssize_t();value=lib.acl_to_text(acl,ctypes.byref(length))
        if not value:raise Refused('ACL kann nicht gelesen werden: '+str(path))
        try:return digest_bytes(ctypes.string_at(value,length.value))
        finally:lib.acl_free(value)
    finally:lib.acl_free(acl)

def xattrs(path):
    """Darwin xattrs; CPython's os.*xattr API is Linux-only on this host."""
    lib=libc()
    lib.listxattr.argtypes=[ctypes.c_char_p,ctypes.c_void_p,ctypes.c_size_t,ctypes.c_int]
    lib.listxattr.restype=ctypes.c_ssize_t
    lib.getxattr.argtypes=[ctypes.c_char_p,ctypes.c_char_p,ctypes.c_void_p,ctypes.c_size_t,ctypes.c_uint32,ctypes.c_int]
    lib.getxattr.restype=ctypes.c_ssize_t
    p=os.fsencode(path);n=lib.listxattr(p,None,0,1)
    if n<0:raise OSError(ctypes.get_errno(),'Extended attributes cannot be listed',str(path))
    if n>1024*1024:raise Refused('Zu viele erweiterte Dateiattribute')
    if not n:return {}
    names=ctypes.create_string_buffer(n)
    if lib.listxattr(p,names,n,1)!=n:raise Refused('Dateiattribute wurden während der Prüfung geändert')
    result={}
    for name in sorted(x for x in names.raw.split(b'\0')if x):
        size=lib.getxattr(p,name,None,0,0,1)
        if size<0 or size>64*1024*1024:raise Refused('Dateiattribut kann nicht sicher gelesen werden')
        value=ctypes.create_string_buffer(max(size,1))
        if lib.getxattr(p,name,value,size,0,1)!=size:raise Refused('Dateiattribut wurde während der Prüfung geändert')
        result[os.fsdecode(name)]=digest_bytes(value.raw[:size])
    return result

def tree_manifest(root,phase='verify'):
    """Full contents + relevant metadata; atime/ctime are intentionally not identity."""
    no_link_parents(root)
    if not root.is_dir():raise Refused('App-Ordner fehlt: '+str(root))
    paths=[root]
    for parent,dirs,files in os.walk(root,followlinks=False,onerror=walk_error):
        paths.extend(Path(parent)/n for n in dirs+files)
    paths=sorted(set(paths),key=lambda p:str(p.relative_to(root)))
    rows=[];last=0;fence={}
    for i,p in enumerate(paths):
        before=p.lstat();link=stat.S_ISLNK(before.st_mode)
        kind='link'if link else 'dir'if stat.S_ISDIR(before.st_mode)else 'file'if stat.S_ISREG(before.st_mode)else 'unsupported'
        if kind=='unsupported':raise Refused('Unbekannter Dateityp: '+str(p))
        attrs=xattrs(p)
        row={'path':str(p.relative_to(root)),'kind':kind,'mode':stat.S_IMODE(before.st_mode),
             'uid':before.st_uid,'gid':before.st_gid,'mtime_ns':before.st_mtime_ns,
             'flags':getattr(before,'st_flags',0),'xattrs':attrs,'acl_sha256':acl_digest(p,link)}
        if kind=='file':row.update(bytes=before.st_size,sha256=file_digest(p))
        elif link:row['target']=os.readlink(p)
        after=p.lstat()
        if (before.st_ino,before.st_mtime_ns,before.st_ctime_ns)!=(after.st_ino,after.st_mtime_ns,after.st_ctime_ns):
            raise Refused('App wird parallel geändert: '+str(p))
        fence[p]=(after.st_dev,after.st_ino,after.st_size,after.st_mtime_ns,after.st_ctime_ns)
        rows.append(row)
        if time.monotonic()-last>0.7 or i+1==len(paths):
            progress(phase,'Dateien und Metadaten prüfen',i+1,len(paths));last=time.monotonic()
    final_paths={root}
    for parent,dirs,files in os.walk(root,followlinks=False,onerror=walk_error):
        final_paths.update(Path(parent)/n for n in dirs+files)
    if final_paths!=set(paths):raise Refused('App-Verzeichnis wurde während der Prüfung geändert')
    for p,expected in fence.items():
        s=p.lstat()
        if (s.st_dev,s.st_ino,s.st_size,s.st_mtime_ns,s.st_ctime_ns)!=expected:
            raise Refused('App wurde während der Prüfung geändert: '+str(p))
    return {'schema':1,'entries':rows,'digest':digest_bytes(json.dumps(rows,sort_keys=True,separators=(',',':')).encode())}

def content_rows(manifest):
    return [{k:r[k] for k in ('path','kind','bytes','sha256','target')if k in r}for r in manifest['entries']]

def same_manifest(a,b):
    return a['digest']==b['digest'] and a['entries']==b['entries']

def clone_bundle(source,dest):
    if dest.exists() or dest.is_symlink():raise Refused('Kopierziel existiert bereits')
    no_link_parents(source);no_link_parents(dest.parent)
    progress('clone','Separate APFS-Kopie vorbereiten')
    # -c requires copy-on-write support. No hard-link or large full-copy fallback.
    run(['/bin/cp','-cRp',source,dest])
    if not dest.is_dir():raise Refused('APFS-Kopie wurde nicht erstellt')

def walk_error(error):
    raise error  # Incomplete traversal can never qualify as a complete backup.

def durable_tree(root):
    progress('durability','Vorbereitete Dateien vollständig auf das Volume schreiben')
    dirs=[];regular=None
    for parent,subdirs,files in os.walk(root,followlinks=False,onerror=walk_error):
        dirs.append(Path(parent))
        for name in files:
            p=Path(parent)/name
            if p.is_symlink():continue
            fd=os.open(p,os.O_RDONLY|os.O_NOFOLLOW)
            try:os.fsync(fd)
            finally:os.close(fd)
            regular=p
    for directory in reversed(dirs):sync_dir(directory)
    sync_dir(root.parent)
    if regular:flush_device(regular)

def atomic_swap(first,second):
    no_link_parents(first);no_link_parents(second)
    if first.stat().st_dev!=second.stat().st_dev:
        raise Refused('App und Sicherung müssen auf demselben Volume liegen')
    lib=libc();lib.renamex_np.argtypes=[ctypes.c_char_p,ctypes.c_char_p,ctypes.c_uint];lib.renamex_np.restype=ctypes.c_int
    if lib.renamex_np(os.fsencode(first),os.fsencode(second),2):
        err=ctypes.get_errno();raise OSError(err,os.strerror(err))
    sync_dir(first.parent);sync_dir(second.parent)

def inode(path):
    s=path.stat();return [s.st_dev,s.st_ino]

def existing_parent(path):
    while not path.exists():
        if path==path.parent:raise Refused('Kein vorhandener übergeordneter Ordner: '+str(path))
        path=path.parent
    return path

def filesystem_name(path):
    # Darwin's public statfs structure; inspect the mounted filesystem without
    # creating probe files or relying on developer tools/diskutil discovery.
    class StatFS(ctypes.Structure):
        _fields_=[('bsize',ctypes.c_uint32),('iosize',ctypes.c_int32),
                  ('blocks',ctypes.c_uint64),('bfree',ctypes.c_uint64),('bavail',ctypes.c_uint64),
                  ('files',ctypes.c_uint64),('ffree',ctypes.c_uint64),('fsid',ctypes.c_int32*2),
                  ('owner',ctypes.c_uint32),('type',ctypes.c_uint32),('flags',ctypes.c_uint32),
                  ('subtype',ctypes.c_uint32),('fstypename',ctypes.c_char*16),
                  ('mountpoint',ctypes.c_char*1024),('mountedfrom',ctypes.c_char*1024),
                  ('reserved',ctypes.c_uint32*8)]
    info=StatFS();lib=libc();lib.statfs.argtypes=[ctypes.c_char_p,ctypes.POINTER(StatFS)];lib.statfs.restype=ctypes.c_int
    if lib.statfs(os.fsencode(path),ctypes.byref(info)):
        error=ctypes.get_errno();raise OSError(error,os.strerror(error),str(path))
    return info.fstypename.decode('ascii')

class Manager:
    def __init__(self,app,state_dir,packs_dir=None):
        self.app=Path(os.path.abspath(app));self.directory=Path(os.path.abspath(state_dir))
        self.packs=Path(os.path.abspath(packs_dir if packs_dir is not None else self.app.parent/'The Sims 4 Packs'))
        self.state_path=self.directory/'state.json';self.journal_path=self.directory/'pending.json'
        # APFS commonly treats case and Unicode normalization as equivalent.
        # Conservative normalization keeps aliases of one installation locked.
        identifier=hashlib.sha256(unicodedata.normalize('NFC',str(self.app)).casefold().encode('utf-8')).hexdigest()
        self.installation_lock=self.app.parent/('.Sims4MacModes-'+identifier+'.lock')
        self.installation_registry=self.installation_lock.with_suffix('.json')
        self.profile=read_json(PROFILE)
        if not self.profile or self.profile.get('schema')!=1:raise Refused('Versionsprofil fehlt')
        if self.directory==self.app or self.directory.is_relative_to(self.app):
            raise Refused('Statusordner darf nicht im Spiel liegen')
        if self.app.is_relative_to(self.directory):
            raise Refused('Spiel darf nicht im Statusordner liegen')
        no_link_parents(self.app);no_link_parents(self.directory)
        if self.app.exists() and any(p.exists() and p.samefile(self.app) for p in [self.directory,*self.directory.parents]):
            raise Refused('Statusordner darf nicht im Spiel liegen')
        if self.directory.exists() and any(p.exists() and p.samefile(self.directory) for p in self.app.parents):
            raise Refused('Spiel darf nicht im Statusordner liegen')

    def preflight(self,local=True):
        errors=[]
        try:
            no_link_parents(self.app);no_link_parents(self.directory)
            if not self.app.is_dir():raise Refused('App-Ordner fehlt: '+str(self.app))
            if not os.access(self.app,os.R_OK|os.X_OK):raise Refused('Spielordner ist nicht lesbar: '+str(self.app))
            if not os.access(self.app.parent,os.W_OK|os.X_OK):raise Refused('Installationsordner ist nicht beschreibbar: '+str(self.app.parent))
            parent=existing_parent(self.directory)
            if not parent.is_dir():raise Refused('Statuspfad ist kein Ordner: '+str(parent))
            if not os.access(parent,os.W_OK|os.X_OK):raise Refused('Statusordner ist nicht beschreibbar: '+str(parent))
            if parent.stat().st_dev!=self.app.stat().st_dev:
                raise Refused('Spiel und Statusordner müssen auf demselben APFS-Volume liegen')
            if filesystem_name(self.app)!='apfs':raise Refused('Der atomare Moduswechsel benötigt ein APFS-Volume')
            if self.directory.exists() and self.directory.stat().st_uid!=os.getuid():
                raise Refused('Statusordner gehört einem anderen Benutzer')
            no_link_parents(self.installation_lock)
            if self.installation_lock.exists() and self.installation_lock.stat().st_uid!=os.getuid():
                raise Refused('Installationssperre gehört einem anderen Benutzer')
            self.check_installation_registry()
        except Exception as error:errors.append(str(error))
        if local:
            try:
                no_link_parents(self.packs)
                if self.packs.exists() and (not self.packs.is_dir() or not os.access(self.packs,os.R_OK|os.X_OK)):
                    raise Refused('Pack-Ordner ist kein lesbarer Ordner: '+str(self.packs))
                if self.packs!=self.app.parent/'The Sims 4 Packs':
                    raise Refused('Dieser Spielbuild lädt lokale Packs nur aus „The Sims 4 Packs“ neben der App; ein anderer Pack-Pfad ist noch nicht unterstützt')
            except Exception as error:errors.append(str(error))
        return {'ok':not errors,'errors':errors}

    def require_preflight(self,local=True):
        result=self.preflight(local)
        if not result['ok']:raise Refused('; '.join(result['errors']))

    def check_installation_registry(self):
        registration=read_json(self.installation_registry,{})
        if not registration:return
        if registration.get('app_path')!=str(self.app):raise Refused('Installationssperre gehört zu einer anderen App')
        registered=registration.get('state_path')
        if not isinstance(registered,str) or not Path(registered).is_absolute():raise Refused('Ungültige Installationsregistrierung')
        if registered==str(self.directory):return
        previous=Path(registered);no_link_parents(previous)
        state=read_json(previous/'state.json',{})
        pending=read_json(previous/'pending.json')
        if state and state.get('app_path')!=str(self.app):raise Refused('Registrierter Statusordner gehört zu einer anderen App')
        if pending or (state and (state.get('current_mode')!='online-original' or state.get('original_path')!=str(self.app))):
            raise Refused('Diese Installation hat einen aktiven Zustand in einem anderen Statusordner: '+registered)

    def state(self):
        value=read_json(self.state_path,{})
        if value and value.get('app_path')!=str(self.app):
            raise Refused('Statusordner gehört zu einer anderen Spielinstallation')
        return value

    def initialize(self):
        self.directory.mkdir(parents=True,exist_ok=True,mode=0o700)
        if self.directory.stat().st_uid!=os.getuid():raise Refused('Statusordner gehört einem anderen Benutzer')
        os.chmod(self.directory,0o700)
        (self.directory/'manifests').mkdir(exist_ok=True,mode=0o700)
        (self.directory/'candidates').mkdir(exist_ok=True,mode=0o700)

    @contextlib.contextmanager
    def state_locked(self):
        self.initialize()
        path=self.directory/'operation.lock'
        fd=os.open(path,os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW,0o600)
        try:
            try:fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
            except BlockingIOError:raise Refused('Ein anderer Moduswechsel läuft bereits')
            yield
        finally:os.close(fd)

    @contextlib.contextmanager
    def read_locked(self):
        # A verification query never creates locks or a registry. Share existing
        # locks and reject a newly created/replaced lock during the query.
        descriptors=[];missing=[]
        try:
            for path in (self.installation_lock,self.directory/'operation.lock'):
                no_link_parents(path)
                try:fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
                except FileNotFoundError:missing.append(path);continue
                descriptors.append((path,fd))
                if not stat.S_ISREG(os.fstat(fd).st_mode):raise Refused('Ungültige Sperrdatei: '+str(path))
                try:fcntl.flock(fd,fcntl.LOCK_SH|fcntl.LOCK_NB)
                except BlockingIOError:raise Refused('Ein anderer Moduswechsel läuft bereits')
            yield
            for path,fd in descriptors:
                if not path.exists() or inode(path)!=[os.fstat(fd).st_dev,os.fstat(fd).st_ino]:
                    raise Refused('Installationssperre wurde während der Prüfung geändert; erneut prüfen')
            if any(path.exists() for path in missing):
                raise Refused('Während der Prüfung wurde ein Wechsel gestartet; erneut prüfen')
        finally:
            for _,fd in descriptors:os.close(fd)

    @contextlib.contextmanager
    def locked(self):
        no_link_parents(self.installation_lock)
        fd=os.open(self.installation_lock,os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW,0o600)
        try:
            try:fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
            except BlockingIOError:raise Refused('Ein anderer Moduswechsel läuft bereits')
            if os.fstat(fd).st_uid!=os.getuid():raise Refused('Installationssperre gehört einem anderen Benutzer')
            self.check_installation_registry()
            with self.state_locked():
                # Keep the lock inode stable; replace only its separate registry
                # so a power loss cannot leave a truncated recovery record.
                atomic_json(self.installation_registry,{'schema':1,'app_path':str(self.app),'state_path':str(self.directory)})
                yield
        finally:
            os.close(fd)

    def require_platform(self):
        if sys.platform!='darwin' or platform.machine()!='arm64':
            raise Refused('Lokale Modi benötigen einen Mac mit Apple Silicon (nativ, ohne Rosetta)')

    def assets(self):
        for name,wanted in self.profile['assets'].items():
            if file_digest(ROOT/name)!=wanted:raise Refused('Werkzeugdatei fehlt oder wurde verändert: '+name)

    def original_identity(self,root,signature=False):
        checks={self.profile['main_rel']:self.profile['main_sha256'],**self.profile['critical']}
        for relative,wanted in checks.items():
            if file_digest(root/relative)!=wanted:
                raise Refused('Unbekannte Spielversion oder geänderte Originaldatei: '+relative)
        if signature:
            progress('signature','Originalsignatur prüfen')
            run(['/usr/bin/codesign','--verify','--deep','--strict',root])

    def original_path(self,state):
        return Path(state.get('original_path',str(self.app)))

    def known_local_identity(self):
        """Recognize a recorded local build without ever qualifying it as original."""
        marker_path=self.app/'Contents/Resources/SimsMacMode.json'
        no_link_parents(marker_path)
        marker=read_json(marker_path)
        if not isinstance(marker,dict):raise Refused('Kein bekannter lokaler Modus erkannt')
        known_states=self.profile.get('known_local_states',[])
        if not isinstance(known_states,list):raise Refused('Ungültiges Profil für bekannte lokale Modi')
        for known in known_states:
            if (not isinstance(known,dict) or set(known)!={'mode','main_sha256','code_resources_sha256'}
                    or known.get('mode')not in ('offline-local','online-local')
                    or any(not isinstance(known.get(k),str) or not re.fullmatch(r'[0-9a-f]{64}',known[k])
                           for k in ('main_sha256','code_resources_sha256'))):
                raise Refused('Ungültiges Profil für bekannte lokale Modi')
        mismatch=None
        for known in known_states:
            mode=known.get('mode')
            expected=local_mode_marker(mode,self.profile,self.packs)
            if marker!=expected or any(type(marker.get(k))is not type(v)for k,v in expected.items()):continue
            checks={self.profile['main_rel']:known['main_sha256'],**self.profile['critical'],
                    'Contents/_CodeSignature/CodeResources':known['code_resources_sha256'],
                    'Contents/Frameworks/SimsMacLocal.dylib':self.profile['assets']['native/build/SimsMacLocal.dylib'],
                    'Contents/Resources/SimsPackManifest.json':self.profile['assets']['catalog/SimsPackManifest.json']}
            for name,wanted in checks.items():
                no_link_parents(self.app/name)
                if file_digest(self.app/name)!=wanted:
                    mismatch='Lokaler Modus stimmt nicht mit dem geprüften Profil überein: '+name
                    break
            else:
                checks['Contents/Resources/SimsMacMode.json']=file_digest(marker_path)
                return mode,checks
        raise Refused(mismatch or 'Kein bekannter lokaler Modus erkannt')

    def require_original_backup(self,state):
        source=self.original_path(state)
        if state.get('current_mode','online-original')!='online-original':
            if source==self.app or not source.is_dir() or not state.get('original_manifest'):
                raise Refused(MISSING_ORIGINAL_MESSAGE)
            self.manifest(state['original_manifest'])
        return source

    def adoption_source(self,original_app):
        """Read-only qualification; both source and installed app stay untouched."""
        self.require_platform();self.assets();self.guard_journal();require_idle();self.require_preflight()
        if self.state_path.exists():raise Refused('Ein Verwaltungszustand existiert bereits; Original-Import ist nicht verfügbar')
        mode,critical=self.known_local_identity()
        source=Path(os.path.abspath(original_app));no_link_parents(source)
        if not source.is_dir():raise Refused('Ausgewählte Original-App fehlt: '+str(source))
        for other in (self.app,self.directory,self.packs):
            a=Path(unicodedata.normalize('NFC',str(source)).casefold())
            b=Path(unicodedata.normalize('NFC',str(other)).casefold())
            if a==b or a.is_relative_to(b) or b.is_relative_to(a):
                raise Refused('Original-App muss getrennt von Spiel, Packs und Statusordner liegen')
            if any(p.exists() and p.samefile(source)for p in (other,*other.parents)) or (
                    other.exists() and any(p.samefile(other)for p in (source,*source.parents))):
                raise Refused('Original-App muss getrennt von Spiel, Packs und Statusordner liegen')
        if source.stat().st_dev!=self.app.stat().st_dev:
            raise Refused('Original-App muss für die sichere APFS-Kopie auf demselben Volume liegen')
        for name in (self.profile['main_rel'],*self.profile['critical']):no_link_parents(source/name)
        self.original_identity(source,signature=True)
        run(['/usr/bin/codesign','--verify','--deep','--strict',self.app])
        return source,mode,critical

    def adopt_original(self,original_app):
        source,mode,critical=self.adoption_source(original_app)
        original=tree_manifest(source,'original-import');current=tree_manifest(self.app,'current-import')
        folder=self.directory/'candidates'/uuid.uuid4().hex;folder.mkdir(mode=0o700)
        candidate=folder/'The Sims 4.app'
        try:
            clone_bundle(source,candidate)
            self.original_identity(candidate,signature=True)
            backup=tree_manifest(candidate,'import-copy-check')
            if content_rows(backup)!=content_rows(original):raise Refused('Importierte Kopie entspricht nicht der Original-App')
            durable_tree(candidate)
            require_idle();self.guard_journal()
            if self.state_path.exists():raise Refused('Verwaltungszustand wurde während des Imports angelegt; Import gestoppt')
            self.original_identity(source,signature=True)
            if not same_manifest(original,tree_manifest(source,'import-source-recheck')):
                raise Refused('Original-App wurde während des Imports geändert')
            if self.known_local_identity()!=(mode,critical) or not same_manifest(current,tree_manifest(self.app,'import-current-recheck')):
                raise Refused('Installierte App wurde während des Imports geändert')
            run(['/usr/bin/codesign','--verify','--deep','--strict',self.app])
            if not same_manifest(backup,tree_manifest(candidate,'import-backup-recheck')):
                raise Refused('Importierte Originalsicherung wurde während der Prüfung geändert')
            require_idle()
            state={'schema':1,'app_path':str(self.app),'original_path':str(candidate),
                   'original_manifest':self.store_manifest(backup),'current_manifest':self.store_manifest(current),
                   'current_mode':mode,'current_critical':critical,'prepared':{},
                   'history':[{'at':stamp(),'action':'adopt-original','mode':mode,'installed_app_unchanged':True}]}
            atomic_json(self.state_path,state)
        except BaseException:
            # A failed import never registers a partial backup or changes either input.
            atomic_json(folder/'failed.json',{'at':stamp(),'action':'adopt-original','app_unchanged':True})
            raise
        return dict(self.status(),message='Original-App geprüft und als Sicherung importiert; installierte App unverändert')

    def guard_journal(self):
        if self.journal_path.exists():raise Refused('Unterbrochener Wechsel: zuerst „Wechsel Wiederherstellen“ ausführen')

    def store_manifest(self,value):
        name=value['digest']+'.json';atomic_json(self.directory/'manifests'/name,value);return name

    def manifest(self,name):
        if not isinstance(name,str) or not re.fullmatch(r'[0-9a-f]{64}\.json',name):raise Refused('Ungültiger Manifestname')
        m=read_json(self.directory/'manifests'/name)
        if (not isinstance(m,dict) or not isinstance(m.get('digest'),str) or m['digest']+'.json'!=name
                or not isinstance(m.get('entries'),list)):raise Refused('Sicherungsmanifest fehlt oder ist ungültig')
        if digest_bytes(json.dumps(m['entries'],sort_keys=True,separators=(',',':')).encode())!=m['digest']:
            raise Refused('Sicherungsmanifest wurde verändert')
        return m

    def verify_current(self,state):
        if state.get('current_manifest'):
            current=tree_manifest(self.app)
            if not same_manifest(current,self.manifest(state['current_manifest'])):
                raise Refused('Die installierte App wurde seit dem letzten Wechsel geändert. Kein Überschreiben; Sicherung bleibt erhalten.')
            return current
        self.original_identity(self.app,signature=True)
        return tree_manifest(self.app)

    def status(self):
        state=self.state();blockers=[];supported=True;current=state.get('current_mode','online-original')
        state_health='managed'if state else 'original';known_local=False;platform_ok=True;assets_ok=True
        local_preflight=self.preflight();restore_preflight=self.preflight(local=False)
        try:self.require_platform()
        except Exception as e:blockers.append(str(e));supported=False;platform_ok=False
        try:
            if not state or current=='online-original':self.original_identity(self.app)
            else:
                critical=state.get('current_critical',{})
                if not critical:raise Refused('Aktiver Zustand ist nicht vollständig dokumentiert')
                for name,wanted in critical.items():
                    if file_digest(self.app/name)!=wanted:raise Refused('Installierte App wurde außerhalb des Werkzeugs geändert')
        except Exception as e:
            supported=False;current='unknown';state_health='unknown'
            if not self.state_path.exists():
                try:
                    current,_=self.known_local_identity();known_local=True;state_health='unmanaged-local'
                except Exception:pass
            blockers.append(UNMANAGED_LOCAL_MESSAGE if known_local else str(e))
        try:self.assets()
        except Exception as e:blockers.append(str(e));supported=False;assets_ok=False
        backup_ok=True
        if state and state.get('current_mode','online-original')!='online-original':
            try:self.require_original_backup(state)
            except Exception as e:
                blockers.append(str(e));supported=False;backup_ok=False
                if state_health=='managed':state_health='missing-original'
        busy=processes()
        if busy:blockers.append('Spiel/EA-Prozesse laufen: '+', '.join(x['name'] for x in busy))
        pending=read_json(self.journal_path)
        if self.journal_path.exists():blockers.append('Unterbrochener Wechsel wartet auf Wiederherstellung')
        prepared={k:v for k,v in state.get('prepared',{}).items() if Path(v['path']).is_dir()
                  and v.get('packs_root')==str(self.packs)
                  and v.get('native_patch_revision')==NATIVE_PATCH_REVISION
                  and v.get('critical',{}).get('Contents/Frameworks/SimsMacLocal.dylib')==
                      self.profile['assets']['native/build/SimsMacLocal.dylib']}
        original=self.original_path(state)
        can_restore=bool(backup_ok and state.get('original_manifest') and original!=self.app and original.is_dir())
        can_adopt=bool(known_local and platform_ok and assets_ok and local_preflight['ok'] and not busy
                       and not self.state_path.exists() and not self.journal_path.exists())
        if current=='online-original' or can_restore:prepared['online-original']={'path':str(original)}
        return {'ok':True,'current_mode':current,'supported':supported,'state_health':state_health,
                'can_adopt_original':can_adopt,'version':self.profile['game_version'],
                'code_version':self.profile['code_version'],'app_path':str(self.app),'backup_path':str(original)if can_restore else '',
                'state_path':str(self.directory),'packs_path':str(self.packs),'blockers':blockers,'processes':busy,'can_restore':can_restore,
                'platform':{'system':sys.platform,'machine':platform.machine(),'macos_version':platform.mac_ver()[0],
                            'python_version':platform.python_version(),'frozen':bool(getattr(sys,'frozen',False))},
                'preflight':{'prepare':local_preflight,'apply':local_preflight,'restore':restore_preflight,'adopt-original':local_preflight},
                'preflight_errors':local_preflight['errors'],
                'can_recover':bool(pending),'prepared_modes':list(prepared),
                'original_identity_verified':current=='online-original' and supported,
                'modes':{m:{'available':supported and (restore_preflight if m=='online-original' else local_preflight)['ok'],
                            'prepared':m in prepared,'runtime_verified':False,
                            'reason':'; '.join((restore_preflight if m=='online-original' else local_preflight)['errors'])
                                     if supported else 'Installation oder Werkzeug zuerst prüfen'}for m in MODES},
                'message':UNMANAGED_LOCAL_MESSAGE if known_local else 'Originalzustand erkannt'if current=='online-original'else 'Manueller Spieltest steht aus',
                'timings':self.timings()}

    def prepare(self,mode):
        self.require_platform();self.assets();self.guard_journal();require_idle()
        self.require_preflight(local=mode!='online-original')
        state=self.state();source=self.require_original_backup(state)
        self.original_identity(source,signature=True)
        original=tree_manifest(source,'original')
        if state.get('original_manifest') and not same_manifest(original,self.manifest(state['original_manifest'])):
            raise Refused('Originalsicherung ist verändert; Vorbereitung gestoppt')
        current=self.verify_current(state)if source!=self.app else original
        state.update(schema=1,app_path=str(self.app),original_path=str(source),
                     original_manifest=self.store_manifest(original),current_manifest=self.store_manifest(current),
                     current_mode=state.get('current_mode','online-original'))
        state.setdefault('prepared',{});state.setdefault('history',[])
        if mode=='online-original':
            atomic_json(self.state_path,state);return {'message':'Original ist zur Wiederherstellung geprüft',**self.status()}
        identifier=uuid.uuid4().hex;folder=self.directory/'candidates'/identifier
        folder.mkdir(mode=0o700);candidate=folder/'The Sims 4.app'
        try:
            clone_bundle(source,candidate)
            clone=tree_manifest(candidate,'clone-check')
            if content_rows(clone)!=content_rows(original):raise Refused('Kopie entspricht nicht dem Original')
            main=candidate/self.profile['main_rel'];output=main.with_name('The Sims 4.local-candidate')
            report=patch(source/self.profile['main_rel'],output,mode,self.profile)
            os.replace(output,main)
            # Modify this copy only. Original Activation remains inside the bundle,
            # but the main dependency now explicitly names the local adapter.
            shutil.copy2(ROOT/'native/build/SimsMacLocal.dylib',candidate/'Contents/Frameworks/SimsMacLocal.dylib')
            shutil.copy2(ROOT/'catalog/SimsPackManifest.json',candidate/'Contents/Resources/SimsPackManifest.json')
            marker=local_mode_marker(mode,self.profile,self.packs)
            atomic_json(candidate/'Contents/Resources/SimsMacMode.json',marker)
            entitlements=folder/'local-entitlements.plist'
            entitlements.write_bytes(plistlib.dumps({'com.apple.security.cs.disable-executable-page-protection':True,
                                                    'com.apple.security.cs.disable-library-validation':True}))
            progress('sign','Nur die vorbereitete Mac-Kopie signieren')
            run(['/usr/bin/codesign','--force','--sign','-','--timestamp=none','--options','runtime',
                 '--entitlements',entitlements,candidate])
            run(['/usr/bin/codesign','--verify','--deep','--strict',candidate])
            durable_tree(candidate)
            prepared_manifest=tree_manifest(candidate,'prepared')
            # Detect updates during preparation before saving any applicable plan.
            require_idle();self.original_identity(source)
            if not same_manifest(original,tree_manifest(source,'source-recheck')):
                raise Refused('Original wurde während der Vorbereitung geändert')
            report.update(path=str(candidate),packs_root=str(self.packs),created_at=stamp(),manifest=self.store_manifest(prepared_manifest),
                          critical={name:file_digest(candidate/name) for name in [self.profile['main_rel'],*self.profile['critical'],
                                     'Contents/Frameworks/SimsMacLocal.dylib','Contents/Resources/SimsPackManifest.json','Contents/Resources/SimsMacMode.json']})
            atomic_json(folder/'preparation.json',report)
            state['prepared'][mode]=report;atomic_json(self.state_path,state)
            return dict(self.status(),message='Mac-Kopie vorbereitet; installierte App unverändert',preparation=report)
        except BaseException:
            # Failed artifacts are kept for inspection; they are never registered as applicable.
            atomic_json(folder/'failed.json',{'at':stamp(),'mode':mode,'app_unchanged':True})
            raise

    def transact(self,state,candidate,to_mode,candidate_manifest,critical):
        require_idle();self.guard_journal()
        self.require_preflight(local=to_mode!='online-original')
        before=self.verify_current(state);incoming=tree_manifest(candidate,'incoming')
        if not same_manifest(incoming,candidate_manifest):raise Refused('Vorbereitete Kopie/Sicherung wurde verändert')
        if self.app.stat().st_dev!=candidate.stat().st_dev:raise Refused('Sicherung liegt auf anderem Volume')
        next_state=json.loads(json.dumps(state));original=self.original_path(state)
        if original==self.app and to_mode!='online-original':next_state['original_path']=str(candidate)
        elif to_mode=='online-original':next_state['original_path']=str(self.app)
        next_state.update(current_mode=to_mode,current_manifest=self.store_manifest(incoming),current_critical=critical)
        next_state.setdefault('prepared',{}).pop(to_mode,None)
        next_state.setdefault('history',[]).append({'at':stamp(),'from':state.get('current_mode','online-original'),
            'to':to_mode,'retained_outgoing_path':str(candidate),'outgoing_manifest':self.store_manifest(before)})
        journal={'schema':1,'app_path':str(self.app),'candidate':str(candidate),'before_inode':inode(self.app),
                 'candidate_inode':inode(candidate),'before_manifest':self.store_manifest(before),
                 'candidate_manifest':self.store_manifest(incoming),'before_state':state,'after_state':next_state,'at':stamp()}
        durable_tree(candidate)
        atomic_json(self.journal_path,journal)
        swapped=False;committed=False
        try:
            # Recheck immediately before the single atomic namespace operation.
            require_idle();progress('swap','Geprüfte App atomar wechseln',0,1)
            atomic_swap(self.app,candidate);swapped=True
            if inode(self.app)!=journal['candidate_inode'] or inode(candidate)!=journal['before_inode']:
                raise Refused('Unerwartete Verzeichnisidentität nach Wechsel')
            # The source directory itself is retained: signature, ACLs and xattrs
            # are not reconstructed from a partial list of modified files.
            atomic_json(self.state_path,next_state)
            committed=True  # Durable new state is the commit point.
            self.journal_path.unlink();sync_dir(self.directory)
            progress('complete','Modus gewechselt; Spiel wird nicht gestartet',1,1)
        except BaseException:
            # Once new state is durable, cleanup failure must never roll the
            # namespace back without a journal. A surviving journal can still
            # explicitly restore the previous state; otherwise the commit stands.
            if committed:raise
            if swapped:
                try:
                    if inode(self.app)==journal['candidate_inode'] and inode(candidate)==journal['before_inode']:
                        require_idle()
                        atomic_swap(self.app,candidate);atomic_json(self.state_path,state)
                        self.journal_path.unlink();sync_dir(self.directory)
                except BaseException:
                    pass  # Persistent journal is the mandatory next recovery path.
            elif inode(self.app)==journal['before_inode']:
                self.journal_path.unlink();sync_dir(self.directory)
            raise
        return self.status()

    def apply(self,mode):
        self.require_platform();self.assets();self.guard_journal();state=self.state()
        if mode=='online-original':return self.restore()
        self.require_preflight()
        if not state:raise Refused('Zuerst den gewünschten Modus vorbereiten')
        prepared=state.get('prepared',{}).get(mode)
        if not prepared:raise Refused('Gewünschter Modus ist nicht vorbereitet')
        if prepared.get('packs_root')!=str(self.packs):raise Refused('Vorbereiteter Modus gehört zu einem anderen Pack-Pfad; erneut vorbereiten')
        if prepared.get('critical',{}).get('Contents/Frameworks/SimsMacLocal.dylib')!=self.profile['assets']['native/build/SimsMacLocal.dylib']:
            raise Refused('Vorbereiteter Modus stammt von einer älteren Werkzeugversion; erneut vorbereiten')
        if prepared.get('native_patch_revision')!=NATIVE_PATCH_REVISION:
            raise Refused('Vorbereiteter Modus enthält einen älteren Programmfix; erneut vorbereiten')
        source=self.require_original_backup(state)
        self.original_identity(source)
        if not same_manifest(tree_manifest(source,'original-backup'),self.manifest(state['original_manifest'])):
            raise Refused('Originalsicherung verändert; Wechsel gestoppt')
        return self.transact(state,Path(prepared['path']),mode,self.manifest(prepared['manifest']),prepared['critical'])

    def restore(self):
        self.require_platform();self.guard_journal();state=self.state();source=self.original_path(state)
        self.require_preflight(local=False)
        if source==self.app:
            self.original_identity(self.app,signature=True)
            return dict(self.status(),message='Originalzustand ist bereits aktiv')
        self.original_identity(source,signature=True)
        return self.transact(state,source,'online-original',self.manifest(state['original_manifest']),
                             {self.profile['main_rel']:self.profile['main_sha256'],**self.profile['critical']})

    def recover(self):
        require_idle();j=read_json(self.journal_path)
        if not j:return dict(self.status(),message='Keine unterbrochene Transaktion')
        self.require_preflight(local=False)
        if j.get('app_path')!=str(self.app):raise Refused('Transaktion gehört zu anderer App')
        candidate=Path(j['candidate'])
        if not candidate.is_relative_to(self.directory/'candidates'):raise Refused('Transaktionsziel liegt außerhalb des Statusordners')
        pair=(inode(self.app),inode(candidate));expected=(j['before_inode'],j['candidate_inode'])
        reversed_pair=pair==(expected[1],expected[0])
        if pair!=expected and not reversed_pair:raise Refused('Transaktionsdateien wurden extern ersetzt; keine automatische Wiederherstellung')
        a=tree_manifest(self.app,'recover');b=tree_manifest(candidate,'recover')
        previous=b if reversed_pair else a;incoming=a if reversed_pair else b
        if not same_manifest(previous,self.manifest(j['before_manifest'])):
            raise Refused('Vorheriger Zustand wurde verändert; Sicherungen bleiben erhalten')
        damaged=not same_manifest(incoming,self.manifest(j['candidate_manifest']))
        # A known incoming inode can be incomplete after sudden power loss. The
        # independently verified preceding tree can still be exchanged back; the
        # changed incoming tree is retained in full, never overwritten/deleted.
        require_idle()
        if reversed_pair:atomic_swap(self.app,candidate)
        restored=j['before_state']
        if damaged:
            restored['prepared']={k:v for k,v in restored.get('prepared',{}).items()if v.get('path')!=str(candidate)}
            restored.setdefault('recovery_history',[]).append({'at':stamp(),'retained_changed_path':str(candidate)})
        atomic_json(self.state_path,restored);self.journal_path.unlink();sync_dir(self.directory)
        return dict(self.status(),message='Zustand vor dem unterbrochenen Wechsel wiederhergestellt',retained_changed_path=str(candidate)if damaged else None)

    def validate(self):
        state=self.state();self.assets()
        if not self.state_path.exists():
            try:known=self.known_local_identity()
            except Refused:known=None
            if known:
                run(['/usr/bin/codesign','--verify','--deep','--strict',self.app])
                current=tree_manifest(self.app)
                if self.known_local_identity()!=known:raise Refused('Installierte App wurde während der Prüfung geändert')
                return dict(self.status(),
                            message='Bekannter lokaler Modus und installierte App geprüft; Verwaltungszustand und vollständige Originalsicherung fehlen',
                            validated_digest=current['digest'],original_backup_verified=False)
        current=self.verify_current(state)
        run(['/usr/bin/codesign','--verify','--deep','--strict',self.app])
        if state.get('original_manifest'):
            original=self.original_path(state);self.original_identity(original,signature=True)
            if not same_manifest(tree_manifest(original,'original-backup'),self.manifest(state['original_manifest'])):
                raise Refused('Originalsicherung verändert')
        return dict(self.status(),message='Alle App-Bytes, Signaturen und gesicherten Metadaten geprüft',validated_digest=current['digest'])

    def timings(self):
        data=read_json(self.directory/'timings.json',{'schema':1,'records':[]})
        return data['records']

    @staticmethod
    def validate_timing(mode,stage,seconds,notes):
        if mode not in MODES or stage not in ('menu','save'):raise Refused('Ungültiger Messmodus oder Messabschnitt')
        if not math.isfinite(seconds) or not 0<seconds<=86400:raise Refused('Ladezeit muss zwischen 0 und 86400 Sekunden liegen')
        if len(notes)>1000:raise Refused('Notiz ist zu lang')

    def timing_add(self,mode,stage,seconds,notes):
        self.validate_timing(mode,stage,seconds,notes)
        values=self.timings();values.append({'at':stamp(),'mode':mode,'stage':stage,'seconds':seconds,
            'notes':notes,'version':self.profile['game_version'],'manual':True})
        atomic_json(self.directory/'timings.json',{'schema':1,'records':values})
        return {'ok':True,'timings':values,'message':'Manuelle Messung gespeichert'}

def main():
    global JSON_OUTPUT
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app',type=Path,default=DEFAULT_APP)
    parser.add_argument('--state-dir',type=Path,default=DEFAULT_STATE)
    parser.add_argument('--packs-dir',type=Path,default=None)
    # Accept --json before or after the command; the GUI uses the latter form.
    parser.add_argument('--json',action='store_true')
    subs=parser.add_subparsers(dest='command',required=True)
    for command in ('status','prepare','apply','restore','recover','validate','adopt-original','timing-add','timing-list'):
        p=subs.add_parser(command);p.add_argument('--json',action='store_true',default=argparse.SUPPRESS)
        if command in ('prepare','apply','timing-add'):p.add_argument('--mode',choices=MODES,required=True)
        if command in ('prepare','apply'):p.add_argument('--display-name')
        if command=='adopt-original':p.add_argument('--original-app',type=Path,required=True)
        if command=='timing-add':
            p.add_argument('--stage',choices=('menu','save'),required=True);p.add_argument('--seconds',type=float,required=True);p.add_argument('--notes',default='')
    args=parser.parse_args();JSON_OUTPUT=args.json
    try:
        version130=read_json(ROOT/'profiles/1.130.60.1230-arm64.json')
        selected130=(Path(args.state_dir)/VERSION130_STATE).exists()
        if not selected130 and version130:
            app=Path(args.app)
            for relative,wanted in ((version130['main_rel'],version130['main_sha256']),
                                    ('Contents/Resources/Default.ini',version130['critical']['Contents/Resources/Default.ini'])):
                try:
                    if file_digest(app/relative)==wanted:
                        selected130=True;break
                except (FileNotFoundError,OSError):
                    pass
        manager=Manager130(args.app,args.state_dir,args.packs_dir,sys.modules[__name__]) if selected130 else Manager(args.app,args.state_dir,args.packs_dir)
        if args.command=='status':result=manager.status()
        elif args.command=='timing-list':result={'ok':True,'timings':manager.timings()}
        elif args.command=='validate':
            if selected130:result=manager.validate()
            else:
                with manager.read_locked():result=manager.validate()
        elif args.command=='timing-add':
            if selected130:
                with manager.locked(False):result=manager.timing_add(args.mode,args.stage,args.seconds,args.notes)
            else:
                manager.validate_timing(args.mode,args.stage,args.seconds,args.notes)
                with manager.state_locked():result=manager.timing_add(args.mode,args.stage,args.seconds,args.notes)
        else:
            if args.command=='adopt-original':
                if selected130:raise Refused('1.130 unterstützt keinen Import einer fremden Originalsicherung')
                # Reject an unsuitable source before creating any manager files.
                manager.adoption_source(args.original_app)
            if args.command in ('prepare','apply','restore','recover'):
                manager.require_preflight(local=args.command in ('prepare','apply') and args.mode!='online-original')
            with manager.locked(local=args.command in ('prepare','apply') and args.mode!='online-original') if selected130 else manager.locked():
                if args.command in ('prepare','apply'):
                    if selected130:result=getattr(manager,args.command)(args.mode,args.display_name if args.display_name is not None else 'Spieler')
                    else:
                        if args.display_name is not None:raise Refused('1.129 unterstützt keinen benutzerdefinierten lokalen Spielnamen')
                        result=getattr(manager,args.command)(args.mode)
                elif args.command=='adopt-original':result=manager.adopt_original(args.original_app)
                else:result=getattr(manager,args.command)()
        emit('result',**result)
    except KeyboardInterrupt:
        emit('result',ok=False,error='Vorgang unterbrochen. Status zeigt eine gegebenenfalls nötige Wiederherstellung.');return 130
    except Exception as exc:
        emit('result',ok=False,error=str(exc));return 1
    return 0

if __name__=='__main__':
    raise SystemExit(main())
