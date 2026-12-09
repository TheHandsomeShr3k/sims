"""Verify the relocated frozen controller against tiny synthetic game files."""
from __future__ import annotations
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def sha(data):
    return hashlib.sha256(data).hexdigest()


def snapshot(root):
    return {str(p.relative_to(root)): ('link:' + os.readlink(p) if p.is_symlink() else sha(p.read_bytes()))
            for p in root.rglob('*') if p.is_symlink() or p.is_file()}


def verify(controller, report, allow_ps_sandbox_denial=False):
    with tempfile.TemporaryDirectory(prefix='relocated controller ') as temporary:
        root = Path(temporary).resolve()
        resources = root / 'Different Folder.app/Contents/Resources'
        executable = resources / 'controller/sims4_modes'
        shutil.copytree(controller, executable.parent, symlinks=True)
        app = root / 'Selected Install/Fake Game.app'
        (app / 'Contents/MacOS').mkdir(parents=True)
        binary = b'Synthetic fixture, never executable or loaded as game code.\n'
        (app / 'Contents/MacOS/Fixture').write_bytes(binary)
        (resources / 'profiles').mkdir()
        (resources / 'catalog').mkdir()
        marker = resources / 'catalog/fixture.txt'
        marker.write_bytes(b'External Resources marker\n')
        profile = {'schema': 1, 'game_version': '1.129.39.1230', 'code_version': 'fixture',
                   'main_rel': 'Contents/MacOS/Fixture', 'main_sha256': sha(binary), 'critical': {},
                   'assets': {'catalog/fixture.txt': sha(marker.read_bytes())}, 'runtime_verified': False}
        (resources / 'profiles/1.129.39.1230-arm64.json').write_text(json.dumps(profile))
        state = root / 'state-must-remain-absent'
        environment = {'PATH': '/nonexistent', 'HOME': str(root), 'LANG': 'en_US.UTF-8',
                       'PYTHONHOME': '/nonexistent-python', 'PYTHONPATH': '/nonexistent-python'}
        before = snapshot(root)
        help_result = subprocess.run([str(executable), '--help'], env=environment, capture_output=True, text=True)
        assert help_result.returncode == 0 and 'status' in help_result.stdout, help_result.stderr
        command = [str(executable), '--app', str(app), '--state-dir', str(state), 'status', '--json']
        status = subprocess.run(command, env=environment, capture_output=True, text=True)
        denied = {'type': 'result', 'ok': False,
                  'error': "[Errno 1] Operation not permitted: '/bin/ps'"}
        if allow_ps_sandbox_denial and status.returncode == 1 and not status.stderr:
            events = [json.loads(line) for line in status.stdout.splitlines()]
            if events == [denied]:
                assert snapshot(root) == before, 'Sandbox-denied status modified fixture files'
                assert not state.exists(), 'Sandbox-denied status created state directory'
                # The constrained host cannot enumerate processes. Keep that
                # production failure intact; prove relocated resource lookup
                # using an invalid fixture profile, rejected before liveness.
                profile['schema'] = 999
                (resources / 'profiles/1.129.39.1230-arm64.json').write_text(json.dumps(profile))
                before_changed = snapshot(root)
                changed = subprocess.run(command, env=environment, capture_output=True, text=True)
                changed_events = [json.loads(line) for line in changed.stdout.splitlines()]
                assert changed.returncode == 1 and not changed.stderr, changed.stderr + changed.stdout
                assert changed_events == [{'type': 'result', 'ok': False, 'error': 'Versionsprofil fehlt'}], changed_events
                assert snapshot(root) == before_changed, 'Invalid-profile status modified fixture files'
                value = {'schema': 1, 'ok': True, 'controller': controller.name,
                         'relocation_status': 'SKIP', 'skip_reason': denied['error'],
                         'explicit_sandbox_exception': True,
                         'relocated_path_contains_spaces': True, 'path': environment['PATH'],
                         'help_exit': help_result.returncode, 'status_exit': status.returncode,
                         'structured_error_protocol_verified': True,
                         'changed_external_profile_rejected': True,
                         'fixture_files_unchanged_by_controller': True, 'state_directory_created': False,
                         'actual_game_read_or_started': False, 'mode_commands_executed': [],
                         'required_follow_up': 'Verify successful controller status through the native app outside the process-enumeration sandbox.'}
                report.write_text(json.dumps(value, indent=2) + '\n')
                print('SKIP: relocated successful status is blocked by the explicit /bin/ps sandbox denial. Help, resource lookup, error protocol and unchanged fixtures passed.')
                return
        assert status.returncode == 0, status.stderr + status.stdout
        events = [json.loads(line) for line in status.stdout.splitlines()]
        assert len(events) == 1 and events[0]['type'] == 'result', events
        result = events[0]
        assert result['ok'] is True and result['supported'] is True, result
        assert result['platform']['frozen'] is True and result['platform']['machine'] == 'arm64', result
        assert result['app_path'] == str(app) and result['state_path'] == str(state), result
        assert snapshot(root) == before, 'Read-only commands modified fixture files'
        assert not state.exists(), 'Status created state directory'
        # A deliberate fixture change must be read from the relocated Resources
        # directory, proving that no original source-tree asset path is used.
        marker.write_bytes(b'Changed fixture marker\n')
        before_changed = snapshot(root)
        changed = subprocess.run(command, env=environment, capture_output=True, text=True)
        changed_result = json.loads(changed.stdout.strip())
        assert changed.returncode == 0 and changed_result['supported'] is False, changed.stdout + changed.stderr
        assert any('catalog/fixture.txt' in value for value in changed_result['blockers']), changed_result
        assert snapshot(root) == before_changed, 'Failed status modified fixture files'
        value = {'schema': 1, 'ok': True, 'controller': controller.name,
                 'relocation_status': 'PASS',
                 'relocated_path_contains_spaces': True, 'path': environment['PATH'],
                 'help_exit': help_result.returncode, 'status_exit': status.returncode,
                 'frozen_platform': result['platform'], 'synthetic_status_supported': result['supported'],
                 'changed_external_asset_rejected': not changed_result['supported'],
                 'fixture_files_unchanged_by_controller': True, 'state_directory_created': False,
                 'actual_game_read_or_started': False, 'mode_commands_executed': []}
        report.write_text(json.dumps(value, indent=2) + '\n')
        print('Relocated controller: help and read-only synthetic status passed with no Python/Xcode in PATH.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('controller', type=Path)
    parser.add_argument('report', type=Path)
    parser.add_argument('--allow-ps-sandbox-denial', action='store_true')
    args = parser.parse_args()
    verify(args.controller.resolve(), args.report.resolve(), args.allow_ps_sandbox_denial)
