#!/usr/bin/env python3
"""Keeps the generated regions of THIRD_PARTY_NOTICES.md in step with their sources.

Four regions are generated: the shader tables (from the two shader catalogs), the four libmysofa licence notices (verbatim, from the
pinned files in third_party/licenses, so that the document cannot drift from the texts the packager checks), the surround data
attribution (from third_party/audio-data/index.json) and the model data attribution with its MIT text (from third_party/model-data/).

The catalogs under Sources/Flayer/Resources/MPVShaders are the single source for which shaders ship, where they come
from, their authors and licences, and whether Flayer changed them. This script renders two tables from them into the
region of THIRD_PARTY_NOTICES.md between the GENERATED markers, and copies the published notice documents into the
application's resource folder (Sources/Flayer/Resources/Notices), which is what the Help menu opens.

    python3 scripts/generate-third-party-notices.py           rewrite the tables and the resource copies
    python3 scripts/generate-third-party-notices.py --check   exit 1 when anything is out of date

Entries of the compatibility pack (kind "local-metal-port") are never listed: they are not part of the public tree.
"""
import json
import re
import sys
import urllib.parse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SHADERS = ROOT / "Sources/Flayer/Resources/MPVShaders"
NOTICES = ROOT / "Sources/Flayer/Resources/Notices"
DOCUMENT = ROOT / "THIRD_PARTY_NOTICES.md"
BEGIN = "<!-- BEGIN GENERATED SHADER TABLES (scripts/generate-third-party-notices.py) -->"
END = "<!-- END GENERATED SHADER TABLES -->"
MYSOFA_BEGIN = "<!-- BEGIN GENERATED LIBMYSOFA NOTICES (scripts/generate-third-party-notices.py) -->"
MYSOFA_END = "<!-- END GENERATED LIBMYSOFA NOTICES -->"
DATA_BEGIN = "<!-- BEGIN GENERATED SURROUND DATA NOTICE (scripts/generate-third-party-notices.py) -->"
DATA_END = "<!-- END GENERATED SURROUND DATA NOTICE -->"
MODEL_BEGIN = "<!-- BEGIN GENERATED MODEL DATA NOTICE (scripts/generate-third-party-notices.py) -->"
MODEL_END = "<!-- END GENERATED MODEL DATA NOTICE -->"
LICENCES = ROOT / "third_party/licenses"
MYSOFA_NOTICES = [
    ("libmysofa-1.3.5-LICENSE.txt", "libmysofa itself: `LICENSE` (Symonics GmbH, Christian Hoene)"),
    ("libmysofa-1.3.5-speex-resampler.txt", "Speex resampler: `src/resampler/speex_resampler.c` and `.h` (Jean-Marc Valin, Thorvald Natvig)"),
    ("libmysofa-1.3.5-speex-xiph.txt", "Speex support headers: `src/resampler/arch.h` and `stack_alloc.h` (Jean-Marc Valin, Xiph.org Foundation form)"),
    ("libmysofa-1.3.5-kdtree.txt", "kd-tree: `src/hrtf/kdtree.c` and `.h` (John Tsiombikas, with credit to Tamas Nepusz)"),
]
PUBLISHED = ["THIRD_PARTY_NOTICES.md", "ACKNOWLEDGEMENTS.md", "LICENSE"]
# A published document whose copy in the resource folder has another name (a plain-text licence opens in any viewer).
BUNDLED_NAME = {"LICENSE": "LICENSE.txt"}
PACK_KINDS = {"local-metal-port"}


def load(name):
    return json.loads((SHADERS / name).read_text(encoding="utf-8"))


def modified(entry, text):
    return "yes" if "Modified by Flayer" in text else "no"


def upstream_file(entry):
    url = entry.get("sourceURL", "")
    parsed = urllib.parse.urlparse(url)
    parts = [urllib.parse.unquote(p) for p in parsed.path.split("/") if p]
    if "releases" in parts and "download" in parts:
        return parts[-1]
    if parsed.netloc == "gist.githubusercontent.com":
        return parts[-1]
    commit = entry.get("commit", "")
    if commit in parts:
        return "/".join(parts[parts.index(commit) + 1:])
    return parts[-1] if parts else ""


def render():
    ports = load("01 着色器目录.json")["ports"]
    sources = load("02 开源着色器来源.json")
    tags = {}
    for upstream in sources.get("upstreams", []):
        for item in upstream.get("commits", []):
            tags[item["commit"]] = item["tag"]
    lines = [BEGIN, "", "#### Ports of MPC-HC pixel shaders", "",
             "| Effect | Upstream file | MPC-HC release | Commit | Algorithm changed |", "| --- | --- | --- | --- | --- |"]
    for entry in sorted((e for e in ports if e["kind"] == "mpc-hc-port"), key=lambda e: e["id"].lower()):
        text = (SHADERS / entry["resource"]).read_text(encoding="utf-8")
        commit = entry["upstreamCommit"]
        lines.append(f"| `{entry['id']}` | `{entry['originalFile']}` | {tags.get(commit, '')} | `{commit}` | {modified(entry, text)} |")
    derived = [e for e in sources["ports"] if e["kind"] == "mpc-hc-derived"]
    for entry in derived:
        text = (SHADERS / entry["resource"]).read_text(encoding="utf-8")
        commit = entry["upstreamCommit"]
        lines.append(f"| `{entry['id']}` | `{entry['originalFile']}` (derived, runs after scaling) | {tags.get(commit, '')} | `{commit}` | {modified(entry, text)} |")
    originals = [e for e in ports if e["kind"] == "flayer-original"]
    lines += ["", "Flayer's own effect" + ("s" if len(originals) != 1 else "") + " in the same catalog: "
              + ", ".join(f"`{e['id']}` ({e['license']})" for e in originals)
              + ". It is written from the ITU-R BT.601 and BT.709 definitions and contains no third-party code.", ""]
    lines += ["#### Shaders from other projects", "",
              "| Shader | Upstream file | Author | Licence | Source and pinned revision | Changed by Flayer |", "| --- | --- | --- | --- | --- | --- |"]
    notes = []
    for entry in sources["ports"]:
        if entry["kind"] != "open-source":
            continue
        text = (SHADERS / entry["resource"]).read_text(encoding="utf-8")
        changed = "yes" if entry.get("patches") or entry.get("sourceSHA256") != entry.get("sha256") else "no"
        if changed == "yes" and "Modified by Flayer" not in text:
            changed = "yes (notice missing)"
        lines.append(f"| `{entry['id']}` | `{upstream_file(entry)}` | {entry['author']} | {entry['license']} | "
                     f"{entry['upstream']} at `{entry['commit']}` | {changed} |")
        if entry.get("attributionNote"):
            notes.append(f"- `{entry['id']}`: {entry['attributionNote']}")
    lines += ["", "Notes on individual files:", ""] + sorted(set(notes)) + ["", END]
    return "\n".join(lines)


def render_mysofa():
    """The four notices, each as a fenced block holding the pinned file exactly (the files end with a newline and contain no triple backtick)."""
    lines = [MYSOFA_BEGIN, ""]
    for file, title in MYSOFA_NOTICES:
        text = (LICENCES / file).read_text(encoding="latin-1")
        if "```" in text or not text.endswith("\n"):
            sys.exit(f"{file} cannot be reproduced in a fenced block")
        lines += [f"**{title}**", "", "```text", text + "```", ""]
    lines.append(MYSOFA_END)
    return "\n".join(lines)


def render_surround_data():
    index = json.loads((ROOT / "third_party/audio-data/index.json").read_text(encoding="utf-8"))
    return "\n>\n".join(["> " + line for line in index["attribution"]]).join([DATA_BEGIN + "\n\n", "\n\n" + DATA_END])


def render_model_data():
    """The attribution lines of third_party/model-data/index.json, then each licence text verbatim in a fenced block."""
    folder = ROOT / "third_party/model-data"
    index = json.loads((folder / "index.json").read_text(encoding="utf-8"))
    lines = [MODEL_BEGIN, "", "\n>\n".join("> " + line for line in index["attribution"]), ""]
    for entry in index["files"]:
        text = (folder / entry["licenceFile"]).read_text(encoding="utf-8")
        if "```" in text:
            sys.exit(f"{entry['licenceFile']} cannot be reproduced in a fenced block")
        lines += [f"**{entry['licenceFile']}**", "", "```text", text.rstrip("\n"), "```", ""]
    lines.append(MODEL_END)
    return "\n".join(lines)


def current_document():
    return DOCUMENT.read_text(encoding="utf-8")


def replace_region(document, block, begin=BEGIN, end=END):
    pattern = re.compile(re.escape(begin) + r".*?" + re.escape(end), re.S)
    if not pattern.search(document):
        sys.exit(f"{DOCUMENT.name} has no generated region ({begin})")
    return pattern.sub(lambda _: block, document, count=1)


def main():
    check = "--check" in sys.argv[1:]
    updated = replace_region(current_document(), render())
    updated = replace_region(updated, render_mysofa(), MYSOFA_BEGIN, MYSOFA_END)
    updated = replace_region(updated, render_surround_data(), DATA_BEGIN, DATA_END)
    updated = replace_region(updated, render_model_data(), MODEL_BEGIN, MODEL_END)
    problems = []
    if updated != current_document():
        problems.append(f"{DOCUMENT.name}: a generated region (shader tables, libmysofa notices, surround data notice, model data notice) is out of date")
        if not check:
            DOCUMENT.write_text(updated, encoding="utf-8")
    for name in PUBLISHED:
        target = NOTICES / BUNDLED_NAME.get(name, name)
        wanted = updated.encode("utf-8") if name == DOCUMENT.name else (ROOT / name).read_bytes()
        if not target.exists() or target.read_bytes() != wanted:
            problems.append(f"{target.relative_to(ROOT)}: differs from {name}")
            if not check:
                NOTICES.mkdir(parents=True, exist_ok=True)
                target.write_bytes(wanted)
    if check and problems:
        print("\n".join(problems))
        sys.exit(1)
    print("up to date" if not problems else "rewrote: " + "; ".join(problems))


if __name__ == "__main__":
    main()
