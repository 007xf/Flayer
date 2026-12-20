#!/usr/bin/env python3
"""Appends a task's block of new interface texts to the nine localization tables, and checks the tables.

    python3 scripts/flayer_l10n_block.py append <list.tsv>
    python3 scripts/flayer_l10n_block.py check

The tables are Sources/Flayer/Resources/Localization/{en,zh-Hant,ja,ko,es,fr,de,pt-BR,ru}.json. A list is a UTF-8 tab-separated file,
one text per line; its columns are the Chinese source text (the table key), then en, zh-Hant, ja, ko, es, fr, de, pt-BR, ru. A first line
that starts with "key" is a header and is skipped; columns after the tenth are notes and are ignored.

append  Adds the keys that are not yet in the tables, in the order of the list, as one block at the end of the "strings" object of every
        table. The tables are edited as text (the comma of the old last line is added, the indentation is kept, nothing else is
        re-serialised). A key that is already in en.json is left out and its row is not compared. A list is refused as a whole, and
        nothing is written, when a row has fewer than ten columns or an empty cell, repeats a key, has a value of a non-English language
        that equals the Chinese key (zh-Hant may: many words are written the same), or has placeholders that differ from the key's; or when a key is in some tables and not in all.
check   Fails (exit status 1) when a table cannot be parsed, has a repeated key in any of its objects, when the nine "strings" objects do
        not have the same keys, or when a value's placeholders differ from its key's. It prints each problem, and "ok" when there is none.

Nothing here reads the network or the user's home.
"""
from __future__ import annotations

import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
TABLES = ROOT / 'Sources' / 'Flayer' / 'Resources' / 'Localization'
LANGUAGES = ['en', 'zh-Hant', 'ja', 'ko', 'es', 'fr', 'de', 'pt-BR', 'ru']
SECTION = 'strings'
# A conversion: %@, %d, %1$@, %ld, %.1f ... but not the literal %%.
PLACEHOLDER = re.compile(r'%(?!%)(?:\d+\$)?[-+#0]*\d*(?:\.\d+)?(?:hh|h|ll|l|q|L|z|t|j)?[@dDiuUxXoOfFeEgGcCsSpaA]')


class BlockError(Exception):
    pass


def table_path(code: str) -> pathlib.Path:
    return TABLES / (code + '.json')


def parse_checked(path: pathlib.Path) -> tuple[dict, list[str]]:
    """The parsed table and the repeated keys of any of its objects."""
    repeated: list[str] = []

    def hook(pairs):
        seen: set[str] = set()
        for key, _ in pairs:
            if key in seen:
                repeated.append(key)
            seen.add(key)
        return dict(pairs)

    data = json.loads(path.read_text(encoding='utf-8'), object_pairs_hook=hook)
    return data, repeated


def placeholders(text: str) -> int:
    """How many values a text takes (the literal %% does not count)."""
    return len(PLACEHOLDER.findall(text))


def placeholder_problem(key: str, value: str) -> str | None:
    return None if placeholders(key) == placeholders(value) else f'placeholders of {value!r} differ from the key {key!r}'


def check() -> list[str]:
    problems: list[str] = []
    strings: dict[str, dict] = {}
    for code in LANGUAGES:
        path = table_path(code)
        try:
            data, repeated = parse_checked(path)
        except (OSError, ValueError) as error:
            problems.append(f'{code}.json cannot be parsed: {error}')
            continue
        for key in sorted(set(repeated)):
            problems.append(f'{code}.json repeats the key {key!r}')
        section = data.get(SECTION)
        if not isinstance(section, dict):
            problems.append(f'{code}.json has no "{SECTION}" object')
            continue
        strings[code] = section
    english = strings.get('en')
    if english is None:
        return problems
    for code, section in strings.items():
        for key in sorted(set(english) - set(section)):
            problems.append(f'{code}.json lacks the key {key!r}')
        for key in sorted(set(section) - set(english)):
            problems.append(f'{code}.json has the key {key!r} that en.json lacks')
        for key, value in section.items():
            if not isinstance(value, str):
                problems.append(f'{code}.json: the value of {key!r} is not text')
            elif (problem := placeholder_problem(key, value)) is not None:
                problems.append(f'{code}.json: {problem}')
    return problems


def read_list(path: pathlib.Path) -> list[list[str]]:
    rows = []
    for number, line in enumerate(path.read_text(encoding='utf-8').splitlines(), start=1):
        if not line.strip():
            continue
        cells = line.split('\t')
        if number == 1 and cells[0] == 'key':
            continue
        rows.append(cells)
    return rows


def append(list_path: pathlib.Path) -> list[str]:
    """Appends the new keys of the list to the nine tables; returns the keys added."""
    rows = read_list(list_path)
    tables: dict[str, dict] = {}
    for code in LANGUAGES:
        data, repeated = parse_checked(table_path(code))
        if repeated:
            raise BlockError(f'{code}.json repeats keys; run "check" first')
        tables[code] = data[SECTION]
    problems: list[str] = []
    fresh: list[list[str]] = []
    seen: set[str] = set()
    for cells in rows:
        key = cells[0]
        if key in seen:
            problems.append(f'the list repeats the key {key!r}')
            continue
        seen.add(key)
        present = [code for code in LANGUAGES if key in tables[code]]
        if present == LANGUAGES:
            continue
        if present:
            problems.append(f'{key!r} is in {", ".join(present)} but not in every table')
            continue
        if len(cells) < 1 + len(LANGUAGES) or any(not cell.strip() for cell in cells[:1 + len(LANGUAGES)]):
            problems.append(f'{key!r} has an empty or missing cell')
            continue
        for code, value in zip(LANGUAGES, cells[1:1 + len(LANGUAGES)]):
            if code not in ('en', 'zh-Hant') and value == key:
                problems.append(f'{key!r}: the {code} value equals the Chinese text')
            if (problem := placeholder_problem(key, value)) is not None:
                problems.append(f'{code}: {problem}')
        fresh.append(cells)
    if problems:
        raise BlockError('\n'.join(problems))
    if not fresh:
        return []
    for index, code in enumerate(LANGUAGES):
        lines = table_path(code).read_text(encoding='utf-8').split('\n')
        start = next((i for i, line in enumerate(lines) if line == f' "{SECTION}": {{'), None)
        if start is None:
            raise BlockError(f'{code}.json: the "{SECTION}" object was not found')
        end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith(' }')), None)
        if end is None or end == start + 1:
            raise BlockError(f'{code}.json: the end of the "{SECTION}" object was not found')
        last = end - 1
        if not lines[last].startswith('  "'):
            raise BlockError(f'{code}.json: unexpected last line of "{SECTION}"')
        if not lines[last].endswith(','):
            lines[last] += ','
        added = [f'  {json.dumps(cells[0], ensure_ascii=False)}: {json.dumps(cells[1 + index], ensure_ascii=False)},' for cells in fresh]
        added[-1] = added[-1][:-1]
        lines[end:end] = added
        table_path(code).write_text('\n'.join(lines), encoding='utf-8')
    return [cells[0] for cells in fresh]


def main(argv: list[str]) -> int:
    if len(argv) == 2 and argv[0] == 'append':
        try:
            added = append(pathlib.Path(argv[1]))
        except (BlockError, OSError) as error:
            print(f'append refused: {error}', file=sys.stderr)
            return 1
        print(f'appended {len(added)} keys')
        return 0
    if argv == ['check']:
        problems = check()
        if problems:
            for problem in problems:
                print(problem, file=sys.stderr)
            return 1
        print('ok')
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
