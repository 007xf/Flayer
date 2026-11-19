"""Unit tests for scripts/release_metadata_key.py (the --embed-release-metadata-key option of scripts/package-flayer.py).
The tests of the export key guard are in test_export_guard.py (full tree only).

Run: python3 -I scripts/tests/test_release_metadata_key.py   (the Swift test suite runs it too)

Nothing here reads a Keychain: the key reader gets a fake command runner, and the script-level tests put a fake `security` program
first (and alone) on the PATH of the packaging script. Key-shaped values are built at run time so that no such literal is in the tree.
"""
from __future__ import annotations

import importlib.util
import json
import os
import pathlib
import stat
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
SCRIPTS = pathlib.Path(__file__).resolve().parents[1]
ROOT = SCRIPTS.parent


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


meta = load('flayer_release_metadata_key_test', 'release_metadata_key.py')
KEY = '0123456789abcdef' * 2
OTHER_KEY = 'fedcba9876543210' * 2


class FakeRunner:
    def __init__(self, status=0, output=''):
        self.status, self.output, self.calls = status, output, []

    def __call__(self, args):
        self.calls.append(list(args))
        return self.status, self.output


class ReadKey(unittest.TestCase):
    def test_reads_with_exactly_the_documented_command_and_returns_the_key(self):
        runner = FakeRunner(0, KEY.upper() + '\n')
        self.assertEqual(meta.read_release_key(runner), KEY)
        self.assertEqual(runner.calls, [['security', 'find-generic-password', '-s', 'app.flayer.release.tmdb', '-a', 'flayer', '-w']])

    def test_a_missing_item_stops_with_a_message_that_names_service_and_account(self):
        with self.assertRaises(meta.MetadataKeyFailure) as raised:
            meta.read_release_key(FakeRunner(44, ''))
        message = str(raised.exception)
        self.assertIn('app.flayer.release.tmdb', message)
        self.assertIn('flayer', message)

    def test_a_malformed_value_is_refused_and_never_echoed(self):
        sentinel = 'SENTINEL-' + KEY[:10]
        for value in [sentinel, KEY[:31], KEY + '0', 'g' + KEY[1:], OTHER_KEY * 2, '', ' ']:
            with self.assertRaises(meta.MetadataKeyFailure) as raised:
                meta.read_release_key(FakeRunner(0, value + '\n'))
            message = str(raised.exception)
            self.assertIn('app.flayer.release.tmdb', message)
            self.assertNotIn(sentinel, message)
            if value.strip():
                self.assertNotIn(value.strip(), message)


class Resource(unittest.TestCase):
    def test_write_check_and_scan(self):
        with tempfile.TemporaryDirectory() as folder:
            resources = pathlib.Path(folder)
            self.assertIsNone(meta.check_resource(resources))            # absent is fine
            path = meta.write_resource(resources, KEY)
            self.assertEqual(path.name, 'MetadataKeys.json')
            self.assertEqual(json.loads(path.read_text()), {'format': 1, 'tmdb': KEY})
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o644)
            self.assertEqual(meta.check_resource(resources), 'ok')
            (resources / 'other.txt').write_text('no key here')
            self.assertEqual(meta.files_containing(resources, KEY, except_path=path), [])
            (resources / 'copy.txt').write_text('x' + KEY)
            self.assertEqual(meta.files_containing(resources, KEY, except_path=path), ['copy.txt'])

    def test_a_malformed_resource_is_reported_without_its_value(self):
        with tempfile.TemporaryDirectory() as folder:
            resources = pathlib.Path(folder)
            for text in ['not json', json.dumps({'format': 2, 'tmdb': KEY}), json.dumps({'format': 1, 'tmdb': 'SENTINEL-' + KEY[:8]}),
                         json.dumps({'format': 1}), json.dumps([KEY])]:
                (resources / 'MetadataKeys.json').write_text(text)
                with self.assertRaises(meta.MetadataKeyFailure) as raised:
                    meta.check_resource(resources)
                self.assertNotIn(KEY, str(raised.exception))
                self.assertNotIn('SENTINEL', str(raised.exception))


class PackagingScript(unittest.TestCase):
    """The real script with a fake `security` program first and alone on its PATH."""
    python = '/usr/bin/python3'

    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        base = pathlib.Path(self.scratch.name)
        self.bin = base / 'bin'
        self.bin.mkdir()
        self.log = base / 'calls.log'

    def tearDown(self):
        self.scratch.cleanup()

    def install_security(self, behaviour):
        script = f'#!/bin/sh\necho "$@" >> "{self.log}"\n'
        if behaviour == 'ok':
            script += f'echo {KEY}\nexit 0\n'
        elif behaviour == 'malformed':
            script += 'echo SENTINEL-not-a-key\nexit 0\n'
        else:
            script += 'exit 44\n'
        path = self.bin / 'security'
        path.write_text(script)
        path.chmod(0o755)

    def run_script(self, *extra):
        if not os.path.exists(self.python):
            self.skipTest('no /usr/bin/python3')
        edition = 'full' if (ROOT / 'docs/Flayer').exists() else 'public'
        env = {'PATH': str(self.bin), 'HOME': self.scratch.name}   # the fake alone: no other `security` can be found
        return subprocess.run([self.python, '-I', str(SCRIPTS / 'package-flayer.py'), *extra, '--no-build', '--development-use-installed-homebrew',
                               '--edition', edition], cwd=ROOT, env=env, capture_output=True, text=True)

    def calls(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def test_nothing_is_read_without_the_option(self):
        self.install_security('ok')
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)                      # it stops later, at the missing libmpv
        self.assertEqual(self.calls(), [])
        self.assertNotIn(KEY, result.stdout + result.stderr)

    def test_with_the_option_the_item_is_read_once_and_the_value_is_not_printed(self):
        self.install_security('ok')
        result = self.run_script('--embed-release-metadata-key')
        self.assertEqual(self.calls(), ['find-generic-password -s app.flayer.release.tmdb -a flayer -w'])
        self.assertNotIn(KEY, result.stdout + result.stderr)

    def test_a_missing_item_stops_the_run_with_a_clear_message(self):
        self.install_security('missing')
        result = self.run_script('--embed-release-metadata-key')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('app.flayer.release.tmdb', result.stderr)
        self.assertIn('account flayer', result.stderr)
        self.assertEqual(len(self.calls()), 1)

    def test_a_malformed_item_stops_the_run_and_is_not_echoed(self):
        self.install_security('malformed')
        result = self.run_script('--embed-release-metadata-key')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('not a TMDB v3 key', result.stderr)
        self.assertNotIn('SENTINEL', result.stdout + result.stderr)


if __name__ == '__main__':
    unittest.main()
