from pathlib import Path
import atexit,hashlib,json,shutil,subprocess,tempfile
D=Path(__file__).resolve().parent
N=D.parents[2]/'ResourceAssets/MacModes/versions/1.130.60.1230/native'
B=Path(tempfile.mkdtemp(prefix='sims-mac-modes-130-'))
atexit.register(shutil.rmtree,B,ignore_errors=True)
common=['-Wall','-Wextra','-Werror','-fexceptions','-fsanitize=address,undefined','-fno-omit-frame-pointer']
def run(command):
 p=subprocess.run(command,capture_output=True,text=True);assert p.returncode==0,(command,p.stdout,p.stderr);assert not p.stderr,(command,p.stderr);return p.stdout.strip()
run(['xcrun','clang','-std=c11',*common,str(D/'test_ui_adapter.c'),'-o',str(B/'test_ui_adapter')])
cases=['collection-first','collection-empty-offers','collection-server-refresh','collection-missing-catalog','collection-reentrant','collection-stronger-record','bad-collection-callback','bad-collection-dispatch','valid','old-ready-byte-only','ready-bit-with-other-bits','empty','duplicate','unknown-enum','bad-code','bad-mtx-constructor-tail','bad-view-loader-tail','bad-uuid','no-catalog','no-mtx','no-db','default-key-missing','unloaded','wrong-vptr','missing-product','wrong-pack','cycle','already-owned','reentrant','tls-other-thread','missing-alias','replace-catalog','not-owned','local-not-owned','missing-display','bad-string','duplicate-display','stronger-expired','former-base-vptr','invalid-vector','unreadable-locale','load-false','load-still-unloaded','load-replaced-catalog','load-replaced-mtx','load-replaced-db','load-reentrant','empty-offers','empty-offers-unloaded','empty-offers-already-owned','allocated-empty-offers','partial-offers','selected-subset','null-begin-nonnull-end','invalid-capacity'];results=[]
for c in cases:results.append({'case':c,'result':run([str(B/'test_ui_adapter'),c])})
run(['xcrun','clang','-std=c11',*common,'-DTEST_FOREIGN_UNWIND','-c',str(D/'test_ui_adapter.c'),'-o',str(B/'test_ui_adapter_unwind.o')])
run(['xcrun','clang++','-std=c++17',*common,str(D/'test_ui_unwind.cpp'),str(B/'test_ui_adapter_unwind.o'),'-o',str(B/'test_ui_unwind')])
results.append({'case':'foreign-cxx-unwind-clears-TLS-and-busy-retry','result':run([str(B/'test_ui_unwind')]) or 'PASS'})
run(['xcrun','clang','-x','objective-c','-std=c11','-fobjc-arc',*common,'-DTEST_FOREIGN_UNWIND','-c',str(D/'test_ui_adapter.c'),'-o',str(B/'test_ui_adapter_objc_unwind.o')])
run(['xcrun','clang++','-std=c++17',*common,str(D/'test_ui_unwind.cpp'),str(B/'test_ui_adapter_objc_unwind.o'),'-framework','Foundation','-lobjc','-o',str(B/'test_ui_objc_unwind')])
results.append({'case':'loader-foreign-cxx-unwind-cleanup-retry','result':run([str(B/'test_ui_unwind'),'load-unwind']) or 'PASS'})
results.append({'case':'loader-production-ObjectiveC-ARC-foreign-unwind-cleanup-retry','result':run([str(B/'test_ui_objc_unwind'),'load-unwind']) or 'PASS'})
results.append({'case':'production-ObjectiveC-ARC-foreign-unwind-cleanup-retry','result':run([str(B/'test_ui_objc_unwind')]) or 'PASS'})
for scenario in ['collection-import-unwind','collection-query-unwind']:
 for binary in ['test_ui_unwind','test_ui_objc_unwind']:
  results.append({'case':scenario+'-'+binary,'result':run([str(B/binary),scenario]) or 'PASS'})
report={'local_only' :True,'target_game_executed':False,'device_access':False,'ASan_UBSan':True,'compiler_requires_fexceptions':True,'case_count':len(results),'results':results,'files_sha256':{n:hashlib.sha256((N/n).read_bytes()).hexdigest() for n in ['SCUIEntitlementAdapter.inc','SCUIEntitlementGuards.inc']}}
(D/'test-results.json').write_text(json.dumps(report,indent=2)+'\n');print('PASS',len(results),'collection cases with ASan/UBSan; no game execution')
