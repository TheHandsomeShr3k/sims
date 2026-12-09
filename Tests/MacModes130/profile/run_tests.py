from pathlib import Path
import argparse
import hashlib
import json
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description='Test against the separately retained, decoded 1.130 analysis Mach-O.')
parser.add_argument('image', type=Path)
IMAGE = parser.parse_args().image
EXPECTED = '207e352646e459c6b0b32e5215e750e09df7786f6ad9283fe96392718efb0caa'
assert hashlib.sha256(IMAGE.read_bytes()).hexdigest() == EXPECTED
with tempfile.TemporaryDirectory(prefix='sims-mac-profile-') as temp:
    binary = Path(temp) / 'test_profile'
    command = ['xcrun', 'clang', '-arch', 'arm64', '-mmacosx-version-min=12.0',
               '-fobjc-arc', '-fexceptions', '-std=gnu11', '-Wall', '-Wextra', '-Werror',
               '-Wno-unused-function', '-fsanitize=address,undefined',
               str(HERE / 'test_profile.m'), '-framework', 'Foundation', '-framework', 'CoreFoundation', '-o', str(binary)]
    compile_result = subprocess.run(command, capture_output=True, text=True)
    assert compile_result.returncode == 0, compile_result.stderr
    cases = ['names', 'offline', 'legacy', 'online', 'invalid-name', 'online-with-name',
             'unknown-field', 'bad-root', 'wrong-uuid', 'wrong-patch', 'wrong-vtable',
             'wrong-callsite', 'wrong-sdk']
    results = []
    for case in cases:
        result = subprocess.run([str(binary), case, str(IMAGE)], capture_output=True, text=True)
        assert result.returncode == 0 and result.stdout.strip() == 'PASS', (case, result.stdout, result.stderr)
        results.append({'case': case, 'result': 'PASS'})
report = {'local_only': True, 'target_game_executed': False, 'ASan_UBSan': True,
          'pinned_image_sha256': EXPECTED, 'cases': results}
(HERE / 'test-results.json').write_text(json.dumps(report, indent=2) + '\n')
print('PASS', len(results), 'profile cases with ASan/UBSan; no game execution')
