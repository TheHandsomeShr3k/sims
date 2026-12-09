"""Exact native Mac ARM64 reconstruction. Never patches the installed source."""
import hashlib
import struct
import sys
from pathlib import Path
from macho import MachO
from binds import bindings

ROOT = Path(sys.executable).resolve().parents[1] if getattr(sys, 'frozen', False) else Path(__file__).resolve().parents[1]
SYMBOL = '___cxa_guard_release'
TEXT_OFFSET, TEXT_SIZE = 0x502c, 40814644
UUID = '2cb677591219375cad6872ee88261c7a'
NATIVE_PATCH_REVISION = 'local-collection-20261102-v3'

def sha(data):
    return hashlib.sha256(data).hexdigest()

def arm64_slice(data):
    if data[:4] != b'\xca\xfe\xba\xbe':
        raise ValueError('Original universal Mac executable required')
    count = struct.unpack_from('>I', data, 4)[0]
    if count != 2 or len(data) < 8 + count * 20:
        raise ValueError('Unexpected universal executable header')
    found = []
    for i in range(count):
        cpu, sub, offset, length, align = struct.unpack_from('>5I', data, 8 + 20 * i)
        if offset < 8 + count * 20 or offset + length > len(data):
            raise ValueError('Universal slice outside source')
        if cpu == 0x100000c:
            if sub != 0:
                raise ValueError('Unexpected ARM64 subtype')
            found.append(data[offset:offset+length])
    if len(found) != 1:
        raise ValueError('Exactly one ARM64 slice required')
    return found[0]

def patch(source, output, mode, profile):
    if mode not in ('offline-local', 'online-local'):
        raise ValueError('A local mode is required')
    if source.resolve() == output.resolve() or output.exists():
        raise ValueError('New isolated executable output required')
    original = source.read_bytes()
    if sha(original) != profile['main_sha256']:
        raise ValueError('Unknown Mac executable/update; no patch applied')
    thin = arm64_slice(original)
    if sha(thin) != profile['arm64_sha256']:
        raise ValueError('Native ARM64 slice mismatch')
    clear = (ROOT/'native/mac-original-text.bin').read_bytes()
    if len(clear) != TEXT_SIZE or sha(clear) != profile['text_sha256']:
        raise ValueError('Original decoded Mac code is missing or changed')
    output.write_bytes(thin)
    output.chmod(0o755)
    m = MachO(output)
    uuids = [m.data[c['offset']+8:c['offset']+24].hex() for c in m.commands if c['cmd']=='0x1b']
    text = [s for s in m.sections if s['section']=='__text' and s['segment']=='__TEXT']
    if uuids != [UUID] or len(text)!=1 or (text[0]['offset'],text[0]['size'])!=(TEXT_OFFSET,TEXT_SIZE):
        raise ValueError('Native UUID or text layout mismatch')
    if m.chained or not m.dyld:
        raise ValueError('Unexpected native fixup format')
    before_bind = {kind:bindings(m,kind) for kind in ('bind','weak_bind','lazy_bind')}
    if any(b['ordinal']==1 for kind in ('bind','lazy_bind') for b in before_bind[kind]):
        raise ValueError('Activation import ordinal is used')
    symbols = m.symbols()
    if any(s['ordinal']==1 for s in symbols if s['type']&0xe==0 and s['type']&1):
        raise ValueError('Activation symbol import exists')
    symbol = [s for s in symbols if s['name']==SYMBOL]
    bound = [b for k in before_bind for b in before_bind[k] if b['name']==SYMBOL]
    if len(symbol)!=1 or symbol[0]['index']!=327 or symbol[0]['ordinal']!=14 or len(bound)!=1:
        raise ValueError('Guard import is ambiguous')
    if bound[0]['kind']!='lazy_bind' or bound[0]['address']!='0x102ddc688':
        raise ValueError('Guard import slot changed')
    act = m.dylibs[0]
    old_name = '@executable_path/../Frameworks/libActivation.dylib'
    if act['name']!=old_name or act['size']!=80:
        raise ValueError('Native Activation load command changed')
    out = bytearray(thin)
    out[TEXT_OFFSET:TEXT_OFFSET+TEXT_SIZE] = clear
    # Keep native macOS build version and every native framework dependency.
    name = b'@executable_path/../Frameworks/SimsMacLocal.dylib\0'
    command = struct.pack('<6I',0xc,80,24,0,0x10000,0x10000)+name
    if len(command)>80:
        raise ValueError('Helper dependency does not fit original command')
    out[act['offset']:act['offset']+80]=command.ljust(80,b'\0')
    lazy_start=m.dyld['lazy_bind_off'];lazy_end=lazy_start+m.dyld['lazy_bind_size']
    needle=SYMBOL.encode()+b'\0'
    if out[lazy_start:lazy_end].count(needle)!=1:
        raise ValueError('Unique lazy guard record required')
    position=out.index(needle,lazy_start,lazy_end)
    if out[position-2:position]!=b'\x1e\x40':
        raise ValueError('Unexpected guard ordinal encoding')
    out[position-2]=0x11  # ordinal one now loads the explicit local adapter
    desc=m.symtab['symoff']+16*327+6
    if struct.unpack_from('<H',out,desc)[0]!=14<<8:
        raise ValueError('Guard nlist descriptor changed')
    struct.pack_into('<H',out,desc,1<<8)
    # Original UI queries retain their arguments, results and native lifecycle.
    # The third alias suppresses only the separate downloader notification during
    # our synchronous local import; all original external calls are forwarded.
    patches=[(0x1680a04,'b9513594','0ac64194'),
             (0x16041cc,'ac160094','18b84394'),
             (0x16045a8,'391c0094','21b74394'),
             (0x191a148,'26a0f797','39603794'),
             # Synchronous Collection type2 request: refresh validated local
             # products before the original dispatcher reads its database.
             # The caller already validated type2 and ignores the return value.
             # Online keeps the original AMP selector and metadata callbacks.
             (0x261ecec,'3a180094','504d0394')]
    if mode=='offline-local':
        patches += [(0x154b968,'ff8303d1f85f0aa9f6570ba9','1fa800b920008052c0035fd6'),
                    (0x14d7a1c,'80000037','1f2003d5'),
                    # RequestDataForEngagementLayout(type=2) has an original
                    # local-MTX collection serializer at 2627218. Select that
                    # existing path in offline mode, after the original DB
                    # enumeration, instead of resolving each local product
                    # through an unavailable AMP bundle. The original filters,
                    # localized names, response channel and cleanup remain.
                    # This does not change AMP/account flags or online modes.
                    # Mac test: 113 native rows and visible named tiles verified;
                    # offline artwork and detail pages are separate limitations.
                    (0x2626eac,'281b0034','db000014')]
    for offset,before,after in patches:
        before=bytes.fromhex(before);after=bytes.fromhex(after)
        if out[offset:offset+len(before)]!=before:
            raise ValueError('Decoded native instruction guard failed at '+hex(offset))
        out[offset:offset+len(after)]=after
    output.write_bytes(out)
    after_m=MachO(output)
    for kind in before_bind:
        expected=[dict(b,ordinal=1) if b['name']==SYMBOL else b for b in before_bind[kind]]
        if bindings(after_m,kind)!=expected:
            raise ValueError('Unexpected native binding change')
    if after_m.dylibs[1:]!=m.dylibs[1:]:
        raise ValueError('Native macOS framework dependencies changed')
    allowed=[(TEXT_OFFSET,TEXT_OFFSET+TEXT_SIZE),(act['offset'],act['offset']+80),
             (position-2,position-1),(desc,desc+2)]
    last=0
    for start,end in sorted(allowed):
        if out[last:start]!=thin[last:start]:
            raise ValueError('Unexpected change outside bounded native ranges')
        last=end
    if out[last:]!=thin[last:]:
        raise ValueError('Unexpected native suffix change')
    return {'mode':mode,'native_patch_revision':NATIVE_PATCH_REVISION,
            'source_sha256':sha(original),'unsigned_sha256':sha(out),
            'native_arm64_only':True,'native_macos_frameworks_preserved':True,
            'runtime_verified':False,'patches':[{'offset':hex(a),'before':b,'after':c}for a,b,c in patches],
            'online_callbacks_unchanged':True,'inverse_setter_unchanged':True}
