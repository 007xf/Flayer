#!/usr/bin/env python3
"""Build the self-contained runtime library prefix of a Flayer release from pinned Homebrew bottles.

  python3 scripts/fetch-runtime-libraries.py --output DIR [--cache DIR ...] [--download-dir DIR]
  python3 scripts/fetch-runtime-libraries.py --verify DIR            (re-read a prefix and check it again)

Components that the project builds itself from a pinned source archive (record section "sourceBuilt": FFmpeg with libmysofa,
made by scripts/build-ffmpeg.py) need the other libraries inside the prefix they will live in, so the prefix is made in two stages:

  python3 scripts/fetch-runtime-libraries.py --output DIR --without-source-built ...   stage 1: every bottle, no source-built component
  python3 scripts/build-ffmpeg.py --output BUILD --runtime-prefix DIR ...              the component, linked against the stage 1 prefix
  python3 scripts/fetch-runtime-libraries.py --complete DIR --source-built ffmpeg=BUILD [--self-check]   stage 2: install and record it

Stage 2 checks the build manifest (every file hash, the record, the prefix it was built against), installs the keg as
Cellar/<name>/<version>, relocates it like a bottle (the neutral build prefix of the record becomes the keg, then the opt form),
signs ad hoc, and rewrites the manifest. A prefix that is still waiting for a stage 2 ("pendingSourceBuilt") is refused by
everything else.

The libraries Flayer bundles are Homebrew bottles at the versions and checksums recorded in
third_party/homebrew-formulae.json (one bottle tag, arm64_sequoia for the 0.3.x and 0.5.x releases). This script

  1. finds every bottle in the given cache folders (a file whose SHA-256 matches the record) or downloads it from
     Homebrew's bottle storage (ghcr.io, anonymous read access) into --download-dir, and refuses any file whose SHA-256
     differs from the record;
  2. extracts the bottles into DIR/Cellar/<formula>/<version> and links DIR/opt/<formula> to it, which is Homebrew's
     layout under a prefix of your own choosing;
  3. replaces the bottles' placeholders (@@HOMEBREW_PREFIX@@, @@HOMEBREW_CELLAR@@) by DIR in every text file
     (pkg-config files, *-config scripts) and in the install names, dependency names and run paths of every Mach-O file,
     so the libraries find each other inside DIR, and signs every Mach-O file again ad hoc;
  4. writes DIR/runtime-manifest.json: formula, version, bottle tag and checksum, and for every Mach-O file its
     SHA-256, architecture, minimum macOS version, kind and the non-system libraries it references.

It stops, and leaves no manifest, when a checksum differs, when a Mach-O file is not arm64 or requires a macOS newer than
--max-minimum (default 15.0), when a Mach-O file still references anything outside DIR and the system, or when a
placeholder remains. Nothing outside DIR (and the download folder) is written, and /opt/homebrew is never read or changed.
Formulae listed under "buildOnly" in the record (headers and pkg-config files needed to configure libmpv, for example
vapoursynth) are extracted without their Mach-O files and are not part of the bundle.

DIR is not movable: install names are absolute paths into it, as in a Homebrew prefix. package-flayer.py rewrites them
to relative ones inside the application.
"""
from __future__ import annotations

import argparse
import fnmatch
import hashlib
import importlib.util
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tarfile

sys.dont_write_bytecode = True


def _load_release_records():
    spec = importlib.util.spec_from_file_location("flayer_release_records_for_fetch", pathlib.Path(__file__).resolve().parent / "flayer_release_records.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


release_records = _load_release_records()  # the one list of required filters (REQUIRED_FILTERS) lives there
SCHEMA = 1
PLACEHOLDER_PREFIX = "@@HOMEBREW_PREFIX@@"
PLACEHOLDER_CELLAR = "@@HOMEBREW_CELLAR@@"
SYSTEM_PREFIXES = ("/usr/lib/", "/System/Library/")
MANIFEST_NAME = "runtime-manifest.json"
RECORD_DEFAULT = pathlib.Path(__file__).resolve().parent.parent / "third_party" / "homebrew-formulae.json"
HOMEBREW_DOWNLOADS = pathlib.Path.home() / "Library" / "Caches" / "Homebrew" / "downloads"
BOTTLE_URL = re.compile(r"^https://ghcr\.io/v2/homebrew/core/([a-z0-9@._+/-]+)/blobs/sha256:([0-9a-f]{64})$")
MACHO_THIN_64 = b"\xcf\xfa\xed\xfe"
SOURCE_BUILT_CONFIGURE_FORBIDDEN = ("--enable-nonfree",)


def _load_audit():
    """scripts/macho_audit.py, loaded by path (the script may run in isolated mode, without its folder on sys.path)."""
    spec = importlib.util.spec_from_file_location("flayer_macho_audit", pathlib.Path(__file__).resolve().parent / "macho_audit.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# ------------------------------------------------------------------------------------------------ pure helpers
audit = _load_audit()
Failure = audit.AuditError  # one error type for both modules
parse_version = audit.parse_version
version_exceeds = audit.version_exceeds
macho_arch = audit.macho_arch
is_fat_macho = audit.is_fat_macho
parse_load_commands = audit.parse_load_commands


def substitute_placeholders(data: bytes, prefix: str) -> bytes:
    return data.replace(PLACEHOLDER_CELLAR.encode(), (prefix + "/Cellar").encode()).replace(PLACEHOLDER_PREFIX.encode(), prefix.encode())


def is_system_reference(name: str) -> bool:
    return name.startswith(SYSTEM_PREFIXES)


def inside(path: str, prefix: str) -> bool:
    return path == prefix or path.startswith(prefix.rstrip("/") + "/")


def expand_rpath(rpath: str, file_dir: str, prefix: str) -> str:
    rpath = rpath.replace(PLACEHOLDER_CELLAR, prefix + "/Cellar").replace(PLACEHOLDER_PREFIX, prefix)
    if rpath.startswith(("@loader_path", "@executable_path")):
        rest = rpath.split("/", 1)[1] if "/" in rpath else ""
        rpath = os.path.normpath(os.path.join(file_dir, rest))
    return rpath


def rewrite_reference(name: str, prefix: str, file_path: str, rpaths: list, exists=os.path.exists, source_built=None) -> str:
    """The new text of one dependency or install name. `file_path` is the absolute path of the Mach-O file in the new
    prefix (used for @loader_path and @rpath). `source_built` maps the neutral build prefix of a source-built component
    (for example /opt/flayer-ffmpeg-build) to the keg that replaces it inside the prefix. Raises Failure for a reference that
    cannot be placed inside the prefix."""
    if is_system_reference(name):
        return name
    for build_prefix, keg in (source_built or {}).items():
        if name.startswith(build_prefix.rstrip("/") + "/"):
            return keg + name[len(build_prefix.rstrip("/")):]
    if name.startswith(PLACEHOLDER_CELLAR):
        return prefix + "/Cellar" + name[len(PLACEHOLDER_CELLAR):]
    if name.startswith(PLACEHOLDER_PREFIX):
        return prefix + name[len(PLACEHOLDER_PREFIX):]
    file_dir = os.path.dirname(file_path)
    if name.startswith("@loader_path/") or name.startswith("@executable_path/"):
        target = os.path.normpath(os.path.join(file_dir, name.split("/", 1)[1]))
        if inside(target, prefix) and exists(target):
            return target
        raise Failure("%s: %s does not resolve inside the prefix" % (file_path, name))
    if name.startswith("@rpath/"):
        leaf = name[len("@rpath/"):]
        for rpath in rpaths:
            candidate = os.path.normpath(os.path.join(expand_rpath(rpath, file_dir, prefix), leaf))
            if inside(candidate, prefix) and exists(candidate):
                return candidate
        raise Failure("%s: %s is not found through its run paths %s" % (file_path, name, rpaths))
    if inside(name, prefix):
        return name
    raise Failure("%s references %s, which is outside the prefix and the system" % (file_path, name))


def opt_form(path: str, prefix: str) -> str:
    """Cellar/<formula>/<version>/x -> opt/<formula>/x, the stable spelling Homebrew uses for install names."""
    m = re.fullmatch(re.escape(prefix) + r"/Cellar/([^/]+)/[^/]+/(.+)", path)
    return "%s/opt/%s/%s" % (prefix, m.group(1), m.group(2)) if m else path


def plan_relocation(info: dict, prefix: str, file_path: str, exists=os.path.exists, source_built=None) -> dict:
    """What has to change in one Mach-O file: {'id': new id or None, 'changes': [(old, new)], 'delete_rpaths': [...]}.
    Every @rpath dependency is replaced by an absolute path, so every run path can go."""
    plan = {"id": None, "changes": [], "delete_rpaths": list(info["rpaths"])}
    neutral = tuple(b.rstrip("/") + "/" for b in (source_built or {}))
    if info["id"]:
        own = info["id"]
        if own.startswith(("@rpath/", PLACEHOLDER_PREFIX, PLACEHOLDER_CELLAR) + neutral):
            new = file_path if own.startswith("@rpath/") else rewrite_reference(own, prefix, file_path, info["rpaths"], exists=exists, source_built=source_built)
            new = opt_form(new, prefix)
            plan["id"] = new
    for name, _weak in info["deps"]:
        if info["id"] and name == info["id"]:
            continue  # install_name_tool -id changes it; the load command list repeats the id for dylibs
        new = opt_form(rewrite_reference(name, prefix, file_path, info["rpaths"], exists=exists, source_built=source_built), prefix)
        if new != name:
            plan["changes"].append((name, new))
    return plan


def check_macho_entry(entry: dict, prefix: str, max_minimum: str) -> list:
    """Problems of one manifest entry (empty = fine): architecture, minimum OS, references outside the prefix."""
    path = entry.get("path", "?")
    problems = []
    if entry.get("arch") != "arm64":
        problems.append("%s: architecture %s, expected arm64" % (path, entry.get("arch")))
    minos = entry.get("minos")
    if not minos:
        problems.append("%s: no minimum macOS version" % path)
    elif version_exceeds(minos, max_minimum):
        problems.append("%s: requires macOS %s, above the allowed %s" % (path, minos, max_minimum))
    for reference in entry.get("references", []):
        if not (is_system_reference(reference) or inside(reference, prefix)):
            problems.append("%s: references %s outside the prefix and the system" % (path, reference))
    if entry.get("unresolvedReferences") and entry.get("inClosure"):
        problems.append("%s: references files that are not in the prefix: %s" % (path, ", ".join(entry["unresolvedReferences"])))
    return problems


def check_manifest(manifest: dict, max_minimum: str) -> list:
    """Every Mach-O file must be arm64, within the minimum and reference only the prefix and the system. Files that the
    bundle closure reaches must also have every referenced file in the prefix; the other files of the bottles (command line
    tools and plug-ins that need formulae outside the release) may not."""
    prefix = manifest["prefix"]
    problems = []
    for name, formula in manifest["formulae"].items():
        if formula.get("buildOnly"):
            if formula.get("macho"):
                problems.append("%s: a build-only formula carries Mach-O files" % name)
            continue
        if not formula.get("macho"):
            problems.append("%s: no Mach-O files" % name)
        for entry in formula.get("macho", []):
            problems += check_macho_entry(entry, prefix, max_minimum)
    return problems


def closure_of(entries: list, roots: list, prefix: str, real=os.path.realpath) -> tuple:
    """(set of manifest paths reached from the roots, problems). `entries` are manifest entries, `roots` are paths below the
    prefix (opt/<formula>/...). A reference to a file that is not among the entries is not followed here (the entry check
    reports it as unresolved)."""
    by_real = {real(os.path.join(prefix, e["path"])): e for e in entries}
    reached, problems, queue = set(), [], []
    for root in roots:
        entry = by_real.get(real(os.path.join(prefix, root)))
        if entry is None:
            problems.append("runtime root %s is not a Mach-O file of the prefix" % root)
        else:
            queue.append(entry)
    while queue:
        entry = queue.pop()
        if entry["path"] in reached:
            continue
        reached.add(entry["path"])
        for reference in entry["references"]:
            nxt = by_real.get(real(reference)) if inside(reference, prefix) else None
            if nxt is not None:
                queue.append(nxt)
    return reached, problems


def active_roots(roots: list, pending: list) -> list:
    """The runtime roots (opt/<formula>/...) that exist in a stage 1 prefix: those of components that are still to come are checked by stage 2."""
    return [r for r in roots if r.split("/")[1] not in pending]


def summarise_minimums(manifest: dict) -> dict:
    counts = {}
    for formula in manifest["formulae"].values():
        for entry in formula.get("macho", []):
            key = "%s / %s" % (entry["minos"], entry["arch"])
            counts[key] = counts.get(key, 0) + 1
    return dict(sorted(counts.items()))


def validate_record(record: dict, tag: str) -> list:
    """The bottle data every formula of the record must carry for the given tag."""
    problems = []
    for section in ("formulae", "buildOnly"):
        for name, item in record.get(section, {}).items():
            bottle = item.get("bottle")
            if not isinstance(bottle, dict):
                problems.append("%s: no bottle entry" % name)
                continue
            if bottle.get("tag") != tag and not (section == "buildOnly" and bottle.get("tag") == "all"):
                problems.append("%s: bottle tag %s, expected %s" % (name, bottle.get("tag"), tag))
            if section == "buildOnly" and not item.get("extract"):
                problems.append("%s: a build-only formula needs the list of folders to extract" % name)
            sha, url = bottle.get("sha256", ""), bottle.get("url", "")
            if not re.fullmatch(r"[0-9a-f]{64}", sha):
                problems.append("%s: bottle sha256 is not a SHA-256" % name)
            m = BOTTLE_URL.match(url)
            if not m or m.group(2) != sha:
                problems.append("%s: bottle url must be https://ghcr.io/v2/homebrew/core/<repo>/blobs/sha256:<bottle sha256>" % name)
    return problems


def validate_source_built(record: dict) -> list:
    """The data every component under "sourceBuilt" must carry (an empty list is fine: nothing is built from source)."""
    problems = []
    sha = re.compile(r"[0-9a-f]{64}")
    commit = re.compile(r"[0-9a-f]{40}")
    bottles = set(record.get("formulae", {})) | set(record.get("buildOnly", {}))
    for name, item in record.get("sourceBuilt", {}).items():
        def bad(text):
            problems.append("%s: %s" % (name, text))

        if name in record.get("formulae", {}) or name in record.get("buildOnly", {}):
            bad("is listed both as a bottle and as source-built")
        if item.get("kind") != "source":
            bad('kind must be "source"')
        version, upstream = item.get("version", ""), item.get("upstreamVersion", "")
        if not upstream or not re.fullmatch(re.escape(upstream) + r"_[A-Za-z0-9.]+", version):
            bad("version must be <upstreamVersion>_<project revision>, for example 9.0.2_flayer1")
        if not str(item.get("source", "")).startswith("https://"):
            bad("source must be an https address")
        if not sha.fullmatch(str(item.get("sourceSHA256", ""))):
            bad("sourceSHA256 is not a SHA-256")
        if not isinstance(item.get("sourceBytes"), int) or item["sourceBytes"] <= 0:
            bad("sourceBytes must be the size of the source archive")
        prefix = str(item.get("buildPrefix", ""))
        if not prefix.startswith("/opt/") or prefix.endswith("/"):
            bad("buildPrefix must be a neutral absolute folder below /opt/")
        configure = item.get("configure")
        if not isinstance(configure, list) or not configure:
            bad("configure must list the arguments")
        else:
            if ("--prefix=" + prefix) not in configure:
                bad("configure must carry --prefix=<buildPrefix>")
            for flag in SOURCE_BUILT_CONFIGURE_FORBIDDEN:
                if flag in configure:
                    bad("configure contains " + flag)
        missing = [f for f in release_records.REQUIRED_FILTERS if f not in (item.get("requiredFilters") or [])]
        if missing:
            bad("requiredFilters must list " + ", ".join(missing))
        if not (item.get("recipeBasis") or {}).get("tapRevision"):
            bad("recipeBasis needs the tap revision of the formula it follows")
        for embedded in item.get("embedded", []):
            label = "embedded " + str(embedded.get("name"))
            if not sha.fullmatch(str(embedded.get("sourceSHA256", ""))) or not commit.fullmatch(str(embedded.get("sourceCommit", ""))) or not str(embedded.get("source", "")).startswith("https://"):
                bad(label + " needs an https source, a SHA-256 and a commit")
            if not embedded.get("licence") or not embedded.get("linking"):
                bad(label + " needs its licence and how it is linked")
        for linked in item.get("linkedBottles", []):
            if linked not in bottles:
                bad("linkedBottles names %s, which is not a bottle of the record" % linked)
    return problems


def check_source_built_manifest(build: dict, entry: dict, prefix_manifest_sha256: str, max_minimum: str) -> list:
    """Problems of a build manifest written by scripts/build-ffmpeg.py against the record entry and the prefix it will join."""
    problems = []
    for key, recorded in (("version", "version"), ("upstreamVersion", "upstreamVersion"), ("sourceURL", "source"), ("sourceSHA256", "sourceSHA256"),
                          ("sourceBytes", "sourceBytes"), ("buildPrefix", "buildPrefix"), ("configureArguments", "configure")):
        if build.get(key) != entry.get(recorded):
            problems.append("build manifest %s is %r, the record says %r" % (key, build.get(key), entry.get(recorded)))
    if build.get("prefixManifestSHA256") != prefix_manifest_sha256:
        problems.append("the component was built against a different prefix (manifest %s, this prefix %s)" % (build.get("prefixManifestSHA256"), prefix_manifest_sha256))
    wanted = [(e["name"], e["version"], e["sourceSHA256"], e["sourceCommit"]) for e in entry.get("embedded", [])]
    found = [(e.get("name"), e.get("version"), e.get("sourceSHA256"), e.get("sourceCommit")) for e in build.get("embedded", [])]
    if wanted != found:
        problems.append("the embedded libraries of the build manifest differ from the record")
    try:
        if version_exceeds(build.get("deploymentTarget", ""), max_minimum):
            problems.append("built for macOS %s, above the allowed %s" % (build.get("deploymentTarget"), max_minimum))
    except Failure:
        problems.append("the build manifest has no usable deployment target")
    for flag in SOURCE_BUILT_CONFIGURE_FORBIDDEN:
        if flag in build.get("configureArguments", []):
            problems.append("built with " + flag)
    if not isinstance(build.get("files"), dict) or not build["files"]:
        problems.append("the build manifest lists no files")
    comparison = build.get("comparisonWithBaseline")
    if not isinstance(comparison, dict) or not isinstance(comparison.get("problems"), list):
        problems.append("the build was not compared with the baseline prefix (run scripts/build-ffmpeg.py with --baseline-prefix)")
    elif comparison["problems"]:
        problems.append("the comparison with the baseline prefix recorded problems: " + "; ".join(str(x) for x in comparison["problems"][:5]))
    return problems


def keg_inventory(keg: pathlib.Path, skip=()) -> dict:
    """{relative path: {'sha256': ...} or {'symlink': target}} for every file and link below the keg, except `skip` (relative paths)."""
    result = {}
    for current, dirs, files in os.walk(keg):
        dirs.sort()
        for name in sorted(files + [d for d in dirs if (pathlib.Path(current) / d).is_symlink()]):
            path = pathlib.Path(current) / name
            relative = path.relative_to(keg).as_posix()
            if relative in skip:
                continue
            if path.is_symlink():
                result[relative] = {"symlink": os.readlink(path)}
            elif path.is_file():
                result[relative] = {"sha256": file_sha256(path)}
    return result


def check_keg_inventory(found: dict, listed: dict) -> list:
    """The files of a keg against the list of the build manifest: nothing missing, nothing added, nothing changed."""
    problems = ["missing: " + p for p in sorted(set(listed) - set(found))] + ["not in the build manifest: " + p for p in sorted(set(found) - set(listed))]
    for path in sorted(set(listed) & set(found)):
        if listed[path] != found[path]:
            problems.append("changed after the build: " + path)
    return problems


# ------------------------------------------------------------------------------------------------ system calls
def run(args, check=True):
    result = subprocess.run([str(a) for a in args], capture_output=True, text=True)
    if check and result.returncode:
        raise Failure("%s failed: %s" % (" ".join(str(a) for a in args[:3]), (result.stderr or result.stdout).strip()[-400:]))
    return result.stdout


def file_sha256(path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def read_header(path) -> bytes:
    with open(path, "rb") as f:
        return f.read(8)


def candidate_cache_files(name: str, tag: str, folders) -> list:
    wanted = {name, name.replace("@", "_at_")}
    found = []
    for folder in folders:
        if not folder.is_dir():
            continue
        for f in sorted(folder.iterdir()):
            if not f.is_file() or not f.name.endswith(".tar.gz") or tag not in f.name:
                continue
            if any(("--%s--" % w) in f.name or f.name.startswith(w + "--") for w in wanted):
                found.append(f)
    return found


def download(url: str, destination: pathlib.Path):
    """GET a ghcr.io blob with the system's curl (macOS trust store): anonymous token first, then the blob; curl follows the
    redirect to the storage host without forwarding the token."""
    m = BOTTLE_URL.match(url)
    if not m:
        raise Failure("not a Homebrew bottle address: " + url)
    common = ["/usr/bin/curl", "--fail", "--silent", "--show-error", "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "20", "--retry", "2"]
    token_url = "https://ghcr.io/token?service=ghcr.io&scope=repository:homebrew/core/%s:pull" % m.group(1)
    token = json.loads(run(common + ["--max-time", "60", token_url]))["token"]
    partial = destination.with_name(destination.name + ".part")
    run(common + ["--location", "--max-time", "900", "-H", "Authorization: Bearer " + token, "--output", partial, url])
    partial.replace(destination)


def obtain_bottle(name: str, item: dict, caches, download_dir: pathlib.Path, offline: bool) -> tuple:
    bottle = item["bottle"]
    expected = bottle["sha256"]
    for candidate in candidate_cache_files(name, bottle["tag"], caches):
        if file_sha256(candidate) == expected:
            return candidate, "cache"
    target = download_dir / ("%s--%s--%s.tar.gz" % (name.replace("@", "_at_"), item["version"], bottle["tag"]))
    if target.is_file() and file_sha256(target) == expected:
        return target, "download folder"
    if offline:
        raise Failure("%s: no bottle with SHA-256 %s in the caches and --offline was given" % (name, expected))
    download_dir.mkdir(parents=True, exist_ok=True)
    download(bottle["url"], target)
    got = file_sha256(target)
    if got != expected:
        target.unlink()
        raise Failure("%s: downloaded bottle has SHA-256 %s, the record says %s" % (name, got, expected))
    return target, "downloaded"


def check_bottle_member(member, formula: str, version: str):
    """Raises Failure unless the member is a plain file, directory or a link that stays inside <formula>/<version>."""
    parts = pathlib.PurePosixPath(member.name).parts
    if member.name.startswith("/") or ".." in parts or not parts or parts[0] != formula:
        raise Failure("%s: bottle member outside the formula: %s" % (formula, member.name))
    if len(parts) >= 2 and parts[1] != version:
        raise Failure("%s: bottle holds version %s, the record says %s" % (formula, parts[1], version))
    if member.isdev() or member.isfifo():
        raise Failure("%s: special file in bottle: %s" % (formula, member.name))
    if member.issym() or member.islnk():
        target = member.linkname
        resolved = os.path.normpath(os.path.join(os.path.dirname(member.name), target))
        if os.path.isabs(target) or not resolved.startswith("%s/%s/" % (formula, version)):
            raise Failure("%s: link leaves the formula: %s -> %s" % (formula, member.name, target))


def extract_bottle(archive: pathlib.Path, name: str, item: dict, cellar: pathlib.Path, only=None):
    """Extracts <name>/<version>/... below `cellar` (only the listed subfolders when `only` is given). Every member that is
    extracted is checked first; members of folders that are skipped are not looked at."""
    with tarfile.open(archive, "r:gz") as tar:
        selected = []
        for member in tar.getmembers():
            parts = pathlib.PurePosixPath(member.name).parts
            if only is not None and len(parts) > 2:
                relative = "/".join(parts[2:])
                if not any(fnmatch.fnmatchcase(relative, o) or fnmatch.fnmatchcase(relative, o + "/*") for o in only):
                    continue
            check_bottle_member(member, name, item["version"])
            selected.append(member)
        cellar.mkdir(parents=True, exist_ok=True)
        for member in selected:
            if hasattr(tarfile, "data_filter"):
                tar.extract(member, cellar, filter="data")
            else:
                tar.extract(member, cellar)


def find_macho_files(root: pathlib.Path):
    for current, dirs, files in os.walk(root):
        dirs.sort()
        for name in sorted(files):
            path = pathlib.Path(current) / name
            if path.is_symlink() or not path.is_file():
                continue
            header = read_header(path)
            if is_fat_macho(header):
                raise Failure("fat Mach-O file, expected thin arm64: %s" % path)
            if header[:4] == MACHO_THIN_64:
                yield path
            elif header[:4] in (b"\xfe\xed\xfa\xcf", b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe"):
                raise Failure("unexpected Mach-O flavour (not 64-bit little endian): %s" % path)


def relocate_text_files(root: pathlib.Path, prefix: str, macho: set) -> int:
    count = 0
    for current, dirs, files in os.walk(root):
        for name in files:
            path = pathlib.Path(current) / name
            if path.is_symlink() or not path.is_file() or path in macho:
                continue
            data = path.read_bytes()
            if b"@@HOMEBREW" in data:
                updated = substitute_placeholders(data, prefix)
                if b"@@HOMEBREW" in updated:
                    raise Failure("an unknown placeholder remains in %s" % path)
                mode = path.stat().st_mode
                path.chmod(mode | 0o200)
                path.write_bytes(updated)
                path.chmod(mode)
                count += 1
    return count


def relocate_macho(path: pathlib.Path, prefix: str, source_built=None):
    info = parse_load_commands(run(["otool", "-l", path]))
    plan = plan_relocation(info, prefix, str(path), source_built=source_built)
    mode = path.stat().st_mode
    path.chmod(mode | 0o200)
    command = ["install_name_tool"]
    if plan["id"]:
        command += ["-id", plan["id"]]
    for old, new in plan["changes"]:
        command += ["-change", old, new]
    for rpath in plan["delete_rpaths"]:
        command += ["-delete_rpath", rpath]
    if len(command) > 1:
        run(command + [path])
    run(["codesign", "--force", "--sign", "-", path])
    path.chmod(mode)


def describe_macho(path: pathlib.Path, prefix: pathlib.Path) -> dict:
    info = parse_load_commands(run(["otool", "-l", path]))
    own = info["id"]
    references = sorted({name for name, _ in info["deps"] if name != own})
    if info["rpaths"]:
        references += ["rpath:" + r for r in info["rpaths"]]
    arch = macho_arch(read_header(path))
    flavour = run(["file", "-b", path]).split(",")[0]
    kind = "dylib" if "shared library" in flavour else "bundle" if "bundle" in flavour else "executable"
    kept = [r for r in references if not r.startswith("rpath:")]
    missing = [r for r in kept if inside(r, str(prefix)) and not os.path.exists(r)]
    return {"path": path.relative_to(prefix).as_posix(), "sha256": file_sha256(path), "arch": arch, "minos": info["minos"], "platform": info["platform"],
            "kind": kind, "id": own, "references": kept, "unresolvedReferences": missing, "runPaths": info["rpaths"]}


def other_files_digest(prefix: pathlib.Path, macho_paths: set) -> tuple:
    """(SHA-256, count) over the path and content of every regular file of the Cellar that is not a Mach-O file listed in the
    manifest: headers, pkg-config files, licence texts, receipts. The Mach-O files carry their own hashes."""
    digest = hashlib.sha256()
    count = 0
    for current, dirs, files in os.walk(prefix / "Cellar"):
        dirs.sort()
        for name in sorted(files):
            path = pathlib.Path(current) / name
            relative = path.relative_to(prefix).as_posix()
            if path.is_symlink() or not path.is_file() or relative in macho_paths:
                continue
            digest.update(relative.encode() + b"\0" + hashlib.sha256(path.read_bytes()).digest())
            count += 1
    return digest.hexdigest(), count


def build(args) -> dict:
    record = json.loads(args.record.read_text(encoding="utf-8"))
    problems = validate_record(record, args.tag) + validate_source_built(record)
    if problems:
        raise Failure("the record is not usable:\n  " + "\n  ".join(problems))
    pending = sorted(record.get("sourceBuilt", {}))
    if pending and not args.without_source_built:
        raise Failure("the record lists source-built components (%s): make the prefix in two stages, see the top of this script (--without-source-built, then --complete)" % ", ".join(pending))
    prefix = args.output.expanduser().resolve()
    if prefix.exists() and any(prefix.iterdir()):
        raise Failure("%s exists and is not empty; give a new folder" % prefix)
    caches = [pathlib.Path(c).expanduser() for c in (args.cache if args.cache is not None else [HOMEBREW_DOWNLOADS])]
    download_dir = (args.download_dir or prefix.parent / (prefix.name + "-bottles")).expanduser().resolve()
    cellar = prefix / "Cellar"
    prefix.mkdir(parents=True, exist_ok=True)
    jobs = [(n, i, False) for n, i in record["formulae"].items()] + [(n, i, True) for n, i in record.get("buildOnly", {}).items()]
    sources = {}
    for name, item, build_only in jobs:
        archive, where = obtain_bottle(name, item, caches, download_dir, args.offline)
        sources[name] = (archive, where)
        print("%-16s %-12s %s" % (name, item["version"], where), flush=True)
        extract_bottle(archive, name, item, cellar, only=item["extract"] if build_only else None)
        (prefix / "opt").mkdir(exist_ok=True)
        link = prefix / "opt" / name
        link.symlink_to("../Cellar/%s/%s" % (name, item["version"]))
    prefix_text = str(prefix)
    machos = list(find_macho_files(cellar))
    text_count = relocate_text_files(cellar, prefix_text, set(machos))
    for path in machos:
        relocate_macho(path, prefix_text)
    formulae = {}
    for name, item, build_only in jobs:
        keg = cellar / name / item["version"]
        entries = [] if build_only else [describe_macho(p, prefix) for p in machos if keg in p.parents]
        formulae[name] = {"version": item["version"], "bottleTag": item["bottle"]["tag"], "bottleSHA256": item["bottle"]["sha256"],
                          "bottleSource": sources[name][1], "buildOnly": build_only, "macho": entries}
    manifest = {"schema": SCHEMA, "prefix": prefix_text, "bottleTag": args.tag, "maxMinimumMacOS": args.max_minimum,
                "record": "third_party/homebrew-formulae.json", "recordSHA256": file_sha256(args.record), "textFilesRelocated": text_count,
                "formulae": formulae}
    entries = [e for f in formulae.values() for e in f["macho"]]
    reached, root_problems = closure_of(entries, active_roots(record.get("runtimeRoots", []), pending), prefix_text)
    for entry in entries:
        entry["inClosure"] = entry["path"] in reached
    manifest["runtimeRoots"] = record.get("runtimeRoots", [])
    manifest["closureSize"] = len(reached)
    if pending:
        manifest["pendingSourceBuilt"] = pending
    problems = root_problems + check_manifest(manifest, args.max_minimum)
    if problems:
        raise Failure("the prefix does not meet its requirements:\n  " + "\n  ".join(problems))
    manifest["summaryByMinimumAndArchitecture"] = summarise_minimums(manifest)
    manifest["otherFilesSHA256"], manifest["otherFiles"] = other_files_digest(prefix, {e["path"] for e in entries})
    return manifest


def residue_scan(prefix: pathlib.Path) -> list:
    hits = []
    for current, dirs, files in os.walk(prefix / "Cellar"):
        for name in files:
            p = pathlib.Path(current) / name
            if not p.is_symlink() and p.is_file() and b"@@HOMEBREW" in p.read_bytes():
                hits.append(p.relative_to(prefix).as_posix())
    return hits


def self_check(prefix: pathlib.Path, manifest: dict, required_filters=()) -> list:
    """Loads every dylib with dlopen in a clean process and runs ffmpeg and ffprobe, all from inside the prefix."""
    problems = []
    env = {"PATH": "/usr/bin:/bin", "HOME": str(prefix)}
    for formula in manifest["formulae"].values():
        for entry in formula["macho"]:
            if entry["kind"] != "dylib" or not entry.get("inClosure"):
                continue
            result = subprocess.run([sys.executable, "-I", "-c", "import ctypes,sys; ctypes.CDLL(sys.argv[1])", str(prefix / entry["path"])],
                                    capture_output=True, text=True, env=env)
            if result.returncode:
                problems.append("dlopen %s: %s" % (entry["path"], result.stderr.strip()[-200:]))
    for tool in ("ffmpeg", "ffprobe"):
        path = prefix / "opt" / "ffmpeg" / "bin" / tool
        result = subprocess.run([str(path), "-version"], capture_output=True, text=True, env=env)
        if result.returncode or "version" not in result.stdout.split("\n", 1)[0]:
            problems.append("%s -version failed" % tool)
    if required_filters:
        problems += filter_problems(prefix, required_filters)
    return problems


def filter_problems(prefix: pathlib.Path, required) -> list:
    """Runs ffmpeg -filters from inside the prefix, in a clean environment, and reports every required filter that is not listed."""
    env = {"PATH": "/usr/bin:/bin", "HOME": str(prefix)}
    result = subprocess.run([str(prefix / "opt" / "ffmpeg" / "bin" / "ffmpeg"), "-hide_banner", "-filters"], capture_output=True, text=True, env=env)
    if result.returncode:
        return ["ffmpeg -filters failed"]
    return release_records.missing_filters(result.stdout, required)


def verify(prefix: pathlib.Path, max_minimum: str, allow_pending: bool = False) -> dict:
    """Re-read an existing prefix: manifest hashes, Mach-O requirements, placeholders. A prefix that still waits for its
    source-built components (stage 1 only) is refused unless `allow_pending` is set (scripts/build-ffmpeg.py and --complete)."""
    if not (prefix / MANIFEST_NAME).is_file():
        raise Failure("%s has no %s; create the prefix with this script" % (prefix, MANIFEST_NAME))
    manifest = json.loads((prefix / MANIFEST_NAME).read_text(encoding="utf-8"))
    if manifest["prefix"] != str(prefix):
        raise Failure("the manifest was written for %s, this folder is %s (a prefix cannot be moved)" % (manifest["prefix"], prefix))
    if manifest.get("pendingSourceBuilt") and not allow_pending:
        raise Failure("the prefix is incomplete: %s still has to be built and installed (--complete)" % ", ".join(manifest["pendingSourceBuilt"]))
    problems = []
    for name, formula in manifest["formulae"].items():
        for entry in formula["macho"]:
            path = prefix / entry["path"]
            if not path.is_file() or file_sha256(path) != entry["sha256"]:
                problems.append("%s differs from the manifest" % entry["path"])
                continue
            fresh = describe_macho(path, prefix)
            if (fresh["arch"], fresh["minos"], fresh["references"]) != (entry["arch"], entry["minos"], entry["references"]):
                problems.append("%s: load commands differ from the manifest" % entry["path"])
            fresh["inClosure"] = entry.get("inClosure")
            problems += check_macho_entry(fresh, str(prefix), max_minimum)
    digest, _count = other_files_digest(prefix, {e["path"] for f in manifest["formulae"].values() for e in f["macho"]})
    if digest != manifest.get("otherFilesSHA256"):
        problems.append("the headers, pkg-config files and other non-Mach-O files differ from the manifest")
    problems += ["placeholder remains in " + p for p in residue_scan(prefix)]
    if problems:
        raise Failure("verification failed:\n  " + "\n  ".join(problems))
    return manifest


def roll_back_stage_two(prefix: pathlib.Path, installed, manifest_path: pathlib.Path, first_stage_manifest: bytes) -> None:
    """Leave the stage 1 prefix as it was: remove the installed kegs and links and write the first stage manifest back."""
    for name in installed:
        link = prefix / "opt" / name
        if link.is_symlink():
            link.unlink()
        shutil.rmtree(prefix / "Cellar" / name, ignore_errors=True)
    manifest_path.write_bytes(first_stage_manifest)


def complete(args) -> dict:
    """Stage 2: install the source-built components named by --source-built into a stage 1 prefix and rewrite its manifest."""
    prefix = args.complete.expanduser().resolve()
    manifest_path = prefix / MANIFEST_NAME
    manifest = verify(prefix, args.max_minimum, allow_pending=True)
    pending = manifest.get("pendingSourceBuilt") or []
    if not pending:
        raise Failure("%s has no pending source-built component: it is complete or was not made with --without-source-built" % prefix)
    given = {}
    for item in args.source_built or []:
        name, _, folder = item.partition("=")
        if not name or not folder or name in given:
            raise Failure("--source-built expects NAME=FOLDER, once per component: " + item)
        given[name] = pathlib.Path(folder).expanduser().resolve()
    if sorted(given) != sorted(pending):
        raise Failure("--source-built must name exactly the pending components (%s), got %s" % (", ".join(pending), ", ".join(sorted(given)) or "none"))
    record = json.loads(args.record.read_text(encoding="utf-8"))
    problems = validate_record(record, args.tag) + validate_source_built(record)
    if problems:
        raise Failure("the record is not usable:\n  " + "\n  ".join(problems))
    for name, item in {**record["formulae"], **record.get("buildOnly", {})}.items():
        have = manifest["formulae"].get(name)
        if not have or have["version"] != item["version"] or have["bottleSHA256"] != item["bottle"]["sha256"]:
            raise Failure("the prefix does not match the record for %s: make it again with this record" % name)
    if sorted(record.get("sourceBuilt", {})) != sorted(pending):
        raise Failure("the record's source-built components differ from the pending ones of the prefix")
    prefix_manifest_sha = file_sha256(manifest_path)
    first_stage_manifest = manifest_path.read_bytes()
    prefix_text = str(prefix)
    installed = []
    try:
        for name in pending:
            entry = record["sourceBuilt"][name]
            keg_source = given[name] / "keg" / name / entry["version"]
            build_manifest_path = keg_source / ".flayer" / "build-manifest.json"
            if not build_manifest_path.is_file():
                raise Failure("%s has no .flayer/build-manifest.json" % keg_source)
            build = json.loads(build_manifest_path.read_text(encoding="utf-8"))
            problems = check_source_built_manifest(build, entry, prefix_manifest_sha, args.max_minimum)
            problems += check_keg_inventory(keg_inventory(keg_source, skip={".flayer/build-manifest.json"}), build.get("files", {}))
            if problems:
                raise Failure("%s: the build result is not acceptable:\n  %s" % (name, "\n  ".join(problems)))
            keg = prefix / "Cellar" / name / entry["version"]
            if keg.exists() or (prefix / "opt" / name).exists() or (prefix / "opt" / name).is_symlink():
                raise Failure("%s is already installed in the prefix" % name)
            installed.append(name)
            keg.parent.mkdir(parents=True, exist_ok=True)
            shutil.copytree(keg_source, keg, symlinks=True)
            (prefix / "opt" / name).symlink_to("../Cellar/%s/%s" % (name, entry["version"]))
            machos = set(find_macho_files(keg))
            relocate_text_files(keg, prefix_text, machos)
            neutral = entry["buildPrefix"]
            for path in sorted(p for p in keg.rglob("*") if p.is_file() and not p.is_symlink() and p not in machos and p.parent.name != ".flayer"):
                if neutral.encode() in path.read_bytes():
                    raise Failure("the neutral build prefix %s remains in %s" % (neutral, path.relative_to(prefix)))
            for path in sorted(machos):
                relocate_macho(path, prefix_text, source_built={neutral: str(keg)})
            entries = [describe_macho(p, prefix) for p in sorted(machos)]
            manifest["formulae"][name] = {"version": entry["version"], "bottleTag": None, "bottleSHA256": None, "bottleSource": "built from source",
                                          "origin": "source", "sourceBuildManifestSHA256": file_sha256(build_manifest_path),
                                          "sourceSHA256": entry["sourceSHA256"], "buildOnly": False, "macho": entries}
        ordered = sorted(n for n, f in manifest["formulae"].items() if not f["buildOnly"]) + [n for n, f in manifest["formulae"].items() if f["buildOnly"]]
        manifest["formulae"] = {n: manifest["formulae"][n] for n in ordered}
        entries = [e for f in manifest["formulae"].values() for e in f["macho"]]
        reached, root_problems = closure_of(entries, record.get("runtimeRoots", []), prefix_text)
        for entry in entries:
            entry["inClosure"] = entry["path"] in reached
        manifest["closureSize"] = len(reached)
        problems = root_problems + check_manifest(manifest, args.max_minimum)
        if problems:
            raise Failure("the completed prefix does not meet its requirements:\n  " + "\n  ".join(problems))
        manifest["summaryByMinimumAndArchitecture"] = summarise_minimums(manifest)
        manifest["otherFilesSHA256"], manifest["otherFiles"] = other_files_digest(prefix, {e["path"] for e in entries})
        manifest["recordSHA256"] = file_sha256(args.record)
        manifest["textFilesRelocated"] = manifest.get("textFilesRelocated", 0)
        del manifest["pendingSourceBuilt"]
        leftovers = residue_scan(prefix)
        if leftovers:
            raise Failure("placeholders remain: " + ", ".join(leftovers[:5]))
        # The required filters are always measured (the record can add to the list, never shorten it); --self-check adds the dlopen of every dylib.
        required = release_records.required_filters(*(record["sourceBuilt"][n] for n in pending))
        if args.self_check:
            problems = self_check(prefix, manifest, required)
            manifest["selfCheck"] = "dlopen of every dylib and ffmpeg/ffprobe -version succeeded; ffmpeg -filters lists " + ", ".join(required) if not problems else problems
        else:
            problems = filter_problems(prefix, required)
            manifest["filterCheck"] = "ffmpeg -filters lists " + ", ".join(required) if not problems else problems
        if problems:
            raise Failure("filter or self-check failed:\n  " + "\n  ".join(problems))
        manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=False) + "\n", encoding="utf-8")
        verify(prefix, args.max_minimum)  # the finished prefix is read back before the stage counts as done; a failure here is rolled back too
    except BaseException:
        roll_back_stage_two(prefix, installed, manifest_path, first_stage_manifest)
        raise
    return manifest


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--output", type=pathlib.Path, help="new folder that becomes the prefix")
    parser.add_argument("--verify", type=pathlib.Path, metavar="DIR", help="check an existing prefix against its manifest and the limits")
    parser.add_argument("--record", type=pathlib.Path, default=RECORD_DEFAULT, help="default third_party/homebrew-formulae.json")
    parser.add_argument("--tag", default="arm64_sequoia", help="bottle tag (default arm64_sequoia)")
    parser.add_argument("--max-minimum", default="15.0", help="highest minimum macOS any Mach-O file may require (default 15.0)")
    parser.add_argument("--cache", action="append", type=pathlib.Path, help="folder with bottle files (repeatable; default Homebrew's download cache, read only)")
    parser.add_argument("--download-dir", type=pathlib.Path, help="where downloaded bottles are kept (default DIR-bottles next to the prefix)")
    parser.add_argument("--offline", action="store_true", help="never download")
    parser.add_argument("--keep-on-failure", action="store_true", help="leave a prefix that failed its checks in place, for inspection")
    parser.add_argument("--self-check", action="store_true", help="after building, dlopen every dylib and run ffmpeg and ffprobe from the prefix")
    parser.add_argument("--without-source-built", action="store_true", help="stage 1: leave out the components the record lists under sourceBuilt (the manifest lists them as pending)")
    parser.add_argument("--complete", type=pathlib.Path, metavar="DIR", help="stage 2: install the source-built components into a stage 1 prefix")
    parser.add_argument("--source-built", action="append", metavar="NAME=FOLDER", help="with --complete: the output folder of scripts/build-ffmpeg.py for that component (repeatable)")
    args = parser.parse_args(argv)
    try:
        parse_version(args.max_minimum)
        if args.verify:
            prefix = args.verify.expanduser().resolve()
            manifest = verify(prefix, args.max_minimum)
            print("prefix verified: %s (%s)" % (prefix, json.dumps(manifest["summaryByMinimumAndArchitecture"])))
            return 0
        if args.complete:
            manifest = complete(args)
            print(json.dumps({"prefix": manifest["prefix"], "formulae": len(manifest["formulae"]), "macho": sum(len(f["macho"]) for f in manifest["formulae"].values()),
                              "byMinimumAndArchitecture": manifest["summaryByMinimumAndArchitecture"], "selfCheck": manifest.get("selfCheck"), "filterCheck": manifest.get("filterCheck")}))
            return 0
        if not args.output:
            parser.error("--output, --complete or --verify is required")
        created = args.output.expanduser().resolve()
        occupied = created.exists() and any(created.iterdir())
        try:
            manifest = build(args)
        except BaseException:
            if created.exists() and not occupied and not args.keep_on_failure:
                shutil.rmtree(created, ignore_errors=True)  # never leave a half-built prefix behind
            raise
        prefix = pathlib.Path(manifest["prefix"])
        leftovers = residue_scan(prefix)
        if leftovers:
            raise Failure("placeholders remain: " + ", ".join(leftovers[:5]))
        if args.self_check and manifest.get("pendingSourceBuilt"):
            print("self-check skipped: the prefix is incomplete (run it with --complete)")
        elif args.self_check:
            problems = self_check(prefix, manifest)
            manifest["selfCheck"] = "dlopen of every dylib and ffmpeg/ffprobe -version succeeded" if not problems else problems
            if problems:
                raise Failure("self-check failed:\n  " + "\n  ".join(problems))
        (prefix / MANIFEST_NAME).write_text(json.dumps(manifest, indent=2, sort_keys=False) + "\n", encoding="utf-8")
        print(json.dumps({"prefix": str(prefix), "formulae": len(manifest["formulae"]), "macho": sum(len(f["macho"]) for f in manifest["formulae"].values()),
                          "byMinimumAndArchitecture": manifest["summaryByMinimumAndArchitecture"], "pendingSourceBuilt": manifest.get("pendingSourceBuilt", [])}))
        return 0
    except Failure as error:
        print("fetch-runtime-libraries: " + str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
