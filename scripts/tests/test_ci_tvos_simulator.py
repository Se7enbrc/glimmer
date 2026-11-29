# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: 2026 ugfugl.io

"""Apple TV Simulator destinations follow the selected Xcode SDK, not inventory order."""

import json
import os
from pathlib import Path
import subprocess
import tempfile

from fixture_git import FixtureTestCase

ROOT = Path(__file__).resolve().parents[2]


class TVOSSimulatorSelectionTests(FixtureTestCase):
    def test_selects_matching_runtime_and_exact_device_type(self):
        result, calls = self.run_helper(existing=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), 'platform=tvOS Simulator,id=matching-tv')
        self.assertFalse(any('create' in call or '-downloadPlatform' in call for call in calls))

    def test_creates_on_matching_runtime_instead_of_reusing_newer_model(self):
        result, calls = self.run_helper(existing=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), 'platform=tvOS Simulator,id=created-tv')
        self.assertIn(['simctl', 'create', 'Glimmer CI Apple TV',
                       'com.apple.CoreSimulator.SimDeviceType.Apple-TV-4K-3rd-generation-4K',
                       'com.apple.CoreSimulator.SimRuntime.tvOS-26-5'], calls)

    def test_download_failure_never_falls_back_to_an_unrelated_runtime(self):
        result, calls = self.run_helper(existing=False, compatible=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(['-downloadPlatform', 'tvOS'], calls)
        self.assertFalse(any('create' in call for call in calls))

    def run_helper(self, *, existing, compatible=True):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            runtimes = [{'platform': 'tvOS', 'isAvailable': True, 'version': version,
                         'identifier': 'com.apple.CoreSimulator.SimRuntime.tvOS-' + version.replace('.', '-')}
                        for version in (['27.1', '26.5'] if compatible else ['27.1'])]
            kind = 'com.apple.CoreSimulator.SimDeviceType.'
            model = 'Apple-TV-4K-3rd-generation-4K'
            tv = lambda name, identifier, device: {'name': name, 'udid': identifier,
                                                   'deviceTypeIdentifier': kind + device}
            devices = {'com.apple.CoreSimulator.SimRuntime.tvOS-27-1': [tv('Apple TV 5K', 'wrong-runtime', model)],
                       'com.apple.CoreSimulator.SimRuntime.tvOS-26-5': [tv('Apple TV HD', 'wrong-model', 'Apple-TV-HD')]}
            if existing:
                devices['com.apple.CoreSimulator.SimRuntime.tvOS-26-5'].append(
                    tv('Renamed test device', 'matching-tv', model))
            inventory = root / 'inventory.json'
            inventory.write_text(json.dumps({'runtimes': runtimes, 'devices': devices}))
            stub = '''#!/usr/bin/env python3
import json, os, pathlib, sys
args = sys.argv[1:]
root = pathlib.Path(os.environ['SIMULATOR_FIXTURE'])
with (root / 'calls.jsonl').open('a') as output: output.write(json.dumps(args) + '\\n')
if args == ['--sdk', 'appletvsimulator', '--show-sdk-version']: print('26.5')
elif args[:3] == ['simctl', 'list', 'runtimes']: print((root / 'inventory.json').read_text())
elif args[:3] == ['simctl', 'list', 'devices']: print((root / 'inventory.json').read_text())
elif args[:2] == ['simctl', 'create']: print('created-tv')
elif args == ['-version']: print('Xcode 26.6')
elif args == ['-downloadPlatform', 'tvOS']: sys.exit(1)
else: raise SystemExit('unexpected command: ' + repr(args))
'''
            for tool in ['xcrun', 'xcodebuild']:
                path = root / tool
                path.write_text(stub)
                path.chmod(0o755)
            env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ['PATH'], SIMULATOR_FIXTURE=str(root))
            result = subprocess.run(['bash', str(ROOT / 'scripts/ci-tvos-simulator.sh')], env=env,
                                    capture_output=True, text=True, timeout=20)
            calls = [json.loads(line) for line in (root / 'calls.jsonl').read_text().splitlines()]
            return result, calls
