"""Bounded offline GFX/ABC reader. Input bytes are data and never executed."""
import collections
import json
from pathlib import Path
import struct
import sys

class Reader:
    def __init__(self,data,origin=0):self.data=data;self.at=0;self.origin=origin
    def take(self,n):
        if n<0 or self.at+n>len(self.data):raise ValueError(('bounds',self.at,n,len(self.data)))
        b=self.data[self.at:self.at+n];self.at+=n;return b
    def byte(self):return self.take(1)[0]
    def u(self):
        v=0
        for i in range(5):
            b=self.byte();v|=(b&127)<<(7*i)
            if b<128:return v
        raise ValueError('oversized integer')
    def text(self):return self.take(self.u()).decode('utf8',errors='replace')

def script_chunks(data):
    if data[:3] not in (b'GFX',b'FWS'):raise ValueError('uncompressed movie required')
    at=8+(5+4*(data[8]>>3)+7)//8+4
    while at<len(data):
        tag=struct.unpack_from('<H',data,at)[0];at+=2;kind=tag>>6;n=tag&63
        if n==63:n=struct.unpack_from('<I',data,at)[0];at+=4
        if at+n>len(data):raise ValueError('tag out of movie')
        if kind==82:
            end=data.index(0,at+4,at+n)+1
            yield end,data[end:at+n]
        at+=n
        if kind==0:break

def parse(data,origin):
    r=Reader(data,origin);version=struct.unpack('<HH',r.take(4))
    ints=[0]+[r.u() for _ in range(1,r.u())]
    ints=[n-(1<<32) if n&(1<<31) else n for n in ints]
    uints=[0]+[r.u() for _ in range(1,r.u())]
    doubles=[None]+[struct.unpack('<d',r.take(8))[0] for _ in range(1,r.u())]
    strings=[''];string_offsets=[0]
    for i in range(1,r.u()):
        length=r.u();string_offsets.append(origin+r.at);strings.append(r.take(length).decode('utf8',errors='replace'))
    namespaces=[None]
    for i in range(1,r.u()):namespaces.append((r.byte(),r.u()))
    sets=[None]
    for i in range(1,r.u()):sets.append([r.u() for _ in range(r.u())])
    names=[None]
    for i in range(1,r.u()):
        kind=r.byte()
        if kind in (7,13):value=[r.u(),r.u()]
        elif kind in (15,16):value=[r.u()]
        elif kind in (17,18):value=[]
        elif kind in (9,14):value=[r.u(),r.u()]
        elif kind in (27,28):value=[r.u()]
        elif kind==29:value=[r.u(),[r.u() for _ in range(r.u())]]
        else:raise ValueError(('multiname kind',kind))
        names.append((kind,value))
    def name(i):
        if i==0:return '*'
        kind,v=names[i]
        if kind in (7,13):
            ns=strings[namespaces[v[0]][1]];return (ns+'::' if ns else '')+strings[v[1]]
        if kind in (9,14,15,16):return strings[v[0]]
        if kind==29:return name(v[0])+'<'+','.join(name(p) for p in v[1])+'>'
        return 'runtime-name#'+str(i)
    methods=[]
    for i in range(r.u()):
        count=r.u();ret=r.u();params=[r.u() for _ in range(count)];nm=r.u();flags=r.byte()
        if flags&8:
            for j in range(r.u()):r.u();r.byte()
        if flags&128:
            for j in range(count):r.u()
        methods.append({'index':i,'name':strings[nm],'return_type':name(ret),'parameters':[name(p) for p in params],'flags':flags,'owners':[]})
    for i in range(r.u()):
        r.u();n=r.u()
        for j in range(2*n):r.u()
    def traits(owner):
        out=[]
        for i in range(r.u()):
            nm=r.u();attr=r.byte();kind=attr&15;item={'name':name(nm),'kind':kind}
            if kind in (0,6):
                item['slot']=r.u();item['type']=name(r.u());value=r.u()
                if value:
                    vk=r.byte();item['default_kind']=vk;item['default_index']=value
                    if vk==1:item['default_value']=strings[value]
                    elif vk==3:item['default_value']=ints[value]
                    elif vk==4:item['default_value']=uints[value]
                    elif vk==6:item['default_value']=doubles[value]
                    elif vk in (10,11,12):item['default_value']={10:False,11:True,12:None}[vk]
            elif kind in (1,2,3):
                item['dispatch']=r.u();method=r.u();item['method']=method;methods[method]['owners'].append(owner+'.'+item['name'])
            elif kind==4:item['slot']=r.u();item['class']=r.u()
            elif kind==5:
                item['slot']=r.u();method=r.u();item['method']=method;methods[method]['owners'].append(owner+'.'+item['name'])
            else:raise ValueError(('trait kind',kind))
            if attr&64:
                for j in range(r.u()):r.u()
            out.append(item)
        return out
    classes=[]
    for i in range(r.u()):
        nm=name(r.u());supername=name(r.u());flags=r.byte()
        if flags&8:r.u()
        interfaces=[name(r.u()) for _ in range(r.u())];init=r.u();methods[init]['owners'].append(nm+'.<init>')
        classes.append({'name':nm,'super':supername,'interfaces':interfaces,'init':init,'traits':traits(nm)})
    for c in classes:
        init=r.u();methods[init]['owners'].append(c['name']+'.<static-init>');c['static_traits']=traits(c['name']+'[static]')
    for i in range(r.u()):
        init=r.u();methods[init]['owners'].append('script#'+str(i));traits('script#'+str(i))
    bodies=[]
    for i in range(r.u()):
        method=r.u();stack=r.u();locals_=r.u();initial=r.u();maximum=r.u();length=r.u();offset=origin+r.at;code=r.take(length)
        exceptions=[[r.u() for _ in range(5)] for _ in range(r.u())];traits('body#'+str(method))
        bodies.append({'method':method,'offset':offset,'code':code,'exceptions':exceptions,'locals':locals_,'max_stack':stack})
    if r.at!=len(data):raise ValueError(('trailing ABC',r.at,len(data)))
    return {'version':version,'ints':ints,'uints':uints,'doubles':doubles,'strings':strings,'string_offsets':string_offsets,'names':names,'name':name,'methods':methods,'classes':classes,'bodies':bodies}

OPS={}
def ops(text,operand=''):
    for item in text.split():
        code,nm=item.split(':');OPS[int(code,16)]=(nm,operand)
ops('01:bkpt 02:nop 03:throw 07:dxnslate 09:label 1c:pushwith 1d:popscope 1e:nextname 1f:hasnext 20:pushnull 21:pushundefined 23:nextvalue 26:pushtrue 27:pushfalse 28:pushnan 29:pop 2a:dup 2b:swap 30:pushscope 35:li8 36:li16 37:li32 38:lf32 39:lf64 3a:si8 3b:si16 3c:si32 3d:sf32 3e:sf64 47:returnvoid 48:returnvalue 50:sxi1 51:sxi8 52:sxi16 57:newactivation 64:getglobalscope 70:convert_s 71:esc_xelem 72:esc_xattr 73:convert_i 74:convert_u 75:convert_d 76:convert_b 77:convert_o 78:checkfilter 81:coerce_b 82:coerce_a 83:coerce_i 84:coerce_d 85:coerce_s 87:astypelate 88:coerce_u 89:coerce_o 90:negate 91:increment 93:decrement 95:typeof 96:not 97:bitnot a0:add a1:subtract a2:multiply a3:divide a4:modulo a5:lshift a6:rshift a7:urshift a8:bitand a9:bitor aa:bitxor ab:equals ac:strictequals ad:lessthan ae:lessequals af:greaterthan b0:greaterequals b1:instanceof b3:istypelate b4:in c0:increment_i c1:decrement_i c4:negate_i c5:add_i c6:subtract_i c7:multiply_i d0:getlocal0 d1:getlocal1 d2:getlocal2 d3:getlocal3 d4:setlocal0 d5:setlocal1 d6:setlocal2 d7:setlocal3')
ops('04:getsuper 05:setsuper 06:dxns 08:kill 25:pushshort 2c:pushstring 2d:pushint 2e:pushuint 2f:pushdouble 31:pushnamespace 40:newfunction 41:call 42:construct 49:constructsuper 53:applytype 55:newobject 56:newarray 58:newclass 59:getdescendants 5a:newcatch 5b:findpropglobalstrict 5c:findpropglobal 5d:findpropstrict 5e:findproperty 5f:finddef 60:getlex 61:setproperty 62:getlocal 63:setlocal 66:getproperty 67:getouterscope 68:initproperty 6a:deleteproperty 6c:getslot 6d:setslot 6e:getglobalslot 6f:setglobalslot 80:coerce 86:astype 92:inclocal 94:declocal b2:istype c2:inclocal_i c3:declocal_i f0:debugline f1:debugfile f2:bkptline','u')
ops('32:hasnext2 43:callmethod 44:callstatic 45:callsuper 46:callproperty 4a:constructprop 4b:callinterface 4c:callproplex 4d:callinterface 4e:callsupervoid 4f:callpropvoid','uu')
ops('24:pushbyte 65:getscopeobject','b')
ops('0c:ifnlt 0d:ifnle 0e:ifngt 0f:ifnge 10:jump 11:iftrue 12:iffalse 13:ifeq 14:ifne 15:iflt 16:ifle 17:ifgt 18:ifge 19:ifstricteq 1a:ifstrictne','s24')
NAMES={4,5,0x45,0x46,0x4a,0x4c,0x4e,0x4f,0x59,0x5b,0x5c,0x5d,0x5e,0x5f,0x60,0x61,0x66,0x68,0x6a,0x80,0x86,0xb2}
def disassemble(abc,body):
    r=Reader(body['code']);out=[]
    def s24():
        n=int.from_bytes(r.take(3),'little');return n-(1<<24) if n&(1<<23) else n
    while r.at<len(r.data):
        at=r.at;code=r.byte()
        if code==0x1b:
            default=s24();n=r.u();args=[at+default]+[at+s24() for _ in range(n+1)];nm='lookupswitch'
        elif code==0xef:nm='debug';args=[r.byte(),r.u(),r.byte(),r.u()]
        else:
            if code not in OPS:raise ValueError(('unknown opcode',hex(code),at))
            nm,fmt=OPS[code]
            args=[r.u() for _ in fmt] if fmt in ('u','uu') else [r.byte()] if fmt=='b' else [s24()] if fmt=='s24' else []
            if fmt=='s24':args=[r.at+args[0]]
        annotation=''
        if args and code in NAMES:annotation=abc['name'](args[0])
        elif args and code in (0x2c,0xf1):annotation=repr(abc['strings'][args[0]])
        elif args and code in (0x2d,0x2e,0x2f):annotation=repr(abc[{0x2d:'ints',0x2e:'uints',0x2f:'doubles'}[code]][args[0]])
        out.append({'pc':at,'movie_offset':body['offset']+at,'op':nm,'args':args,'annotation':annotation})
    return out

if __name__=='__main__':
    source=Path(sys.argv[1]);output=Path(sys.argv[2]);movie=source.read_bytes();assert len(movie)<=10*1024*1024
    result=[]
    for origin,data in script_chunks(movie):
        abc=parse(data,origin);records=[]
        for body in abc['bodies']:
            method=abc['methods'][body['method']]
            if any('widgets.Store' in o or 'gamedata.Amp' in o or 'gamedata.Commerce' in o for o in method['owners']):
                item={**method,'body_offset':body['offset'],'body_length':len(body['code']),'exceptions':body['exceptions']}
                try:item['instructions']=disassemble(abc,body)
                except ValueError as e:item['decode_error']=str(e);item['code_hex']=body['code'].hex()
                records.append(item)
        result.append({'abc_offset':origin,'version':abc['version'],'method_count':len(abc['methods']),'class_count':len(abc['classes']),
                       'classes':abc['classes'],'methods':records,'string_pool':[
                           {'index':i,'movie_offset':abc['string_offsets'][i],'value':s} for i,s in enumerate(abc['strings']) if i]})
    output.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
    print(json.dumps({'output':str(output),'abc_count':len(result),'methods':sum(len(a['methods']) for a in result),
                      'decode_errors':sum('decode_error' in m for a in result for m in a['methods'])}))
