#!/usr/bin/env python3
"""Reproduce Apple-tool AIR recompilation. Writes only the selected output directory."""
import argparse, concurrent.futures, hashlib, json, pathlib, re, subprocess
p=argparse.ArgumentParser()
p.add_argument('input',type=pathlib.Path)
p.add_argument('output',type=pathlib.Path)
p.add_argument('--target',default='air64-apple-ios13.0',choices=['air64-apple-ios13.0','air64-apple-macosx10.11'])
a=p.parse_args()
a.output.mkdir(parents=True,exist_ok=True)
raw=subprocess.check_output(['xcrun','metal-objdump','--metallib','--disassemble',str(a.input)],text=True)
(a.output/'input-air.txt').write_text(raw)
c=re.split(r'^0x[0-9a-fA-F]+ -- ([^\n]+):\n',raw,flags=re.M)
modules=[(c[i],c[i+1].strip()+'\n') for i in range(1,len(c),2)]
sdk='iphoneos' if 'ios' in a.target else 'macosx'
def compile_one(item):
 i,(name,text)=item
 ll=a.output/f'{i:03d}_{name}.ll';air=ll.with_suffix('.air');ll.write_text(text)
 cmd=['xcrun','-sdk',sdk,'metal','-x','ir','-c','-target',a.target,str(ll),'-o',str(air)]
 r=subprocess.run(cmd,text=True,capture_output=True)
 return {'name':name,'command':cmd,'air':str(air),'returncode':r.returncode,'stdout':r.stdout,'stderr':r.stderr}
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:results=list(ex.map(compile_one,enumerate(modules)))
(a.output/'compile-results.json').write_text(json.dumps(results,indent=2))
if any(x['returncode'] for x in results):raise SystemExit('Compilation failed; inspect compile-results.json')
output=a.output/'Metal.recompiled.metallib'
cmd=['xcrun','-sdk',sdk,'metallib',*[x['air'] for x in results],'-o',str(output)]
r=subprocess.run(cmd,text=True,capture_output=True)
(a.output/'link-result.json').write_text(json.dumps({'command':cmd,'returncode':r.returncode,'stdout':r.stdout,'stderr':r.stderr},indent=2))
if r.returncode:raise SystemExit('Link failed; inspect link-result.json')
(a.output/'output-air.txt').write_text(subprocess.check_output(['xcrun','metal-objdump','--metallib','--disassemble',str(output)],text=True))
print(json.dumps({'input_sha256':hashlib.sha256(a.input.read_bytes()).hexdigest(),'output':str(output),'output_sha256':hashlib.sha256(output.read_bytes()).hexdigest(),'modules':len(modules),'target':a.target},indent=2))
