#!/usr/bin/env python3
"""Play the same synthetic samples on an old and on a new runtime and compare what comes out.

  python3 -I scripts/compare-runtimes.py --old RUNTIME --new RUNTIME --work NEW_EMPTY_DIR
          [--allow scripts/runtime-diff-allow.json | --no-allow] [--allow-any-pair] [--seed N] [--samples DIR]...
          [--layers lists,probe,decode,filters,subtitles,mpv] [--surround-data FILE (default: the repository's SADIE file)] [--test-bundle PATH]
          [--keep-media] [--jobs N] [--only NAME]... [--timeout SECONDS] [--allow-missing-rows]

A runtime is a folder with the layout of the runtime prefix and the libmpv that Flayer bundles:
<runtime>/prefix/opt/ffmpeg/bin/{ffmpeg,ffprobe} and <runtime>/mpv/build/libmpv.2.dylib with the mpv source beside it. The old runtime
is the oracle. The samples are made once, with the old runtime's ffmpeg, from lavfi sources (scripts/flayer_runtime_diff.py holds the
table); then each layer runs on both runtimes and the observations are compared:

  lists      the names (and flag columns) of filters, codecs, formats, protocols, bitstream filters, hardware methods, pixel and
             sample formats and channel layouts
  probe      ffprobe's description of every sample
  decode     software decode of every video stream (every frame's hash) and audio stream (hash and length of the samples at
             full precision: 32-bit integers for a lossless source, 32-bit float otherwise)
  filters    the graphs of scripts/runtime-diff-filters.json, the ones Flayer writes into mpv's af and vf (sofalizer included
             when both runtimes have the filter)
  subtitles  every subtitle stream as SRT and as ASS and its packet timeline
  mpv        what libmpv of each runtime delivers (scripts/flayer_runtime_probe.py; not available until that module exists)
  suite      with --test-bundle: the set of failing Swift tests of the test bundle on each runtime (outside the promises below:
             the Swift tests start whatever they start, DYLD_LIBRARY_PATH reaches the programs they spawn, and the format of the
             helper's output has not been checked against a real run)

Intended differences are listed in the allow-list (scripts/runtime-diff-allow.json); an entry that matches nothing is an error, too.
A case in which the old runtime gives no observation (a tool error) is a difference of its own: an error that both runtimes share is
not "equal". A layer that compared no case, a table whose required rows were not generated and a run that could not compare what it was
asked to are "incomplete".
A run is clean (exit 0) only when it is the full gate: all six default layers ran on every row of the table and the surround data
file was available. A run that was narrowed on purpose (--layers with a subset, --only, no surround data, --allow-missing-rows with
rows missing, --filters with a table other than the committed one) and found no difference ends with the verdict "partial" and exit status 2: it could not give the full answer. Its first
report line and the first line printed say what was left out, and the allow-list entries of the layers that did not run are named as
not evaluated. The optional suite layer (--test-bundle) is not part of the full gate; when it was not requested the report says so.
Exit status: 0 the full gate, no unexplained difference and no stale entry; 1 at least one difference (also in a narrowed run);
2 usage, a broken environment, an incomplete run or a narrowed run without a difference.
WORK/report.json and WORK/report.md are written (also when a layer failed); the last line printed is one JSON object. Nothing is
written outside WORK, nothing outside the two runtimes and /usr/bin and /bin is executed, no network (the tools get a local-files
protocol whitelist), no sound, no window (the layers lists, probe, decode, filters, subtitles and mpv; not the suite layer).
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import importlib.util
import itertools
import json
import os
import pathlib
import platform
import shutil
import subprocess
import sys
import threading
import time

sys.dont_write_bytecode = True
SCRIPTS = pathlib.Path(__file__).resolve().parent


def _load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


rd = _load("flayer_runtime_diff_for_compare", "flayer_runtime_diff.py")
ALLOW_DEFAULT = SCRIPTS / "runtime-diff-allow.json"
FILTERS_DEFAULT = SCRIPTS / "runtime-diff-filters.json"
PROBE_MODULE = "flayer_runtime_probe.py"
# The surround data file of the repository (the HRTF set of the sofalizer filter); it is the default of --surround-data.
SURROUND_DATA_FILE = "third_party/audio-data/SADIE-II-D1-KU100-48k-subset.sofa"
SURROUND_DEFAULT = SCRIPTS.parent / SURROUND_DATA_FILE
# Characters that would end a filter option or a graph early: a surround data path may not contain them.
GRAPH_SPECIAL = set(":,;[]'\\= \t\n")
# The impulse-response files of the headphone fallback graphs ({hrirDir} in the filter table). Flayer ships none of them in this tree (the
# application reads them from a data folder), so the filters layer makes its own, once per run, with the old runtime's ffmpeg: one stereo
# file per speaker (what the application's per-speaker form reads) and one multichannel file per layout (its single-file form), 48 kHz.
HRIR_SPEAKER_FILES = ("FL", "FR", "FC", "BL", "BR", "SL", "SR")
HRIR_MULTICHANNEL_FILES = (("multich6.wav", 12), ("multich8.wav", 16))
OTOOL = "/usr/bin/otool"
SWIFT_TEST_HELPER = "/Library/Developer/CommandLineTools/usr/libexec/swift/pm/swiftpm-testing-helper"
SWIFT_LIBRARIES = "/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
SYSTEM_PREFIXES = ("/usr/lib/", "/System/Library/")
MEDIA_EXTENSIONS = {".mkv", ".mka", ".mp4", ".m4a", ".m4v", ".mov", ".ts", ".m2ts", ".webm", ".avi", ".flv", ".ogg", ".ogv", ".opus", ".wav", ".flac", ".mp3",
                    ".ac3", ".eac3", ".dts", ".thd", ".aac", ".mpg", ".mpeg", ".wmv", ".asf", ".m3u8", ".srt", ".ass", ".ssa", ".vtt", ".sup"}
SUBTITLE_EXTENSIONS = {".srt", ".ass", ".ssa", ".vtt"}
DEFAULT_TIMEOUT = 300
SKIPPED_AFTER_TIMEOUT = "skipped: an earlier run of this sample timed out on this runtime"


class Failure(Exception):
    """A usage error or a broken environment: exit status 2."""


# --------------------------------------------------------------------------------------------------------------------------------
# Runtimes and child processes


class Runtime:
    """A folder with the layout of the bundled runtime. Nothing is executed until the files are checked."""

    def __init__(self, root, tag):
        self.tag = tag
        self.root = pathlib.Path(root).expanduser().resolve()
        self.ffmpeg = self.root / "prefix/opt/ffmpeg/bin/ffmpeg"
        self.ffprobe = self.root / "prefix/opt/ffmpeg/bin/ffprobe"
        self.libmpv = self.root / "mpv/build/libmpv.2.dylib"
        self.id = None
        self.libmpv_sha256 = None
        self.files = {}
        self.files_sha256 = None

    def check_files(self):
        for path in (self.ffmpeg, self.ffprobe):
            if not path.is_file() or not os.access(path, os.X_OK):
                raise Failure("%s runtime lacks an executable %s" % (self.tag, path.relative_to(self.root) if path.is_relative_to(self.root) else path))
        if not self.libmpv.is_file():
            raise Failure("%s runtime lacks mpv/build/libmpv.2.dylib" % self.tag)
        headers = sorted((self.root / "mpv").glob("mpv-*/include/mpv/client.h"))
        if not headers:
            raise Failure("%s runtime lacks the mpv source with include/mpv/client.h beside the library" % self.tag)

    def headers(self):
        return sorted((self.root / "mpv").glob("mpv-*/include/mpv/client.h"))[0].parent.parent


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


class Runner:
    """Starts children with a fixed, small environment: PATH is /usr/bin:/bin, HOME and TMPDIR are folders in WORK."""

    def __init__(self, work, timeout=DEFAULT_TIMEOUT):
        self.timeout = timeout
        self.work = pathlib.Path(work)
        self.home = self.work / "home"
        self.tmp = self.work / "tmp"
        self.home.mkdir(parents=True, exist_ok=True)
        self.tmp.mkdir(parents=True, exist_ok=True)
        self.env = {"PATH": rd.TOOL_PATH, "HOME": str(self.home), "TMPDIR": str(self.tmp), "XDG_CACHE_HOME": str(self.home / ".cache"), "LC_ALL": "C"}

    def run(self, argv, timeout=None, env=None, cwd=None):
        timeout = self.timeout if timeout is None else timeout
        try:
            done = subprocess.run([str(a) for a in argv], env=env or self.env, stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout, cwd=cwd)
            return done.returncode, done.stdout, done.stderr
        except subprocess.TimeoutExpired:
            return -999, b"", b"timed out after %d seconds" % timeout


def text_of(data):
    return data.decode("utf-8", errors="replace")


def macho_dependencies(runner, path):
    """The libraries a Mach-O file loads, as `otool -L` lists them (the file's own install name is left out)."""
    code, out, err = runner.run([OTOOL, "-L", path], timeout=60)
    if code != 0:
        raise Failure("otool could not read %s: %s" % (path, rd.error_summary(text_of(err), [])))
    lines = text_of(out).splitlines()[1:]
    return [line.strip().split(" (")[0] for line in lines if line.strip()]


def foreign_dependencies(dependencies, prefix, own_names=()):
    """Dependencies that are neither system libraries nor inside prefix (the runtime's own libraries). prefix is one folder or a
    list of folders (a test runtime may borrow the libraries of another)."""
    prefixes = [str(prefix)] if isinstance(prefix, (str, os.PathLike)) else [str(p) for p in prefix]
    prefixes = [p.rstrip("/") + "/" for p in prefixes]
    return [d for d in dependencies if not d.startswith(SYSTEM_PREFIXES) and not d.startswith(tuple(prefixes)) and not any(d.endswith(n) for n in own_names)]


def walk_closure(runner, start, prefix, own_names=(), exists=os.path.exists, real_path=os.path.realpath):
    """(outside, files): every library that `start` loads, directly or through the libraries of the prefix, split into the
    dependencies outside the prefix and the system, and the real paths of all the files the walk visited (start included)."""
    prefixes = [str(prefix)] if isinstance(prefix, (str, os.PathLike)) else [str(p) for p in prefix]
    seen, queue, outside = set(), [str(start)], []
    while queue:
        path = queue.pop()
        real = real_path(path)
        if real in seen:
            continue
        seen.add(real)
        dependencies = macho_dependencies(runner, real)
        for dependency in foreign_dependencies(dependencies, prefixes, own_names):
            if dependency not in outside:
                outside.append(dependency)
        for dependency in dependencies:
            if dependency.startswith(tuple(p.rstrip("/") + "/" for p in prefixes)):
                if exists(dependency):
                    queue.append(dependency)
                elif dependency + " (no such file)" not in outside:
                    outside.append(dependency + " (no such file)")
    return outside, seen


def dependency_closure(runner, start, prefix, own_names=(), exists=os.path.exists, real_path=os.path.realpath):
    """Every library that `start` loads, directly or through the libraries of the prefix: the dependencies outside the prefix and the
    system. An install name inside the prefix that names no file is reported as well."""
    return walk_closure(runner, start, prefix, own_names, exists, real_path)[0]


def check_images(runner, runtime, wrapper_prefixes=None):
    """The tools must be Mach-O files whose libraries (and theirs, all the way down) lie in the runtime's own prefix or the system: a
    developer's Homebrew ffmpeg cannot be what runs. A shell script in place of a tool is refused unless the sabotage tests pass
    wrapper_prefixes (the prefixes of the real runtime that their scripts call); libmpv is checked either way."""
    prefix = runtime.root / "prefix"
    allowed = [prefix] + [pathlib.Path(p) for p in (wrapper_prefixes or [])]
    for tool in (runtime.ffmpeg, runtime.ffprobe):
        head = tool.read_bytes()[:2]
        if head == b"#!":
            if wrapper_prefixes is None:
                raise Failure("%s is a script, not the runtime's own program (only the sabotage tests may stand in a script for it)" % tool.name)
            continue
        outside = dependency_closure(runner, tool, prefix)
        if outside:
            raise Failure("%s of the %s runtime loads libraries from outside its prefix: %s" % (tool.name, runtime.tag, ", ".join(outside[:3])))
    outside = dependency_closure(runner, runtime.libmpv, allowed, ("libmpv.2.dylib",))
    if outside:
        raise Failure("libmpv of the %s runtime loads libraries from outside the runtime's prefix: %s" % (runtime.tag, ", ".join(outside[:3])))


def relative_name(real, roots):
    """The path of a file relative to the first of `roots` that contains it (never an absolute path of this machine)."""
    for root in roots:
        try:
            return pathlib.Path(real).relative_to(root).as_posix()
        except ValueError:
            continue
    raise Failure("%s lies outside the runtime folder, so its place in the runtime cannot be named" % pathlib.Path(real).name)


def runtime_files(runner, runtime, wrapper_prefixes=None):
    """{name: sha256} of every Mach-O file that ffmpeg, ffprobe and libmpv of the runtime load from the runtime: the three programs
    and libraries themselves and the whole dependency closure that check_images walks (system libraries under /usr/lib and /System
    are not part of it). The name is the path relative to the runtime folder, so the result does not depend on where the runtime
    lies. A tool that is a script (only the sabotage tests use one) counts as its own bytes; its libraries are not followed."""
    root = pathlib.Path(os.path.realpath(runtime.root))
    prefix = runtime.root / "prefix"
    # a test runtime may borrow the libraries of another one (wrapper_prefixes): they are named relative to the parent of that prefix
    borrowed = [pathlib.Path(os.path.realpath(p)).parent for p in (wrapper_prefixes or [])]
    allowed = [prefix] + [pathlib.Path(p) for p in (wrapper_prefixes or [])]
    found = {}
    for program, prefixes, own in ((runtime.ffmpeg, prefix, ()), (runtime.ffprobe, prefix, ()), (runtime.libmpv, allowed, ("libmpv.2.dylib",))):
        # the program itself is named by the place it has in the runtime (a link to another file keeps the link's place)
        found[pathlib.Path(program).relative_to(runtime.root).as_posix()] = sha256_file(program)
        if program.read_bytes()[:2] == b"#!":
            continue
        for real in sorted(walk_closure(runner, program, prefixes, own)[1]):
            found.setdefault(relative_name(real, [root] + borrowed), sha256_file(real))
    return found


def identify(runner, runtime, wrapper_prefixes=None):
    code, out, err = runner.run([runtime.ffmpeg, "-version"], timeout=60)
    if code != 0:
        raise Failure("%s runtime: ffmpeg -version failed: %s" % (runtime.tag, rd.error_summary(text_of(err), [])))
    first = text_of(out).splitlines()[0] if out else ""
    if not first.startswith("ffmpeg version"):
        raise Failure("%s runtime: ffmpeg -version printed %r" % (runtime.tag, first))
    runtime.libmpv_sha256 = sha256_file(runtime.libmpv)
    runtime.files = runtime_files(runner, runtime, wrapper_prefixes)
    runtime.files_sha256 = rd.files_digest(runtime.files.items())
    runtime.id = rd.runtime_id(first, runtime.libmpv_sha256, runtime.files_sha256)


# --------------------------------------------------------------------------------------------------------------------------------
# Context


class Context:
    def __init__(self, args, old, new, runner, work):
        self.args = args
        self.old, self.new = old, new
        self.runner = runner
        self.work = work
        self.media = work / "media"
        self.raw_dir = work / "raw"
        self.raw_dir.mkdir(exist_ok=True)
        self.samples = []
        self.lists = {}
        self.probes = {}
        self.raw = {"old": {}, "new": {}}
        self.counter = itertools.count()
        self.lock = threading.Lock()
        self.surround = pathlib.Path(args.surround_data).resolve() if args.surround_data else None
        self.hrir = None
        self.layers_run = []
        self.layer_status = {}
        self.tolerated = []
        self.information = []
        self.not_covered = list(rd.NOT_COVERED)
        self.diffs = []
        self.observations = {}
        self.timings = {}
        self.mpv_identity = {}
        self.allow_doc = None
        self.layer_cases = {}
        self.problems = []
        self.fatal = []
        self.warnings = []
        self.timed_out = set()

    def runtimes(self):
        return (("old", self.old), ("new", self.new))

    def pmap(self, function, items):
        items = list(items)
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, self.args.jobs)) as pool:
            return list(pool.map(function, items))

    def list_of(self, runtime, option):
        key = (runtime.tag, option)
        with self.lock:
            cached = self.lists.get(key)
        if cached is not None:
            return cached
        code, out, err = self.runner.run([runtime.ffmpeg, "-hide_banner", "-" + option], timeout=120)
        if code != 0:
            raise Failure("%s runtime: ffmpeg -%s failed: %s" % (runtime.tag, option, rd.error_summary(text_of(err), [])))
        try:
            parsed = rd.parse_list(option, text_of(out))
        except ValueError as error:
            raise Failure("%s runtime: %s" % (runtime.tag, error))
        with self.lock:
            self.lists[key] = parsed
        return parsed

    def tool(self, runtime, sample, argv):
        """Run a tool on one sample. After a timeout the remaining runs of that sample on that runtime are not started: the wait would be
        the same again for every one of them (the skipped runs report SKIPPED_AFTER_TIMEOUT, so they still differ from a run that worked)."""
        key = (runtime.tag, sample["name"])
        with self.lock:
            if key in self.timed_out:
                return -998, b"", SKIPPED_AFTER_TIMEOUT.encode()
        code, out, err = self.runner.run(argv)
        if code == -999:
            with self.lock:
                self.timed_out.add(key)
        return code, out, err

    def raw_path(self, runtime):
        return self.raw_dir / ("%s-%d.pcm" % (runtime.tag, next(self.counter)))

    def sample_named(self, name):
        return next(s for s in self.samples if s["name"] == name)

    def replacements(self, sample):
        pairs = [(str(sample["path"]), "<sample>"), (str(self.media), "<media>"), (str(sample["path"].parent), "<dir>"), (str(self.work), "<work>"),
                 (str(self.old.root), "<runtime>"), (str(self.new.root), "<runtime>")]
        if self.surround:
            pairs.append((str(self.surround), "<surround-data>"))
        if self.hrir:
            pairs.append((str(self.hrir), "<hrir-data>"))
        return pairs


# --------------------------------------------------------------------------------------------------------------------------------
# Samples


def make_sample(name, path, **extra):
    sample = {"name": name, "path": pathlib.Path(path), "role": "media", "external": [], "carrier": False, "duration": None}
    sample.update(extra)
    return sample


def external_files(directories):
    """Every media file below the given folders, in a stable order. The names are relative to the folder; a repeated name gets a number."""
    found, used = [], set()
    for directory in directories:
        directory = pathlib.Path(directory).expanduser().resolve()
        if not directory.is_dir():
            raise Failure("--samples %s is not a folder" % directory)
        for path in sorted(p for p in directory.rglob("*") if p.is_file() and p.suffix.lower() in MEDIA_EXTENSIONS):
            name = "ext/" + path.relative_to(directory).as_posix()
            if name in used:
                name = "ext%d/%s" % (len(used), path.relative_to(directory).as_posix())
            used.add(name)
            found.append(make_sample(name, path, external_file=True, sha256=sha256_file(path), bytes=path.stat().st_size,
                                     role="text" if path.suffix.lower() in SUBTITLE_EXTENSIONS else "media"))
    return found


def generate(ctx, rows, texts):
    """Make every row of the table with the old runtime's ffmpeg. A row the old runtime cannot make is reported, never skipped silently."""
    ctx.media.mkdir()
    for name, content in texts.items():
        (ctx.media / name).write_text(content, encoding="utf-8", newline="")
    encoders = ctx.list_of(ctx.old, "encoders")
    muxers = ctx.list_of(ctx.old, "muxers")
    samples = [make_sample(name, ctx.media / name, role="text", generated=True) for name in sorted(texts)]
    skipped = []

    def make(row):
        needs = rd.row_requirements(row)
        missing = [e for e in needs["encoders"] if e not in encoders]
        if missing:
            return row, "the old runtime has no encoder " + ", ".join(missing)
        if needs["muxer"] not in muxers:
            return row, "the old runtime has no muxer " + needs["muxer"]
        if row["container"] == "hls":
            (ctx.media / row["name"]).mkdir(exist_ok=True)
        code, out, err = ctx.runner.run([ctx.old.ffmpeg] + rd.generation_args(row, ctx.media))
        path = ctx.media / rd.row_file(row)
        if code != 0 or not path.is_file() or path.stat().st_size == 0:
            return row, rd.error_summary(text_of(err), [(str(ctx.media), "<media>")])
        return row, None

    for row, reason in ctx.pmap(make, rows):
        if reason:
            skipped.append({"name": row["name"], "reason": reason})
            continue
        path = ctx.media / rd.row_file(row)
        samples.append(make_sample(row["name"], path, row=row, generated=True, carrier=row["carrier"], sha256=sha256_file(path),
                                   bytes=sum(p.stat().st_size for p in path.parent.iterdir()) if row["container"] == "hls" else path.stat().st_size))
    for sample in samples:
        if "sha256" not in sample:
            sample["sha256"] = sha256_file(sample["path"])
            sample["bytes"] = sample["path"].stat().st_size
    return samples, skipped


def probe(ctx, runtime, sample):
    """ffprobe's document of a sample on one runtime, as parsed JSON; {'error': ...} when the runtime cannot read it."""
    key = (runtime.tag, sample["name"])
    with ctx.lock:
        if key in ctx.probes:
            return ctx.probes[key]
    code, out, err = ctx.tool(runtime, sample, [runtime.ffprobe, "-v", "error"] + list(rd.PROTOCOL_ARGS) + ["-show_format", "-show_streams", "-show_chapters", "-of", "json", sample["path"]])
    if code != 0:
        result = {"error": rd.error_summary(text_of(err), ctx.replacements(sample))}
    else:
        try:
            result = json.loads(text_of(out))
        except ValueError:
            result = {"error": "ffprobe printed no JSON"}
    with ctx.lock:
        ctx.probes[key] = result
    return result


def inventory(ctx):
    """Counts of the streams of every sample, read once from the old runtime. A sample that the old runtime cannot read is an error."""
    unreadable = []
    for sample in ctx.samples:
        document = probe(ctx, ctx.old, sample)
        if "error" in document:
            unreadable.append("%s: %s" % (sample["name"], document["error"]))
            continue
        kinds = [s.get("codec_type") for s in document.get("streams", [])]
        sample["streams"] = {kind: kinds.count(kind) for kind in ("video", "audio", "subtitle")}
        sample["audioChannels"] = [s.get("channels") for s in document.get("streams", []) if s.get("codec_type") == "audio"]
        sample["audioCodecs"] = [s.get("codec_name") for s in document.get("streams", []) if s.get("codec_type") == "audio"]
        sample["audioProfiles"] = [s.get("profile") for s in document.get("streams", []) if s.get("codec_type") == "audio"]
        try:
            sample["duration"] = round(float(document["format"]["duration"]), 3)
        except (KeyError, ValueError):
            sample["duration"] = None
    if unreadable:
        raise Failure("the old runtime cannot read:\n  " + "\n  ".join(unreadable))


def verify_rows(ctx):
    """Check every row that declares what it is (V(expect=...)) against the generated file, as read by the old runtime: ffprobe's profile,
    pixel format and reorder depth, and the stream's own headers (ffmpeg's trace_headers filter). A row that is not what its name says
    makes the run incomplete: the table would claim a decoder path that the sample does not exercise."""
    tasks = [s for s in ctx.samples if "row" in s and (s["row"].get("video") or {}).get("expect")]

    def one(sample):
        expect = sample["row"]["video"]["expect"]
        document = probe(ctx, ctx.old, sample)
        stream = next((x for x in document.get("streams", []) if x.get("codec_type") == "video"), {})
        elements = {}
        if rd.needs_trace(expect):
            argv = [ctx.old.ffmpeg, "-hide_banner", "-nostdin", "-loglevel", "trace"] + list(rd.PROTOCOL_ARGS) + ["-i", sample["path"], "-map", "0:v:0", "-c", "copy", "-bsf:v", "trace_headers", "-f", "null", "-"]
            code, out, err = ctx.tool(ctx.old, sample, argv)
            if code != 0:
                return ["%s: the old runtime could not read the stream headers: %s" % (sample["name"], rd.error_summary(text_of(err)[-2000:], ctx.replacements(sample)))]
            elements = rd.parse_trace_headers(text_of(err))
        return rd.expectation_problems(sample["name"], expect, stream, elements)

    for problems in ctx.pmap(one, tasks):
        ctx.problems.extend(problems)


# --------------------------------------------------------------------------------------------------------------------------------
# Layers. Each returns nothing; it adds its observations and differences to the context.


def finish(ctx, layer, old_tree, new_tree, diffs, cases):
    """Record a layer. cases is the number of cases that were compared (a layer that compared none is a problem of the run); every
    case in which the old runtime gave only an error is a difference of its own."""
    ctx.observations[layer] = {"old": old_tree, "new": new_tree}
    ctx.diffs.extend(diffs)
    ctx.diffs.extend(rd.oracle_failures(layer, old_tree))
    ctx.layer_cases[layer] = cases
    ctx.layers_run.append(layer)
    ctx.layer_status[layer] = "run"


def layer_lists(ctx):
    pairs = [(rt, option) for _, rt in ctx.runtimes() for option in rd.LIST_OPTIONS]
    ctx.pmap(lambda p: ctx.list_of(*p), pairs)
    old = {option: ctx.list_of(ctx.old, option) for option in rd.LIST_OPTIONS}
    new = {option: ctx.list_of(ctx.new, option) for option in rd.LIST_OPTIONS}
    diffs = []
    for option in rd.LIST_OPTIONS:
        diffs.extend(rd.diff_member_sets("lists", option, old[option], new[option]))
    finish(ctx, "lists", old, new, diffs, sum(len(old[option]) for option in rd.LIST_OPTIONS))


def layer_probe(ctx):
    trees = {}
    for tag, runtime in ctx.runtimes():
        trees[tag] = {}
    tasks = [(tag, runtime, sample) for tag, runtime in ctx.runtimes() for sample in ctx.samples]

    def one(task):
        tag, runtime, sample = task
        document = probe(ctx, runtime, sample)
        if "error" in document:
            return tag, sample["name"], document
        return tag, sample["name"], rd.normalise_probe(document, sample["path"], sample["path"].parent)

    for tag, name, value in ctx.pmap(one, tasks):
        trees[tag][name] = value
    finish(ctx, "probe", trees["old"], trees["new"], rd.diff_tree("probe", trees["old"], trees["new"]), len(trees["old"]))


def thread_args(mode):
    return ["-threads", "1"] if mode == "1" else []


def video_frames(ctx, runtime, sample, graph, index, mode):
    argv = [runtime.ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-hwaccel", "none", "-bitexact"] + thread_args(mode) + list(rd.PROTOCOL_ARGS) + ["-i", sample["path"], "-map", "0:v:%d" % index,
            "-an", "-sn", "-dn"] + (["-vf", graph] if graph else []) + ["-fps_mode", "passthrough", "-f", "framemd5", "-"]
    code, out, err = ctx.tool(runtime, sample, argv)
    if code != 0:
        return {"error": rd.error_summary(text_of(err), ctx.replacements(sample))}
    try:
        frames = rd.parse_framemd5(text_of(out))
    except ValueError as error:
        return {"error": str(error)}
    return {"frames": len(frames), "framemd5": frames}


def audio_samples(ctx, runtime, sample, graph, index, mode, key, fmt):
    """Decode one audio stream (through the graph, when there is one) to raw samples of format fmt (rd.PCM_FORMATS: 32-bit integers
    for a lossless source, 32-bit float for the rest); the file stays until the two runtimes are compared."""
    path = ctx.raw_path(runtime)
    encoder = rd.PCM_FORMATS[fmt][0]
    argv = [runtime.ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-hwaccel", "none", "-bitexact"] + thread_args(mode) + list(rd.PROTOCOL_ARGS) + ["-i", sample["path"], "-map", "0:a:%d" % index,
            "-vn", "-sn", "-dn"] + (["-af", graph] if graph else []) + ["-c:a", encoder, "-f", fmt, path]
    code, out, err = ctx.tool(runtime, sample, argv)
    if code != 0 or not path.is_file():
        return {"error": rd.error_summary(text_of(err), ctx.replacements(sample))}
    data = path.read_bytes()
    ctx.raw["old" if runtime is ctx.old else "new"][key] = path
    return {"format": fmt, "values": len(data) // 4, "md5": hashlib.md5(data).hexdigest()}


def set_path(tree, path, value):
    for key in path[:-1]:
        tree = tree.setdefault(key, {})
    tree[path[-1]] = value


def get_path(tree, path):
    for key in path:
        tree = tree[key]
    return tree


def reconcile_audio(ctx, layer, old_tree, new_tree, policy):
    """Where two audio decodes differ, compare the raw samples at full precision. policy(key) returns (format, codecs): the sample
    format of the case and the lossy float decoder(s) whose rounding is allowed (None: no rounding, the decodes must be equal byte for
    byte: a lossless codec, an unknown codec). Rounding is listed with its largest difference, mean and RMS: see rd.compare_pcm."""
    for key, old_file in sorted(ctx.raw["old"].items(), key=lambda kv: str(kv[0])):
        new_file = ctx.raw["new"].get(key)
        try:
            old_value, new_value = get_path(old_tree, key), get_path(new_tree, key)
        except KeyError:
            continue
        if new_file is None or "md5" not in old_value or "md5" not in new_value or old_value["md5"] == new_value["md5"]:
            continue
        fmt, codecs = policy(key)
        result = rd.compare_pcm(old_file.read_bytes(), new_file.read_bytes(), fmt, tolerate=codecs is not None)
        if result["verdict"] == "tolerated":
            ctx.tolerated.append(rd.tolerated_entry(layer, "/".join(str(k) for k in key), result, "+".join(codecs), old=dict(old_value), new=dict(new_value)))
            set_path(new_tree, key, dict(old_value))
        elif result["maxDelta"] is not None:
            ctx.information.append("%s %s: the %s samples differ (%s)%s; not rounding" % (
                layer, "/".join(str(k) for k in key), fmt, rd.size_text(result),
                "" if codecs is not None else ": the codec of this stream is lossless (or not a lossy float decoder), so the decodes must be equal byte for byte"))
    for files in ctx.raw.values():
        for path in files.values():
            path.unlink(missing_ok=True)
        files.clear()


def stream_codec(sample, index):
    """The codec name the audio policy uses for a stream: ffprobe's codec_name, 'dts_hd_ma' for a dts stream with the DTS-HD MA profile."""
    codecs, profiles = sample.get("audioCodecs", []), sample.get("audioProfiles", [])
    if index >= len(codecs):
        return None
    return rd.source_codec(codecs[index], profiles[index] if index < len(profiles) else None)


def stream_format(sample, index):
    """The format an audio stream is decoded to: 32-bit integers for a lossless codec, 32-bit float for everything else."""
    return rd.audio_format(stream_codec(sample, index))


def layer_decode(ctx):
    trees = {"old": {}, "new": {}}
    tasks = []
    for sample in ctx.samples:
        streams = sample.get("streams", {})
        for kind in ("video", "audio"):
            for index in range(streams.get(kind, 0)):
                for mode in ("1", "default"):
                    for tag, runtime in ctx.runtimes():
                        tasks.append((tag, runtime, sample, kind, index, mode))

    def one(task):
        tag, runtime, sample, kind, index, mode = task
        path = (sample["name"], "%s:%d" % (kind, index), "threads=" + mode)
        if kind == "video":
            return tag, path, video_frames(ctx, runtime, sample, None, index, mode)
        return tag, path, audio_samples(ctx, runtime, sample, None, index, mode, path, stream_format(sample, index))

    for tag, path, value in ctx.pmap(one, tasks):
        set_path(trees[tag], path, value)
    def decode_policy(key):
        sample = ctx.sample_named(key[0])
        index = int(key[1].split(":")[1])
        codec = stream_codec(sample, index)
        return stream_format(sample, index), [codec] if rd.may_round([codec]) else None

    reconcile_audio(ctx, "decode", trees["old"], trees["new"], decode_policy)
    finish(ctx, "decode", trees["old"], trees["new"], rd.diff_tree("decode", trees["old"], trees["new"]), len(tasks) // 2)


def load_filter_table(path):
    document = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
    names = [f["name"] for f in document["filters"]]
    if len(set(names)) != len(names):
        raise Failure("%s: a filter name occurs twice" % path)
    return document


def filter_graph(ctx, entry):
    graph = entry["graph"]
    if "{surroundData}" in graph:
        graph = graph.replace("{surroundData}", str(ctx.surround))
    if "{hrirDir}" in graph:
        graph = graph.replace("{hrirDir}", str(ctx.hrir))
    return graph


def hrir_expression(channels, first):
    """The aevalsrc expressions of one impulse-response file: channel k holds two impulses, at sample first+k+1 and first+k+40 (the files only
    have to differ from each other and be deterministic; the two runtimes read the same bytes)."""
    return "|".join("if(eq(n\\,%d)\\,0.5\\,if(eq(n\\,%d)\\,0.25\\,0))" % (first + k + 1, first + k + 40) for k in range(channels))


def make_hrir_data(ctx):
    """Make the impulse-response files of the headphone fallback graphs in <work>/hrir with the old runtime's ffmpeg; returns the folder."""
    folder = ctx.work / "hrir"
    special = sorted(set(str(folder)) & GRAPH_SPECIAL)
    if special:
        raise Failure("the work folder path contains %s, which a filter graph cannot carry: use a plainer --work path" % ", ".join(repr(c) for c in special))
    folder.mkdir()
    jobs = [(name + ".wav", 2, 2 * index) for index, name in enumerate(HRIR_SPEAKER_FILES)] + [(name, channels, 0) for name, channels in HRIR_MULTICHANNEL_FILES]
    for name, channels, first in jobs:
        argv = [ctx.old.ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-f", "lavfi", "-i",
                "aevalsrc=%s:s=48000:d=0.01:c=%dc" % (hrir_expression(channels, first), channels), "-c:a", "pcm_f32le", "-bitexact", str(folder / name)]
        code, out, err = ctx.runner.run(argv)
        if code != 0 or not (folder / name).is_file():
            raise Failure("the impulse-response file %s could not be made: %s" % (name, rd.error_summary(text_of(err), [(str(folder), "<hrir-data>")])))
    return folder


def ebur128_summary(ctx, runtime, sample, graph):
    argv = [runtime.ffmpeg, "-hide_banner", "-nostats", "-loglevel", "info", "-nostdin", "-hwaccel", "none", "-bitexact", "-threads", "1"] + list(rd.PROTOCOL_ARGS) + ["-i", sample["path"], "-map", "0:a:0", "-vn", "-sn", "-dn",
            "-af", graph, "-f", "null", "-"]
    code, out, err = ctx.tool(runtime, sample, argv)
    if code != 0:
        return {"error": rd.error_summary(text_of(err), ctx.replacements(sample))}
    summary = rd.parse_ebur128_summary(text_of(err))
    return {"summary": summary} if summary else {"error": "no ebur128 summary was printed"}


def filter_audio_policy(sample):
    """(format, codecs) of a graph run on a sample: a graph computes in floating point whatever its input is, so the output is pcm_f32le;
    the rounding rule applies only when the SOURCE (the first audio stream, the one the graph reads) is a lossy float decoder. The output
    of a graph on a lossless (or unknown) source is compared bit for bit: codecs None."""
    codec = stream_codec(sample, 0)
    return "f32le", [codec] if rd.may_round([codec]) else None


def layer_filters(ctx):
    table = load_filter_table(ctx.args.filters)
    if any(entry.get("needsHrirData") for entry in table["filters"]):
        ctx.hrir = make_hrir_data(ctx)
        digest = hashlib.sha256()
        for path in sorted(ctx.hrir.iterdir()):
            digest.update(path.name.encode() + b"\0" + path.read_bytes())
        ctx.information.append("impulse-response files of the headphone fallback graphs, made by the old runtime: %s, combined sha256 %s" % (", ".join(sorted(p.name for p in ctx.hrir.iterdir())), digest.hexdigest()))
    by_name = {s["name"]: s for s in ctx.samples}
    trees = {"old": {}, "new": {}}
    tasks = []
    for entry in table["filters"]:
        runs_on = {}
        for tag, runtime in ctx.runtimes():
            names = ctx.list_of(runtime, "filters")
            absent = [r for r in entry.get("requires", []) if r not in names]
            if absent:
                everywhere = [r for r in absent if all(r not in ctx.list_of(other, "filters") for _, other in ctx.runtimes())]
                one_sided = [r for r in absent if r not in everywhere]
                if everywhere and tag == "old":
                    # neither runtime has it: the two agree, so this is not a difference of the lists layer, only a graph that cannot run
                    ctx.information.append("filter graph %s was not run: neither runtime has the filter %s (the two agree, not a difference)" % (entry["name"], ", ".join(everywhere)))
                if one_sided:
                    ctx.information.append("filter graph %s was not run on the %s runtime: it has no filter %s (a difference of the lists layer)" % (entry["name"], tag, ", ".join(one_sided)))
            else:
                runs_on[tag] = runtime
        if entry.get("needsSurroundData") and not ctx.surround:
            ctx.information.append("filter graph %s was not run: no --surround-data file was given" % entry["name"])
            continue
        for sample_name in entry["samples"]:
            sample = by_name.get(sample_name)
            if sample is None:
                ctx.not_covered.append("filter graph %s on %s: that sample was not generated" % (entry["name"], sample_name))
                continue
            for tag, runtime in runs_on.items():
                for mode in ("1", "default"):
                    tasks.append((tag, runtime, entry, sample, mode, len(runs_on) == 2 and not entry.get("informationOnly")))

    def one(task):
        tag, runtime, entry, sample, mode, compared = task
        path = (entry["name"], sample["name"], "threads=" + mode)
        graph = filter_graph(ctx, entry)
        if entry["kind"] == "video":
            value = video_frames(ctx, runtime, sample, graph, 0, mode)
        elif entry.get("output") == "ebur128":
            value = ebur128_summary(ctx, runtime, sample, graph)
        else:
            value = audio_samples(ctx, runtime, sample, graph, 0, mode, path, "f32le")
        return tag, path, value, compared

    for tag, path, value, compared in ctx.pmap(one, tasks):
        if compared:
            set_path(trees[tag], path, value)
        else:
            ctx.information.append("filter graph %s on %s (threads=%s) ran only on the %s runtime: %s" % (path[0], path[1], path[2][8:], tag, rd.canonical(value)))
    def filter_policy(key):
        return filter_audio_policy(ctx.sample_named(key[1]))

    reconcile_audio(ctx, "filters", trees["old"], trees["new"], filter_policy)
    finish(ctx, "filters", trees["old"], trees["new"], rd.diff_tree("filters", trees["old"], trees["new"]), sum(1 for t in tasks if t[5]) // 2)


def subtitle_conversion(ctx, runtime, sample, index, codec):
    argv = [runtime.ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-bitexact"] + list(rd.PROTOCOL_ARGS) + ["-i", sample["path"], "-map", "0:s:%d" % index, "-c:s", codec, "-f", codec, "-"]
    code, out, err = ctx.tool(runtime, sample, argv)
    if code != 0:
        return {"error": rd.error_summary(text_of(err), ctx.replacements(sample))}
    return rd.normalise_text(text_of(out))


def subtitle_packets(ctx, runtime, sample, index):
    argv = [runtime.ffprobe, "-v", "error"] + list(rd.PROTOCOL_ARGS) + ["-select_streams", "s:%d" % index, "-show_packets", "-show_entries", "packet=pts,duration,size", "-of", "json", sample["path"]]
    code, out, err = ctx.tool(runtime, sample, argv)
    if code != 0:
        return {"error": rd.error_summary(text_of(err), ctx.replacements(sample))}
    try:
        return rd.packet_rows(json.loads(text_of(out)))
    except ValueError:
        return {"error": "ffprobe printed no JSON"}


def layer_subtitles(ctx):
    trees = {"old": {}, "new": {}}
    tasks = [(tag, runtime, sample, index) for sample in ctx.samples for index in range(sample.get("streams", {}).get("subtitle", 0)) for tag, runtime in ctx.runtimes()]

    def one(task):
        tag, runtime, sample, index = task
        value = {"srt": subtitle_conversion(ctx, runtime, sample, index, "srt"), "ass": subtitle_conversion(ctx, runtime, sample, index, "ass"),
                 "packets": subtitle_packets(ctx, runtime, sample, index)}
        return tag, (sample["name"], "s:%d" % index), value

    for tag, path, value in ctx.pmap(one, tasks):
        set_path(trees[tag], path, value)
    finish(ctx, "subtitles", trees["old"], trees["new"], rd.diff_tree("subtitles", trees["old"], trees["new"]), len(tasks) // 2)


def load_probe_module(directory=SCRIPTS):
    """scripts/flayer_runtime_probe.py when it exists and has the interface; otherwise None."""
    path = pathlib.Path(directory) / PROBE_MODULE
    if not path.is_file():
        return None
    spec = importlib.util.spec_from_file_location("flayer_runtime_probe_for_compare", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    if not all(hasattr(module, n) for n in ("build_probe", "run_probe", "ProbeError")):
        return None
    return module


UNKNOWN_DURATION_SEEK = 1.0
ESTIMATED_DURATION = "<estimate, depends on how much libmpv had read>"


def seek_start(sample):
    """The point of the libmpv seek run: half the container duration, or a fixed second when the container reports none (a raw
    TrueHD stream). Never libmpv's own duration property: for a stream without a container duration it is the amount read so far,
    which differs from run to run (measured: 30 runs of one raw TrueHD file gave 11 different values on the same runtime)."""
    if sample.get("duration"):
        return round(sample["duration"] / 2, 3)
    return UNKNOWN_DURATION_SEEK


def mpv_graphs(ctx, table, sample, wanted=None):
    """The audio graphs of the filter table that the libmpv layer runs on a sample: those marked "mpv" for it. A graph that needs a filter
    runs only when BOTH runtimes list that filter (otherwise the presence difference belongs to the lists layer), and a graph that needs
    the surround data only when the file is there. wanted limits the result to those names."""
    graphs = []
    for entry in table["filters"]:
        if not entry.get("mpv") or sample["name"] not in entry["samples"] or (wanted is not None and entry["name"] not in wanted):
            continue
        if entry.get("needsSurroundData") and not ctx.surround or entry.get("needsHrirData") and not ctx.hrir:
            continue
        if any(r not in ctx.list_of(runtime, "filters") for _, runtime in ctx.runtimes() for r in entry.get("requires", [])):
            continue
        graphs.append({"name": entry["name"], "graph": filter_graph(ctx, entry)})
    return graphs


def layer_mpv(ctx, module):
    table = load_filter_table(ctx.args.filters)
    mpv_dir = ctx.work / "mpv"
    mpv_dir.mkdir(exist_ok=True)
    try:
        executable = module.build_probe(ctx.old.root, mpv_dir)
    except module.ProbeError as error:
        raise Failure("the libmpv probe: %s" % error)
    media = [s for s in ctx.samples if s["role"] == "media" and (s.get("streams", {}).get("video") or s.get("streams", {}).get("audio"))]
    text = {s["name"]: s["path"] for s in ctx.samples if s["role"] == "text" and s["path"].suffix.lower() in SUBTITLE_EXTENSIONS and not s.get("external_file")}
    trees = {"old": {}, "new": {}}
    notes = []
    tasks = [(tag, runtime, sample) for sample in media for tag, runtime in ctx.runtimes()]

    def one(task):
        tag, runtime, sample = task
        folder = mpv_dir / tag / ("%03d" % ctx.samples.index(sample))
        folder.mkdir(parents=True, exist_ok=True)
        channels = max([c or 0 for c in sample.get("audioChannels", [])], default=0)
        graphs = mpv_graphs(ctx, table, sample) if channels > 2 else []
        start = seek_start(sample)
        external = [text[n] for n in sorted(text)] if sample["carrier"] else []
        try:
            result = module.run_probe(executable, runtime.root, sample["path"], folder, external_subtitles=external, audio_graphs=graphs, start_seconds=start,
                                      audio_format=rd.audio_format(stream_codec(sample, 0)))
        except module.ProbeError as error:
            message = "the libmpv probe on %s (%s runtime): %s" % (sample["name"], tag, error)
            if tag == "old" or isinstance(error, getattr(module, "IdentityError", ())):
                raise Failure(message)  # the oracle cannot play it, or the run did not use the runtime it was meant for
            # libmpv of the new runtime could not play it (crash, timeout, refused option): that is what this layer is there to find
            return tag, sample, {"error": rd.normalise_paths(str(error), ctx.replacements(sample))[:600]}
        return tag, sample, result

    for tag, sample, result in ctx.pmap(one, tasks):
        runtime = ctx.old if tag == "old" else ctx.new
        if rd.is_error_observation(result):
            trees[tag][sample["name"]] = result
            continue
        identity = result.get("identity", {})
        image = identity.get("image")
        if not image or not pathlib.Path(image).resolve().is_relative_to(runtime.root):
            raise Failure("the libmpv probe loaded %s for the %s runtime, which is not inside that runtime" % (image, tag))
        ctx.mpv_identity[tag] = dict(identity, image=str(pathlib.Path(image).resolve().relative_to(runtime.root)))  # relative: a report names no home folder
        notes.extend(result.get("notCovered", []))
        observed = {k: v for k, v in result.items() if k not in ("identity", "notCovered")}
        if sample.get("duration") is None and isinstance(observed.get("tracks"), dict) and "duration" in observed["tracks"]:
            # Understood and inherent: without a container duration libmpv reports what it has read so far. ffprobe (layer probe) compares the container.
            observed["tracks"]["duration"] = ESTIMATED_DURATION
            note = "mpv %s: the container reports no duration, so libmpv's duration property (an estimate that depends on read timing) is not compared; the seek run starts at %s s" % (sample["name"], UNKNOWN_DURATION_SEEK)
            if note not in ctx.information:
                ctx.information.append(note)
        trees[tag][sample["name"]] = rd.normalise_paths(observed, ctx.replacements(sample))
    for note in notes:
        if note not in ctx.not_covered:
            ctx.not_covered.append(note)
    reconcile_mpv_audio(ctx, module, executable, mpv_dir, media, table, trees)
    finish(ctx, "mpv", trees["old"], trees["new"], rd.diff_tree("mpv", trees["old"], trees["new"]), len(media))


def run_path(tree, path):
    """The frame run that a candidate path ('plain',) / ('seek',) / ('filters', NAME) names in a sample's frames."""
    for key in path:
        tree = tree[key]
    return tree


def reconcile_mpv_audio(ctx, module, executable, mpv_dir, media, table, trees):
    """A frame hash of libmpv's output cannot say how large a difference is. Where the audio frames of a run differ only in their md5
    (same frames, time stamps, sizes and side data), the audio of that run is dumped as raw samples by both libmpvs (32-bit integers
    for the plain and seek runs of a lossless codec, 32-bit float otherwise and for every graph run) and compared sample by sample with
    the rule of the decode layer (rd.compare_pcm): rounding of a lossy float decoder within the limits is tolerated and listed, anything
    else stays a difference. Video is never tolerated: a run in which a video frame differs is not a candidate. The codec of the
    run is the first audio stream's: the one libmpv plays."""
    for sample in media:
        name = sample["name"]
        if name not in trees["old"] or name not in trees["new"]:
            continue
        candidates = rd.rounding_candidates(trees["old"][name], trees["new"][name])
        if not candidates:
            continue
        wanted = sorted({c[1] for c in candidates if c[0] == "filters"})
        graphs = mpv_graphs(ctx, table, sample, wanted)
        start = seek_start(sample)
        index = ctx.samples.index(sample)
        dumps = {}
        for tag, runtime in ctx.runtimes():
            folder = mpv_dir / "raw" / tag / ("%03d" % index)
            try:
                dumps[tag] = module.run_probe_raw(executable, runtime.root, sample["path"], folder / "audio", folder, audio_graphs=graphs, start_seconds=start,
                                                  audio_format=rd.audio_format(stream_codec(sample, 0)))
            except module.ProbeError as error:
                if isinstance(error, getattr(module, "IdentityError", ())):
                    raise Failure("the libmpv probe (raw audio) on %s (%s runtime): %s" % (name, tag, error))
                ctx.information.append("mpv %s: the raw audio dump failed on the %s runtime (%s), so the hash differences of this sample stay" % (name, tag, str(error)[:200]))
        if len(dumps) < 2:
            continue
        for path in candidates:
            case = "/".join([name, "frames"] + list(path))
            try:
                old_file, new_file = run_path(dumps["old"]["runs"], path), run_path(dumps["new"]["runs"], path)
            except KeyError:
                ctx.information.append("mpv %s: no raw dump of this run on both runtimes, the hash difference stays" % case)
                continue
            codecs = [stream_codec(sample, 0)] if sample.get("audioCodecs") else []
            rounding = rd.may_round(codecs)
            fmt = "f32le" if path[0] == "filters" else rd.audio_format(codecs[0] if codecs else None)
            result = rd.compare_pcm(old_file.read_bytes(), new_file.read_bytes(), fmt, tolerate=rounding)
            if result["verdict"] == "tolerated":
                old_frames, new_frames = trees["old"][name]["frames"], trees["new"][name]["frames"]
                before = (old_frames[path[0]], new_frames[path[0]]) if len(path) == 1 else (old_frames[path[0]][path[1]], new_frames[path[0]][path[1]])
                ctx.tolerated.append(rd.tolerated_entry("mpv", case, result, "+".join(codecs) or "unknown", old=before[0], new=before[1]))
                if len(path) == 1:
                    new_frames[path[0]] = old_frames[path[0]]
                else:
                    new_frames[path[0]][path[1]] = old_frames[path[0]][path[1]]
            else:
                ctx.information.append("mpv %s: raw %s audio %s (%s)%s" % (
                    case, fmt, result["verdict"], rd.size_text(result), "" if rounding else "; the codec is lossless (or not a lossy float decoder), so the decodes must be equal byte for byte"))
    shutil.rmtree(mpv_dir / "raw", ignore_errors=True)


def run_suite(ctx, bundle):
    """The failing test names of the Swift test bundle on each runtime. Nothing is retried. A helper that crashes, or prints no test
    summary, is a problem of the run (never two empty sets that compare equal). The bundle runs in a folder of WORK; what the Swift
    tests start is outside the promises of this script (no window, no sound), and DYLD_LIBRARY_PATH reaches their children."""
    result = {}
    cwd = ctx.work / "suite-cwd"
    cwd.mkdir(exist_ok=True)
    for tag, runtime in ctx.runtimes():
        home = ctx.work / "suite-home" / tag
        home.mkdir(parents=True, exist_ok=True)
        env = {"PATH": "%s/prefix/opt/ffmpeg/bin:%s" % (runtime.root, rd.TOOL_PATH), "HOME": str(home), "CFFIXED_USER_HOME": str(home), "TMPDIR": str(ctx.runner.tmp),
               "DYLD_LIBRARY_PATH": "%s:%s/mpv/build" % (SWIFT_LIBRARIES, runtime.root)}
        argv = [SWIFT_TEST_HELPER, "--test-bundle-path", bundle, "--testing-library", "swift-testing"]
        code, out, err = ctx.runner.run(argv, timeout=3600, env=env, cwd=cwd)
        if code == -999:
            raise Failure("the test bundle timed out on the %s runtime" % tag)
        text = text_of(out) + "\n" + text_of(err)
        result[tag] = rd.parse_failed_tests(text)
        ctx.information.append("test bundle on the %s runtime: exit status %d, %d failing tests" % (tag, code, len(result[tag])))
        problem = rd.suite_problem(code, text, result[tag])
        if problem:
            ctx.problems.append("suite, %s runtime: %s" % (tag, problem))
    artefacts = (ctx.allow_doc or {}).get("suiteArtefacts", [])
    diffs = rd.suite_differences(result["old"], result["new"], artefacts)
    finish(ctx, "suite", {"failedTests": sorted(result["old"])}, {"failedTests": sorted(result["new"])}, diffs, 1)


# --------------------------------------------------------------------------------------------------------------------------------
# Main


def parse_arguments(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--old", type=pathlib.Path, required=True, metavar="RUNTIME", help="the old runtime (the oracle)")
    parser.add_argument("--new", type=pathlib.Path, required=True, metavar="RUNTIME", help="the new runtime")
    parser.add_argument("--work", type=pathlib.Path, required=True, metavar="NEW_EMPTY_DIR", help="folder for samples, scratch files and the report; must be new or empty")
    allow = parser.add_mutually_exclusive_group()
    allow.add_argument("--allow", type=pathlib.Path, default=ALLOW_DEFAULT, help="the allow-list (default scripts/runtime-diff-allow.json)")
    allow.add_argument("--no-allow", action="store_true", help="use an empty allow-list (every difference is unexplained)")
    parser.add_argument("--allow-any-pair", action="store_true", help="use an allow-list that was written for another pair of runtimes (the report says so)")
    parser.add_argument("--seed", type=int, default=0, help="add seeded variations of a few rows (default 0: the table only)")
    parser.add_argument("--samples", action="append", type=pathlib.Path, default=[], metavar="DIR", help="also play every media file below DIR (read only, named by relative path and SHA-256)")
    parser.add_argument("--layers", default=None, help="comma separated, default %s" % ",".join(rd.LAYERS))
    parser.add_argument("--filters", type=pathlib.Path, default=FILTERS_DEFAULT, help="the filter table (default scripts/runtime-diff-filters.json)")
    parser.add_argument("--surround-data", type=pathlib.Path, default=None, metavar="FILE", help="the SOFA data file of the sofalizer graphs (default: %s of the repository; without a file the run is partial)" % SURROUND_DATA_FILE)
    parser.add_argument("--test-bundle", default=None, metavar="PATH", help="also compare the failing tests of this FlayerPackageTests bundle on both runtimes")
    parser.add_argument("--keep-media", action="store_true", help="keep WORK/media when nothing differs (it is always kept when something does)")
    parser.add_argument("--jobs", type=int, default=4, help="parallel children (default 4)")
    parser.add_argument("--only", action="append", default=[], metavar="NAME", help="make only the table rows (and standalone text files) with this name (repeatable)")
    parser.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT, metavar="SECONDS", help="longest wait for one tool run (default %d); after a timeout the remaining runs of that sample are skipped" % DEFAULT_TIMEOUT)
    parser.add_argument("--allow-missing-rows", action="store_true", help="a table row that the old runtime cannot make (a missing encoder) does not make the run incomplete (the report says so in its first line)")
    args = parser.parse_args(argv)
    if args.jobs < 1:
        parser.error("--jobs must be at least 1")
    if args.timeout < 1:
        parser.error("--timeout must be at least 1")
    if args.seed < 0:
        parser.error("--seed must not be negative")
    layers = [x.strip() for x in args.layers.split(",") if x.strip()] if args.layers else None
    if layers is not None:
        unknown = [x for x in layers if x not in rd.LAYERS]
        if unknown or not layers:
            parser.error("unknown layer %s (known: %s)" % (", ".join(unknown) or "(none given)", ", ".join(rd.LAYERS)))
    args.layers_named = layers is not None
    args.layers = layers or list(rd.LAYERS)
    return args


def load_allow(args):
    if args.no_allow:
        return None
    try:
        document = json.loads(args.allow.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise Failure("cannot read the allow-list %s: %s" % (args.allow, error))
    problems = rd.allow_problems(document)
    if problems:
        raise Failure("the allow-list %s is not valid:\n  %s" % (args.allow, "\n  ".join(problems)))
    return document


def prepare_work(work, forbidden=()):
    """The folder for everything this run writes: new or empty, and not inside a runtime or a --samples folder (nothing is written there)."""
    work = pathlib.Path(work).expanduser().resolve()
    for root in forbidden:
        root = pathlib.Path(root).expanduser().resolve()
        if work == root or root in work.parents:
            raise Failure("--work %s lies inside %s, where nothing may be written" % (work, root))
    if work.exists() and (not work.is_dir() or any(work.iterdir())):
        raise Failure("--work %s must be a new or empty folder" % work)
    try:
        work.mkdir(parents=True, exist_ok=True)
    except OSError as error:
        raise Failure("cannot create --work %s: %s" % (work, error))
    return work


def non_default_filters(args):
    """The file name of the filter table when it is not the committed one (compared by resolved path), else None."""
    path = pathlib.Path(args.filters)
    if path.resolve() == FILTERS_DEFAULT.resolve():
        return None
    return path.name


def known_names(rows, variation_rows, texts):
    return {r["name"] for r in list(rows) + list(variation_rows)} | set(texts)


def coverage_problems(ctx, args, rows, texts, not_generated):
    """What the sample generation leaves of the specification's table. A run of the whole table must still cover every required codec,
    layout and container; a run restricted with --only must have every row it asked for. A row the old runtime cannot make is always
    listed (report header and table); it makes the run incomplete unless --allow-missing-rows is given."""
    if not not_generated:
        return
    if args.only:
        wanted = {n["name"] for n in not_generated}
        message = "rows asked for with --only were not generated: " + ", ".join(sorted(wanted))
    else:
        generated = [s["row"] for s in ctx.samples if "row" in s]
        missing = rd.missing_required_tags(generated, texts)
        if not missing:
            ctx.information.append("rows not generated (nothing of the required coverage is lost): " + ", ".join(n["name"] for n in not_generated))
            return
        message = "the required coverage of the sample table is incomplete (%s); rows not generated: %s" % (", ".join(missing), ", ".join(n["name"] for n in not_generated))
    if args.allow_missing_rows:
        ctx.information.append(message + " (allowed by --allow-missing-rows)")
        ctx.warnings.append("--allow-missing-rows: rows that the old runtime could not make are not an error of this run")
    else:
        ctx.problems.append(message + "; give --allow-missing-rows only when that is expected")


def execute(args, wrapper_prefixes=None):
    started = time.time()
    forbidden = [args.old, args.new] + list(args.samples)
    work = prepare_work(args.work, forbidden)
    runner = Runner(work, args.timeout)
    old, new = Runtime(args.old, "old"), Runtime(args.new, "new")
    for runtime in (old, new):
        runtime.check_files()
    if args.test_bundle and not pathlib.Path(args.test_bundle).exists():
        raise Failure("--test-bundle %s does not exist" % args.test_bundle)
    if args.surround_data and not pathlib.Path(args.surround_data).is_file():
        raise Failure("--surround-data %s is not a file" % args.surround_data)
    if not args.surround_data and SURROUND_DEFAULT.is_file():
        args.surround_data = SURROUND_DEFAULT
    if args.surround_data:
        bad = sorted(set(str(pathlib.Path(args.surround_data).resolve())) & GRAPH_SPECIAL)
        if bad:
            raise Failure("--surround-data: the path of the file contains %s, which a filter graph cannot carry; copy the file to a plainer path" % ", ".join(repr(c) for c in bad))
    if not pathlib.Path(args.filters).is_file():
        raise Failure("the filter table %s does not exist" % args.filters)
    for runtime in (old, new):
        check_images(runner, runtime, wrapper_prefixes)
        identify(runner, runtime, wrapper_prefixes)
    allow_doc = load_allow(args)
    if allow_doc is not None:
        problem = rd.pair_problem(allow_doc, old.id, new.id, args.allow_any_pair)
        if problem:
            raise Failure(problem)
    ctx = Context(args, old, new, runner, work)
    ctx.allow_doc = allow_doc
    if wrapper_prefixes is not None:
        ctx.warnings.append("TEST RUNTIME: script wrappers stand in for ffmpeg and ffprobe (the sabotage tests); this is not a comparison of two runtimes")
    probe_module = None
    if "mpv" in args.layers:
        probe_module = load_probe_module()
        if probe_module is None:
            if args.layers_named:
                raise Failure("the layer mpv was asked for, but scripts/%s is not available" % PROBE_MODULE)
            ctx.layer_status["mpv"] = "not available (scripts/%s does not exist yet)" % PROBE_MODULE
            ctx.not_covered.append("the libmpv layer did not run: scripts/%s is not available" % PROBE_MODULE)
    # samples
    tick = time.time()
    rows = [r for r in rd.SAMPLE_TABLE if not args.only or r["name"] in args.only]
    variations, variation_texts, parameters = rd.derive_variations(args.seed)
    variation_rows = [r for r in variations if not args.only or r["name"] in args.only]
    unknown = [n for n in args.only if n not in known_names(rd.SAMPLE_TABLE, variations, {**rd.text_files(), **variation_texts})]
    if unknown:
        raise Failure("--only names no row or file of the table: %s" % ", ".join(unknown))
    rows += variation_rows
    needed = {s["file"] for r in rows for s in r["subtitles"]}
    texts = {n: c for n, c in {**rd.text_files(), **variation_texts}.items() if not args.only or n in needed or n in args.only}
    ctx.samples, not_generated = generate(ctx, rows, texts)
    ctx.samples += external_files(args.samples)
    if not ctx.samples:
        raise Failure("no sample was generated")
    coverage_problems(ctx, args, rows, texts, not_generated)
    inventory(ctx)
    verify_rows(ctx)
    if ctx.surround:
        ctx.information.append("surround data file %s, sha256 %s" % (ctx.surround.name, sha256_file(ctx.surround)))
    ctx.timings["samples"] = round(time.time() - tick, 1)
    runners = {"lists": layer_lists, "probe": layer_probe, "decode": layer_decode, "filters": layer_filters, "subtitles": layer_subtitles}
    try:
        for layer in rd.LAYERS:
            if layer not in args.layers:
                ctx.layer_status.setdefault(layer, "not requested")
                continue
            tick = time.time()
            try:
                if layer == "mpv":
                    if probe_module is not None:
                        layer_mpv(ctx, probe_module)
                else:
                    runners[layer](ctx)
            except Failure as error:
                ctx.layer_status[layer] = "failed"
                raise
            ctx.timings[layer] = round(time.time() - tick, 1)
        if args.test_bundle:
            tick = time.time()
            try:
                run_suite(ctx, args.test_bundle)
            except Failure:
                ctx.layer_status["suite"] = "failed"
                raise
            ctx.timings["suite"] = round(time.time() - tick, 1)
        else:
            ctx.layer_status["suite"] = "not requested (no --test-bundle)"
    except Failure as error:
        ctx.fatal.append(str(error))  # the layers that already ran keep their results in the report
    ctx.timings["total"] = round(time.time() - started, 1)
    allowed = allow_doc["allowed"] if allow_doc else []
    report = rd.build_report({
        "old": {"id": old.id, "libmpvSHA256": old.libmpv_sha256, "filesSHA256": old.files_sha256}, "new": {"id": new.id, "libmpvSHA256": new.libmpv_sha256, "filesSHA256": new.files_sha256},
        "allowAny": bool(args.allow_any_pair and allow_doc is not None), "allowFile": "none (empty)" if allow_doc is None else args.allow.name,
        "python": platform.python_version(), "seed": args.seed, "seedParameters": parameters, "layerStatus": ctx.layer_status, "layersRun": ctx.layers_run, "layerCases": ctx.layer_cases,
        "problems": ctx.problems, "fatal": ctx.fatal, "warnings": ctx.warnings, "subset": list(args.only),
        "leftOut": rd.left_out(ctx.layers_run, args.only, bool(ctx.surround), [n["name"] for n in not_generated] if args.allow_missing_rows else [],
                              non_default_filters(args)),
        "differences": ctx.diffs, "allowed": allowed, "tolerated": ctx.tolerated,
        "information": ctx.information + ["libmpv identity (%s): %s" % (t, rd.canonical(i)) for t, i in sorted(ctx.mpv_identity.items())],
        "notCovered": ctx.not_covered,
        "samples": [{k: s.get(k) for k in ("name", "bytes", "duration", "sha256")} | {"generated": bool(s.get("generated"))} for s in ctx.samples],
        "notGenerated": not_generated, "observations": ctx.observations, "timings": ctx.timings})
    (work / "report.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    (work / "report.md").write_text(rd.render_markdown(report), encoding="utf-8")
    if not args.keep_media and report["verdict"] in ("clean", "partial"):
        shutil.rmtree(work / "media", ignore_errors=True)
    shutil.rmtree(work / "raw", ignore_errors=True)
    return report, work


def main(argv=None, *, wrapper_prefixes=None):
    """wrapper_prefixes is for the sabotage tests only (it is not an option of the command line): a list of library prefixes that
    lets shell scripts stand in for ffmpeg and ffprobe, and names the prefixes of the real runtime that those scripts call."""
    args = parse_arguments(sys.argv[1:] if argv is None else argv)
    try:
        report, work = execute(args, wrapper_prefixes)
    except Failure as error:
        print("compare-runtimes: " + str(error), file=sys.stderr)
        return 2
    for item in report["fatal"] + report["problems"]:
        print("compare-runtimes: " + item, file=sys.stderr)
    for line in rd.first_block(report)[0]:
        print(line)
    print(json.dumps({"verdict": report["verdict"], "exitStatus": report["exitStatus"], "counts": report["counts"], "leftOut": report["leftOut"],
                      "report": str(work / "report.md"), "reportJSON": str(work / "report.json")}))
    return report["exitStatus"]


if __name__ == "__main__":
    sys.exit(main())
