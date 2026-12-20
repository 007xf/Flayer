#!/usr/bin/env python3
"""Static architecture metrics and boundary gate for Flayer.

Enforcement classification (also emitted under JSON key ``enforcement_classification``):
- Hard-enforced boundary rules (fail-closed):
  * Manifest-bound pure Swift targets (``pure_targets`` / ``pure_target_violations``):
    resolved from ``Package.swift`` target ``path:`` / ``exclude:`` / ``sources:``,
    enforcing an explicit module import allowlist (``PURE_ALLOWED_IMPORTS``),
    zero ``Package.swift`` target dependencies, and forbidden side-effect / I/O /
    process / network / global-state APIs (including inside Swift string interpolations).
  * Mandatory non-empty ``required_pure_targets`` in the budget file (unique non-empty
    target names; missing or empty fails closed).
  * ``excluded_uiswiftui`` dead-directory budget.
- Heuristic static regression metrics (calibrated to repo baseline, regex/identifier-based):
  * ``reverse_layer_edges``, ``non_ui_appkit_imports``, ``bidirectional_cycle_count``,
    and ``global_state_smells``.

Zero third-party dependencies.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
from collections import defaultdict
from collections.abc import Iterable
from pathlib import Path

TYPE_DECL_RE = re.compile(
    r"^\s*(?:(?:public|internal|private|fileprivate|open)\s+)*"
    r"(?:final\s+)?(?:class|struct|enum|protocol|actor)\s+([A-Z][A-Za-z0-9_]+)\b",
    re.MULTILINE,
)

REVERSE_RULES: dict[str, dict[str, list[str]]] = {
    "Core": {
        "FlayerPreferencesStore": [r"\bFlayerPreferencesStore\b"],
        "FlayerPreferences": [r"\bFlayerPreferences\b"],
        "VodPlayerError": [r"\bVodPlayerError\b"],
        "PlaybackCoordinator": [r"\bPlaybackCoordinator\b"],
    },
    "Media": {
        "FlayerPreferencesStore": [r"\bFlayerPreferencesStore\b"],
        "FlayerPreferences": [r"\bFlayerPreferences\b"],
        "FlayerSession": [r"\bFlayerSession\b"],
        "VodURLCodec": [r"\bVodURLCodec\b"],
    },
    "Library": {
        "FlayerSession": [r"\bFlayerSession\b"],
        "FlayerHomeService": [r"\bFlayerHomeService\b"],
        "FlayerUITestEnvironment": [r"\bFlayerUITestEnvironment\b"],
    },
    "Artwork": {
        "FlayerPreferencesStore": [r"\bFlayerPreferencesStore\b"],
        "DriveTitleDetailSource": [r"\bDriveTitleDetailSource\b"],
        "FlayerSnapshotMode": [r"\bFlayerSnapshotMode\b"],
    },
    "DriveBrowser": {
        "FlayerPreferencesStore": [r"\bFlayerPreferencesStore\b"],
        "FlayerPreferences": [r"\bFlayerPreferences\b"],
        "FlayerHomeService": [r"\bFlayerHomeService\b"],
    },
}

NON_UI_SUBSYSTEMS = [
    "Core",
    "Media",
    "Library",
    "Artwork",
    "DriveBrowser",
    "Cinema",
    "Subtitles",
    "Playlist",
    "Flayer/Vod",
    "Contract",
]

PURE_SWIFT_TARGETS = [
    "FlayerDomainRules",
]

PURE_ALLOWED_IMPORTS = frozenset({"Foundation"})

SWIFT_IMPORT_RE = re.compile(
    r"(?:^|(?<=[;\n]))[ \t]*"
    r"(?:(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?|"
    r"public|internal|private|fileprivate|package)\s+)*"
    r"import\s+"
    r"(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?"
    r"([A-Za-z_][A-Za-z0-9_]*)",
)

PURE_FORBIDDEN_PATTERNS: dict[str, str] = {
    "FileManager": r"\bFileManager\b",
    "FileHandle": r"\bFileHandle\b",
    "InputStream": r"\bInputStream\b",
    "OutputStream": r"\bOutputStream\b",
    "NSFileCoordinator": r"\bNSFileCoordinator\b",
    "NSFilePresenter": r"\bNSFilePresenter\b",
    "Process": r"\bProcess\b",
    "ProcessInfo": r"\bProcessInfo\b",
    "URLSession": r"\bURLSession\b",
    "URLRequest": r"\bURLRequest\b",
    "URLCache": r"\bURLCache\b",
    "HTTPCookieStorage": r"\bHTTPCookieStorage\b",
    "URLProtocol": r"\bURLProtocol\b",
    "NotificationCenter": r"\bNotificationCenter\b",
    "DistributedNotificationCenter": r"\bDistributedNotificationCenter\b",
    "UserDefaults": r"\bUserDefaults\b",
    "Bundle": r"\bBundle\b",
    "RunLoop": r"\bRunLoop\b",
    "Timer": r"\bTimer\b",
    "DispatchQueue": r"\bDispatchQueue\b",
    "OperationQueue": r"\bOperationQueue\b",
    "FlayerPreferencesStore": r"\bFlayerPreferencesStore\b",
    "FlayerSession": r"\bFlayerSession\b",
    "contentsOf:": r"\bcontentsOf\s*:",
    ".write(to:": r"\.\s*write\s*\(\s*to\s*:",
}

ENFORCEMENT_CLASSIFICATION: dict[str, list[str]] = {
    "hard_boundary_rules": [
        "pure_targets",
        "pure_target_violations",
        "required_pure_targets",
        "excluded_uiswiftui",
    ],
    "heuristic_regression_metrics": [
        "reverse_layer_edges",
        "non_ui_appkit_imports",
        "bidirectional_cycle_count",
        "global_state_smells",
    ],
}

KEY_CYCLE_PAIRS = [
    ("Core", "Media"),
    ("Artwork", "Library"),
    ("Media", "Subtitles"),
    ("Flayer/Model", "Media"),
    ("Flayer/Model", "Library"),
    ("Cinema", "Flayer/Model"),
]


def _scan_swift(
    text: str,
    i: int,
    n: int,
    out: list[str],
    *,
    blank_strings: bool,
    stop_on_close_paren: bool = False,
) -> tuple[int, bool]:
    """Scan Swift code, stripping comments and optionally blanking string text while preserving interpolations."""
    paren_depth = 0
    while i < n:
        ch = text[i]
        if stop_on_close_paren:
            if ch == "(":
                paren_depth += 1
            elif ch == ")":
                if paren_depth == 0:
                    return i + 1, True
                paren_depth -= 1
        # Line comment
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            continue
        # Nested block comment
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            depth = 1
            i += 2
            out.append(" ")
            while i < n and depth > 0:
                if text[i] == "/" and i + 1 < n and text[i + 1] == "*":
                    depth += 1
                    i += 2
                elif text[i] == "*" and i + 1 < n and text[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    if text[i] == "\n":
                        out.append("\n")
                    i += 1
            continue
        # Raw / normal / multiline string literal: #"..."#, """...""", "..."
        if ch == "#" or ch == '"':
            hashes = 0
            j = i
            while j < n and text[j] == "#":
                hashes += 1
                j += 1
            if j < n and text[j] == '"':
                is_multiline = text[j : j + 3] == '"""'
                delim_len = 3 if is_multiline else 1
                open_end = j + delim_len
                if blank_strings:
                    out.append(" ")
                else:
                    out.append(text[i:open_end])
                i = open_end
                close_seq = ('"""' if is_multiline else '"') + ("#" * hashes)
                interp_seq = "\\" + ("#" * hashes) + "("
                escape_prefix = "\\" + ("#" * hashes)
                while i < n:
                    if text.startswith(close_seq, i):
                        if blank_strings:
                            out.append(" ")
                        else:
                            out.append(close_seq)
                        i += len(close_seq)
                        break
                    # Preserve Swift string-interpolation expressions \(...) / \#(...) even when blanking strings.
                    if text.startswith(interp_seq, i):
                        if blank_strings:
                            out.append(" (")
                        else:
                            out.append(interp_seq)
                        i += len(interp_seq)
                        i, closed = _scan_swift(
                            text,
                            i,
                            n,
                            out,
                            blank_strings=blank_strings,
                            stop_on_close_paren=True,
                        )
                        if closed:
                            out.append(") " if blank_strings else ")")
                        continue
                    # Handle backslash escape when matching raw hash count (not interpolation)
                    if text.startswith(escape_prefix, i) and i + len(escape_prefix) < n:
                        step = len(escape_prefix) + 1
                        if blank_strings:
                            for c in text[i : i + step]:
                                out.append("\n" if c == "\n" else " ")
                        else:
                            out.append(text[i : i + step])
                        i += step
                        continue
                    c = text[i]
                    if blank_strings:
                        out.append("\n" if c == "\n" else " ")
                    else:
                        out.append(c)
                    i += 1
                continue
            # Standalone '#' not followed by '"'
            out.append(text[i:j])
            i = j
            continue
        out.append(ch)
        i += 1
    return i, False


def strip_swift_comments(text: str, *, blank_strings: bool = False) -> str:
    """Strip Swift // line comments and nested /* ... */ block comments while respecting strings and interpolations."""
    out: list[str] = []
    _scan_swift(text, 0, len(text), out, blank_strings=blank_strings)
    return "".join(out)


def strip_comments_and_strings(text: str) -> str:
    """Best-effort strip of Swift line comments (kept baseline-compatible with phase0-baseline.json)."""
    lines = []
    for line in text.splitlines():
        idx = line.find("//")
        if idx >= 0:
            prefix = line[:idx]
            if prefix.count('"') % 2 == 0:
                line = prefix
        lines.append(line)
    return "\n".join(lines)


def subsystem_for_relpath(rel_posix: str) -> str | None:
    parts = rel_posix.split("/")
    if len(parts) < 3 or parts[0] != "Sources":
        return None
    target = parts[1]
    if target != "Flayer":
        return target
    if len(parts) == 3:
        return "Flayer"
    top = parts[2]
    if top == "Flayer" and len(parts) >= 4:
        return f"Flayer/{parts[3]}"
    return top


def _skip_swift_string(text: str, start: int) -> int | None:
    """Advance past a Swift string literal starting at `start`, returning the index after its close delimiter."""
    n = len(text)
    hashes = 0
    j = start
    while j < n and text[j] == "#":
        hashes += 1
        j += 1
    if j >= n or text[j] != '"':
        return None
    is_multiline = text[j : j + 3] == '"""'
    i = j + (3 if is_multiline else 1)
    close_seq = ('"""' if is_multiline else '"') + ("#" * hashes)
    escape_prefix = "\\" + ("#" * hashes)
    while i < n:
        if text.startswith(close_seq, i):
            return i + len(close_seq)
        if text.startswith(escape_prefix, i) and i + len(escape_prefix) < n:
            if text[i + len(escape_prefix)] == "(":
                bal = _extract_balanced(text, i + len(escape_prefix), "(", ")")
                if bal is None:
                    return n
                i = bal[1]
                continue
            i += len(escape_prefix) + 1
            continue
        i += 1
    return n


def _extract_balanced(text: str, start: int, open_ch: str, close_ch: str) -> tuple[str, int] | None:
    """Return (inner_content, end_index_exclusive) for balanced delimiters starting at text[start] == open_ch."""
    if start >= len(text) or text[start] != open_ch:
        return None
    depth = 0
    i = start
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "#" or ch == '"':
            after = _skip_swift_string(text, i)
            if after is not None:
                i = after
                continue
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return text[start + 1 : i], i + 1
        i += 1
    return None


def _split_top_level_args(text: str) -> list[str]:
    """Split a Swift argument or array body on top-level commas outside strings and nested brackets."""
    parts: list[str] = []
    start = 0
    depth = 0
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "#" or ch == '"':
            after = _skip_swift_string(text, i)
            if after is not None:
                i = after
                continue
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth = max(0, depth - 1)
        elif ch == "," and depth == 0:
            parts.append(text[start:i])
            start = i + 1
        i += 1
    parts.append(text[start:])
    return parts


def _parse_swift_string_literal(expr: str) -> str | None:
    """Parse a static single-line Swift string literal (no interpolation or concatenation); return None otherwise."""
    s = expr.strip()
    if not s:
        return None
    hashes = 0
    while hashes < len(s) and s[hashes] == "#":
        hashes += 1
    if hashes >= len(s) or s[hashes] != '"' or s[hashes : hashes + 3] == '"""':
        return None
    close_seq = '"' + ("#" * hashes)
    if len(s) < hashes + 1 + len(close_seq) or not s.endswith(close_seq):
        return None
    inner = s[hashes + 1 : len(s) - len(close_seq)]
    escape_prefix = "\\" + ("#" * hashes)
    out: list[str] = []
    i = 0
    n = len(inner)
    simple_escapes = {"\\": "\\", '"': '"', "'": "'", "n": "\n", "r": "\r", "t": "\t", "0": "\0"}
    while i < n:
        if inner.startswith(close_seq, i):
            return None
        if inner.startswith(escape_prefix, i):
            after = i + len(escape_prefix)
            if after >= n:
                return None
            esc = inner[after]
            if esc == "(":
                return None  # dynamic string interpolation
            if esc in simple_escapes:
                out.append(simple_escapes[esc])
                i = after + 1
                continue
            return None
        if hashes == 0 and inner[i] == '"':
            return None
        if inner[i] == "\n":
            return None
        out.append(inner[i])
        i += 1
    return "".join(out)


def _parse_swift_string_list(expr: str) -> list[str] | None:
    """Parse a static Swift array literal of string literals; return None on dynamic or non-literal syntax."""
    s = expr.strip()
    if not s.startswith("["):
        return None
    balanced = _extract_balanced(s, 0, "[", "]")
    if balanced is None or balanced[1] != len(s):
        return None
    inner = balanced[0]
    if not inner.strip():
        return []
    raw_items = _split_top_level_args(inner)
    # Allow a single trailing comma in Swift array literals.
    if raw_items and not raw_items[-1].strip():
        raw_items = raw_items[:-1]
    result: list[str] = []
    for item in raw_items:
        parsed = _parse_swift_string_literal(item)
        if parsed is None:
            return None
        result.append(parsed)
    return result


def parse_package_target_specs(root: Path) -> list[dict]:
    """Parse Package.swift target declarations with manifest path/exclude/sources and fail-closed parse errors."""
    pkg = root / "Package.swift"
    if not pkg.is_file():
        return []
    text = strip_swift_comments(pkg.read_text(encoding="utf-8", errors="ignore"), blank_strings=False)
    specs: list[dict] = []
    head_re = re.compile(r"\.(executableTarget|testTarget|target|systemLibrary|binaryTarget)\s*\(")
    arg_re = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.*)$", re.DOTALL)

    pos = 0
    while True:
        m = head_re.search(text, pos)
        if not m:
            break
        open_idx = m.end() - 1
        balanced = _extract_balanced(text, open_idx, "(", ")")
        if balanced is None:
            pos = m.end()
            continue
        body, end_idx = balanced
        pos = end_idx
        kind = m.group(1)

        args: dict[str, str] = {}
        parse_errors: list[str] = []
        for raw_arg in _split_top_level_args(body):
            if not raw_arg.strip():
                continue
            am = arg_re.match(raw_arg)
            if not am:
                continue
            label, value_expr = am.group(1), am.group(2).strip()
            if label in args:
                parse_errors.append(f"duplicate argument '{label}:' in Package.swift")
            args[label] = value_expr

        if "name" not in args:
            continue
        name = _parse_swift_string_literal(args["name"])
        if not name:
            continue

        has_non_empty_deps = False
        if "dependencies" in args:
            dep_expr = args["dependencies"].strip()
            if dep_expr.startswith("["):
                arr = _extract_balanced(dep_expr, 0, "[", "]")
                if arr is None or arr[1] != len(dep_expr) or arr[0].strip():
                    has_non_empty_deps = True
            else:
                has_non_empty_deps = True

        default_prefix = "Tests" if kind == "testTarget" else "Sources"
        target_path = f"{default_prefix}/{name}"
        if "path" in args:
            parsed_path = _parse_swift_string_literal(args["path"])
            if parsed_path is None:
                parse_errors.append("dynamic or non-literal 'path:' in Package.swift")
                target_path = ""
            elif not parsed_path.strip():
                parse_errors.append("empty 'path:' in Package.swift")
                target_path = ""
            else:
                target_path = parsed_path

        exclude_list: list[str] = []
        if "exclude" in args:
            parsed_exclude = _parse_swift_string_list(args["exclude"])
            if parsed_exclude is None:
                parse_errors.append("dynamic or non-literal 'exclude:' in Package.swift")
            else:
                exclude_list = parsed_exclude

        sources_list: list[str] | None = None
        if "sources" in args:
            parsed_sources = _parse_swift_string_list(args["sources"])
            if parsed_sources is None:
                parse_errors.append("dynamic or non-literal 'sources:' in Package.swift")
            else:
                sources_list = parsed_sources

        specs.append(
            {
                "kind": kind,
                "name": name,
                "has_dependencies": has_non_empty_deps,
                "path": target_path,
                "exclude": exclude_list,
                "sources": sources_list,
                "manifest_parse_error": "; ".join(parse_errors) if parse_errors else None,
            }
        )
    return specs


def parse_package_targets(root: Path) -> list[dict[str, str]]:
    return [{"kind": s["kind"], "name": s["name"]} for s in parse_package_target_specs(root)]


def _resolve_within(root: Path, base: Path, raw: str) -> Path | None:
    """Resolve a manifest-relative path under `base` and verify it stays within `root`."""
    p = Path(raw)
    if not raw.strip() or p.is_absolute():
        return None
    resolved_root = root.resolve()
    candidate = (base / p).resolve()
    try:
        candidate.relative_to(resolved_root)
    except ValueError:
        return None
    return candidate


def _collect_manifest_target_swift_files(
    root: Path,
    spec: dict,
    violations: list[dict[str, str]],
) -> list[Path]:
    """Resolve and list Swift source files for a manifest target, honoring path/exclude/sources."""
    resolved_root = root.resolve()
    raw_path = spec.get("path", "")
    target_dir = _resolve_within(resolved_root, resolved_root, raw_path)
    if target_dir is None:
        violations.append(
            {
                "file": "Package.swift",
                "rule": f"pure target path escapes repository: {raw_path!r}",
            }
        )
        return []
    if not target_dir.is_dir():
        violations.append(
            {
                "file": "Package.swift",
                "rule": f"pure target path missing or not a directory: {raw_path!r}",
            }
        )
        return []

    excluded_paths: list[Path] = []
    for entry in spec.get("exclude", []):
        ex_path = _resolve_within(resolved_root, target_dir, entry)
        if ex_path is None:
            violations.append(
                {
                    "file": "Package.swift",
                    "rule": f"pure target exclude entry escapes repository: {entry!r}",
                }
            )
            continue
        excluded_paths.append(ex_path)

    def is_excluded(path: Path) -> bool:
        for ex in excluded_paths:
            if path == ex or ex in path.parents:
                return True
        return False

    collected: set[Path] = set()

    def scan_dir(directory: Path) -> None:
        for dirpath, dirnames, filenames in os.walk(directory):
            cur_dir = Path(dirpath)
            dirnames.sort()
            kept_dirs: list[str] = []
            for dn in dirnames:
                sub = cur_dir / dn
                resolved_sub = sub.resolve()
                try:
                    resolved_sub.relative_to(resolved_root)
                except ValueError:
                    violations.append(
                        {
                            "file": sub.relative_to(resolved_root).as_posix(),
                            "rule": "pure target directory symlink escapes repository",
                        }
                    )
                    continue
                if not is_excluded(resolved_sub):
                    kept_dirs.append(dn)
            dirnames[:] = kept_dirs
            for fn in sorted(filenames):
                full = cur_dir / fn
                resolved_full = full.resolve()
                try:
                    resolved_full.relative_to(resolved_root)
                except ValueError:
                    violations.append(
                        {
                            "file": full.relative_to(resolved_root).as_posix(),
                            "rule": "pure target file symlink escapes repository",
                        }
                    )
                    continue
                if is_excluded(resolved_full):
                    continue
                if resolved_full.suffix.lower() == ".swift" and resolved_full.is_file():
                    collected.add(resolved_full)

    sources_spec = spec.get("sources")
    if sources_spec is not None:
        for entry in sources_spec:
            src_path = _resolve_within(resolved_root, target_dir, entry)
            if src_path is None:
                violations.append(
                    {
                        "file": "Package.swift",
                        "rule": f"pure target sources entry escapes repository: {entry!r}",
                    }
                )
                continue
            if not src_path.exists():
                violations.append(
                    {
                        "file": "Package.swift",
                        "rule": f"pure target sources entry missing: {entry!r}",
                    }
                )
                continue
            if is_excluded(src_path):
                continue
            if src_path.is_dir():
                scan_dir(src_path)
            elif src_path.is_file() and src_path.suffix.lower() == ".swift":
                collected.add(src_path)
    else:
        scan_dir(target_dir)

    return sorted(collected)


def collect_metrics(root: Path, *, pure_targets: Iterable[str] | None = None) -> dict:
    resolved_root = root.resolve()
    sources_dir = resolved_root / "Sources"
    swift_files: list[tuple[str, str, str, int]] = []  # (rel_posix, subsystem, content, loc)
    c_files: list[tuple[str, str, int]] = []
    excluded_uiswiftui = {"files": 0, "loc": 0}

    if sources_dir.is_dir():
        for dirpath, _, filenames in os.walk(sources_dir):
            for fn in sorted(filenames):
                full = Path(dirpath) / fn
                rel_posix = full.relative_to(resolved_root).as_posix()
                ext = full.suffix.lower()
                if ext not in (".swift", ".c", ".h", ".m", ".mm"):
                    continue
                content = full.read_text(encoding="utf-8", errors="ignore")
                loc = content.count("\n") + (1 if content and not content.endswith("\n") else 0)
                if rel_posix.startswith("Sources/Flayer/UISwiftUI/"):
                    excluded_uiswiftui["files"] += 1
                    excluded_uiswiftui["loc"] += loc
                    continue
                sub = subsystem_for_relpath(rel_posix) or "Other"
                if ext == ".swift":
                    swift_files.append((rel_posix, sub, content, loc))
                else:
                    c_files.append((rel_posix, sub, loc))

    subsystem_stats: dict[str, dict[str, int]] = defaultdict(lambda: {"files": 0, "loc": 0})
    for _, sub, _, loc in swift_files:
        subsystem_stats[sub]["files"] += 1
        subsystem_stats[sub]["loc"] += loc
    for _, sub, loc in c_files:
        subsystem_stats[sub]["files"] += 1
        subsystem_stats[sub]["loc"] += loc

    # Reverse layer edges
    reverse_edges: dict[str, dict[str, list[str]]] = {}
    reverse_edge_total = 0
    for sub, rules in REVERSE_RULES.items():
        reverse_edges[sub] = {}
        for target_symbol, patterns in rules.items():
            matched_files = []
            for rel_posix, file_sub, content, _ in swift_files:
                if file_sub != sub:
                    continue
                cleaned = strip_comments_and_strings(content)
                if any(re.search(pat, cleaned) for pat in patterns):
                    matched_files.append(rel_posix)
            reverse_edges[sub][target_symbol] = sorted(matched_files)
            reverse_edge_total += len(matched_files)

    # Non-UI AppKit imports (comment- and string-stripped)
    non_ui_appkit: dict[str, list[str]] = {}
    non_ui_appkit_total = 0
    for sub in NON_UI_SUBSYSTEMS:
        hits = []
        for rel_posix, file_sub, content, _ in swift_files:
            if file_sub != sub:
                continue
            code = strip_swift_comments(content, blank_strings=True)
            if any(m.group(1) == "AppKit" for m in SWIFT_IMPORT_RE.finditer(code)):
                hits.append(rel_posix)
        non_ui_appkit[sub] = sorted(hits)
        non_ui_appkit_total += len(hits)

    # Pure Swift target purity check (manifest-bound path/exclude/sources, import allowlist,
    # zero Package.swift target dependencies, and forbidden side-effect / I/O APIs).
    target_specs = parse_package_target_specs(resolved_root)
    spec_by_name = {s["name"]: s for s in target_specs}
    extra_pure = [t for t in (pure_targets or ()) if isinstance(t, str) and t.strip()]
    evaluated_pure_targets = sorted(set(PURE_SWIFT_TARGETS) | set(extra_pure))
    pure_target_violations: dict[str, list[dict[str, str]]] = {}
    pure_target_stats: dict[str, dict[str, int]] = {}
    for target in evaluated_pure_targets:
        spec = spec_by_name.get(target)
        fallback_dir = sources_dir / target
        if spec is None and not fallback_dir.is_dir():
            continue
        violations: list[dict[str, str]] = []
        target_files: list[Path] = []
        if spec is not None:
            if spec["manifest_parse_error"]:
                violations.append(
                    {
                        "file": "Package.swift",
                        "rule": f"manifest parse error: {spec['manifest_parse_error']}",
                    }
                )
            if spec["has_dependencies"]:
                violations.append(
                    {
                        "file": "Package.swift",
                        "rule": "Package.swift declares non-empty dependencies for pure target",
                    }
                )
            if not spec["manifest_parse_error"] or spec["path"]:
                target_files = _collect_manifest_target_swift_files(resolved_root, spec, violations)
        else:
            # Directory exists on disk without a Package.swift declaration; scan files for violations too.
            for dirpath, _, filenames in os.walk(fallback_dir):
                for fn in sorted(filenames):
                    full = Path(dirpath) / fn
                    if full.suffix.lower() == ".swift" and full.is_file():
                        target_files.append(full.resolve())
            target_files.sort()

        if target_files or (spec is not None and not spec["manifest_parse_error"]):
            pure_target_stats[target] = {"files": 0, "loc": 0}
        for full in target_files:
            rel_posix = full.relative_to(resolved_root).as_posix()
            content = full.read_text(encoding="utf-8", errors="ignore")
            loc = content.count("\n") + (1 if content and not content.endswith("\n") else 0)
            pure_target_stats.setdefault(target, {"files": 0, "loc": 0})
            pure_target_stats[target]["files"] += 1
            pure_target_stats[target]["loc"] += loc
            code = strip_swift_comments(content, blank_strings=True)
            seen_disallowed_imports: set[str] = set()
            for m in SWIFT_IMPORT_RE.finditer(code):
                module = m.group(1)
                if module not in PURE_ALLOWED_IMPORTS and module not in seen_disallowed_imports:
                    seen_disallowed_imports.add(module)
                    violations.append({"file": rel_posix, "rule": f"disallowed import: {module}"})
            for label, pat in PURE_FORBIDDEN_PATTERNS.items():
                if re.search(pat, code, re.MULTILINE):
                    violations.append({"file": rel_posix, "rule": label})
        pure_target_violations[target] = violations

    # Global state & concurrency smells across compiled Swift files
    smell_patterns = {
        "shared_refs": r"\.shared\b",
        "static_var": r"\bstatic\s+var\b",
        "unchecked_sendable": r"@unchecked\s+Sendable\b",
        "nonisolated_unsafe": r"nonisolated\(unsafe\)",
        "unstructured_task": r"\bTask\s*\{",
        "task_detached": r"\bTask\.detached\b",
        "dispatch_queue": r"\bDispatchQueue\b",
        "explicit_locks": r"\b(?:NSLock|OSAllocatedUnfairLock)\b",
        "notification_center": r"\bNotificationCenter\b",
        "user_defaults_standard": r"\bUserDefaults\.standard\b",
    }
    smells: dict[str, int] = {k: 0 for k in smell_patterns}
    for _, _, content, _ in swift_files:
        cleaned = strip_comments_and_strings(content)
        for key, pat in smell_patterns.items():
            smells[key] += len(re.findall(pat, cleaned))

    # Subsystem directed type graph & bidirectional 2-cycles
    type_owners: dict[str, set[str]] = defaultdict(set)
    for _, sub, content, _ in swift_files:
        for m in TYPE_DECL_RE.finditer(content):
            type_owners[m.group(1)].add(sub)
    unique_type_owner = {
        t: next(iter(owners))
        for t, owners in type_owners.items()
        if len(owners) == 1 and len(t) >= 4
    }
    ident_re = re.compile(r"\b([A-Z][A-Za-z0-9_]{3,})\b")
    edges: dict[tuple[str, str], set[str]] = defaultdict(set)
    for _, sub, content, _ in swift_files:
        cleaned = strip_comments_and_strings(content)
        for tok in set(ident_re.findall(cleaned)):
            owner = unique_type_owner.get(tok)
            if owner and owner != sub:
                edges[(sub, owner)].add(tok)

    all_subs = sorted({s for pair in edges for s in pair})
    bidirectional_pairs = []
    for i, a in enumerate(all_subs):
        for b in all_subs[i + 1 :]:
            ab = len(edges.get((a, b), set()))
            ba = len(edges.get((b, a), set()))
            if ab >= 2 and ba >= 2:
                bidirectional_pairs.append({"a": a, "b": b, "a_to_b": ab, "b_to_a": ba})

    key_cycles = {}
    for a, b in KEY_CYCLE_PAIRS:
        key_cycles[f"{a} <-> {b}"] = {
            "a_to_b": len(edges.get((a, b), set())),
            "b_to_a": len(edges.get((b, a), set())),
        }

    top_files = [
        {"file": rel_posix, "loc": loc}
        for rel_posix, _, _, loc in sorted(swift_files, key=lambda x: (-x[3], x[0]))[:15]
    ]

    return {
        "enforcement_classification": ENFORCEMENT_CLASSIFICATION,
        "targets": [{"kind": s["kind"], "name": s["name"]} for s in target_specs],
        "compiled_swift": {
            "files": len(swift_files),
            "loc": sum(x[3] for x in swift_files),
        },
        "compiled_c": {
            "files": len(c_files),
            "loc": sum(x[2] for x in c_files),
        },
        "excluded_uiswiftui": excluded_uiswiftui,
        "subsystems": dict(sorted(subsystem_stats.items())),
        "reverse_layer_edges": reverse_edges,
        "reverse_layer_edge_total": reverse_edge_total,
        "non_ui_appkit_imports": non_ui_appkit,
        "non_ui_appkit_total": non_ui_appkit_total,
        "pure_targets": pure_target_stats,
        "pure_target_violations": pure_target_violations,
        "global_state_smells": smells,
        "bidirectional_cycle_count": len(bidirectional_pairs),
        "key_cycles": key_cycles,
        "top_files_by_loc": top_files,
    }


def check_budget(current: dict, budget: dict) -> list[str]:
    failures: list[str] = []

    raw_required = budget.get("required_pure_targets")
    valid_required: list[str] = []
    if (
        "required_pure_targets" not in budget
        or not isinstance(raw_required, list)
        or not raw_required
        or any(not isinstance(t, str) or not t.strip() or t != t.strip() for t in raw_required)
        or len(set(raw_required)) != len(raw_required)
    ):
        failures.append(
            "Budget 'required_pure_targets' must be present and a non-empty list of unique non-empty strings"
        )
        if isinstance(raw_required, list):
            seen: set[str] = set()
            for t in raw_required:
                if isinstance(t, str) and t.strip() and t == t.strip() and t not in seen:
                    seen.add(t)
                    valid_required.append(t)
    else:
        valid_required = list(raw_required)

    evaluated_pure = sorted(set(PURE_SWIFT_TARGETS) | set(valid_required))
    declared_targets = {t["name"] for t in current.get("targets", [])}

    reported_violation_targets: set[str] = set()
    for target in evaluated_pure:
        reported_violation_targets.add(target)
        for v in current.get("pure_target_violations", {}).get(target, []):
            failures.append(f"Pure target '{target}' violation: {v['rule']} in {v['file']}")
        stats = current.get("pure_targets", {}).get(target)
        if not stats or stats.get("files", 0) <= 0:
            failures.append(f"Required pure target '{target}' missing or has no compiled Swift files")
        if target not in declared_targets:
            failures.append(f"Required pure target '{target}' not declared in Package.swift")

    for target, violations in current.get("pure_target_violations", {}).items():
        if target in reported_violation_targets:
            continue
        for v in violations:
            failures.append(f"Pure target '{target}' violation: {v['rule']} in {v['file']}")

    if "max_reverse_layer_edge_total" in budget:
        limit = budget["max_reverse_layer_edge_total"]
        actual = current["reverse_layer_edge_total"]
        if actual > limit:
            failures.append(f"reverse_layer_edge_total regressed: {actual} > budget {limit}")

    for sub, rules in budget.get("max_reverse_edges", {}).items():
        for sym, limit in rules.items():
            actual = len(current.get("reverse_layer_edges", {}).get(sub, {}).get(sym, []))
            if actual > limit:
                failures.append(f"reverse edge {sub} -> {sym} regressed: {actual} > budget {limit}")

    if "max_non_ui_appkit_total" in budget:
        limit = budget["max_non_ui_appkit_total"]
        actual = current["non_ui_appkit_total"]
        if actual > limit:
            failures.append(f"non_ui_appkit_total regressed: {actual} > budget {limit}")

    if "max_excluded_uiswiftui_files" in budget:
        limit = budget["max_excluded_uiswiftui_files"]
        actual = current["excluded_uiswiftui"]["files"]
        if actual > limit:
            failures.append(f"excluded UISwiftUI files regressed: {actual} > budget {limit}")

    if "max_bidirectional_cycle_count" in budget:
        limit = budget["max_bidirectional_cycle_count"]
        actual = current["bidirectional_cycle_count"]
        if actual > limit:
            failures.append(f"bidirectional_cycle_count regressed: {actual} > budget {limit}")

    return failures


def print_summary(current: dict, baseline: dict | None = None) -> None:
    def delta(curr: int, prev: int | None) -> str:
        if prev is None:
            return ""
        d = curr - prev
        sign = "+" if d > 0 else ""
        return f" ({sign}{d} vs baseline {prev})"

    print("=== Flayer Architecture Boundary Metrics ===")
    tlist = ", ".join(f"{t['name']}({t['kind']})" for t in current["targets"])
    print(f"Targets ({len(current['targets'])}): {tlist}")
    print(
        f"Compiled Swift: {current['compiled_swift']['files']} files, "
        f"{current['compiled_swift']['loc']} LOC"
    )
    print(
        f"Excluded UISwiftUI: {current['excluded_uiswiftui']['files']} files, "
        f"{current['excluded_uiswiftui']['loc']} LOC"
        + delta(
            current["excluded_uiswiftui"]["files"],
            baseline["excluded_uiswiftui"]["files"] if baseline else None,
        )
    )
    print(
        f"Reverse layer edges (tracked): {current['reverse_layer_edge_total']}"
        + delta(
            current["reverse_layer_edge_total"],
            baseline["reverse_layer_edge_total"] if baseline else None,
        )
    )
    for sub, rules in current["reverse_layer_edges"].items():
        non_zero = {k: len(v) for k, v in rules.items() if v}
        if non_zero:
            print(f"  {sub}: {non_zero}")
    print(
        f"Non-UI AppKit imports: {current['non_ui_appkit_total']}"
        + delta(
            current["non_ui_appkit_total"],
            baseline["non_ui_appkit_total"] if baseline else None,
        )
    )
    print(
        f"Bidirectional subsystem cycles (>=2 types both ways): {current['bidirectional_cycle_count']}"
        + delta(
            current["bidirectional_cycle_count"],
            baseline["bidirectional_cycle_count"] if baseline else None,
        )
    )
    for pair, counts in current["key_cycles"].items():
        print(f"  {pair}: {counts['a_to_b']} / {counts['b_to_a']}")
    if current["pure_targets"]:
        print(f"Pure targets: {current['pure_targets']}")
        print(f"Pure target violations: {current['pure_target_violations']}")
    print("Top 5 largest Swift files:")
    for item in current["top_files_by_loc"][:5]:
        print(f"  {item['loc']:5d}  {item['file']}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Flayer architecture boundary analyzer and gate.")
    parser.add_argument("--root", default=".", help="Repository root directory")
    parser.add_argument("--json", action="store_true", help="Print JSON report to stdout")
    parser.add_argument("--write-baseline", help="Write JSON metrics to the given path")
    parser.add_argument("--compare", help="Compare against a saved baseline JSON")
    parser.add_argument("--enforce-budget", help="Enforce boundary limits from a JSON budget file")
    args = parser.parse_args(argv)

    root = Path(args.root).resolve()
    budget = None
    extra_pure_targets: list[str] = []
    if args.enforce_budget:
        budget = json.loads(Path(args.enforce_budget).read_text(encoding="utf-8"))
        req = budget.get("required_pure_targets") if isinstance(budget, dict) else None
        if isinstance(req, list):
            extra_pure_targets = [t for t in req if isinstance(t, str) and t.strip()]

    current = collect_metrics(root, pure_targets=extra_pure_targets)

    if args.write_baseline:
        out = Path(args.write_baseline)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(current, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    baseline = None
    if args.compare:
        baseline = json.loads(Path(args.compare).read_text(encoding="utf-8"))

    if args.json:
        print(json.dumps(current, indent=2, sort_keys=True))
    else:
        print_summary(current, baseline)

    if budget is not None:
        failures = check_budget(current, budget)
        if failures:
            print("\nARCHITECTURE BOUNDARY VIOLATIONS:", file=sys.stderr)
            for f in failures:
                print(f"  - {f}", file=sys.stderr)
            return 1
        print("ARCHITECTURE BUDGET OK")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
