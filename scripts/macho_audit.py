#!/usr/bin/env python3
"""Static checks of Mach-O files for the claimed minimum macOS and for imports of newer system APIs.

Used by scripts/fetch-runtime-libraries.py, scripts/package-flayer.py and scripts/verify-portable-bundle.py; it can also be
run directly:

  python3 scripts/macho_audit.py inventory --root DIR [--claim 15.0]
      reads the minimum macOS and the architecture of every Mach-O file below DIR and fails when one is not arm64 or
      requires more than the claim.
  python3 scripts/macho_audit.py imports --binary FILE [--binary FILE ...] [--sdk SDK] [--claim 15.0]
      lists the system libraries a binary links and checks its imported system symbols against the availability
      annotations in the SDK headers: a strong import of an API introduced after the claim is a violation.

What the import check proves and what it does not is written down in docs/BUILD.md ("Static check for older systems").
Short version: it proves that no C or Objective-C symbol that the SDK headers mark as introduced after the claim is imported
strongly (a strong import of a missing symbol makes dyld refuse to load the file). It cannot prove anything about Swift
symbols (mangled names have no header), Objective-C methods and selectors (resolved at run time), symbols that the headers
do not annotate, behaviour, or whether the files run on an older system. Nothing here was run on an older system.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import subprocess
import sys

sys.dont_write_bytecode = True

MACHO_THIN_64 = b"\xcf\xfa\xed\xfe"
CPU_NAMES = {0x0100000C: "arm64", 0x01000007: "x86_64", 0x0200000C: "arm64_32"}


class AuditError(Exception):
    pass


# ------------------------------------------------------------------------------------------------ pure helpers
def parse_version(text: str) -> tuple:
    if not re.fullmatch(r"\d+(\.\d+){0,2}", text or ""):
        raise AuditError("not a version: %r" % (text,))
    parts = tuple(int(x) for x in text.split("."))
    return parts + (0,) * (3 - len(parts))


def version_exceeds(found: str, limit: str) -> bool:
    return parse_version(found) > parse_version(limit)


def macho_arch(header: bytes):
    """Architecture name of a thin 64-bit little-endian Mach-O header (at least 8 bytes); None for anything else."""
    if len(header) < 8 or header[:4] != MACHO_THIN_64:
        return None
    cpu = int.from_bytes(header[4:8], "little")
    return CPU_NAMES.get(cpu, "cpu-0x%x" % cpu)


def is_fat_macho(header: bytes) -> bool:
    """Fat Mach-O files and Java class files share the magic 0xcafebabe: the second word is the architecture count in the
    first (a handful) and the class file version (45 or more) in the second."""
    return len(header) >= 8 and header[:4] in (b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca") and int.from_bytes(header[4:8], "big") <= 30


def parse_load_commands(text: str) -> dict:
    """Reads `otool -l` output: install name, dependencies (name, weak), run paths, platform, minimum OS and SDK."""
    result = {"id": None, "deps": [], "rpaths": [], "minos": None, "platform": None, "sdk": None}
    blocks, command, block = [], None, []
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("cmd "):
            if command:
                blocks.append((command, block))
            command, block = stripped[4:], []
        elif command:
            block.append(stripped)
    if command:
        blocks.append((command, block))
    for command, lines in blocks:
        fields = {}
        for entry in lines:
            if entry.startswith(("name ", "path ")):
                fields["name"] = entry.split(" ", 1)[1].split(" (offset", 1)[0]
            else:
                parts = entry.split(None, 1)
                if len(parts) == 2:
                    fields[parts[0]] = parts[1]
        if command == "LC_ID_DYLIB":
            result["id"] = fields.get("name")
        elif command in ("LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB", "LC_LAZY_LOAD_DYLIB", "LC_LOAD_UPWARD_DYLIB"):
            result["deps"].append((fields["name"], command == "LC_LOAD_WEAK_DYLIB"))
        elif command == "LC_RPATH":
            result["rpaths"].append(fields["name"])
        elif command == "LC_BUILD_VERSION":
            result["minos"], result["platform"], result["sdk"] = fields.get("minos"), fields.get("platform"), fields.get("sdk")
        elif command == "LC_VERSION_MIN_MACOSX":
            result["minos"], result["platform"], result["sdk"] = fields.get("version"), "MACOS", fields.get("sdk")
    return result


def check_slice(path: str, arch, minos, claim: str) -> list:
    """Problems of one Mach-O slice against the claim: architecture and minimum macOS."""
    problems = []
    if arch != "arm64":
        problems.append("%s: architecture %s, expected arm64" % (path, arch))
    if not minos:
        problems.append("%s: no minimum macOS version" % path)
    elif version_exceeds(minos, claim):
        problems.append("%s: requires macOS %s, above the claimed %s" % (path, minos, claim))
    return problems


def summarise(entries: list) -> dict:
    """{'15.0 / arm64': count, ...} over every slice of every entry."""
    counts = {}
    for entry in entries:
        for sl in entry["slices"]:
            key = "%s / %s" % (sl["minos"], sl["arch"])
            counts[key] = counts.get(key, 0) + 1
    return dict(sorted(counts.items(), key=lambda kv: (parse_version(kv[0].split(" / ")[0]) if kv[0][0].isdigit() else (0,), kv[0])))


def highest_minimum(entries: list):
    values = [sl["minos"] for e in entries for sl in e["slices"] if sl["minos"]]
    return max(values, key=parse_version) if values else None


# ------------------------------------------------------------------------------------------------ inventory
def run(args) -> str:
    result = subprocess.run([str(a) for a in args], capture_output=True, text=True)
    if result.returncode:
        raise AuditError("%s failed: %s" % (" ".join(str(a) for a in args[:3]), (result.stderr or result.stdout).strip()[-300:]))
    return result.stdout


def iter_macho(root: pathlib.Path):
    """Every regular, non-link file below root that is a Mach-O file (thin or fat)."""
    root = pathlib.Path(root)
    if root.is_file():
        files = [root]
    else:
        files = []
        for current, dirs, names in os.walk(root):
            dirs.sort()
            files += [pathlib.Path(current) / n for n in sorted(names)]
    for path in files:
        if path.is_symlink() or not path.is_file():
            continue
        try:
            with open(path, "rb") as f:
                header = f.read(8)
        except OSError:
            continue
        if macho_arch(header) is not None or is_fat_macho(header) or header[:4] in (b"\xfe\xed\xfa\xcf", b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe"):
            yield path


def slices_of(path: pathlib.Path) -> list:
    """[{arch, minos, platform}] of every slice of a Mach-O file."""
    with open(path, "rb") as f:
        header = f.read(8)
    if macho_arch(header) is not None:
        arch = macho_arch(header)
        info = parse_load_commands(run(["otool", "-l", path]))
        return [{"arch": arch, "minos": info["minos"], "platform": info["platform"]}]
    if is_fat_macho(header):
        out = []
        for arch in run(["lipo", "-archs", path]).split():
            info = parse_load_commands(run(["otool", "-arch", arch, "-l", path]))
            out.append({"arch": arch, "minos": info["minos"], "platform": info["platform"]})
        return out
    return [{"arch": "unsupported-flavour", "minos": None, "platform": None}]


def inventory(root: pathlib.Path) -> list:
    root = pathlib.Path(root)
    base = root if root.is_dir() else root.parent
    return [{"path": path.relative_to(base).as_posix(), "slices": slices_of(path)} for path in iter_macho(root)]


def check_inventory(entries: list, claim: str) -> list:
    problems = []
    for entry in entries:
        for sl in entry["slices"]:
            problems += check_slice(entry["path"], sl["arch"], sl["minos"], claim)
    return problems


# ------------------------------------------------------------------------------------------------ imports of system symbols
IMPORT_LINE = re.compile(r"^\s+(?:0x[0-9A-Fa-f]+\s+)?(\S+)\s*(\[weak-import\])?\s*\(from ([^)]*)\)\s*$")


def parse_dyld_imports(text: str) -> list:
    """[(symbol, library, weak)] from `dyld_info -imports` output."""
    found = []
    for line in text.splitlines():
        m = IMPORT_LINE.match(line)
        if m:
            found.append((m.group(1), m.group(3), bool(m.group(2))))
    return found


def symbol_identifier(symbol: str):
    """(kind, identifier) of a Mach-O symbol, or None for names that do not come from a C or Objective-C header
    (Swift and C++ mangled names, linker-synthesised symbols)."""
    for marker in ("_OBJC_CLASS_$_", "_OBJC_METACLASS_$_", "_OBJC_EHTYPE_$_"):
        if symbol.startswith(marker):
            return ("class", symbol[len(marker):])
    if symbol.startswith(("_$s", "_$S", "$s", "__Z", "_Z", "__swift", "_swift_", "_OBJC_", "__OBJC_", "dyld_stub", "_$")):
        return None
    if symbol.startswith("_") and re.fullmatch(r"_[A-Za-z_][A-Za-z0-9_]*", symbol):
        return ("c", symbol[1:])
    return None


_MACOS = re.compile(r"\bmacos(?:x)?\s*\(\s*([0-9]+(?:\.[0-9]+)*)\s*[,)]")
_NS_MAC = re.compile(r"\b(?:NS_AVAILABLE_MAC|NS_CLASS_AVAILABLE_MAC|NS_AVAILABLE|NS_CLASS_AVAILABLE|CF_AVAILABLE_STARTING|CF_CLASS_AVAILABLE|NS_DEPRECATED_MAC)\s*\(\s*([0-9]+_[0-9]+(?:_[0-9]+)?)\b")
_OSX_STARTING = re.compile(r"\b__OSX_AVAILABLE_STARTING\s*\(\s*__MAC_([0-9]+_[0-9]+(?:_[0-9]+)?)\b")
_MAC_CONST = re.compile(r"\b(?:__MAC_|MAC_OS_X_VERSION_)([0-9]+)(?:_([0-9]+))?(?:_([0-9]+))?\b")
_REGION_BEGIN = re.compile(r"\bAPI_AVAILABLE_BEGIN\s*\(([^\n]*)\)")
_REGION_END = re.compile(r"\bAPI_AVAILABLE_END\b")


def _underscore_version(text: str) -> str:
    parts = text.split("_")
    major, minor = int(parts[0]), int(parts[1]) if len(parts) > 1 else 0
    if major == 10:
        return "10.%d" % minor
    return "%d.%d" % (major, minor)


def introduced_in(statement: str, region=None):
    """macOS version in which the declaration was introduced according to the availability macros in its text (or in the
    API_AVAILABLE_BEGIN region around it); None when it carries no macOS annotation."""
    versions = [m.group(1) for m in _MACOS.finditer(statement)]
    versions += [_underscore_version(m.group(1)) for m in _NS_MAC.finditer(statement)]
    versions += [_underscore_version(m.group(1)) for m in _OSX_STARTING.finditer(statement)]
    if versions:
        return min(versions, key=parse_version)  # a list of platforms: take the macOS one; several macOS entries: the earliest
    return region


def _window_left(text: str, start: int) -> int:
    end_of_previous = text.rfind("@end", 0, start)
    return max(text.rfind(";", 0, start), text.rfind("}", 0, start), text.rfind("\n#", 0, start), end_of_previous + 3 if end_of_previous != -1 else -1)


def declaration_window(text: str, start: int, end: int, interface: bool = False) -> str:
    """The declaration around text[start:end]: back to the previous ';', '}' or preprocessor line, forward to the next ';' or '{'
    (for an @interface: to the end of its line, so that the availability of its first member is not taken for the class's)."""
    left = _window_left(text, start)
    if interface:
        newline = text.find("\n", end)
        right = newline if newline != -1 else len(text)
    else:
        right_candidates = [i for i in (text.find(";", end), text.find("{", end)) if i != -1]
        right = min(right_candidates) if right_candidates else min(len(text), end + 400)
    return text[left + 1:right + 1]


_COMMENT = re.compile(r"/\*.*?\*/|//[^\n]*", re.S)
_TOKEN = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


_DECLARES = re.compile(r"\s*(?:\(|;|\[|__attribute__|API_|NS_|CF_|__OSX|__MAC|__IOS|[A-Z][A-Z0-9_]*_(?:AVAILABLE|DEPRECATED|UNAVAILABLE)|AVAILABLE|DEPRECATED)")


def reduce_sightings(sightings: list):
    """(version, ambiguous) for the sightings of one name, each a (version or None, declares) pair. Sightings that declare the name win
    over mere mentions (a use inside another declaration, a category of a class); among declarations the latest known introduction
    is taken, so that nothing can hide the real one, and `ambiguous` is True when they disagree. A name seen only in mentions
    gets the earliest known version of them, because a mention cannot make an API newer."""
    declaring = [v for v, d in sightings if d]
    if declaring:
        known = sorted({v for v in declaring if v}, key=parse_version)
        return (known[-1] if known else None), len(known) > 1
    known = sorted({v for v, _d in sightings if v}, key=parse_version)
    return (known[0] if known else None), False


def scan_header_sightings(text: str, wanted: set) -> dict:
    """{key: [(introduced version or None, declares)]} for the wanted identifiers found in this header (see scan_header)."""
    return _scan(text, wanted)


def scan_header(text: str, wanted: set) -> dict:
    """{identifier: introduced version or None} for the wanted identifiers that this header declares (variables, functions,
    and, for 'class' lookups, @interface declarations are returned under the key '@class:<name>')."""
    return {key: reduce_sightings(sightings)[0] for key, sightings in _scan(text, wanted).items()}


def _scan(text: str, wanted: set) -> dict:
    clean = _COMMENT.sub(lambda m: " " * len(m.group(0)) if "\n" not in m.group(0) else "\n" * m.group(0).count("\n"), text)
    regions = []
    stack = []
    for m in sorted(list(_REGION_BEGIN.finditer(clean)) + list(_REGION_END.finditer(clean)), key=lambda x: x.start()):
        if m.re is _REGION_BEGIN:
            macos = _MACOS.search(m.group(1) + ")")
            stack.append((m.start(), macos.group(1) if macos else None))
        elif stack:
            begin, version = stack.pop()
            regions.append((begin, m.start(), version))
    results = {}
    for m in _TOKEN.finditer(clean):
        name = m.group(0)
        if name not in wanted:
            continue
        before = clean[max(0, m.start() - 40):m.start()]
        is_interface = bool(re.search(r"@interface\s*$", before))
        is_forward = bool(re.search(r"@(?:class|protocol)\s*$", before)) or bool(re.search(r"@(?:class|protocol)\s+[A-Za-z0-9_,\s*]*$", before))
        if is_forward and not is_interface:
            continue
        window = declaration_window(clean, m.start(), m.end(), is_interface)
        if not is_interface and ("typedef" in window.split("(")[0] or re.search(r"\b(?:enum|struct)\b", window.split("(")[0])):
            continue
        region = next((v for b, e, v in regions if b <= m.start() < e and v), None)
        version = introduced_in(window, region)
        key = "@class:" + name if is_interface else name
        if is_interface:
            declares = not re.match(r"\s*\(", clean[m.end():m.end() + 40])  # a category or extension does not declare the class
        else:
            # A C declaration has no '(' before the name (a parameter or a macro argument does) and is not an Objective-C member.
            lead = clean[_window_left(clean, m.start()) + 1:m.start()]
            declares = bool(_DECLARES.match(clean, m.end())) and "(" not in lead and "@property" not in lead
        results.setdefault(key, []).append((version, declares))
    return results


class HeaderIndex:
    """Introduction versions of the C and Objective-C symbols an SDK declares, looked up on demand for a set of names."""

    def __init__(self, sdk: pathlib.Path):
        self.sdk = pathlib.Path(sdk)
        self.versions = {}
        self.ambiguous = []

    def header_files(self):
        frameworks = self.sdk / "System" / "Library" / "Frameworks"
        for header in sorted(frameworks.glob("*.framework/Headers/**/*.h")):
            yield header
        for header in sorted(frameworks.glob("*.framework/Frameworks/*.framework/Headers/**/*.h")):
            yield header
        for header in sorted((self.sdk / "usr" / "include").glob("**/*.h")):
            yield header

    def load(self, wanted: set):
        sightings = {}
        for header in self.header_files():
            try:
                text = header.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            if not wanted & set(_TOKEN.findall(text)):
                continue
            for key, found in scan_header_sightings(text, wanted).items():
                sightings.setdefault(key, []).extend(found)
        self.versions = {}
        self.ambiguous = []
        for key, found in sightings.items():
            self.versions[key], ambiguous = reduce_sightings(found)
            if ambiguous:
                self.ambiguous.append(key)


def system_short_name(path: str):
    """The name dyld_info prints after 'from' for a system library: Foundation, libSystem, libz, libswiftCore, ..."""
    if path.startswith("/System/Library/") and ".framework/" in path:
        return path.split(".framework/")[0].rsplit("/", 1)[-1]
    if path.startswith("/usr/lib/"):
        m = re.match(r"(lib[^.]+)", os.path.basename(path))
        return m.group(1) if m else None
    return None


def classify_imports(imports: list, index: dict, limit: str, system=None) -> dict:
    """Sorts imports: 'violations' are strong imports of C or Objective-C symbols introduced after `limit`; 'weakNewer' are weak ones
    (fine); 'older' have an annotation up to the limit; 'unannotated' were found without a macOS annotation; 'notInHeaders' are
    Swift or C++ mangled names and symbols no SDK header declares. `index` maps identifiers (classes as '@class:<name>') to versions."""
    out = {"imports": len(imports), "weak": sum(1 for i in imports if i[2]), "strong": sum(1 for i in imports if not i[2]),
           "violations": [], "weakNewer": [], "older": 0, "unannotated": 0, "notInHeaders": 0, "swiftOrCxx": 0, "fromBundledLibraries": 0}
    for symbol, library, weak in imports:
        if system is not None and library not in system:
            out["fromBundledLibraries"] += 1
            continue
        ident = symbol_identifier(symbol)
        if ident is None:
            out["swiftOrCxx"] += 1
            continue
        kind, name = ident
        key = "@class:" + name if kind == "class" else name
        if key not in index:
            out["notInHeaders"] += 1
            continue
        version = index[key]
        if version is None:
            out["unannotated"] += 1
        elif version_exceeds(version, limit):
            (out["weakNewer"] if weak else out["violations"]).append({"symbol": symbol, "library": library, "introduced": version})
        else:
            out["older"] += 1
    return out


def report_keys(imports: list) -> set:
    keys = set()
    for symbol, _library, _weak in imports:
        ident = symbol_identifier(symbol)
        if ident:
            keys.add("@class:" + ident[1] if ident[0] == "class" else ident[1])
    return keys


def binary_report(binary: pathlib.Path, headers: HeaderIndex, claim: str) -> dict:
    binary = pathlib.Path(binary)
    imports = parse_dyld_imports(run(["dyld_info", "-arch", "arm64", "-imports", binary]))
    info = parse_load_commands(run(["otool", "-arch", "arm64", "-l", binary]))
    system = [(name, weak) for name, weak in info["deps"] if name.startswith(("/System/", "/usr/lib/"))]
    system_names = {system_short_name(name) for name, _weak in system}
    wanted = set()
    for symbol, library, _weak in imports:
        ident = symbol_identifier(symbol)
        if ident and library in system_names:
            wanted.add(ident[1])
    headers.load(wanted)
    report = classify_imports(imports, headers.versions, claim, system_names)
    report["ambiguousDeclarations"] = sorted(k for k in headers.ambiguous if k in report_keys(imports))
    report["binary"] = binary.name
    report["claim"] = claim
    report["linkedSystemLibraries"] = len(system)
    report["linkedSystemLibrariesWeak"] = sorted(os.path.basename(n) for n, w in system if w)
    report["linkedSystemFrameworksStrong"] = sorted(os.path.basename(n) for n, w in system if not w and n.startswith("/System/Library/Frameworks/"))
    report["linkedSystemDylibsStrong"] = sorted(os.path.basename(n) for n, w in system if not w and n.startswith("/usr/lib/"))
    return report


def default_sdk() -> pathlib.Path:
    return pathlib.Path(run(["xcrun", "--show-sdk-path"]).strip())


def check_binaries(binaries: list, claim: str, sdk=None) -> tuple:
    """(reports, problems): the strong imports above the claim are the problems."""
    headers = HeaderIndex(sdk or default_sdk())
    reports, problems = [], []
    for binary in binaries:
        report = binary_report(binary, headers, claim)
        reports.append(report)
        for item in report["violations"]:
            problems.append("%s imports %s (from %s) strongly, introduced in macOS %s" % (report["binary"], item["symbol"], item["library"], item["introduced"]))
    return reports, problems


# ------------------------------------------------------------------------------------------------ command line
def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    inv = sub.add_parser("inventory")
    inv.add_argument("--root", type=pathlib.Path, required=True)
    inv.add_argument("--claim", default="15.0")
    imp = sub.add_parser("imports")
    imp.add_argument("--binary", type=pathlib.Path, action="append", required=True)
    imp.add_argument("--claim", default="15.0")
    imp.add_argument("--sdk", type=pathlib.Path)
    args = parser.parse_args(argv)
    try:
        if args.command == "inventory":
            entries = inventory(args.root)
            problems = check_inventory(entries, args.claim)
            print(json.dumps({"files": len(entries), "byMinimumAndArchitecture": summarise(entries), "highestMinimum": highest_minimum(entries)}, indent=2))
        else:
            reports, problems = check_binaries(args.binary, args.claim, args.sdk)
            print(json.dumps(reports, indent=2))
        for problem in problems:
            print("FAIL " + problem, file=sys.stderr)
        return 1 if problems else 0
    except AuditError as error:
        print("macho_audit: " + str(error), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
