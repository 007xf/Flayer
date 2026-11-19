#!/usr/bin/env python3
"""Keeps the Homebrew table of docs/SOURCES.md in step with third_party/homebrew-formulae.json.

third_party/homebrew-formulae.json records, for exactly one release, the version of every Homebrew component in the
application, the revision of Homebrew/homebrew-core whose formula built that version, the upstream source archive and the
patches the formula applies, and the bottle (tag and SHA-256) that is bundled. This script renders the table between the GENERATED markers of docs/SOURCES.md from it, so
the document cannot drift from the record. scripts/package-flayer.py refuses to package when the record differs from the
libraries it bundles or when the document is out of date. A second generated table lists the components that the project builds itself from
source (FFmpeg with libmysofa), from the "sourceBuilt" part of the record.

    python3 scripts/generate-sources-table.py           rewrite the table
    python3 scripts/generate-sources-table.py --check   exit 1 when the table is out of date
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RECORD = ROOT / "third_party" / "homebrew-formulae.json"
DOCUMENT = ROOT / "docs" / "SOURCES.md"
BEGIN = "<!-- BEGIN GENERATED FORMULA TABLE (scripts/generate-sources-table.py) -->"
END = "<!-- END GENERATED FORMULA TABLE -->"
SOURCE_BEGIN = "<!-- BEGIN GENERATED SOURCE-BUILT TABLE (scripts/generate-sources-table.py) -->"
SOURCE_END = "<!-- END GENERATED SOURCE-BUILT TABLE -->"
CLASS_ORDER = {"GPL": 0, "LGPL": 1, "permissive": 2}


def load_record(path=RECORD):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def formula_path(name):
    base = name.split("@")[0]
    return "Formula/" + ("lib" if base.startswith("lib") else base[0]) + "/" + name + ".rb"


def formula_link(record, name):
    revision = record["formulae"][name]["tapRevision"]
    return f"{record['tap']}/blob/{revision}/{formula_path(name)}"


def render(record):
    rows = sorted(record["formulae"].items(), key=lambda item: (CLASS_ORDER[item[1]["licenceClass"]], item[0].lower()))
    tags = sorted({item["bottle"]["tag"] for item in record["formulae"].values()})
    tag = tags[0] if len(tags) == 1 else ", ".join(tags)
    lines = [BEGIN, "",
             f"Versions of Flayer {record['release']}. Every library in this table is the Homebrew bottle for the `{tag}` tag (macOS 15 on Apple Silicon) "
             "at the version in the table, identified by the SHA-256 of the bottle file. The formula links point to the revision of "
             "`Homebrew/homebrew-core` whose formula is the one that bottle was built from (the bottle carries a copy of it in "
             "`.brew/<formula>.rb`).", "",
             f"| Component | Version | Licence class | Homebrew formula (pinned revision) | Bottle SHA-256 (`{tag}`) | Upstream source | Patches added by the formula |",
             "| --- | --- | --- | --- | --- | --- | --- |"]
    for name, item in rows:
        patches = "; ".join(item["patches"])
        source = f"<{item['source']}>" + (f" at revision `{item['sourceRevision']}`" if item.get("sourceRevision") else "")
        lines.append(f"| {name} | {item['version']} | {item['licenceClass']} | [`{name}`]({formula_link(record, name)}) "
                     f"(`{item['tapRevision'][:10]}`) | `{item['bottle']['sha256']}` | {source} | {patches} |")
    if record.get("buildOnly"):
        lines += ["", "Build-only formulae, used to configure libmpv and not part of the application (headers and pkg-config files only):", "",
                  "| Component | Version | Bottle tag | Bottle SHA-256 | Upstream source |", "| --- | --- | --- | --- | --- |"]
        for name, item in sorted(record["buildOnly"].items()):
            lines.append(f"| {name} | {item['version']} | {item['bottle']['tag']} | `{item['bottle']['sha256']}` | <{item['source']}> |")
    lines += ["", END]
    return "\n".join(lines)


def render_source_built(record):
    """The table of the components the project builds itself (record["sourceBuilt"]), then one list per component."""
    items = sorted(record.get("sourceBuilt", {}).items())
    lines = [SOURCE_BEGIN, "",
             "| Component | Version | Licence class | Source archive | SHA-256 of the archive | Signature | Recipe basis (Homebrew formula at the pinned revision) |",
             "| --- | --- | --- | --- | --- | --- | --- |"]
    for name, item in items:
        basis = item["recipeBasis"]
        link = f"{record['tap']}/blob/{basis['tapRevision']}/{formula_path(basis['formula'])}"
        lines.append(f"| {name} | {item['version']} | {item['licenceClass']} | <{item['source']}> ({item['sourceBytes']} bytes) | `{item['sourceSHA256']}` | "
                     f"<{item['signature']}> (key `{item['signingKeyFingerprint']}`) | [`{basis['formula']}`]({link}) (`{basis['tapRevision'][:10]}`, bottle {basis['bottle']}) |")
    if items:
        lines += ["", "The signature column names the detached signature that the project publishes with the archive and the fingerprint of its signing key. "
                  "`scripts/build-ffmpeg.py` verifies the SHA-256 of the archive and does not verify the signature. The signature was checked with GnuPG "
                  "when the archive was pinned (a good signature by that key, using the key file from the FFmpeg website); the key's authenticity is not "
                  "established any further than that.",
                  "", "The archive of an embedded library that GitHub generates from a tag (`archive/refs/tags/...`) is pinned by SHA-256; GitHub does not promise "
                  "that a generated archive stays byte-identical, so a later download from the same address may differ. The exact archive that was "
                  "pinned can be requested under the written offer in section 7."]
    for name, item in items:
        lines += ["", f"**{name} {item['version']}**", "",
                  f"- Configure options: `{' '.join(item['configure'])}`",
                  "- Differences from the Homebrew bottle of the recipe basis: " + "; ".join(item["deviationsFromBottle"]) + ".",
                  "- Libraries linked from the Homebrew bottles of section 3: " + ", ".join(f"`{x}`" for x in item["linkedBottles"]) + ".",
                  "- Patches: " + ("; ".join(item["patches"]) if item["patches"] else "none") + ".",
                  "- Filters the build must provide: " + ", ".join(f"`{x}`" for x in item.get("requiredFilters", [])) + "."]
        for part in item.get("embedded", []):
            lines.append(f"- Embedded: {part['name']} {part['version']}, {part['linking']}; licence: {part['licence']}; source <{part['source']}> "
                         f"(SHA-256 `{part['sourceSHA256']}`, {part['sourceBytes']} bytes, commit `{part['sourceCommit']}`).")
    lines += ["", SOURCE_END]
    return "\n".join(lines)


def replace_region(document, block, begin=BEGIN, end=END):
    pattern = re.compile(re.escape(begin) + r".*?" + re.escape(end), re.S)
    if not pattern.search(document):
        raise SystemExit(f"{DOCUMENT.name} has no generated region ({begin})")
    return pattern.sub(lambda _: block, document, count=1)


def render_document(text, record):
    """The document with both generated regions rewritten."""
    text = replace_region(text, render(record))
    return replace_region(text, render_source_built(record), SOURCE_BEGIN, SOURCE_END)


def problems_for(root=ROOT):
    """Problems (empty = up to date) of docs/SOURCES.md in the tree at root."""
    record = load_record(Path(root) / "third_party" / "homebrew-formulae.json")
    document = Path(root) / "docs" / "SOURCES.md"
    text = document.read_text(encoding="utf-8")
    if BEGIN not in text:
        return ["docs/SOURCES.md has no generated formula table"]
    if SOURCE_BEGIN not in text:
        return ["docs/SOURCES.md has no generated table of the source-built components"]
    return [] if render_document(text, record) == text else ["docs/SOURCES.md: the generated tables differ from third_party/homebrew-formulae.json; run scripts/generate-sources-table.py"]


def heading_problem(text):
    """None when the numbered '## N. ...' headings of the document run 1, 2, 3, ... in order, else a description."""
    numbers = [int(m.group(1)) for m in re.finditer(r"^## (\d+)\. ", text, re.M)]
    if numbers != list(range(1, len(numbers) + 1)):
        return "docs/SOURCES.md: section numbers are %s, expected 1 to %d in order" % (numbers, len(numbers))
    return None


def main():
    check = "--check" in sys.argv[1:]
    record = load_record()
    text = DOCUMENT.read_text(encoding="utf-8")
    problem = heading_problem(text)
    if problem:
        print(problem)
        sys.exit(1)
    updated = render_document(text, record)
    if updated == text:
        print("up to date")
        return
    if check:
        print("docs/SOURCES.md: the generated tables are out of date")
        sys.exit(1)
    DOCUMENT.write_text(updated, encoding="utf-8")
    print("rewrote the generated tables")


if __name__ == "__main__":
    main()
