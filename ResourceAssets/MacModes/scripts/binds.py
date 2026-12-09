from macho import MachO,ROOT,OUT
from pathlib import Path
import json

def number(data,pos,signed=False):
 value=shift=0
 while True:
  assert pos<len(data);b=data[pos];pos+=1;value|=(b&127)<<shift;shift+=7;assert shift<=70
  if not b&128:
   if signed and b&64:value-=1<<shift
   return value,pos

def bindings(m,kind):
 info=m.dyld
 if not info or not info[kind+'_size']:return []
 data=m.data[info[kind+'_off']:info[kind+'_off']+info[kind+'_size']];pos=0;ordinal=0;name='';flags=0;seg=None;offset=0;addend=0;typ=1;result=[]
 def emit():
  assert seg is not None and seg<len(m.segments),(kind,seg,name,hex(offset),ordinal,pos);segment=m.segments[seg]
  assert 0<=offset<segment['vmsize'],(kind,seg,segment,hex(offset),name,ordinal,pos);result.append({'kind':kind,'ordinal':ordinal,'name':name,'flags':flags,'type':typ,'addend':addend,'segment_index':seg,'segment_offset':offset,'address':hex(segment['vmaddr']+offset)})
 while pos<len(data):
  b=data[pos];pos+=1;op=b&0xf0;imm=b&15
  if op==0:
   if kind!='lazy_bind':
    assert all(x==0 for x in data[pos:]),('nonzero after done',kind,pos)
    break
   # Preserve context across lazy DONE/padding for a conservative full-stream inventory.
   # Existing shortened Darwin-symbol records contain zero padding before DO_BIND.
   pass
  elif op==0x10:ordinal=imm
  elif op==0x20:ordinal,pos=number(data,pos)
  elif op==0x30:ordinal=imm-16 if imm else 0
  elif op==0x40:
   end=data.index(0,pos);name=data[pos:end].decode();flags=imm;pos=end+1
  elif op==0x50:typ=imm
  elif op==0x60:addend,pos=number(data,pos,True)
  elif op==0x70:seg=imm;offset,pos=number(data,pos)
  elif op==0x80:value,pos=number(data,pos);offset=(offset+value)&0xffffffffffffffff
  elif op==0x90:emit();offset=(offset+8)&0xffffffffffffffff
  elif op==0xa0:emit();value,pos=number(data,pos);offset=(offset+8+value)&0xffffffffffffffff
  elif op==0xb0:emit();offset=(offset+8+8*imm)&0xffffffffffffffff
  elif op==0xc0:
   count,pos=number(data,pos);skip,pos=number(data,pos)
   for _ in range(count):emit();offset=(offset+8+skip)&0xffffffffffffffff
  else:raise ValueError(('unsupported binding opcode',hex(b),pos))
 return result

