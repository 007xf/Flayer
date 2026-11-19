"""The libmpv probe of the runtime differential test (spec: layer "mpv").

scripts/runtime-probe/mpv-probe.c is compiled once, against the headers of the OLD runtime, and then run against the libmpv of each
runtime by pointing DYLD_LIBRARY_PATH at that runtime's mpv/build folder. This module builds the program, builds its command line,
runs it with a wall-clock limit, parses its JSON lines and refuses a run that did not really use the runtime it was meant for.

    build_probe(old_runtime, work)                      -> path of the compiled program
    run_probe(probe, runtime, sample, work, ...)        -> {"identity", "tracks", "frames", "subtitles", "notCovered", ...}

Everything that decides (argument building, parsing, the identity check, the assembly of the result) is a pure function; the two
functions that start a process are thin. A failing run is a ProbeError that names the sample; nothing is retried and no partial
result is ever returned.

No sound and no window: the program uses vo=null / ao=null or encode mode. Children get PATH=/usr/bin:/bin and nothing of the
developer's environment; DYLD_LIBRARY_PATH is set for the probe only, DYLD_PRINT_LIBRARIES never.
"""
from __future__ import annotations

import json
import os
import pathlib
import re
import signal
import subprocess

CLANG = "/usr/bin/clang"
CHILD_PATH = "/usr/bin:/bin"
PROBE_SOURCE = pathlib.Path(__file__).resolve().parent / "runtime-probe" / "mpv-probe.c"
DEFAULT_LIMIT_SECONDS = 120
DEFAULT_KILL_GRACE_SECONDS = 5.0
# The FFmpeg libraries libmpv is expected to use, as reported by the program (names of the symbols it looks up).
FFMPEG_LIBRARIES = ("avcodec", "avformat", "avfilter", "avutil", "swresample", "swscale")
TRACK_KEYS = ("track-list", "duration", "chapter-list", "video-params", "audio-params", "file-format")
FILTER_NAME = re.compile(r"^[A-Za-z0-9_.+-]+$")
NOT_COVERED_ALWAYS = (
    "rendering (vo=gpu, shaders, colour management), hardware decoding and real audio output are not exercised by the probe",
    "subtitles are walked on a 20 ms grid of exact seeks: a cue shorter than the grid step that falls between two grid points is not seen",
    "video filters (vf) are not run by the probe; the ffmpeg layers cover them",
)


class ProbeError(Exception):
    """The probe could not be built, did not run to the end, or did not use the runtime it was meant for."""


class IdentityError(ProbeError):
    """The probe ran but not with the runtime it was meant for (another libmpv or FFmpeg image was loaded). A broken environment, never
    a property of the runtime under test: the caller must not turn it into a difference."""


# ------------------------------------------------------------------------------------------------------------------------------
# pure functions


def mpv_include_dir(runtime):
    """The libmpv headers beside the runtime's mpv source (<runtime>/mpv/mpv-*/include)."""
    candidates = sorted(pathlib.Path(runtime, "mpv").glob("mpv-*/include"))
    candidates = [path for path in candidates if (path / "mpv" / "client.h").is_file()]
    if len(candidates) != 1:
        raise ProbeError("expected exactly one mpv source tree with include/mpv/client.h below %s/mpv, found %d" % (runtime, len(candidates)))
    return candidates[0]


def mpv_library_dir(runtime):
    return pathlib.Path(runtime, "mpv", "build")


def compile_arguments(include_dir, library_dir, source, output):
    """The compile command. No rpath is recorded: without DYLD_LIBRARY_PATH the program cannot start at all, so no other libmpv can
    be picked up by accident."""
    return [CLANG, "-std=c99", "-Wall", "-Wextra", "-Werror", "-O1", "-I" + str(include_dir), "-L" + str(library_dir), "-lmpv", "-o", str(output), str(source)]


def child_environment(runtime, work, with_library_path=True):
    """Nothing is inherited. DYLD_LIBRARY_PATH selects the runtime's libmpv; its FFmpeg libraries are found through the absolute
    install names inside that libmpv (checked at run time by check_identity)."""
    env = {"PATH": CHILD_PATH, "HOME": str(work), "TMPDIR": str(work), "LC_ALL": "en_US.UTF-8"}
    if with_library_path:
        env["DYLD_LIBRARY_PATH"] = str(mpv_library_dir(runtime))
    return env


def format_start(start_seconds):
    if start_seconds is None:
        return "auto"
    if not isinstance(start_seconds, (int, float)) or isinstance(start_seconds, bool) or start_seconds < 0:
        raise ProbeError("start_seconds must be None or a non-negative number, got %r" % (start_seconds,))
    return "%.3f" % start_seconds


def filter_arguments(audio_graphs):
    """--af NAME=GRAPH for every entry {"name": ..., "graph": ...}; any other key (kind, samples, source) is ignored."""
    arguments = []
    names = set()
    for entry in audio_graphs:
        if not isinstance(entry, dict) or not isinstance(entry.get("name"), str) or not isinstance(entry.get("graph"), str):
            raise ProbeError("an audio graph must be a dict with string keys name and graph, got %r" % (entry,))
        name, graph = entry["name"], entry["graph"]
        if not FILTER_NAME.match(name):
            raise ProbeError("audio graph name %r is not usable (letters, digits and _.+- only)" % name)
        if name in names:
            raise ProbeError("audio graph name %r is used twice" % name)
        if not graph.strip() or "\n" in graph or "\0" in graph:
            raise ProbeError("audio graph %r is empty or contains a line break" % name)
        names.add(name)
        arguments += ["--af", name + "=" + graph]
    return arguments


AUDIO_FORMATS = ("s32le", "f32le")


def build_arguments(probe, sample, work, *, external_subtitles, audio_graphs, start_seconds, audio_format, limit_seconds=DEFAULT_LIMIT_SECONDS):
    """audio_format is the sample format of the plain and seek runs ('s32le' for a lossless source, 'f32le' for the rest); a run through
    an audio graph is always f32le. There is no default: a precision that is not chosen is a precision that is lost."""
    if audio_format not in AUDIO_FORMATS:
        raise ProbeError("audio_format must be one of %s, got %r" % (", ".join(AUDIO_FORMATS), audio_format))
    arguments = [str(probe), "--file", str(sample)]
    for subtitle in external_subtitles:
        arguments += ["--sub", str(subtitle)]
    arguments += filter_arguments(audio_graphs)
    arguments += ["--start", format_start(start_seconds), "--work", str(work), "--limit", str(int(limit_seconds)), "--audio-format", audio_format]
    return arguments


def parse_probe_output(text):
    """The JSON lines of one probe run. A run without the final {"type":"done"} line, with an error line or with a line that is not
    a JSON object has no result: ProbeError, never a partial list."""
    events = []
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip():
            continue
        try:
            event = json.loads(line)
        except ValueError as exc:
            raise ProbeError("line %d of the probe output is not JSON (%s): %.120r" % (number, exc, line)) from None
        if not isinstance(event, dict) or not isinstance(event.get("type"), str):
            raise ProbeError("line %d of the probe output is not an object with a type: %.120r" % (number, line))
        events.append(event)
    for event in events:
        if event["type"] == "error":
            raise ProbeError("the probe reported an error in phase %s: %s" % (event.get("phase", "?"), event.get("message", "?")))
    if not events or events[-1]["type"] != "done":
        raise ProbeError("the probe output does not end with its done line (%d line(s) read)" % len(events))
    return events[:-1]


def _inside(path, root):
    real_path, real_root = pathlib.PurePath(os.path.realpath(path)), pathlib.PurePath(os.path.realpath(root))
    return real_path == real_root or real_root in real_path.parents


def check_identity(identity, runtime):
    """The libmpv image must be the runtime's own libmpv.2.dylib and every FFmpeg image must lie below the runtime's prefix.
    The comparison is on resolved paths and on whole path components (a sibling folder with the same leading characters is
    outside), so a developer's Homebrew libraries cannot be mistaken for the runtime's."""
    image = identity.get("image")
    expected = mpv_library_dir(runtime) / "libmpv.2.dylib"
    if not isinstance(image, str) or not image or os.path.realpath(image) != os.path.realpath(expected):
        raise IdentityError("libmpv was loaded from %r, not from the runtime's %s" % (image, expected))
    images = identity.get("ffmpegImages")
    if not isinstance(images, dict):
        raise IdentityError("the probe did not report the FFmpeg libraries it uses")
    prefix = pathlib.Path(runtime, "prefix")
    for name in FFMPEG_LIBRARIES:
        path = images.get(name)
        if not isinstance(path, str) or not path:
            raise IdentityError("the probe could not locate lib%s in the process" % name)
        if not _inside(path, prefix):
            raise IdentityError("lib%s was loaded from %r, which is outside the runtime prefix %s" % (name, path, prefix))


STREAM_HEADER = re.compile(r"^#([A-Za-z_]+) (\d+): (.*)$")
MEDIA_ORDER = {"video": 0, "audio": 1}


def canonical_run(headers, frames):
    """(headers, frames) of one encode-mode run with the stream numbers made canonical: video is stream 0, audio stream 1.

    Encode mode creates the output streams from two threads, so which of them gets number 0 changes from run to run (seen on the
    same file, same runtime and same command: "#tb 0" was the video stream in one run and the audio stream in the next, and the
    frame lines followed). The number is therefore not a property of what libmpv decodes; the media type is. Every per-stream
    header line and every frame is renumbered by media type, the frames are grouped by stream (stable, so each stream keeps its own
    order) because the interleaving of the two streams in the file is racy as well. Time stamps, sizes and hashes are untouched."""
    kinds = {}
    for line in headers:
        match = STREAM_HEADER.match(line)
        if match and match.group(1) == "media_type":
            kinds[int(match.group(2))] = match.group(3).strip()
    order = sorted(kinds, key=lambda number: (MEDIA_ORDER.get(kinds[number], len(MEDIA_ORDER)), number))
    renumber = {old: new for new, old in enumerate(order)}
    general, per_stream, columns = [], [], []
    for line in headers:
        match = STREAM_HEADER.match(line)
        if match:
            old = int(match.group(2))
            if old not in renumber:
                raise ProbeError("a framemd5 header line names stream %d, which has no media type: %r" % (old, line))
            per_stream.append((renumber[old], "#%s %d: %s" % (match.group(1), renumber[old], match.group(3))))
        elif line.startswith("#stream#"):
            columns.append(line)
        else:
            general.append(line)
    per_stream.sort(key=lambda item: item[0])  # stable: the keys of one stream keep their order
    canonical_headers = general + [line for _, line in per_stream] + columns
    canonical_frames = []
    for frame in frames:
        if frame[0] not in renumber:
            raise ProbeError("a framemd5 frame belongs to stream %r, which has no media type" % (frame[0],))
        canonical_frames.append([renumber[frame[0]]] + list(frame[1:]))
    canonical_frames.sort(key=lambda frame: frame[0])
    return canonical_headers, canonical_frames


def _is_cue(value):
    return isinstance(value, list) and len(value) == 3 and isinstance(value[0], int) and isinstance(value[1], int) and isinstance(value[2], str)


def assemble_result(events, requested_filters=(), has_audio_track=True):
    """The documented result from the events of one run. requested_filters: names of the audio graphs that were asked for."""
    by_type = {}
    for event in events:
        by_type.setdefault(event["type"], []).append(event)
    unknown = sorted(set(by_type) - {"identity", "tracks", "frames", "subtitles", "note"})
    if unknown:
        raise ProbeError("the probe printed unknown event types: %s" % ", ".join(unknown))
    for needed in ("identity", "tracks"):
        if len(by_type.get(needed, [])) != 1:
            raise ProbeError("expected exactly one %s event, found %d" % (needed, len(by_type.get(needed, []))))
    identity_event, tracks_event = by_type["identity"][0], by_type["tracks"][0]
    identity = {key: identity_event.get(key) for key in ("mpvVersion", "ffmpegVersion", "image")}
    if not all(isinstance(value, str) and value for value in identity.values()):
        raise ProbeError("the identity event is incomplete: %r" % (identity,))
    missing = [key for key in TRACK_KEYS if key not in tracks_event]
    if missing:
        raise ProbeError("the tracks event lacks %s" % ", ".join(missing))
    tracks = {key: tracks_event[key] for key in TRACK_KEYS}

    frames = {"plain": None, "seek": [], "filters": {}}
    headers = {"plain": [], "seek": [], "filters": {}}
    seek_start = None
    for event in by_type.get("frames", []):
        if not isinstance(event.get("frames"), list) or not isinstance(event.get("headers"), list):
            raise ProbeError("a frames event has no frames/headers list")
        kind = event.get("name")
        run_headers, run = canonical_run(event["headers"], event["frames"])
        if kind == "plain":
            frames["plain"], headers["plain"] = run, run_headers
        elif kind == "seek":
            frames["seek"], headers["seek"], seek_start = run, run_headers, event.get("start")
        elif kind == "filter" and isinstance(event.get("filter"), str):
            frames["filters"][event["filter"]], headers["filters"][event["filter"]] = run, run_headers
        else:
            raise ProbeError("a frames event has an unknown name: %r" % (kind,))
    if frames["plain"] is None:
        raise ProbeError("the probe delivered no plain frame run")
    absent = sorted(set(requested_filters) - set(frames["filters"]))
    if absent:
        raise ProbeError("no frame run for the requested audio graph(s): %s" % ", ".join(absent))

    subtitles, subtitles_ass, subtitle_codecs = {}, {}, {}
    for event in by_type.get("subtitles", []):
        key, cues, ass = event.get("key"), event.get("cues"), event.get("ass")
        if not isinstance(key, str) or not isinstance(cues, list) or not all(_is_cue(cue) for cue in cues) or not isinstance(ass, list) or len(ass) != len(cues):
            raise ProbeError("a subtitles event is malformed: %.120r" % (event,))
        if key in subtitles:
            raise ProbeError("subtitle track key %s appears twice" % key)
        subtitles[key], subtitles_ass[key], subtitle_codecs[key] = cues, ass, event.get("codec")

    not_covered = [str(event.get("message")) for event in by_type.get("note", [])]
    if requested_filters and not has_audio_track:
        not_covered.append("audio graph(s) %s not applied: the sample has no audio track" % ", ".join(sorted(requested_filters)))
    not_covered.extend(NOT_COVERED_ALWAYS)
    return {
        "identity": identity,
        "tracks": tracks,
        "frames": frames,
        "subtitles": subtitles,
        "notCovered": not_covered,
        # Evidence kept beside the documented keys: the framemd5 header lines (layout, sample rate, time base) of every run, the
        # raw text of ASS cues, the codec of every walked subtitle track and the start time of the seek run.
        "framemd5Headers": headers,
        "subtitlesAss": subtitles_ass,
        "subtitleCodecs": subtitle_codecs,
        "seekStartSeconds": seek_start,
    }


RAW_FILE = re.compile(r"^raw-\d+\.pcm$")


def assemble_raw(events, raw_dir, requested_filters=(), audio_format=None):
    """{"plain": path, "seek": path?, "filters": {name: path}} from the raw events of one run. Every file must exist in raw_dir and have
    the size the program reported; a missing run (a requested graph without a file) is an error, never a gap. With audio_format given,
    every event must say that its file has that format (plain and seek) or f32le (a graph run): a dump in another format would be
    compared as something it is not."""
    runs = {"filters": {}}
    for event in events:
        if event["type"] == "frames":
            raise ProbeError("a framemd5 run was delivered although raw dumps were asked for")
        if event["type"] != "raw":
            continue
        file_name, size, kind = event.get("file"), event.get("bytes"), event.get("name")
        if not isinstance(file_name, str) or not RAW_FILE.match(file_name) or not isinstance(size, int) or isinstance(size, bool) or size < 0:
            raise ProbeError("a raw event is malformed: %.120r" % (event,))
        if audio_format is not None and event.get("format") != ("f32le" if kind == "filter" else audio_format):
            raise ProbeError("raw dump %s has format %r, not the requested %s" % (file_name, event.get("format"), "f32le" if kind == "filter" else audio_format))
        path = pathlib.Path(raw_dir) / file_name
        if not path.is_file() or path.stat().st_size != size:
            raise ProbeError("raw dump %s is missing or does not have the reported size %s" % (file_name, size))
        if kind in ("plain", "seek"):
            if kind in runs:
                raise ProbeError("the %s raw run appears twice" % kind)
            runs[kind] = path
        elif kind == "filter" and isinstance(event.get("filter"), str):
            if event["filter"] in runs["filters"]:
                raise ProbeError("the raw run of graph %s appears twice" % event["filter"])
            runs["filters"][event["filter"]] = path
        else:
            raise ProbeError("a raw event has an unknown name: %r" % (kind,))
    if "plain" not in runs:
        raise ProbeError("the probe delivered no plain raw run")
    absent = sorted(set(requested_filters) - set(runs["filters"]))
    if absent:
        raise ProbeError("no raw run for the requested audio graph(s): %s" % ", ".join(absent))
    return runs


def leftover_pattern(pid):
    """The encode-mode files of one probe process (the program names them probe-<pid>-<n>.framemd5 inside the work folder)."""
    return "probe-%d-*.framemd5" % pid


def path_leaks(result, forbidden):
    """Every string of `forbidden` that occurs in the result outside identity.image (the one place a path may appear)."""
    body = {key: value for key, value in result.items() if key != "identity"}
    text = json.dumps(body, ensure_ascii=False)
    return [item for item in forbidden if item and item in text]


# ------------------------------------------------------------------------------------------------------------------------------
# processes


def build_probe(old_runtime, work):
    """Compile mpv-probe.c against the old runtime's headers and libmpv into work/mpv-probe."""
    old_runtime, work = pathlib.Path(old_runtime), pathlib.Path(work)
    if not PROBE_SOURCE.is_file():
        raise ProbeError("probe source missing: %s" % PROBE_SOURCE)
    include_dir, library_dir = mpv_include_dir(old_runtime), mpv_library_dir(old_runtime)
    if not (library_dir / "libmpv.2.dylib").is_file():
        raise ProbeError("no libmpv.2.dylib in %s" % library_dir)
    work.mkdir(parents=True, exist_ok=True)
    output = work / "mpv-probe"
    result = subprocess.run(compile_arguments(include_dir, library_dir, PROBE_SOURCE, output), env=child_environment(old_runtime, work, with_library_path=False),
                            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=300)
    if result.returncode != 0 or not output.is_file():
        raise ProbeError("the probe does not compile (exit %d):\n%s" % (result.returncode, (result.stderr or result.stdout)[-2000:]))
    return output


def _execute(arguments, runtime, work, name, limit_seconds, kill_grace_seconds):
    """Start the program, wait for it (killing the process group when it overruns) and return the parsed events of its run.
    Any failure is a ProbeError that names the sample."""
    work.mkdir(parents=True, exist_ok=True)
    process = subprocess.Popen(arguments, env=child_environment(runtime, work), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    try:
        stdout, stderr = process.communicate(timeout=limit_seconds + kill_grace_seconds)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.communicate()
        raise ProbeError("%s: the probe did not finish within %s s (killed)" % (name, limit_seconds)) from None
    finally:
        for leftover in work.glob(leftover_pattern(process.pid)):  # a run that was cut short leaves its encode file behind
            leftover.unlink()
    try:
        text = stdout.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise ProbeError("%s: the probe output is not UTF-8 (%s)" % (name, exc)) from None
    try:
        events = parse_probe_output(text)
    except ProbeError as exc:
        tail = stderr.decode("utf-8", "replace")[-300:].strip()
        raise ProbeError("%s: %s (exit status %s%s)" % (name, exc, process.returncode, "; stderr: " + tail if tail else "")) from None
    if process.returncode != 0:
        raise ProbeError("%s: the probe exited with status %s after its done line" % (name, process.returncode))
    return events


def run_probe(probe, runtime, sample, work, *, external_subtitles, audio_graphs, start_seconds, audio_format, limit_seconds=DEFAULT_LIMIT_SECONDS, kill_grace_seconds=DEFAULT_KILL_GRACE_SECONDS):
    """Run the probe on one sample with the libmpv of `runtime`. The probe has its own alarm at limit_seconds; this function kills
    the process group if it is still alive kill_grace_seconds later. Either way the run is a ProbeError naming the sample."""
    probe, runtime, sample, work = pathlib.Path(probe), pathlib.Path(runtime), pathlib.Path(sample), pathlib.Path(work)
    name = sample.name
    external_subtitles = [pathlib.Path(path) for path in external_subtitles]
    arguments = build_arguments(probe, sample, work, external_subtitles=external_subtitles, audio_graphs=audio_graphs, start_seconds=start_seconds, audio_format=audio_format, limit_seconds=limit_seconds)
    events = _execute(arguments, runtime, work, name, limit_seconds, kill_grace_seconds)
    try:
        identity_events = [event for event in events if event["type"] == "identity"]
        if len(identity_events) != 1:
            raise ProbeError("expected one identity event, found %d" % len(identity_events))
        check_identity(identity_events[0], runtime)
        tracks_events = [event for event in events if event["type"] == "tracks"]
        has_audio = bool(tracks_events) and any(isinstance(track, dict) and track.get("type") == "audio" for track in (tracks_events[0].get("track-list") or []))
        result = assemble_result(events, [entry["name"] for entry in audio_graphs], has_audio_track=has_audio)
    except ProbeError as exc:
        raise type(exc)("%s: %s" % (name, exc)) from None
    leaks = path_leaks(result, {str(sample), str(sample.parent), os.path.realpath(sample.parent), str(work), os.path.realpath(work)})
    if leaks:
        raise ProbeError("%s: the result contains a path of this machine: %s" % (name, leaks[0]))
    return result


def run_probe_raw(probe, runtime, sample, raw_dir, work, *, audio_graphs, start_seconds, audio_format, limit_seconds=DEFAULT_LIMIT_SECONDS, kill_grace_seconds=DEFAULT_KILL_GRACE_SECONDS):
    """The audio of every frames run of run_probe (plain, seek, one per graph) as raw little-endian files in raw_dir (audio_format for the
    plain and seek runs, f32le for a graph run), written by libmpv's own decode and filter chain: {"identity": ..., "runs": {"plain":
    path, "seek": path, "filters": {name: path}}}. Used only to size a difference that the frame hashes showed: a hash cannot say how
    large a difference is."""
    probe, runtime, sample, raw_dir, work = pathlib.Path(probe), pathlib.Path(runtime), pathlib.Path(sample), pathlib.Path(raw_dir), pathlib.Path(work)
    name = sample.name
    raw_dir.mkdir(parents=True, exist_ok=True)
    arguments = build_arguments(probe, sample, work, external_subtitles=[], audio_graphs=audio_graphs, start_seconds=start_seconds, audio_format=audio_format, limit_seconds=limit_seconds)
    arguments += ["--phases", "identity,frames", "--raw-dir", str(raw_dir)]
    events = _execute(arguments, runtime, work, name, limit_seconds, kill_grace_seconds)
    try:
        identity_events = [event for event in events if event["type"] == "identity"]
        if len(identity_events) != 1:
            raise ProbeError("expected one identity event, found %d" % len(identity_events))
        check_identity(identity_events[0], runtime)
        runs = assemble_raw(events, raw_dir, [entry["name"] for entry in audio_graphs], audio_format)
    except ProbeError as exc:
        raise type(exc)("%s: %s" % (name, exc)) from None
    return {"identity": {key: identity_events[0].get(key) for key in ("mpvVersion", "ffmpegVersion", "image")}, "runs": runs}
