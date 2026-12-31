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
import plistlib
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
OSUB = 'gT7x' * 7
KEYS = {'tmdb': KEY, 'opensubtitles': OSUB}
TMDB_SERVICE = 'app.flayer.release.tmdb'
OSUB_SERVICE = 'app.flayer.release.opensubtitles'
COMMANDS = [['security', 'find-generic-password', '-s', service, '-a', 'flayer', '-w']
            for service in (TMDB_SERVICE, OSUB_SERVICE)]


class FakeRunner:
    def __init__(self, tmdb=(0, KEY.upper() + '\n'), opensubtitles=(0, '\t' + OSUB + ' \n')):
        self.items = {TMDB_SERVICE: tmdb, OSUB_SERVICE: opensubtitles}
        self.calls = []

    def __call__(self, args):
        self.calls.append(list(args))
        return self.items[args[args.index('-s') + 1]]


class ReadKey(unittest.TestCase):
    def test_reads_exactly_the_two_documented_commands_in_order_and_preserves_osub_case(self):
        runner = FakeRunner()
        self.assertEqual(meta.read_release_keys(runner), KEYS)
        self.assertEqual(runner.calls, COMMANDS)

    def test_a_missing_item_stops_with_a_message_that_names_service_and_account(self):
        for field, service in [('tmdb', TMDB_SERVICE), ('opensubtitles', OSUB_SERVICE)]:
            with self.subTest(field=field), self.assertRaises(meta.MetadataKeyFailure) as raised:
                meta.read_release_keys(FakeRunner(**{field: (44, OSUB)}))
            message = str(raised.exception)
            self.assertIn(service, message)
            self.assertIn('account flayer', message)
            self.assertNotIn(KEY, message)
            self.assertNotIn(OSUB, message)

    def test_a_malformed_value_is_refused_and_never_echoed(self):
        sentinel = 'SENTINEL-' + KEY[:10]
        bad = {
            'tmdb': [sentinel, KEY[:31], KEY + '0', 'g' + KEY[1:], OTHER_KEY * 2, '', ' '],
            'opensubtitles': [sentinel, OSUB[:19], OSUB * 2 + OSUB[:9], OSUB + 'é', OSUB + '９', OSUB + '_',
                              OSUB[:10] + ' ' + OSUB[10:], '', ' '],
        }
        for field, values in bad.items():
            for value in values:
                with self.assertRaises(meta.MetadataKeyFailure) as raised:
                    meta.read_release_keys(FakeRunner(**{field: (0, value + '\n')}))
                message = str(raised.exception)
                self.assertIn('app.flayer.release.' + field, message)
                self.assertIn('account flayer', message)
                self.assertNotIn(sentinel, message)
                self.assertNotIn(KEY, message)
                self.assertNotIn(OSUB, message)
                if value.strip():
                    self.assertNotIn(value.strip(), message)

    def test_boundary_lengths_and_uniform_case_are_valid_without_rewriting(self):
        for value in [OSUB[:20], (OSUB * 3)[:64], 'G' * 20, 'z' * 20, '7' * 20]:
            result = meta.read_release_keys(FakeRunner(opensubtitles=(0, ' \t' + value + '\r\n')))
            self.assertEqual(result['opensubtitles'], value)


class Resource(unittest.TestCase):
    def test_write_check_and_scan(self):
        with tempfile.TemporaryDirectory() as folder:
            resources = pathlib.Path(folder)
            self.assertIsNone(meta.check_resource(resources))            # absent is fine
            path = meta.write_resource(resources, KEYS)
            self.assertEqual(path.name, 'MetadataKeys.json')
            self.assertEqual(json.loads(path.read_text()), {'format': 1, **KEYS})
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o644)
            self.assertEqual(meta.check_resource(resources), 'ok')
            (resources / 'other.txt').write_text('no key here')
            self.assertEqual(meta.files_containing(resources, KEY, except_path=path), [])
            self.assertIsNone(meta.check_no_other_copies(resources, KEYS, path))
            (resources / 'copy.txt').write_text('x' + KEY)
            self.assertEqual(meta.files_containing(resources, KEY, except_path=path), ['copy.txt'])

    def test_finished_bundle_guard_identifies_each_copy_but_never_prints_a_value(self):
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            resources = root / 'Contents' / 'Resources'
            resources.mkdir(parents=True)
            only = meta.write_resource(resources, KEYS)
            for name, value in KEYS.items():
                with self.subTest(field=name):
                    copy = root / (value + '.bin')                       # a path must not reveal the value either
                    copy.write_bytes(b'\0' + value.encode() + b'\xff')
                    with self.assertRaises(meta.MetadataKeyFailure) as raised:
                        meta.check_no_other_copies(root, KEYS, only)
                    self.assertIn(f'the {name} key', str(raised.exception))
                    for other in KEYS.values():
                        self.assertNotIn(other, str(raised.exception))
                    copy.unlink()
            (root / 'copies.bin').write_text(KEY + '\n' + OSUB)
            with self.assertRaises(meta.MetadataKeyFailure) as raised:
                meta.check_no_other_copies(root, KEYS, only)
            for name, value in KEYS.items():
                self.assertIn(f'the {name} key', str(raised.exception))
                self.assertNotIn(value, str(raised.exception))

    def test_a_malformed_resource_is_reported_without_its_value(self):
        with tempfile.TemporaryDirectory() as folder:
            resources = pathlib.Path(folder)
            records = [{'format': 2, **KEYS}, {'format': True, **KEYS}, {'format': 1, 'tmdb': 'SENTINEL-' + KEY[:8], 'opensubtitles': OSUB},
                       {'format': 1, 'tmdb': KEY, 'opensubtitles': 'SENTINEL-' + OSUB}, {'format': 1, 'tmdb': KEY},
                       {'format': 1, 'opensubtitles': OSUB}, {'format': 1}, [KEY]]
            for text in ['not json', *(json.dumps(record) for record in records)]:
                (resources / 'MetadataKeys.json').write_text(text)
                with self.assertRaises(meta.MetadataKeyFailure) as raised:
                    meta.check_resource(resources)
                self.assertNotIn(KEY, str(raised.exception))
                self.assertNotIn(OSUB, str(raised.exception))
                self.assertNotIn('SENTINEL', str(raised.exception))

    def test_invalid_second_field_never_creates_or_overwrites_a_resource(self):
        with tempfile.TemporaryDirectory() as folder:
            resources = pathlib.Path(folder)
            resource = resources / 'MetadataKeys.json'
            for valid_already_exists in [False, True]:
                if valid_already_exists:
                    meta.write_resource(resources, KEYS)
                for fields in [{'tmdb': KEY}, {'tmdb': KEY, 'opensubtitles': OSUB + '!'}]:
                    with self.assertRaises(meta.MetadataKeyFailure):
                        meta.write_resource(resources, fields)
                    if valid_already_exists:
                        self.assertEqual(json.loads(resource.read_text()), {'format': 1, **KEYS})
                    else:
                        self.assertFalse(resource.exists())


class PackagingScript(unittest.TestCase):
    """The real script with a fake security program alone on its PATH."""
    python = '/usr/bin/python3'

    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        base = pathlib.Path(self.scratch.name)
        self.bin = base / 'bin'
        self.bin.mkdir()
        self.log = base / 'calls.log'

    def tearDown(self):
        self.scratch.cleanup()

    def install_security(self, tmdb='ok', opensubtitles='ok'):
        self.log.write_text('')
        script = f'#!/bin/sh\necho "$@" >> "{self.log}"\n[ "$2" = "-s" ] || exit 65\ncase "$3" in\n'
        for service, state, value in [(TMDB_SERVICE, tmdb, KEY.upper()), (OSUB_SERVICE, opensubtitles, OSUB)]:
            script += f'{service})\n'
            # Some tools echo details on failure. Neither their stderr nor failed stdout may be forwarded.
            script += f"printf '%s\\n' 'SENTINEL-{value}' >&2\n"
            if state == 'ok':
                script += f"printf ' \\t%s \\n' '{value}'\nexit 0\n"
            elif state == 'malformed':
                script += f"printf '%s\\n' 'SENTINEL-{value}'\nexit 0\n"
            elif state == 'nonutf8':
                script += "printf '\\377\\n'\nexit 0\n"
            else:
                script += f"printf '%s\\n' '{value}'\nexit 44\n"
            script += ';;\n'
        script += '*) exit 65;;\nesac\n'
        path = self.bin / 'security'
        path.write_text(script)
        path.chmod(0o755)

    def run_script(self, *extra):
        if not os.path.exists(self.python):
            self.skipTest('no /usr/bin/python3')
        edition = 'full' if (ROOT / 'docs/Flayer').exists() else 'public'
        env = {'PATH': str(self.bin), 'HOME': self.scratch.name, 'CFFIXED_USER_HOME': self.scratch.name}
        result = subprocess.run([self.python, '-I', str(SCRIPTS / 'package-flayer.py'), *extra, '--no-build', '--development-use-installed-homebrew',
                                 '--edition', edition, '--output', self.scratch.name], cwd=ROOT, env=env, capture_output=True, text=True)
        for value in [KEY, KEY.upper(), OSUB, OSUB.lower(), 'SENTINEL']:
            self.assertNotIn(value, result.stdout + result.stderr)
        return result

    def calls(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def test_nothing_is_read_without_the_option(self):
        self.install_security()
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('the patched libmpv is required', result.stderr)
        self.assertEqual(self.calls(), [])

    def test_with_the_option_both_items_are_read_once_and_no_value_is_printed(self):
        self.install_security()
        result = self.run_script('--embed-release-metadata-key')
        self.assertEqual(self.calls(), [' '.join(command[1:]) for command in COMMANDS])
        self.assertIn('the patched libmpv is required', result.stderr)   # reached only after both were accepted

    def test_a_missing_item_stops_the_run_with_a_clear_message(self):
        for field, count in [('tmdb', 1), ('opensubtitles', 2)]:
            self.install_security(**{field: 'missing'})
            result = self.run_script('--embed-release-metadata-key')
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('service app.flayer.release.' + field + ' and account flayer', result.stderr)
            self.assertEqual(self.calls(), [' '.join(command[1:]) for command in COMMANDS[:count]])
            self.assertFalse((pathlib.Path(self.scratch.name) / '.Flayer-staging').exists())

    def test_a_malformed_item_stops_the_run_and_is_not_echoed(self):
        for field, description in [('tmdb', 'a TMDB v3 key'), ('opensubtitles', 'an OpenSubtitles application key')]:
            for state in ['malformed', 'nonutf8']:
                self.install_security(**{field: state})
                result = self.run_script('--embed-release-metadata-key')
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('service app.flayer.release.' + field + ' and account flayer', result.stderr)
                self.assertIn('not ' + description, result.stderr)
                self.assertFalse((pathlib.Path(self.scratch.name) / '.Flayer-staging').exists())

    def test_verify_edition_rejects_an_older_embedded_resource_but_accepts_absence_or_a_pair(self):
        fixture = load('flayer_metadata_edition_fixture', 'tests/test_package_edition.py').AppEditionTests('test_matches')
        self.addCleanup(fixture.doCleanups)
        fixture.setUp()
        fixture.info.write_bytes(plistlib.dumps({'FlayerEdition': 'public'}))
        resource = fixture.app / 'Contents' / 'Resources' / 'MetadataKeys.json'
        self.install_security()
        self.assertEqual(self.run_script('--verify-edition', str(fixture.app), 'public').returncode, 0)
        resource.write_text(json.dumps({'format': 1, 'tmdb': KEY}))
        old = self.run_script('--verify-edition', str(fixture.app), 'public')
        self.assertNotEqual(old.returncode, 0)
        self.assertIn('opensubtitles', old.stderr)
        meta.write_resource(resource.parent, KEYS)
        self.assertEqual(self.run_script('--verify-edition', str(fixture.app), 'public').returncode, 0)
        self.assertEqual(self.calls(), [])


if __name__ == '__main__':
    unittest.main()
