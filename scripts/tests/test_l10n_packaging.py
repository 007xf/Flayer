"""Unit tests for scripts/flayer_l10n.py (the per-language lproj folders of the packaged application).

Run: python3 -I scripts/tests/test_l10n_packaging.py
Only temporary directories are used; nothing is packaged.
"""
from __future__ import annotations

import importlib.util
import json
import pathlib
import plistlib
import re
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
SCRIPTS = pathlib.Path(__file__).resolve().parents[1]
REPO = SCRIPTS.parent
spec = importlib.util.spec_from_file_location('flayer_l10n_test', SCRIPTS / 'flayer_l10n.py')
l10n = importlib.util.module_from_spec(spec)
spec.loader.exec_module(l10n)

EXPECTED_ORDER = ['en', 'zh-Hans', 'zh-Hant', 'ja', 'ko', 'es', 'fr', 'de', 'pt-BR', 'ru']
TABLE_CODES = [c for c in EXPECTED_ORDER if c != 'zh-Hans']


def make_table(code: str) -> dict:
    return {'infoPlist': {'影片': code + ' movie', 'NSCameraUsageDescription': code + ' camera'},
            'servicesMenu': {'用 Flayer 打开链接': code + ' open link'},
            'strings': {'确定': code + ' ok'}}


def write_tables(folder: pathlib.Path, codes=TABLE_CODES, tables=None) -> None:
    folder.mkdir(parents=True, exist_ok=True)
    for code in codes:
        table = (tables or {}).get(code) or make_table(code)
        (folder / (code + '.json')).write_text(json.dumps(table, ensure_ascii=False, indent=1), encoding='utf-8')


class LanguageListTests(unittest.TestCase):
    def test_order_is_fixed_and_includes_the_source_language(self):
        with tempfile.TemporaryDirectory() as tmp:
            write_tables(pathlib.Path(tmp))
            self.assertEqual(l10n.languages(pathlib.Path(tmp)), EXPECTED_ORDER)
            self.assertEqual(l10n.bundle_localizations(pathlib.Path(tmp)), EXPECTED_ORDER)

    def test_development_region_is_english(self):
        self.assertEqual(l10n.DEVELOPMENT_REGION, 'en')
        self.assertEqual(l10n.SOURCE_LANGUAGE, 'zh-Hans')

    def test_missing_table_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            write_tables(pathlib.Path(tmp), [c for c in TABLE_CODES if c != 'ru'])
            with self.assertRaisesRegex(l10n.LocalizationError, 'ru.json'):
                l10n.languages(pathlib.Path(tmp))

    def test_unknown_table_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            write_tables(pathlib.Path(tmp), TABLE_CODES + ['it'])
            with self.assertRaisesRegex(l10n.LocalizationError, 'unknown languages: it'):
                l10n.languages(pathlib.Path(tmp))

    def test_a_source_language_table_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            write_tables(pathlib.Path(tmp), TABLE_CODES + ['zh-Hans'])
            with self.assertRaises(l10n.LocalizationError):
                l10n.languages(pathlib.Path(tmp))

    def test_real_tree_has_the_ten_languages(self):
        self.assertEqual(l10n.languages(REPO / l10n.TABLE_DIRECTORY), EXPECTED_ORDER)


class ValidationTests(unittest.TestCase):
    def tables(self):
        return {c: make_table(c) for c in TABLE_CODES}

    def test_complete_tables_pass(self):
        l10n.validate(self.tables())

    def test_missing_info_plist_key_fails(self):
        tables = self.tables()
        del tables['de']['infoPlist']['NSCameraUsageDescription']
        with self.assertRaisesRegex(l10n.LocalizationError, r"de.json lacks infoPlist key 'NSCameraUsageDescription'"):
            l10n.validate(tables)

    def test_missing_services_menu_key_fails(self):
        tables = self.tables()
        tables['ja']['servicesMenu'] = {}
        with self.assertRaisesRegex(l10n.LocalizationError, 'ja.json lacks servicesMenu key'):
            l10n.validate(tables)

    def test_empty_value_fails(self):
        tables = self.tables()
        tables['ko']['infoPlist']['影片'] = '  '
        with self.assertRaisesRegex(l10n.LocalizationError, 'ko.json has an empty'):
            l10n.validate(tables)

    def test_missing_section_fails(self):
        tables = self.tables()
        del tables['fr']['strings']
        with self.assertRaisesRegex(l10n.LocalizationError, 'fr.json has no "strings" section'):
            l10n.validate(tables)

    def test_the_optional_catalog_section_is_accepted_in_non_english_tables(self):
        tables = self.tables()
        tables['de']['catalog'] = {'播放': 'Wiedergabe'}
        l10n.validate(tables)

    def test_a_catalog_section_in_english_is_refused(self):
        tables = self.tables()
        tables['en']['catalog'] = {'播放': 'Play'}
        with self.assertRaisesRegex(l10n.LocalizationError, 'en.json has a "catalog" section'):
            l10n.validate(tables)

    def test_any_other_unknown_section_is_refused(self):
        tables = self.tables()
        tables['ja']['extras'] = {'a': 'b'}
        with self.assertRaisesRegex(l10n.LocalizationError, 'ja.json has an unknown section "extras"'):
            l10n.validate(tables)

    def test_an_empty_catalog_value_or_a_non_table_catalog_is_refused(self):
        tables = self.tables()
        tables['ko']['catalog'] = {'播放': ' '}
        with self.assertRaisesRegex(l10n.LocalizationError, 'ko.json has an empty or non-text value for catalog key'):
            l10n.validate(tables)
        tables = self.tables()
        tables['ru']['catalog'] = ['x']
        with self.assertRaisesRegex(l10n.LocalizationError, 'ru.json "catalog" is not a table'):
            l10n.validate(tables)

    def test_the_catalog_section_does_not_change_the_lproj_files(self):
        tables = self.tables()
        before = l10n.lproj_tables('de', tables)
        tables['de']['catalog'] = {'播放': 'Wiedergabe'}
        self.assertEqual(l10n.lproj_tables('de', tables), before)

    def test_every_problem_is_listed(self):
        tables = self.tables()
        del tables['es']['infoPlist']['影片']
        del tables['ru']['servicesMenu']['用 Flayer 打开链接']
        with self.assertRaises(l10n.LocalizationError) as raised:
            l10n.validate(tables)
        self.assertIn('es.json', str(raised.exception))
        self.assertIn('ru.json', str(raised.exception))

    def test_real_tables_are_complete(self):
        tables = l10n.load_tables(REPO / l10n.TABLE_DIRECTORY)
        l10n.validate(tables)


class LprojTests(unittest.TestCase):
    def build(self, tmp):
        table_dir = pathlib.Path(tmp) / 'tables'
        write_tables(table_dir)
        resources = pathlib.Path(tmp) / 'Resources'
        resources.mkdir()
        tables = l10n.load_tables(table_dir)
        for code in l10n.languages(table_dir):
            l10n.write_lproj(resources, code, tables)
        return resources, tables

    def read(self, path):
        with path.open('rb') as f:
            return plistlib.load(f)

    def test_one_lproj_per_language_with_the_same_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            resources, _ = self.build(tmp)
            folders = sorted(p.name for p in resources.glob('*.lproj'))
            self.assertEqual(folders, sorted(c + '.lproj' for c in EXPECTED_ORDER))
            for folder in resources.glob('*.lproj'):
                self.assertEqual(sorted(p.name for p in folder.iterdir()), ['InfoPlist.strings', 'Localizable.strings', 'ServicesMenu.strings'])

    def test_content_comes_from_the_language_table(self):
        with tempfile.TemporaryDirectory() as tmp:
            resources, _ = self.build(tmp)
            for code in TABLE_CODES:
                folder = resources / (code + '.lproj')
                self.assertEqual(self.read(folder / 'InfoPlist.strings')['影片'], code + ' movie')
                self.assertEqual(self.read(folder / 'ServicesMenu.strings'), {'用 Flayer 打开链接': code + ' open link'})
                self.assertEqual(self.read(folder / 'Localizable.strings'), {'确定': code + ' ok'})

    def test_source_language_lproj_stays_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            resources, _ = self.build(tmp)
            for name in ('InfoPlist', 'Localizable', 'ServicesMenu'):
                self.assertEqual(self.read(resources / 'zh-Hans.lproj' / (name + '.strings')), {})

    def test_escaping_round_trips_for_every_script(self):
        values = {
            'ja': '「再生後の動作」で設定した\nカウントダウン',
            'ru': 'Открыть ссылку в «Flayer»\\n',
            'de': 'He said "yes" and \\ left\tnow\r\nline',
            'ko': '‘열기’ "따옴표" \\',
        }
        with tempfile.TemporaryDirectory() as tmp:
            table_dir = pathlib.Path(tmp) / 'tables'
            tables = {c: make_table(c) for c in TABLE_CODES}
            for code, value in values.items():
                tables[code]['infoPlist']['NSCameraUsageDescription'] = value
                tables[code]['servicesMenu']['用 Flayer 打开链接'] = value
            write_tables(table_dir, tables=tables)
            loaded = l10n.load_tables(table_dir)
            resources = pathlib.Path(tmp) / 'Resources'
            resources.mkdir()
            for code, value in values.items():
                l10n.write_lproj(resources, code, loaded)
                folder = resources / (code + '.lproj')
                self.assertEqual(self.read(folder / 'InfoPlist.strings')['NSCameraUsageDescription'], value)
                self.assertEqual(self.read(folder / 'ServicesMenu.strings')['用 Flayer 打开链接'], value)

    def test_real_tables_round_trip_through_the_lproj_files(self):
        table_dir = REPO / l10n.TABLE_DIRECTORY
        tables = l10n.load_tables(table_dir)
        with tempfile.TemporaryDirectory() as tmp:
            resources = pathlib.Path(tmp)
            for code in l10n.languages(table_dir):
                l10n.write_lproj(resources, code, tables)
            for code in TABLE_CODES:
                folder = resources / (code + '.lproj')
                for section, name in l10n.SECTION_FILES:
                    self.assertEqual(self.read(folder / (name + '.strings')), tables[code][section], (code, name))


class PackagerWiringTests(unittest.TestCase):
    """package-flayer.py is a script, not a module: check its source for the wiring."""

    source = (SCRIPTS / 'package-flayer.py').read_text(encoding='utf-8')

    def test_cfbundlelocalizations_come_from_the_tables(self):
        self.assertIn("'CFBundleLocalizations': flayer_l10n.bundle_localizations(", self.source)
        self.assertNotIn("'CFBundleLocalizations': ['en'", self.source)

    def test_development_region_stays_english(self):
        self.assertIn("'CFBundleDevelopmentRegion': 'en'", self.source)

    def test_no_hard_coded_language_pair_is_left(self):
        self.assertIsNone(re.search(r"\('zh-Hans', \{'Localizable'", self.source))

    def test_the_minimum_system_is_checked_per_document_and_language(self):
        """The English phrase must be in README.md and the Chinese phrase in README.zh-CN.md; either missing stops the build."""
        import ast, pathlib, tempfile
        tree = ast.parse(self.source)
        node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == 'readme_minimum_problems')
        scope = {'pathlib': pathlib}
        exec(compile(ast.Module([node], []), 'package-flayer.py', 'exec'), scope)
        check = scope['readme_minimum_problems']
        english, chinese = 'The app needs macOS 15.0 or later.', '应用需要 macOS 15.0 及以上。'

        def folder(files):
            directory = tempfile.TemporaryDirectory()
            self.addCleanup(directory.cleanup)
            for name, text in files.items(): (pathlib.Path(directory.name) / name).write_text(text, encoding='utf-8')
            return pathlib.Path(directory.name)
        both = {'README.md': english, 'README.zh-CN.md': chinese}
        self.assertEqual(check(folder(both), '15.0'), [])
        self.assertEqual(len(check(folder({**both, 'README.md': 'nothing'}), '15.0')), 1)
        self.assertEqual(len(check(folder({**both, 'README.zh-CN.md': 'nothing'}), '15.0')), 1)
        # The Chinese phrase in README.md does not stand in for the one in README.zh-CN.md, nor the English one in the other file.
        self.assertEqual(len(check(folder({'README.md': english + chinese, 'README.zh-CN.md': english}), '15.0')), 1)
        self.assertEqual(len(check(folder({'README.md': chinese, 'README.zh-CN.md': chinese}), '15.0')), 1)
        # A tree with a single README.md (the full tree) needs both phrases in it.
        self.assertEqual(check(folder({'README.md': english + chinese}), '15.0'), [])
        self.assertEqual(len(check(folder({'README.md': english}), '15.0')), 1)
        self.assertIn("readme_problems = readme_minimum_problems(root, minimum_system)", self.source)


if __name__ == '__main__':
    unittest.main()
