#!/usr/bin/env python3
"""Merge task-owned docs/l10n-fragments/*.json into the nine existing language tables.

Format: {"entries": [{"key": "简体源串", "translations": {"en": "...", ...}}]}.
--init NAME creates an empty fragment without overwriting; --check validates and
reports pending keys without writing; --apply appends pending keys sorted by key.
Retaining a fully applied, identical fragment is OK. Conflicting keys never overwrite.
Requires POSIX for the cooperative writer lock. No network, home, or Git access.
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import runpy
import stat
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BLOCK = runpy.run_path(str(Path(__file__).resolve().with_name("flayer_l10n_block.py")))
LANGUAGES = tuple(BLOCK["LANGUAGES"])
TABLES = Path("Sources/Flayer/Resources/Localization")
FRAGMENTS = Path("docs/l10n-fragments")
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}")


# Scan %% as one token so its second percent cannot start a conversion.
# Object placeholders match FlayerL10n.placeholderCount (%@ and %<1-based>$@ only;
# no flags, width, precision, length modifiers, or leading-zero slots).
OBJECT_DIRECTIVE = re.compile(r"%(?:(?P<slot>[1-9][0-9]*)\$)?(?P<kind>@)")

# C/numeric printf conversions (no space flag ' ' so plain prose like "100% done"
# is not misread as a conversion). Width/precision constants take no arguments; * takes one.
NUMERIC_DIRECTIVE = re.compile(
    r"%(?:(?P<slot>[1-9][0-9]*)\$)?[-+#0']*"
    r"(?:[1-9][0-9]*|(?P<width>\*)(?:(?P<width_slot>[1-9][0-9]*)\$)?)?"
    r"(?:\.(?:[0-9]*|(?P<precision>\*)(?:(?P<precision_slot>[1-9][0-9]*)\$)?))?"
    r"(?P<kind>(?:hh|ll|[hlqLztj])?[dDiuUxXoOfFeEgGcCsSpaA])"
)

# Malformed or unsupported explicit directive in otherwise unparameterized text
# (e.g. %0$@, %01$@, %-@, %10@, %l@, %.2@, %n, %*, %z, % d).
MALFORMED_DIRECTIVE = re.compile(
    r"%(?:"
    r"[0-9]+\$"
    r"|[-+#0']*0[0-9]*\$"
    r"|[-+#0']*(?:[0-9]+|\*)(?:\.(?:[0-9]*|\*))?(?:hh|ll|[hlqLztj])?@"
    r"|[-+#0']+\.(?:[0-9]*|\*)(?:hh|ll|[hlqLztj])?@"
    r"|[-+#0']+(?:hh|ll|[hlqLztj])?@"
    r"|\.(?:[0-9]*|\*)(?:hh|ll|[hlqLztj])?@"
    r"|(?:hh|ll|[hlqLztj])@"
    r"|[-+#0'.]*(?:[0-9]+|\*)?(?:\.(?:[0-9]*|\*))?(?:hh|ll|[hlqLztj])?n"
    r"|[-+#0'.]*\*"
    r"|(?:hh|ll|[hlqLztj])(?![A-Za-z])"
    r"|[-+#0']* [-+#0']*(?:hh|ll|[hlqLztj])?[dDiuUxXoOfFeEgGcCsSpA@](?![A-Za-z])"
    r")"
)


def runtime_object_placeholder_count(text):
    """Mirror Sources/Flayer/Core/FlayerL10n.swift placeholderCount(_:) exactly."""
    count = 0
    index = 0
    length = len(text)
    while index < length:
        if text[index] != "%":
            index += 1
            continue
        nxt = index + 1
        if nxt >= length:
            break
        if text[nxt] == "%":
            index = nxt + 1
            continue
        while nxt < length and (text[nxt].isnumeric() or text[nxt] == "$"):
            nxt += 1
        if nxt < length and text[nxt] == "@":
            count += 1
        index = nxt + 1 if nxt < length else nxt
    return count


def placeholder_signature(text, *, strict=False):
    """Conversion (including length) for each one-based argument, in call order.

    In any parameterized format string (when ``strict=True`` or when any valid
    placeholder is present), every ``%`` must be either ``%%`` or a supported
    ``OBJECT_DIRECTIVE`` / ``NUMERIC_DIRECTIVE``; bare ``%`` or unsupported
    directives raise ``ValueError``. Plain unparameterized strings with ordinary
    percentages (e.g. ``"100% complete"``) return ``()`` unless they contain a
    malformed explicit directive (e.g. ``%-@``, ``%10@``, ``%0$@``, ``%z``).
    """
    slots = {}
    numbered = None
    first_bare = None

    def add(raw_slot, kind):
        nonlocal numbered
        explicit = raw_slot is not None
        if numbered is not None and numbered != explicit:
            raise ValueError("mixed numbered and sequential placeholders")
        numbered = explicit
        slot = raw_slot if explicit else str(len(slots) + 1)
        if slot in slots:
            raise ValueError(f"repeated placeholder slot {slot}")
        slots[slot] = kind

    pos = 0
    while (pos := text.find("%", pos)) != -1:
        if text.startswith("%%", pos):
            pos += 2
            continue
        directive = OBJECT_DIRECTIVE.match(text, pos) or NUMERIC_DIRECTIVE.match(text, pos)
        if directive is None:
            snippet = text[pos:pos + 8]
            if strict:
                raise ValueError(f"unescaped '%' or unsupported placeholder near {snippet!r}")
            if MALFORMED_DIRECTIVE.match(text, pos):
                raise ValueError(f"unsupported placeholder near {snippet!r}")
            if first_bare is None:
                first_bare = snippet
            pos += 1
            continue
        pos = directive.end()
        groups = directive.groupdict()
        for field in ("width", "precision"):
            if groups.get(field):
                add(groups.get(field + "_slot"), "*" + field)
        add(groups["slot"], groups["kind"])

    try:
        signature = tuple(slots[str(i)] for i in range(1, len(slots) + 1))
    except KeyError as exc:
        raise ValueError("placeholder slots must be consecutive starting at 1") from exc

    if signature and first_bare is not None:
        raise ValueError(f"unescaped '%' or unsupported placeholder near {first_bare!r}")
    return signature


def check_placeholders(key, value, label):
    try:
        expected = placeholder_signature(key)
        actual = placeholder_signature(value, strict=bool(expected))
        if expected != actual:
            raise ValueError(f"placeholder slots differ: expected {expected}, got {actual}")
        if expected and all(kind == "@" for kind in expected):
            if runtime_object_placeholder_count(key) != len(expected):
                raise ValueError("source placeholder count differs from FlayerL10n runtime")
            if runtime_object_placeholder_count(value) != len(actual):
                raise ValueError("translation placeholder count differs from FlayerL10n runtime")
    except ValueError as exc:
        raise ValueError(f"{label}: {key!r}: {exc}") from exc


def checked(root, relative):
    path = root / relative
    if path.resolve() != path:
        raise ValueError(f"refusing symlink: {relative}")
    return path


def strict_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate key {key!r}")
        result[key] = value
    return result


def parse(raw, path):
    def invalid_constant(token):
        raise ValueError(f"invalid JSON constant {token}")
    try:
        return json.loads(raw, object_pairs_hook=strict_object, parse_constant=invalid_constant)
    except ValueError as exc:
        raise ValueError(f"{path}: {exc}") from exc


def read_entries(root):
    folder = checked(root, FRAGMENTS)
    entries = {}
    if not folder.exists():
        return entries
    if not folder.is_dir():
        raise ValueError(f"{FRAGMENTS} is not a directory")
    for path in sorted(folder.glob("*.json")):
        checked(root, path.relative_to(root))
        if not path.is_file():
            raise ValueError(f"not a regular fragment: {path.name}")
        fragment = parse(path.read_bytes().decode("utf-8"), path.name)
        if not isinstance(fragment, dict) or set(fragment) != {"entries"} or not isinstance(fragment["entries"], list):
            raise ValueError(f"{path.name}: expected an entries array")
        for index, entry in enumerate(fragment["entries"], 1):
            label = f"{path.name}: entry {index}"
            if not isinstance(entry, dict) or set(entry) != {"key", "translations"}:
                raise ValueError(f"{label}: expected key and translations")
            key, values = entry["key"], entry["translations"]
            if not isinstance(key, str) or not key.strip():
                raise ValueError(f"{label}: key must be nonempty text")
            key.encode("utf-8")
            if key in entries:
                raise ValueError(f"{label}: duplicate fragment key {key!r}")
            if not isinstance(values, dict) or set(values) != set(LANGUAGES):
                raise ValueError(f"{label}: expected translations for exactly {', '.join(LANGUAGES)}")
            for lang, value in values.items():
                if not isinstance(value, str) or not value.strip():
                    raise ValueError(f"{label}: {lang} translation is not nonempty text")
                value.encode("utf-8")
                if lang not in ("en", "zh-Hant") and value == key:
                    raise ValueError(f"{label}: {lang} translation equals its source")
                check_placeholders(key, value, f"{label}: {lang}")
            entries[key] = values
    return entries


def append_strings(text, rows):
    """Locate the real top-level section using the JSON decoder, not a text marker."""
    decoder = json.JSONDecoder()
    white = re.compile(r"[ \t\r\n]*")
    skip = lambda n: white.match(text, n).end()
    pos = skip(skip(0) + 1)
    while text[pos] != "}":
        key, end = decoder.raw_decode(text, pos)
        begin = skip(skip(end) + 1)
        _, end = decoder.raw_decode(text, begin)
        if key == "strings":
            # All values are strings, so trailing JSON whitespace follows the
            # final value (or the opening brace). Preserve it, like every old byte.
            last = len(text[:end - 1].rstrip(" \t\r\n"))
            first = skip(begin + 1)
            nonempty = text[first] != "}"
            spacing = text[begin + 1:first]
            if "\n" in spacing:
                newline = "\r\n" if "\r\n" in spacing else "\n"
                indent = spacing.rsplit("\n", 1)[1]
                if not nonempty:
                    indent += " "
                sep = newline + indent
            else:
                sep = spacing if nonempty else ""
            dump = lambda s: json.dumps(s, ensure_ascii=False)
            added = ("," + sep).join(f"{dump(k)}: {dump(v)}" for k, v in rows)
            return text[:last] + ("," if nonempty else "") + sep + added + text[last:]
        pos = skip(end)
        if text[pos] == "}":
            break
        pos = skip(pos + 1)
    raise ValueError('missing top-level "strings"')


def plan(root, entries):
    original, sections = {}, {}
    for lang in LANGUAGES:
        path = checked(root, TABLES / (lang + ".json"))
        if not path.is_file():
            raise ValueError(f"{path.name} missing or not a regular table")
        raw = path.read_bytes()
        table = parse(raw.decode("utf-8"), path.name)
        if not isinstance(table, dict) or not isinstance(table.get("strings"), dict):
            raise ValueError(f"{path.name}: missing strings object")
        section = table["strings"]
        for key, value in section.items():
            if not isinstance(value, str):
                raise ValueError(f"{path.name}: invalid translation for {key!r}")
            check_placeholders(key, value, path.name)
        if sections and section.keys() != sections["en"].keys():
            raise ValueError(f"{path.name}: strings keys differ from en.json")
        original[path] = raw
        sections[lang] = section
    new = []
    for key in sorted(entries):
        if key not in sections["en"]:
            new.append(key)
        elif any(sections[lang][key] != entries[key][lang] for lang in LANGUAGES):
            raise ValueError(f"conflict with existing translation of {key!r}")
    changes = {}
    if new:
        for path, before in original.items():
            rows = [(key, entries[key][path.stem]) for key in new]
            text = before.decode("utf-8")
            updated = append_strings(text, rows)
            expected = json.loads(text)
            expected["strings"].update(rows)
            if parse(updated, path.name) != expected:
                raise ValueError(f"{path.name}: proposed insertion did not validate")
            changes[path] = before, updated.encode("utf-8")
    return changes, len(new)


def apply_changes(changes):
    if not changes:
        return
    # Same-volume staging, permission preservation, rollback on ordinary errors.
    # Nine renames cannot form a single crash-atomic filesystem transaction.
    folder = next(iter(changes)).parent
    with tempfile.TemporaryDirectory(prefix=".fragment-", dir=folder) as tmp:
        tmp = Path(tmp)
        for path, (before, after) in changes.items():
            for suffix, value in ((".old", before), (".new", after)):
                staged = tmp / (path.name + suffix)
                staged.write_bytes(value)
                staged.chmod(stat.S_IMODE(path.stat().st_mode))
        published = []
        try:
            for path, (before, _) in changes.items():
                if path.is_symlink() or path.read_bytes() != before:
                    raise ValueError(f"{path.name}: changed during apply; retry")
                os.replace(tmp / (path.name + ".new"), path)
                published.append(path)
        except BaseException:
            for path in reversed(published):
                os.replace(tmp / (path.name + ".old"), path)
            raise


def run(args):
    if args.init is not None:
        if not NAME.fullmatch(args.init):
            raise ValueError("name must be 1–64 ASCII letters/digits, hyphens or underscores, starting with a letter/digit")
        path = checked(ROOT, FRAGMENTS / (args.init + ".json"))
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("x", encoding="utf-8") as file:
            file.write('{\n  "entries": []\n}\n')
        print(f"created {path.relative_to(ROOT)}")
        return
    # Concurrent invocations in this checkout share the table-directory lock.
    fd = os.open(checked(ROOT, TABLES), os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX if args.apply else fcntl.LOCK_SH)
        entries = read_entries(ROOT)
        changes, pending = plan(ROOT, entries)
        if args.apply:
            apply_changes(changes)
        action = "appended" if args.apply else "pending"
        print(f"verified {len(entries)} fragment keys; {action}: {pending}")
    finally:
        os.close(fd)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument("--init", metavar="NAME")
    modes.add_argument("--check", action="store_true")
    modes.add_argument("--apply", action="store_true")
    try:
        run(parser.parse_args())
    except (ValueError, OSError) as exc:
        parser.exit(1, f"fragment refused: {exc}\n")


if __name__ == "__main__":
    main()
