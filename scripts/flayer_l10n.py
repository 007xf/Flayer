"""Interface-language tables for the packaged application (spec rule L4).

Pure functions, loaded by path by scripts/package-flayer.py and by the tests. Nothing here reads the network or the user's home.

The language list is derived from the table files in Sources/Flayer/Resources/Localization (<code>.json) plus the source language
zh-Hans, which has no table. CANONICAL_ORDER only fixes the order and the set of codes that may exist; a table file with another
name, or a missing table of a listed language, is an error, so the list cannot drift from the files unnoticed.
"""
from __future__ import annotations

import json
import pathlib
import plistlib

SOURCE_LANGUAGE = 'zh-Hans'
DEVELOPMENT_REGION = 'en'
# Order of CFBundleLocalizations and of the lproj folders.
CANONICAL_ORDER = ['en', 'zh-Hans', 'zh-Hant', 'ja', 'ko', 'es', 'fr', 'de', 'pt-BR', 'ru']
TABLE_DIRECTORY = 'Sources/Flayer/Resources/Localization'
# Sections every table has; the strings files written for a language, by section.
SECTION_FILES = (('strings', 'Localizable'), ('infoPlist', 'InfoPlist'), ('servicesMenu', 'ServicesMenu'))
# An optional fourth section of the non-English tables: command names of the catalog (cleaned Chinese title or crumb -> text).
CATALOG_SECTION = 'catalog'
# A missing key in these sections stops the packaging (the system reads them without Flayer's own lookup chain).
REQUIRED_SECTIONS = ('infoPlist', 'servicesMenu')


class LocalizationError(Exception):
    pass


def table_codes(table_dir: pathlib.Path) -> list[str]:
    """Language codes of the <code>.json files in table_dir, in canonical order."""
    found = sorted(p.stem for p in table_dir.glob('*.json'))
    unknown = [c for c in found if c not in CANONICAL_ORDER or c == SOURCE_LANGUAGE]
    if unknown:
        raise LocalizationError('localization tables for unknown languages: ' + ', '.join(unknown))
    missing = [c for c in CANONICAL_ORDER if c != SOURCE_LANGUAGE and c not in found]
    if missing:
        raise LocalizationError('localization tables missing: ' + ', '.join(m + '.json' for m in missing))
    return [c for c in CANONICAL_ORDER if c in found]


def languages(table_dir: pathlib.Path) -> list[str]:
    """Every packaged language: the tables present plus the source language, in canonical order."""
    present = set(table_codes(table_dir)) | {SOURCE_LANGUAGE}
    return [c for c in CANONICAL_ORDER if c in present]


def load_tables(table_dir: pathlib.Path) -> dict[str, dict]:
    """code -> table, for every language that has a table (all but the source language)."""
    tables = {}
    for code in table_codes(table_dir):
        tables[code] = json.loads((table_dir / (code + '.json')).read_text(encoding='utf-8'))
    return tables


def validate(tables: dict[str, dict]) -> None:
    """Fail with one message that lists every problem."""
    if DEVELOPMENT_REGION not in tables:
        raise LocalizationError('the development-region table en.json is missing')
    english = tables[DEVELOPMENT_REGION]
    problems = []
    for code, table in tables.items():
        shaped = True
        for section, _ in SECTION_FILES:
            if not isinstance(table.get(section), dict):
                problems.append(f'{code}.json has no "{section}" section')
                shaped = False
        known = {section for section, _ in SECTION_FILES}
        for section in table:
            if section == CATALOG_SECTION:
                if code == DEVELOPMENT_REGION:
                    problems.append(f'{code}.json has a "{CATALOG_SECTION}" section (English uses the catalog\'s own names)')
            elif section not in known:
                problems.append(f'{code}.json has an unknown section "{section}"')
        if isinstance(table.get(CATALOG_SECTION), dict):
            for key, value in table[CATALOG_SECTION].items():
                if not isinstance(value, str) or not value.strip():
                    problems.append(f'{code}.json has an empty or non-text value for catalog key {key!r}')
        elif CATALOG_SECTION in table:
            problems.append(f'{code}.json "{CATALOG_SECTION}" is not a table')
        if not shaped:
            continue
        for section in REQUIRED_SECTIONS:
            for key in english[section]:
                if key not in table[section]:
                    problems.append(f'{code}.json lacks {section} key {key!r}')
            for key, value in table[section].items():
                if not isinstance(value, str) or not value.strip():
                    problems.append(f'{code}.json has an empty or non-text value for {section} key {key!r}')
    if problems:
        raise LocalizationError('localization tables are incomplete:\n  ' + '\n  '.join(problems))


def bundle_localizations(table_dir: pathlib.Path) -> list[str]:
    """The CFBundleLocalizations value."""
    return languages(table_dir)


def lproj_tables(code: str, tables: dict[str, dict]) -> dict[str, dict]:
    """The .strings tables of <code>.lproj: the language's own sections, empty ones for the source language."""
    if code == SOURCE_LANGUAGE:
        return {name: {} for _, name in SECTION_FILES}
    return {name: dict(tables[code][section]) for section, name in SECTION_FILES}


def write_lproj(resources: pathlib.Path, code: str, tables: dict[str, dict]) -> list[pathlib.Path]:
    """Write <code>.lproj with binary-plist .strings files (the format the packaging has always used); returns the files."""
    folder = resources / (code + '.lproj')
    folder.mkdir(parents=True, exist_ok=True)
    written = []
    for name, table in lproj_tables(code, tables).items():
        path = folder / (name + '.strings')
        with path.open('wb') as f:
            plistlib.dump(table, f, fmt=plistlib.FMT_BINARY, sort_keys=True)
        written.append(path)
    return written
