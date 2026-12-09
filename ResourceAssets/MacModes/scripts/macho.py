from pathlib import Path
import struct,hashlib,json,subprocess
ROOT=Path(__file__).resolve().parents[3];OUT=Path(__file__).resolve().parent
DYLIB_CMDS={0xc,0x18|0x80000000,0x1f|0x80000000,0x20,0x23|0x80000000}
class MachO:
 def __init__(self,path):
  self.path=Path(path);self.data=self.path.read_bytes();d=self.data
  magic,cpu,subtype,kind,ncmd,size,flags,reserved=struct.unpack_from('<8I',d);assert magic==0xfeedfacf
  self.header={'cpu':cpu,'subtype':subtype,'type':kind,'ncmds':ncmd,'sizeofcmds':size,'flags':hex(flags)};self.commands=[];self.sections=[];self.segments=[];self.dylibs=[];self.dyld=None;self.symtab=None;self.chained=None;self.export_trie=None
  off=32
  for i in range(ncmd):
   cmd,cmdsize=struct.unpack_from('<II',d,off);assert cmdsize>=8 and off+cmdsize<=32+size
   entry={'index':i,'offset':off,'cmd':hex(cmd),'size':cmdsize}
   if cmd in DYLIB_CMDS or cmd==0xd:
    nameoff,timestamp,current,compat=struct.unpack_from('<4I',d,off+8);name=d[off+nameoff:off+cmdsize].split(b'\0',1)[0].decode();entry['name']=name
    if cmd in DYLIB_CMDS:entry['ordinal']=len(self.dylibs)+1;self.dylibs.append(entry)
   if cmd==0x19:
    seg,vmaddr,vmsize,fileoff,filesize,maxprot,initprot,nsects,segflags=struct.unpack_from('<16s4Q4I',d,off+8);segment={'name':seg.split(b'\0')[0].decode(),'vmaddr':vmaddr,'vmsize':vmsize,'fileoff':fileoff,'filesize':filesize};self.segments.append(segment)
    for j in range(nsects):
     segoff=off+72+j*80;sn,sg,addr,sz,fo,align,ro,nr,fl,r1,r2,r3=struct.unpack_from('<16s16s2Q8I',d,segoff)
     self.sections.append({'segment':sg.split(b'\0')[0].decode(),'section':sn.split(b'\0')[0].decode(),'address':addr,'size':sz,'offset':fo,'flags':hex(fl),'reserved1':r1,'reserved2':r2,'sha256':hashlib.sha256(d[fo:fo+sz]).hexdigest() if (fl&0xff) not in (1,12,18) else None})
   if cmd in (0x22,0x80000022):
    keys=['rebase_off','rebase_size','bind_off','bind_size','weak_bind_off','weak_bind_size','lazy_bind_off','lazy_bind_size','export_off','export_size'];self.dyld=dict(zip(keys,struct.unpack_from('<10I',d,off+8)))
   if cmd==2:self.symtab=dict(zip(['symoff','nsyms','stroff','strsize'],struct.unpack_from('<4I',d,off+8)))
   if cmd==0x80000034:self.chained=dict(zip(['offset','size'],struct.unpack_from('<2I',d,off+8)))
   if cmd==0x80000033:self.export_trie=dict(zip(['offset','size'],struct.unpack_from('<2I',d,off+8)))
   self.commands.append(entry);off+=cmdsize
  assert off==32+size
 def vmoffset(self,addr):
  matches=[s['fileoff']+addr-s['vmaddr'] for s in self.segments if s['vmaddr']<=addr<s['vmaddr']+s['filesize']];assert len(matches)==1;return matches[0]
 def symbols(self):
  if not self.symtab:return []
  d=self.data;t=self.symtab;out=[]
  for i in range(t['nsyms']):
   nameoff,typ,sect,desc,value=struct.unpack_from('<IBBHQ',d,t['symoff']+16*i);name=d[t['stroff']+nameoff:t['stroff']+t['strsize']].split(b'\0')[0].decode(errors='replace');ordinal=desc>>8
   out.append({'index':i,'name':name,'type':typ,'section':sect,'descriptor':desc,'value':value,'ordinal':ordinal if ordinal<0xfe else ordinal-256})
  return out
 def summary(self):
  symbols=self.symbols();undefined=[s for s in symbols if not s['type']&0xe and s['type']&1]
  return {'path':str(self.path),'size':len(self.data),'sha256':hashlib.sha256(self.data).hexdigest(),'header':self.header,'commands':self.commands,'sections':self.sections,'dyld':self.dyld,'chained':self.chained,'export_trie':self.export_trie,'undefined_symbol_count':len(undefined),'undefined_ordinals':{str(o):sum(s['ordinal']==o for s in undefined) for o in sorted(set(s['ordinal'] for s in undefined))},'initializer_pointers':[{'section':s['section'],'section_offset':s['offset'],'addresses':[hex(x[0]) for x in struct.iter_unpack('<Q',self.data[s['offset']:s['offset']+s['size']])]} for s in self.sections if int(s['flags'],16)&0xff==9]}
