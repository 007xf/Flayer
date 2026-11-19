"""Pure code of scripts/compare-runtimes.py: the sample table and its generation commands, parsers for the tools' text output, the
normalisations, the comparison of observations, the rounding tolerance of lossy audio, the allow-list and the report.

Nothing here starts a process or reads a file: every rule has a unit test (scripts/tests/test_compare_runtimes.py), and the script
does the input and output at the edges.

A difference is one dict with these keys:

    layer   "lists", "probe", "decode", "filters", "subtitles", "mpv" or "suite"
    case    what was compared: the list name for "lists", otherwise the path of the observation ("<sample>/<key>/<key>...")
    change  "added", "removed" or "changed"
    value   the member (added, removed and the flags of a list member that changed) or the canonical JSON of the new value (changed)
    old     the old runtime's value as text (None when it has none)
    new     the new runtime's value as text (None when it has none)
    detail  optional free text (for a changed list of scalars: where the first difference is)

An allow-list entry matches a difference only by layer, case, change and value, all four equal.
"""
from __future__ import annotations

import hashlib
import json
import math
import pathlib
import platform
import re
import sys

sys.dont_write_bytecode = True

SCHEMA = 1
LAYERS = ("lists", "probe", "decode", "filters", "subtitles", "mpv")
LIST_OPTIONS = ("filters", "decoders", "encoders", "demuxers", "muxers", "protocols", "bsfs", "hwaccels", "pix_fmts", "layouts", "sample_fmts")
CHANGES = ("added", "removed", "changed")
CREATION_TIME = "2024-01-01T00:00:00Z"
TOOL_PATH = "/usr/bin:/bin"
# Audio is compared at full precision. One "step" is 2**-15 of full scale (one step of a 16-bit sample); it is the unit of the rounding
# rule below, whatever the sample format of the comparison is.
STEP = 2.0 ** -15
# The largest difference of two decodes of a lossy float codec that still counts as rounding: one step.
ROUNDING_STEPS = 1.0
# Rounding is not a bias: the signed mean of (new - old) over all samples must stay this close to zero (in steps), and the root mean
# square of the difference must stay below ROUNDING_RMS_LIMIT steps (the float form of "at most 1 percent of the samples off by one
# step": a hundredth of the samples one step off has an RMS of 0.1 step). A constant offset of one step on every sample is a difference.
ROUNDING_MEAN_LIMIT = 0.0005
ROUNDING_RMS_LIMIT = 0.1
# The decoders whose output is floating point and may round differently in two builds: they are decoded to 32-bit float and may
# differ within the limits above.
ROUNDING_CODECS = frozenset(("aac", "ac3", "eac3", "dts", "opus", "vorbis", "mp3", "mp2"))
# The lossless codecs (and every integer PCM codec, see is_lossless): decoded to 32-bit integers, which hold every sample of a 24-bit
# source exactly; the two decodes must be equal byte for byte.
LOSSLESS_CODECS = frozenset(("flac", "alac", "truehd", "mlp", "wavpack", "tta", "ape", "dts_hd_ma"))
# ffprobe names the DTS-HD Master Audio lossless extension "dts" like the lossy core; only its profile tells them apart (see source_codec).
DTS_HD_MA_PROFILE = "DTS-HD MA"
# Local files only: a playlist (m3u8, concat) may not make a tool open a network address.
PROTOCOL_ARGS = ("-protocol_whitelist", "file,crypto,data")
# What a text value must have in common before a long value is shown as a window around the first difference.
TEXT_WINDOW = 40
LONG_TEXT = 200

# What this test does not cover. This tuple is the one source of truth: every report prints it (the section "Not covered"), and the
# section "What the script does not cover" of docs/BUILD.md repeats it item by item (a test compares the two). A run adds items of
# its own to the report (a sample that was not generated, a layer that did not run); those are not part of this list. The first
# three strings are also the ones the libmpv probe reports (scripts/flayer_runtime_probe.py, NOT_COVERED_ALWAYS, checked by a test), so
# a report names each of them once.
NOT_COVERED = (
    "rendering (vo=gpu, shaders, colour management), hardware decoding and real audio output are not exercised by the probe",
    "subtitles are walked on a 20 ms grid of exact seeks: a cue shorter than the grid step that falls between two grid points is not seen",
    "video filters (vf) are not run by the probe; the ffmpeg layers cover them",
    "hardware decoding: every decode of the command-line layers is software (-hwaccel none) and libmpv runs with hwdec off",
    "real audio output and audio device changes: nothing opens an audio device",
    "network streams: https and TLS, live HLS playlists that reload, DASH; the only HLS sample is a local playlist, and every tool is limited to local files",
    "speed and pitch processing (scaletempo2, rubberband)",
    "A/V sync and real-time timing: libmpv runs untimed in encode mode, so nothing about the timing of playback is compared",
    "libass styling and fonts: the text, start and end of every subtitle cue are compared, how libass draws them is not",
    "libplacebo processing (deband, tone mapping): nothing is rendered",
    "libmpv layer, audio filter graphs run only on samples with more than two channels, and no video filter graph runs at all",
    "libmpv layer, one audio track per file: libmpv plays the first audio stream, so other tracks of a file are not compared",
    "libmpv layer, no sample has chapters, so the chapter list is compared on empty lists",
    "libmpv layer, no bitmap subtitles (PGS, DVD, DVB): such a track would be noted and not walked",
    "libmpv layer, no HDR or colour-tagged sample: colour primaries, transfer and tone mapping are not exercised",
    "libmpv layer, a single seek point (half the container duration, or one second where there is none): other seek positions and keyframe handling are not compared",
    "libmpv layer, the first cue of an ASS track is never delivered by libmpv, on either runtime, so that cue is invisible to the subtitle timeline",
    "libmpv layer, a cue shorter than the 20 ms grid of the subtitle walk can fall between two grid points and is not seen",
    "the command-line layers decode with -bitexact, which can select other code paths than normal playback; only the libmpv layer runs the libraries without it (with decoder threads fixed to 1 and hwdec off)",
    "damaged files, and real-world files: only the synthetic samples of the table and the files of --samples are played, and none of them is damaged on purpose",
    "CPU-dependent dispatch: FFmpeg and its libraries choose code paths by CPU features, and the whole run happens on one machine",
    "the lut3d filter is not in the filter table because no Flayer source writes it; the bundled ffmpeg has no libass, so burned-in subtitle filters are not in it either",
    "the test-bundle layer (--test-bundle) has never been run against a real test bundle: the parser of the helper's output was written from the two known summary line formats, and the Swift tests start whatever they start (outside the no-window, no-sound promise, with DYLD_LIBRARY_PATH reaching the programs they spawn)",
    "the Swift test suites: run them against each runtime through the SwiftPM helper, or give --test-bundle",
    "Python 3.12, the oldest version the script claims to support, has never been run (every run and test so far used a newer one: the report header names the version of its run)",
)

# --------------------------------------------------------------------------------------------------------------------------------
# Differences


def make_diff(layer, case, change, value, old=None, new=None, detail=None):
    if change not in CHANGES:
        raise ValueError("unknown change: %r" % (change,))
    diff = {"layer": layer, "case": case, "change": change, "value": value, "old": old, "new": new}
    if detail is not None:
        diff["detail"] = detail
    return diff


def canonical(value):
    return json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":"))


def diff_key(diff):
    return (diff["layer"], diff["case"], diff["change"], diff["value"])


def sort_diffs(diffs):
    return sorted(diffs, key=lambda d: (d["layer"], d["case"], d["change"], d["value"]))


def diff_member_sets(layer, case, old, new):
    """Compare two mappings name -> flags text. Added and removed names are differences; so is a changed flags column."""
    diffs = []
    for name in sorted(set(old) | set(new)):
        if name not in old:
            diffs.append(make_diff(layer, case, "added", name, None, new[name]))
        elif name not in new:
            diffs.append(make_diff(layer, case, "removed", name, old[name], None))
        elif old[name] != new[name]:
            diffs.append(make_diff(layer, case, "changed", name, old[name], new[name]))
    return diffs


def is_container(value):
    return isinstance(value, (dict, list))


def list_summary(items):
    text = canonical(items)
    if len(text) <= 120:
        return text
    return "list[%d] sha256:%s" % (len(items), hashlib.sha256(text.encode("utf-8")).hexdigest()[:16])


def text_difference(old, new, window=TEXT_WINDOW):
    """Where two texts first differ: 'first difference at character N of A and B: old ...x... | new ...y...' with a window of
    characters on both sides of that place (the head of a long text says nothing when the texts only differ far in)."""
    first = next((i for i in range(min(len(old), len(new))) if old[i] != new[i]), min(len(old), len(new)))
    lo = max(0, first - window)

    def piece(text):
        return ("..." if lo else "") + canonical(text[lo:first + window]) + ("..." if first + window < len(text) else "")

    return "first difference at character %d (lengths %d and %d): old %s | new %s" % (first, len(old), len(new), piece(old), piece(new))


def diff_tree(layer, old, new, path=()):
    """Compare two nested observations key by key. The path of an item is the case of its difference."""
    case = "/".join(str(p) for p in path)
    if isinstance(old, dict) and isinstance(new, dict):
        diffs = []
        for key in sorted(set(old) | set(new), key=str):
            if key not in new:
                diffs.append(make_diff(layer, case, "removed", str(key), canonical(old[key]), None))
            elif key not in old:
                diffs.append(make_diff(layer, case, "added", str(key), None, canonical(new[key])))
            else:
                diffs.extend(diff_tree(layer, old[key], new[key], path + (key,)))
        return diffs
    if isinstance(old, list) and isinstance(new, list):
        if not any(is_container(x) for x in old) and not any(is_container(x) for x in new):
            if old == new:
                return []
            first = next((i for i in range(min(len(old), len(new))) if old[i] != new[i]), min(len(old), len(new)))
            before = old[first] if first < len(old) else None
            after = new[first] if first < len(new) else None
            detail = "first difference at item %d: %s | %s; lengths %d and %d" % (first, canonical(before), canonical(after), len(old), len(new))
            return [make_diff(layer, case, "changed", list_summary(new), list_summary(old), list_summary(new), detail)]
        diffs = []
        for index in range(max(len(old), len(new))):
            if index >= len(new):
                diffs.append(make_diff(layer, case, "removed", str(index), canonical(old[index]), None))
            elif index >= len(old):
                diffs.append(make_diff(layer, case, "added", str(index), None, canonical(new[index])))
            else:
                diffs.extend(diff_tree(layer, old[index], new[index], path + (index,)))
        return diffs
    if old == new and type(old) is type(new):
        return []
    detail = text_difference(old, new) if isinstance(old, str) and isinstance(new, str) and max(len(old), len(new)) > LONG_TEXT else None
    return [make_diff(layer, case, "changed", canonical(new), canonical(old), canonical(new), detail)]


def is_error_observation(node):
    return isinstance(node, dict) and set(node) == {"error"} and isinstance(node["error"], str)


def oracle_failures(layer, old_tree, path=()):
    """The cases in which the OLD runtime (the oracle) produced no observation but an error. A tool that fails the same way on both
    runtimes compares equal, so a case that fails everywhere would be clean: every such case is a difference of its own, which only
    an allow-list entry can explain."""
    found = []
    if is_error_observation(old_tree):
        case = "/".join(str(p) for p in path)
        found.append(make_diff(layer, case, "changed", "old runtime failed: " + old_tree["error"], old_tree["error"], None,
                               "the old runtime gave no observation here, so nothing was compared"))
    elif isinstance(old_tree, dict):
        for key in sorted(old_tree, key=str):
            found.extend(oracle_failures(layer, old_tree[key], path + (key,)))
    elif isinstance(old_tree, list):
        for index, item in enumerate(old_tree):
            found.extend(oracle_failures(layer, item, path + (index,)))
    return found


def reverse_diff(diff):
    """The same difference seen from the other side (used by the property tests)."""
    flipped = {"added": "removed", "removed": "added", "changed": "changed"}[diff["change"]]
    result = dict(diff, change=flipped, old=diff["new"], new=diff["old"])
    if diff["change"] == "changed" and diff["layer"] != "lists":
        result["value"] = diff["old"]
    return result


# --------------------------------------------------------------------------------------------------------------------------------
# Parsers of ffmpeg's lists

_FILTER_LINE = re.compile(r"^ ([T.][S.][C.]?) +(\S+)\s+(\S+)\s")
_CODEC_LINE = re.compile(r"^ ([VAS][.F][.S][.X][.B][.D]) (\S+)\s")
_FORMAT_LINE = re.compile(r"^ ([D ])([E ])([d ]) +(\S+)")
_PIXFMT_LINE = re.compile(r"^([I.])([O.])([H.])([P.])([B.]) (\S+)\s+(\d+)\s+(\d+)\s+(\S*)")
_SAMPLEFMT_LINE = re.compile(r"^(\S+)\s+(\d+)\s*$")


def _after(lines, marker):
    """The lines after the first one that starts with marker (leading blanks do not count)."""
    for index, line in enumerate(lines):
        if line.strip().startswith(marker.strip()) and set(line.strip()) <= set("-"):
            return lines[index + 1:]
    return []


def parse_list(option, text):
    """The output of `ffmpeg -hide_banner -<option>` as {name: flags text}. An output that yields no name at all is an error."""
    lines = text.splitlines()
    names = {}
    if option == "filters":
        for line in _after(lines, " ------"):
            m = _FILTER_LINE.match(line)
            if m:
                names[m.group(2)] = m.group(1).ljust(3, ".") + " " + m.group(3)
    elif option in ("decoders", "encoders"):
        for line in _after(lines, " ------"):
            m = _CODEC_LINE.match(line)
            if m:
                names[m.group(2)] = m.group(1)
    elif option in ("demuxers", "muxers"):
        for line in _after(lines, " ---"):
            m = _FORMAT_LINE.match(line)
            if m:
                names[m.group(4)] = (m.group(1) + m.group(2) + m.group(3)).replace(" ", ".")
    elif option == "protocols":
        direction = None
        for line in lines:
            if line.strip() in ("Input:", "Output:"):
                direction = "in" if line.strip() == "Input:" else "out"
            elif direction and line.startswith("  ") and line.strip():
                name = line.strip()
                names[name] = ",".join(sorted(set(names[name].split(",") + [direction]))) if name in names else direction
    elif option in ("bsfs", "hwaccels"):
        for line in lines[1:]:
            if line.strip():
                names[line.strip()] = ""
    elif option == "pix_fmts":
        for line in _after(lines, "-----"):
            m = _PIXFMT_LINE.match(line)
            if m:
                names[m.group(6)] = "".join(m.group(i) for i in range(1, 6)) + " " + " ".join((m.group(7), m.group(8), m.group(9)))
    elif option == "layouts":
        section = None
        for line in lines:
            if line.startswith("Individual channels"):
                section = "channel"
            elif line.startswith("Standard channel layouts"):
                section = "layout"
            elif section and line.strip() and not line.startswith("NAME"):
                parts = line.split(None, 1)
                names["%s:%s" % (section, parts[0])] = parts[1].strip() if len(parts) > 1 else ""
    elif option == "sample_fmts":
        for line in lines[1:]:
            m = _SAMPLEFMT_LINE.match(line)
            if m:
                names[m.group(1)] = m.group(2)
    else:
        raise ValueError("unknown list: " + option)
    if not names:
        raise ValueError("the output of ffmpeg -%s lists no name; it was not understood" % option)
    return names


# --------------------------------------------------------------------------------------------------------------------------------
# Normalisation (the rules are written down in docs/BUILD.md; each keeps its function idempotent)


def normalise_text(text):
    """Line endings only: CRLF and lone CR become LF."""
    return text.replace("\r\n", "\n").replace("\r", "\n")


def normalise_paths(value, replacements):
    """Replace every occurrence of a path inside the strings of a nested observation. replacements is a list of (path, token); the
    longer path goes first, so a sample inside a folder is not half replaced. The tokens must not contain a path (idempotence)."""
    ordered = sorted(replacements, key=lambda r: -len(r[0]))
    if isinstance(value, str):
        for path, token in ordered:
            if path:
                value = value.replace(path, token)
        return value
    if isinstance(value, dict):
        return {normalise_paths(k, ordered): normalise_paths(v, ordered) for k, v in value.items()}
    if isinstance(value, list):
        return [normalise_paths(v, ordered) for v in value]
    return value


def normalise_probe(document, sample_path, sample_dir, token="<sample>", dir_token="<dir>"):
    """ffprobe's document with the path of the file taken out, and nothing else."""
    return normalise_paths(document, [(str(sample_path), token), (str(sample_dir), dir_token)])


def error_summary(stderr, replacements):
    """The last non-empty line of a tool's error output, paths taken out."""
    lines = [line.strip() for line in normalise_text(stderr).splitlines() if line.strip()]
    return normalise_paths(lines[-1] if lines else "no output", replacements)


def parse_framemd5(text):
    """The lines of `-f framemd5` as 'pts,duration,size,hash' (the stream index and the dts are not part of what a runtime decides)."""
    frames = []
    for line in normalise_text(text).splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        parts = [p.strip() for p in line.split(",")]
        if len(parts) != 6:
            raise ValueError("unexpected framemd5 line: " + line)
        frames.append(",".join((parts[2], parts[3], parts[4], parts[5])))
    return frames


_HEADING = re.compile(r"^\s*([A-Za-z][A-Za-z ]*):\s*$")
_VALUE = re.compile(r"^\s*([A-Za-z][A-Za-z ]*):\s*(\S.*?)\s*$")


def parse_ebur128_summary(stderr):
    """The block that the ebur128 filter prints at the end, as {'Integrated loudness/I': '-18.0 LUFS', ...}; None when there is none."""
    lines = normalise_text(stderr).splitlines()
    start = None
    for index, line in enumerate(lines):
        if "Summary:" in line:
            start = index + 1
    if start is None:
        return None
    result = {}
    heading = ""
    for line in lines[start:]:
        h = _HEADING.match(line)
        if h:
            heading = h.group(1).strip()
            continue
        v = _VALUE.match(line)
        if v:
            result["%s/%s" % (heading, v.group(1).strip())] = v.group(2)
    return result or None


def packet_rows(document):
    """[[pts, duration, size], ...] of ffprobe -show_packets -of json (values as text, as ffprobe prints them)."""
    rows = []
    for packet in document.get("packets", []):
        rows.append([str(packet.get("pts")), str(packet.get("duration")), str(packet.get("size"))])
    return rows


def parse_probe_lines(text):
    """The JSON lines the C probe prints: one object per line; text that is not JSON is an error. Returns the list of objects."""
    objects = []
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip():
            continue
        try:
            obj = json.loads(line)
        except ValueError as error:
            raise ValueError("probe output line %d is not JSON: %s" % (number, error))
        if not isinstance(obj, dict):
            raise ValueError("probe output line %d is not an object" % number)
        objects.append(obj)
    return objects


# ----------------------------------------------------------------------------------------------------------------------------
# Audio comparison at full precision


# format -> (ffmpeg encoder, array typecode, units of one full scale)
PCM_FORMATS = {"s32le": ("pcm_s32le", "i", 2.0 ** 31), "f32le": ("pcm_f32le", "f", 1.0)}


def source_codec(codec, profile=None):
    """The name the policy functions use for an audio stream: ffprobe's codec_name, except that a dts stream whose ffprobe profile is DTS-HD MA
    (core plus lossless extension) is 'dts_hd_ma', a lossless codec decoded to 32-bit integers and compared exactly."""
    if codec == "dts" and DTS_HD_MA_PROFILE in str(profile or ""):
        return "dts_hd_ma"
    return codec


def is_lossless(codec):
    """True for the lossless codecs and every integer PCM codec: their decode is integer and must agree bit for bit."""
    codec = str(codec or "")
    return codec in LOSSLESS_CODECS or (codec.startswith("pcm_") and not codec.startswith("pcm_f"))


def audio_format(codec):
    """The sample format an audio stream of this codec is compared in: 's32le' for a lossless source (a 24-bit sample is held
    exactly), 'f32le' for everything else (a float decoder, or a codec the table does not know)."""
    return "s32le" if is_lossless(codec) else "f32le"


def pcm_values(data, fmt):
    import array
    values = array.array(PCM_FORMATS[fmt][1])
    if values.itemsize != 4:
        raise ValueError("this platform has no 4-byte array type for %s" % fmt)
    values.frombytes(data)
    if sys.byteorder == "big":
        values.byteswap()
    return values


def compare_pcm(old, new, fmt, tolerate=True):
    """Compare two raw little-endian decodes in format fmt ('s32le' or 'f32le'). Equal bytes are 'equal'. Otherwise the sizes of the
    difference are measured in steps (STEP, one 16-bit step at full scale 1.0) and returned: {'verdict': 'equal' | 'tolerated' |
    'different', 'format', 'maxDelta' (largest absolute difference), 'meanDelta' (signed mean of new - old), 'rmsDelta', 'differing',
    'oldValues', 'newValues'} (the sizes are None when the values cannot be compared). Tolerated only when tolerate is true and
    the same number of values, maxDelta <= ROUNDING_STEPS, abs(meanDelta) <= ROUNDING_MEAN_LIMIT and rmsDelta <= ROUNDING_RMS_LIMIT.
    tolerate=False (a lossless codec, or a codec the table does not know): any difference is a difference."""
    result = {"verdict": "different", "format": fmt, "maxDelta": None, "meanDelta": None, "rmsDelta": None, "differing": None,
              "oldValues": len(old) // 4, "newValues": len(new) // 4}
    if len(old) % 4 or len(new) % 4 or len(old) != len(new):
        return result
    if old == new:
        return dict(result, verdict="equal", maxDelta=0.0, meanDelta=0.0, rmsDelta=0.0, differing=0)
    unit = STEP * PCM_FORMATS[fmt][2]
    a, b = pcm_values(old, fmt), pcm_values(new, fmt)
    if fmt == "s32le":
        deltas = [y - x for x, y in zip(a, b)]
    else:
        deltas = [(y - x) if x != y else 0.0 for x, y in zip(a, b)]
    if not all(math.isfinite(d) for d in deltas):
        return result
    differing = sum(1 for d in deltas if d)
    maxdelta = max(abs(d) for d in deltas) / unit
    mean = sum(deltas) / len(deltas) / unit
    rms = math.sqrt(sum(d * d for d in deltas) / len(deltas)) / unit
    ok = tolerate and maxdelta <= ROUNDING_STEPS and abs(mean) <= ROUNDING_MEAN_LIMIT and rms <= ROUNDING_RMS_LIMIT
    return dict(result, verdict="tolerated" if ok else "different", maxDelta=_sig(maxdelta), meanDelta=_sig(mean), rmsDelta=_sig(rms), differing=differing)


def _sig(value):
    """A measured size with six significant digits (the report is for people; the verdict was taken on the exact value)."""
    return float("%.6g" % value)


def may_round(codecs):
    """True when every audio codec of the stream(s) is a lossy float decoder (see ROUNDING_CODECS); an unknown codec is not tolerated."""
    return bool(codecs) and all(c in ROUNDING_CODECS for c in codecs)


def tolerated_entry(layer, case, result, codec, old=None, new=None):
    """One tolerated case of the report. old and new are the two observations that were compared (the hash and size of each decode, or
    the frame list of each run); both stay in report.json, so that a tolerated difference can be looked at again."""
    return {"layer": layer, "case": case, "codec": codec, "maxDelta": result["maxDelta"], "differing": result["differing"], "meanDelta": result["meanDelta"],
            "rmsDelta": result.get("rmsDelta"), "values": result["oldValues"], "old": old, "new": new}


def size_text(result):
    """The sizes of a measured difference as the report prints them (steps of a 16-bit sample at full scale)."""
    if result["maxDelta"] is None:
        return "not comparable (values old %s, new %s)" % (result["oldValues"], result["newValues"])
    return "largest difference %g steps, %d of %d values differ, mean difference %g steps, RMS %g steps" % (
        result["maxDelta"], result["differing"], result["oldValues"], result["meanDelta"], result["rmsDelta"])


# --------------------------------------------------------------------------------------------------------------------------------
# libmpv layer: sizing a difference of audio frame hashes


def _split_hash_column(column):
    """('md5', 'side data') of a framemd5 hash column: the md5 comes first, then ', S=<n>, <size>, <md5>' per side data entry."""
    head, _, rest = str(column).partition(",")
    return head.strip(), rest.strip()


_MEDIA_TYPE_LINE = re.compile(r"^#media_type (\d+): (\w+)\s*$")


def audio_streams(headers):
    """The stream numbers that the header lines of a framemd5 run declare as audio ('#media_type 1: audio')."""
    found = set()
    for line in headers or []:
        match = _MEDIA_TYPE_LINE.match(str(line))
        if match and match.group(2) == "audio":
            found.add(int(match.group(1)))
    return found


def frame_hash_only_differs(old_run, new_run, audio):
    """True when two frame runs of the libmpv layer differ only in the md5 of audio frames: same number of frames, same stream,
    time stamps, duration, size and side data everywhere, and at least one audio md5 that is not the same. `audio` is the set of
    stream numbers that are audio. A different video frame, a different frame count, a different time stamp or different side data
    is not a rounding question and gives False."""
    if not isinstance(old_run, list) or not isinstance(new_run, list) or len(old_run) != len(new_run):
        return False
    differing = False
    for old, new in zip(old_run, new_run):
        if not (isinstance(old, list) and isinstance(new, list) and len(old) == len(new) == 6):
            return False
        if old[:5] != new[:5]:
            return False
        old_md5, old_side = _split_hash_column(old[5])
        new_md5, new_side = _split_hash_column(new[5])
        if old_side != new_side:
            return False
        if old_md5 != new_md5:
            if old[0] not in audio:
                return False
            differing = True
    return differing


def rounding_candidates(old_sample, new_sample):
    """The runs (('plain',), ('seek',), ('filters', NAME)) of one sample whose audio frames differ only in their md5 (see
    frame_hash_only_differs) and whose framemd5 header lines are equal on both sides: the runs that a raw sample comparison can
    still explain. old_sample and new_sample are the observations of the libmpv layer for that sample (keys frames and
    framemd5Headers). A run that is missing on one side is not a candidate."""
    found = []
    if not isinstance(old_sample, dict) or not isinstance(new_sample, dict):
        return found
    old_frames, new_frames = old_sample.get("frames"), new_sample.get("frames")
    old_headers, new_headers = old_sample.get("framemd5Headers") or {}, new_sample.get("framemd5Headers") or {}
    if not isinstance(old_frames, dict) or not isinstance(new_frames, dict):
        return found

    def check(old_run, new_run, old_head, new_head, path):
        if old_head == new_head and frame_hash_only_differs(old_run, new_run, audio_streams(old_head)):
            found.append(path)

    for kind in ("plain", "seek"):
        check(old_frames.get(kind), new_frames.get(kind), old_headers.get(kind), new_headers.get(kind), (kind,))
    old_filters, new_filters = old_frames.get("filters") or {}, new_frames.get("filters") or {}
    old_fh, new_fh = old_headers.get("filters") or {}, new_headers.get("filters") or {}
    for name in sorted(set(old_filters) & set(new_filters)):
        check(old_filters[name], new_filters[name], old_fh.get(name), new_fh.get(name), ("filters", name))
    return found


# --------------------------------------------------------------------------------------------------------------------------------
# Allow-list

ALLOW_KEYS = ("layer", "case", "change", "value", "reason", "decided")


def allow_problems(document):
    """Problems of an allow-list document's shape; an empty list means it can be used."""
    problems = []
    if not isinstance(document, dict):
        return ["the allow-list is not a JSON object"]
    for key in ("description", "from", "to"):
        if not isinstance(document.get(key), str) or not document.get(key):
            problems.append("allow-list: %r is missing or not text" % key)
    allowed = document.get("allowed")
    if not isinstance(allowed, list):
        return problems + ["allow-list: 'allowed' is not a list"]
    seen = set()
    for index, entry in enumerate(allowed):
        if not isinstance(entry, dict):
            problems.append("allowed[%d] is not an object" % index)
            continue
        for key in ALLOW_KEYS:
            if not isinstance(entry.get(key), str) or (key != "value" and not entry[key]):
                problems.append("allowed[%d]: %r is missing or not text" % (index, key))
        if entry.get("layer") not in LAYERS + ("suite",):
            problems.append("allowed[%d]: unknown layer %r" % (index, entry.get("layer")))
        if entry.get("change") not in CHANGES:
            problems.append("allowed[%d]: unknown change %r" % (index, entry.get("change")))
        key = tuple(entry.get(k) for k in ("layer", "case", "change", "value"))
        if key in seen:
            problems.append("allowed[%d]: duplicate entry %r" % (index, key))
        seen.add(key)
    artefacts = document.get("suiteArtefacts", [])
    if not isinstance(artefacts, list) or not all(isinstance(x, str) for x in artefacts):
        problems.append("allow-list: 'suiteArtefacts' is not a list of test names")
    return problems


def pair_problem(document, old_id, new_id, allow_any=False):
    """None when the allow-list was written for this pair of runtimes (or --allow-any-pair is given)."""
    if allow_any:
        return None
    if document.get("from") != old_id or document.get("to") != new_id:
        return ("the allow-list was written for another pair of runtimes (from %r to %r); this run compares %r with %r. "
                "Use a list for this pair, or --allow-any-pair" % (document.get("from"), document.get("to"), old_id, new_id))
    return None


def apply_allow(diffs, allowed, layers_run):
    """Split the differences. Returns (unexplained, explained, stale, unevaluated): explained is [(difference, entry)]; stale are the
    entries of a layer that ran and matched nothing; unevaluated are the entries of layers that did not run (not a failure)."""
    index = {}
    for entry in allowed:
        index[(entry["layer"], entry["case"], entry["change"], entry["value"])] = entry
    matched = set()
    unexplained, explained = [], []
    for diff in diffs:
        key = diff_key(diff)
        if key in index:
            explained.append((diff, index[key]))
            matched.add(key)
        else:
            unexplained.append(diff)
    stale, unevaluated = [], []
    for key, entry in index.items():
        if key in matched:
            continue
        (stale if entry["layer"] in layers_run else unevaluated).append(entry)
    return unexplained, explained, stale, unevaluated


def allow_list_for(diffs, old_id, new_id, reason="test", decided="test"):
    """An allow-list that explains exactly these differences (used by the property tests)."""
    seen, entries = set(), []
    for diff in diffs:
        key = diff_key(diff)
        if key not in seen:
            seen.add(key)
            entries.append({"layer": diff["layer"], "case": diff["case"], "change": diff["change"], "value": diff["value"], "reason": reason, "decided": decided})
    return {"description": "generated", "from": old_id, "to": new_id, "allowed": entries, "suiteArtefacts": []}


def runtime_id(version_line, libmpv_sha256, files_sha256):
    """The id of a runtime: the first line of `ffmpeg -version`, the digest of its libmpv and one digest over every Mach-O file that
    ffmpeg, ffprobe and libmpv load from the runtime (see files_digest): a runtime that differs in any of them has another id."""
    return "%s | libmpv sha256:%s | files sha256:%s" % (version_line.strip(), libmpv_sha256, files_sha256)


def files_digest(named_digests):
    """One SHA-256 over [(name, sha256 of the file)] in the order given by name. The name is the file's path relative to the runtime
    folder (never an absolute path), so the same runtime copied to another place has the same digest."""
    text = "".join("%s %s\n" % (name, digest) for name, digest in sorted(named_digests))
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def missing_required_tags(rows, texts):
    """The tags of REQUIRED_TAGS (section 2 of the specification) that the generated rows and text files do not cover."""
    return sorted(set(REQUIRED_TAGS) - table_tags(rows, texts))


# --------------------------------------------------------------------------------------------------------------------------------
# Suite layer (the Swift test bundle)

_SWIFT_TESTING_FAILURE = re.compile(r'(?:✘|✖|×|✗)\s+Test\s+(?:"(?P<quoted>.+?)"|(?P<function>[^\s"]+\([^)]*\)))\s+(?:failed|recorded)')
_XCTEST_FAILURE = re.compile(r"Test Case '(?P<case>[^']+)' failed")


def parse_failed_tests(output):
    """The set of names of failed tests in the output of the test helper (swift-testing lines and XCTest lines)."""
    names = set()
    for line in normalise_text(output).splitlines():
        m = _SWIFT_TESTING_FAILURE.search(line)
        if m:
            names.add(m.group("quoted") or m.group("function"))
            continue
        m = _XCTEST_FAILURE.search(line)
        if m:
            names.add(m.group("case"))
    return names


_SUITE_SUMMARIES = (re.compile(r"Test run with \d+ tests?\b.*\b(?:passed|failed)\b"), re.compile(r"Executed \d+ tests?, with \d+ failures?"))


def suite_problem(exit_status, output, failed):
    """Why the output of one test run cannot be trusted (None when it can): a run without any summary line, or a non-zero exit status
    with no failing test recognised, is a crashed or unrecognised run, not a clean one. The format was written from the two known
    summary lines (swift-testing and XCTest) and has not been compared with a real run of the helper."""
    text = normalise_text(output)
    if not any(pattern.search(text) for pattern in _SUITE_SUMMARIES):
        return "the test helper printed no test summary line (exit status %d)" % exit_status
    if exit_status != 0 and not failed:
        return "the test helper exited with status %d but no failing test was recognised in its output" % exit_status
    return None


def suite_differences(old_failed, new_failed, artefacts):
    """Failed names of the two runs, with the known artefacts of this way of starting removed from both sets."""
    old = set(old_failed) - set(artefacts)
    new = set(new_failed) - set(artefacts)
    return [make_diff("suite", "failedTests", "added", name, None, "fails") for name in sorted(new - old)] + \
           [make_diff("suite", "failedTests", "removed", name, "fails", None) for name in sorted(old - new)]


# --------------------------------------------------------------------------------------------------------------------------------
# Sample table
#
# One row = one file (or, for HLS, one playlist with its segments). Every row is generated once, with the old runtime's ffmpeg, from
# lavfi sources: nothing here comes from outside the repository.

CONTAINERS = {
    "mkv": ("mkv", "matroska", "mkv"), "mka": ("mka", "matroska", "mkv"), "mp4": ("mp4", "mp4", "mp4"), "m4a": ("m4a", "mp4", "mp4"),
    "mov": ("mov", "mov", "mov"), "ts": ("ts", "mpegts", "mpegts"), "webm": ("webm", "webm", "webm"), "avi": ("avi", "avi", "avi"),
    "flv": ("flv", "flv", "flv"), "hls": ("m3u8", "hls", "hls"), "ac3": ("ac3", "ac3", "ac3"), "eac3": ("eac3", "eac3", "eac3"),
    "dts": ("dts", "dts", "dts"), "thd": ("thd", "truehd", "truehd"), "flac": ("flac", "flac", "flac"), "opus": ("opus", "opus", "opus"),
    "ogg": ("ogg", "ogg", "ogg"), "wav": ("wav", "wav", "wav"), "mp3": ("mp3", "mp3", "mp3"),
}
CHANNELS = {"mono": 1, "stereo": 2, "3.0": 3, "4.0": 4, "quad": 4, "5.0": 5, "5.1": 6, "6.1": 7, "7.1": 8}
VIDEO_TAGS = {("libx264", "yuv420p"): "h264-8bit", ("libx264", "yuv420p10le"): "h264-10bit", ("libx265", "yuv420p"): "hevc-main",
              ("libx265", "yuv420p10le"): "hevc-main10", ("libvpx-vp9", None): "vp9", ("libsvtav1", None): "av1", ("libvpx", None): "vp8",
              ("mpeg2video", None): "mpeg2", ("mpeg4", None): "mpeg4-part2", ("prores_ks", None): "prores", ("mjpeg", None): "mjpeg"}
AUDIO_TAGS = {"aac": "aac", "ac3": "ac3", "eac3": "eac3", "dca": "dts", "truehd": "truehd", "flac": "flac", "libopus": "opus",
              "pcm_s24le": "pcm24", "libmp3lame": "mp3", "vorbis": "vorbis", "alac": "alac", "mp2": "mp2", "pcm_s16le": "pcm16"}

# The cues of the text subtitle files. The order is the file order: the third cue starts before the second one ends and before it
# starts (out of order), the fourth has zero length, and the text is not only ASCII.
CUES = (
    (0, 1200, "First line"),
    (2000, 3000, "Привет, мир — проверка субтитров"),
    (1000, 2500, "Overlaps the lines around it\nand has a second line"),
    (2600, 2600, "A cue of zero length"),
    (3200, 3900, "你好，世界。字幕测试。"),
)


def timestamp(milliseconds, comma=True):
    seconds, ms = divmod(int(milliseconds), 1000)
    minutes, seconds = divmod(seconds, 60)
    hours, minutes = divmod(minutes, 60)
    return "%02d:%02d:%02d%s%03d" % (hours, minutes, seconds, "," if comma else ".", ms)


def srt_text(cues=CUES):
    blocks = ["%d\n%s --> %s\n%s\n" % (i, timestamp(a), timestamp(b), text) for i, (a, b, text) in enumerate(cues, 1)]
    return "\n".join(blocks)


def vtt_text(cues=CUES):
    blocks = ["%s --> %s\n%s\n" % (timestamp(a, False), timestamp(b, False), text) for a, b, text in cues]
    return "WEBVTT\n\n" + "\n".join(blocks)


ASS_HEADER = """[Script Info]
ScriptType: v4.00+
PlayResX: 320
PlayResY: 180

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Arial,16,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,2,1,2,10,10,12,1
Style: Accent,Arial,18,&H000000FF,&H0000FFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,8,10,10,10,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
"""


def ass_dialogues():
    """(layer, start ms, end ms, style, text) rows: overlapping lines, two styles, and lines with override tags."""
    return (
        (0, 0, 3000, "Default", "Plain {\\b1}bold{\\b0} text, with a comma"),
        (1, 500, 2000, "Accent", "{\\pos(160,40)\\t(0,1000,\\fscx120)}Override tags and a transform"),
        (1, 1500, 3500, "Accent", "{\\move(20,60,300,60)}A line that moves"),
        (0, 2000, 3900, "Default", "Привет, 你好"),
    )


def ass_text():
    rows = ["Dialogue: %d,%s,%s,%s,,0,0,0,,%s" % (layer, timestamp(a, False)[1:-1], timestamp(b, False)[1:-1], style, text)
            for layer, a, b, style, text in ass_dialogues()]
    return ASS_HEADER + "\n".join(rows) + "\n"


def text_files(cues=CUES):
    """The standalone subtitle files of the table: name -> content."""
    return {"ext-srt.srt": srt_text(cues), "ext-ass.ass": ass_text(), "ext-vtt.vtt": vtt_text(cues)}


def cue_tags(cues):
    tags = set()
    if any(any(ord(ch) > 127 for ch in text) for _, _, text in cues):
        tags.add("non-ascii")
    if any(a == b for a, b, _ in cues):
        tags.add("zero-length-cue")
    if any(cues[i][0] > cues[i + 1][0] for i in range(len(cues) - 1)):
        tags.add("cues-out-of-order")
    return tags


def ass_tags(dialogues):
    tags = set()
    if len({d[3] for d in dialogues}) >= 2:
        tags.add("ass-styles")
    if any(a1 < b2 and a2 < b1 for i, (_, a1, b1, _, _) in enumerate(dialogues) for (_, a2, b2, _, _) in dialogues[i + 1:]):
        tags.add("ass-overlap")
    if any("{\\" in d[4] for d in dialogues):
        tags.add("ass-override-tags")
    return tags


def V(codec, pix_fmt="yuv420p", opts=(), size="320x180", rate=25, source="testsrc2", interlaced=False, expect=None, tag=None):
    """One video stream of a row. expect (optional) says what the generated stream must really be; the script checks it against ffprobe
    and the stream's own headers (see expectation_problems), so that a row named after a profile or a tool cannot silently be another. tag
    names what the row covers when it must not stand in for the plain row of its codec (the rows of a normal preset do not)."""
    return {"codec": codec, "pix_fmt": pix_fmt, "opts": list(opts), "size": size, "rate": rate, "source": source, "interlaced": interlaced, "expect": dict(expect or {}), "tag": tag}


def A(codec, layout="stereo", rate=48000, opts=(), seed=1):
    return {"codec": codec, "layout": layout, "rate": rate, "opts": list(opts), "seed": seed}


def S(codec, file, language, title=None):
    return {"codec": codec, "file": file, "language": language, "title": title or language}


def row(name, container, video=None, audio=(), subtitles=(), duration=3, carrier=False):
    return {"name": name, "container": container, "video": video, "audio": list(audio), "subtitles": list(subtitles), "duration": duration, "carrier": carrier}


FAST = ["-preset", "ultrafast"]
SAMPLE_TABLE = (
    # Video. The first row carries the external subtitle files in the libmpv layer.
    row("h264-8bit-aac", "mp4", V("libx264", opts=FAST), [A("aac", opts=["-b:a", "96k"])], duration=4, carrier=True),
    row("h264-10bit", "mkv", V("libx264", "yuv420p10le", FAST + ["-profile:v", "high10"])),
    row("h264-interlaced", "mkv", V("libx264", opts=FAST + ["-flags", "+ilme+ildct", "-x264-params", "tff=1"], size="320x240", rate=50, interlaced=True)),
    row("hevc-main", "mkv", V("libx265", opts=FAST + ["-x265-params", "log-level=error:frame-threads=1:pools=1"])),
    row("hevc-main10", "mp4", V("libx265", "yuv420p10le", FAST + ["-tag:v", "hvc1", "-x265-params", "log-level=error:frame-threads=1:pools=1"], source="mandelbrot")),
    row("vp9-opus", "webm", V("libvpx-vp9", None, ["-deadline", "good", "-cpu-used", "8", "-b:v", "0", "-crf", "40"]), [A("libopus", opts=["-b:a", "64k"])]),
    row("av1", "mkv", V("libsvtav1", None, ["-preset", "12", "-crf", "40"])),
    row("vp8-vorbis", "webm", V("libvpx", None, ["-deadline", "good", "-cpu-used", "5", "-b:v", "400k"]), [A("vorbis", opts=["-strict", "-2"])]),
    row("mpeg2-mp2", "ts", V("mpeg2video", None, ["-b:v", "1M"], source="smptebars"), [A("mp2", opts=["-b:a", "128k"])]),
    row("mpeg4-mp3", "avi", V("mpeg4", None, ["-qscale:v", "5"], source="mandelbrot"), [A("libmp3lame", rate=44100, opts=["-b:a", "128k"])]),
    row("prores-pcm", "mov", V("prores_ks", "yuv422p10le", ["-profile:v", "2"]), [A("pcm_s16le")]),
    row("mjpeg", "mkv", V("mjpeg", "yuvj420p", ["-q:v", "5"], source="smptebars")),
    row("flv-h264-mp3", "flv", V("libx264", opts=FAST), [A("libmp3lame", rate=44100, opts=["-b:a", "96k"])]),
    row("hls-h264-aac", "hls", V("libx264", opts=FAST + ["-g", "25"]), [A("aac", opts=["-b:a", "96k"])], duration=4),
    # The decoder paths of typical real files. The ultrafast rows above are Constrained Baseline (no CABAC, no B-frames, no 8x8 transform, no
    # weighted prediction), x265 ultrafast leaves SAO off, SVT-AV1 preset 12 and VP9 cpu-used 8 switch most coding tools off. These rows use
    # the tools that an encoder with a normal preset writes. Every encoder is single threaded so that two generations give the same bytes.
    # Each row's expect is checked against ffprobe and the stream's own headers when the samples are made (expectation_problems).
    row("h264-high", "mp4", V("libx264", opts=["-preset", "medium", "-profile:v", "high", "-bf", "3", "-weightp", "smart", "-8x8dct", "1", "-coder", "ac", "-g", "25", "-threads", "1"],
                              tag="h264-high", expect={"probe": {"codec_name": "h264", "profile": "High", "pix_fmt": "yuv420p"}, "minBFrames": 1,
                                      "all": {"entropy_coding_mode_flag": [1], "transform_8x8_mode_flag": [1], "weighted_pred_flag": [1], "disable_deblocking_filter_idc": [0]},
                                      "some": {"slice_type": [1, 6], "luma_weight_l0_flag": [1]}})),
    row("h264-high10-bframes", "mkv", V("libx264", "yuv420p10le", ["-preset", "veryfast", "-profile:v", "high10", "-bf", "3", "-g", "25", "-threads", "1"], source="mandelbrot",
                                        tag="h264-high10-bframes", expect={"probe": {"codec_name": "h264", "profile": "High 10", "pix_fmt": "yuv420p10le"}, "minBFrames": 1,
                                                "all": {"entropy_coding_mode_flag": [1], "transform_8x8_mode_flag": [1], "disable_deblocking_filter_idc": [0], "bit_depth_luma_minus8": [2]},
                                                "some": {"slice_type": [1, 6]}})),
    row("hevc-main-full", "mkv", V("libx265", opts=["-preset", "medium", "-x265-params", "log-level=error:frame-threads=1:pools=1:bframes=4:sao=1:deblock=1:weightp=1:keyint=30"],
                                   tag="hevc-main-full", expect={"probe": {"codec_name": "hevc", "profile": "Main", "pix_fmt": "yuv420p"}, "minBFrames": 1,
                                           "all": {"sample_adaptive_offset_enabled_flag": [1], "weighted_pred_flag": [1]},
                                           "some": {"slice_type": [0], "slice_sao_luma_flag": [1]}, "never": {"pps_deblocking_filter_disabled_flag": [1], "slice_deblocking_filter_disabled_flag": [1]}})),
    row("hevc-main10-full", "mp4", V("libx265", "yuv420p10le", ["-preset", "medium", "-tag:v", "hvc1", "-x265-params", "log-level=error:frame-threads=1:pools=1:bframes=4:sao=1:deblock=1:weightp=1:keyint=30"], source="mandelbrot",
                                     tag="hevc-main10-full", expect={"probe": {"codec_name": "hevc", "profile": "Main 10", "pix_fmt": "yuv420p10le"}, "minBFrames": 1,
                                             "all": {"sample_adaptive_offset_enabled_flag": [1], "weighted_pred_flag": [1], "bit_depth_luma_minus8": [2]},
                                             "some": {"slice_type": [0], "slice_sao_luma_flag": [1]}, "never": {"pps_deblocking_filter_disabled_flag": [1], "slice_deblocking_filter_disabled_flag": [1]}})),
    row("av1-preset4", "mkv", V("libsvtav1", None, ["-preset", "4", "-crf", "35", "-g", "25"],
                                tag="av1-preset4", expect={"probe": {"codec_name": "av1", "profile": "Main", "pix_fmt": "yuv420p"},
                                        "some": {"enable_cdef": [1], "enable_filter_intra": [1], "enable_warped_motion": [1], "reference_select": [1], "skip_mode_present": [1]}})),
    row("vp9-cpu1", "webm", V("libvpx-vp9", None, ["-deadline", "good", "-cpu-used", "1", "-b:v", "0", "-crf", "35", "-g", "25", "-threads", "1"],
                              tag="vp9-cpu1", expect={"probe": {"codec_name": "vp9", "profile": "Profile 0", "pix_fmt": "yuv420p"}, "some": {"loop_filter_level": list(range(1, 64))}})),
    # Audio.
    row("aac-stereo", "m4a", audio=[A("aac", opts=["-b:a", "128k"], seed=11)]),
    row("aac-mono", "m4a", audio=[A("aac", "mono", opts=["-b:a", "64k"], seed=12)]),
    row("aac-5.1", "m4a", audio=[A("aac", "5.1", opts=["-b:a", "384k"], seed=13)]),
    row("ac3-5.1", "ac3", audio=[A("ac3", "5.1", opts=["-b:a", "448k"], seed=14)]),
    row("eac3-5.1", "eac3", audio=[A("eac3", "5.1", opts=["-b:a", "448k"], seed=15)]),
    row("dts-5.1", "dts", audio=[A("dca", "5.1", opts=["-strict", "-2", "-b:a", "1411k"], seed=16)]),
    row("truehd-7.1", "thd", audio=[A("truehd", "7.1", opts=["-strict", "-2"], seed=17)]),
    row("flac-7.1", "flac", audio=[A("flac", "7.1", seed=18)]),
    row("opus-5.1", "opus", audio=[A("libopus", "5.1", opts=["-b:a", "256k"], seed=19)]),
    row("opus-7.1", "mka", audio=[A("libopus", "7.1", opts=["-b:a", "384k"], seed=20)]),
    row("pcm24-7.1", "wav", audio=[A("pcm_s24le", "7.1", seed=21)]),
    row("mp3-stereo-44k", "mp3", audio=[A("libmp3lame", rate=44100, opts=["-b:a", "128k"], seed=22)]),
    row("vorbis-stereo", "ogg", audio=[A("vorbis", opts=["-strict", "-2"], seed=23)]),
    row("alac-stereo", "m4a", audio=[A("alac", seed=24)]),
    row("flac-stereo-96k", "flac", audio=[A("flac", rate=96000, opts=["-sample_fmt", "s32", "-bits_per_raw_sample", "24"], seed=25)]),
    # Subtitles: embedded in a container (the standalone files come from text_files()).
    row("mkv-two-text-subs", "mkv", V("libx264", opts=FAST, size="320x180"), [A("aac", "mono", opts=["-b:a", "48k"], seed=31)],
        [S("srt", "ext-srt.srt", "eng", "English SRT"), S("ass", "ext-ass.ass", "zho", "Chinese ASS")], duration=4),
    row("mp4-movtext", "mp4", V("libx264", opts=FAST), subtitles=[S("mov_text", "ext-srt.srt", "eng", "English")], duration=4),
)
TEXT_SAMPLE_NAMES = tuple(text_files())


def row_file(row_):
    """The path of the row's output below the media folder."""
    extension = CONTAINERS[row_["container"]][0]
    if row_["container"] == "hls":
        return "%s/index.%s" % (row_["name"], extension)
    return "%s.%s" % (row_["name"], extension)


def row_requirements(row_):
    """The encoders and the muxer a row needs from the old runtime's ffmpeg."""
    encoders = []
    if row_.get("video"):
        encoders.append(row_["video"]["codec"])
    encoders += [a["codec"] for a in row_.get("audio", [])] + [s["codec"] for s in row_.get("subtitles", [])]
    return {"encoders": encoders, "muxer": CONTAINERS[row_["container"]][1]}


def row_tags(row_, texts=None):
    """What the row covers, derived from its definition: the test of the table names the tags that section 2 of the specification requires."""
    texts = text_files() if texts is None else texts
    tags = {CONTAINERS[row_["container"]][2]}
    video = row_.get("video")
    if video:
        pix = video["pix_fmt"] if (video["codec"], video["pix_fmt"]) in VIDEO_TAGS else None
        tag = video.get("tag") or VIDEO_TAGS.get((video["codec"], pix))
        if tag:
            tags.add(tag)
        if video["interlaced"]:
            tags.add("h264-interlaced" if video["codec"] == "libx264" else "interlaced")
            tags.discard("h264-8bit")
    for audio in row_.get("audio", []):
        tags.add("%s-%s" % (AUDIO_TAGS[audio["codec"]], audio["layout"]))
        tags.add("rate-%d" % audio["rate"])
        if audio["layout"] == "mono":
            tags.add("mono")
    subs = row_.get("subtitles", [])
    if row_["container"] == "mkv" and {"srt", "ass"} <= {s["codec"] for s in subs} and len(subs) == 2:
        tags.add("mkv-two-text-tracks")
    if row_["container"] == "mp4" and any(s["codec"] == "mov_text" for s in subs):
        tags.add("mp4-mov_text")
    for s in subs:
        tags |= text_tags(s["file"], texts)
    return tags


_TRACE_ELEMENT = re.compile(r"\] +\d+ +([A-Za-z_][A-Za-z0-9_]*)(?:\[\d+\])* +[01]* *= *(-?\d+)\s*$")


def parse_trace_headers(text):
    """The syntax elements that ffmpeg's trace_headers bitstream filter prints (loglevel trace): {name: [values in stream order]}. An array
    index is dropped (luma_weight_l0_flag[3] counts as luma_weight_l0_flag). Lines that are not an element with a value are ignored."""
    found = {}
    for line in text.splitlines():
        match = _TRACE_ELEMENT.search(line)
        if match:
            found.setdefault(match.group(1), []).append(int(match.group(2)))
    return found


def needs_trace(expect):
    return bool(expect and any(expect.get(key) for key in ("all", "some", "never")))


def expectation_problems(name, expect, stream, elements):
    """What a row's declared properties (V(expect=...)) get wrong, as sentences; empty when the generated stream is what the row says.
    stream is the ffprobe description of the first video stream, elements the parsed trace of its headers. Keys of expect: probe (ffprobe
    stream fields that must be equal), minBFrames (ffprobe has_b_frames at least), all (every occurrence of the element has one of the
    values, and there is at least one), some (at least one occurrence has one of the values), never (no occurrence has one of the values)."""
    problems = []
    if not expect:
        return problems
    for key, wanted in sorted(expect.get("probe", {}).items()):
        if stream.get(key) != wanted:
            problems.append("%s: ffprobe says %s=%r, the row declares %r" % (name, key, stream.get(key), wanted))
    if "minBFrames" in expect and (stream.get("has_b_frames") or 0) < expect["minBFrames"]:
        problems.append("%s: ffprobe says has_b_frames=%r, the row declares at least %d" % (name, stream.get("has_b_frames"), expect["minBFrames"]))
    for element, values in sorted(expect.get("all", {}).items()):
        seen = elements.get(element, [])
        if not seen:
            problems.append("%s: the stream headers have no %s, the row declares it as %s" % (name, element, values))
        elif any(v not in values for v in seen):
            problems.append("%s: %s takes the values %s in the stream, the row declares only %s" % (name, element, sorted(set(seen)), values))
    for element, values in sorted(expect.get("some", {}).items()):
        if not any(v in values for v in elements.get(element, [])):
            problems.append("%s: no %s of %s occurs in the stream (values seen: %s)" % (name, element, values if len(values) < 8 else "a value in the declared range", sorted(set(elements.get(element, []))) or "none"))
    for element, values in sorted(expect.get("never", {}).items()):
        if any(v in values for v in elements.get(element, [])):
            problems.append("%s: %s takes a value of %s in the stream, the row declares that it never does" % (name, element, values))
    return problems


def text_tags(name, texts):
    """Tags of a standalone subtitle file, found in its content."""
    content = texts[name]
    tags = {"ext-" + name.rsplit(".", 1)[1]}
    if name.endswith(".ass"):
        tags |= ass_tags(ass_dialogues())
        tags |= {"non-ascii"} if any(ord(ch) > 127 for ch in content) else set()
    else:
        tags |= cue_tags(CUES)
    return tags


def table_tags(rows=SAMPLE_TABLE, texts=None):
    texts = text_files() if texts is None else texts
    tags = set()
    for row_ in rows:
        tags |= row_tags(row_, texts)
    for name in texts:
        tags |= text_tags(name, texts)
    return tags


REQUIRED_TAGS = (
    # video
    "h264-8bit", "h264-10bit", "h264-interlaced", "hevc-main", "hevc-main10", "vp9", "av1", "vp8", "mpeg2", "mpeg4-part2", "prores", "mjpeg",
    # the rows of a normal encoder preset (B-frames, weighted prediction in h264-high, SAO, slower tools): the fast-preset rows above do not stand in for them
    "h264-high", "h264-high10-bframes", "hevc-main-full", "hevc-main10-full", "av1-preset4", "vp9-cpu1",
    # audio
    "aac-stereo", "aac-5.1", "ac3-5.1", "eac3-5.1", "dts-5.1", "truehd-7.1", "flac-7.1", "opus-5.1", "opus-7.1", "pcm24-7.1", "mp3-stereo",
    "vorbis-stereo", "alac-stereo", "rate-44100", "rate-96000", "mono",
    # subtitles
    "ext-srt", "ext-ass", "ext-vtt", "mkv-two-text-tracks", "mp4-mov_text", "non-ascii", "zero-length-cue", "cues-out-of-order",
    "ass-styles", "ass-overlap", "ass-override-tags",
    # containers
    "mkv", "mp4", "mov", "mpegts", "webm", "avi", "flv", "hls",
)


def audio_source_graph(audio, duration, label="a0"):
    """The filter graph that makes the row's audio from sines and seeded pink noise, one source per channel; its output is [label]."""
    channels = CHANNELS[audio["layout"]]
    rate = audio["rate"]
    parts = []
    for channel in range(channels):
        if channel % 2 == 0:
            parts.append("sine=frequency=%d:sample_rate=%d:duration=%s[%ss%d]" % (220 + 110 * channel, rate, duration, label, channel))
        else:
            parts.append("anoisesrc=sample_rate=%d:duration=%s:color=pink:amplitude=0.25:seed=%d[%ss%d]" % (rate, duration, audio["seed"] * 10 + channel, label, channel))
    if channels == 1:
        parts.append("[%ss0]anull[%s]" % (label, label))
    else:
        inputs = "".join("[%ss%d]" % (label, c) for c in range(channels))
        parts.append("%samerge=inputs=%d,channelmap=channel_layout=%s[%s]" % (inputs, channels, audio["layout"], label))
    return ";".join(parts)


def generation_args(row_, media_dir):
    """The ffmpeg arguments (without the program) that make one row. media_dir is a pathlib.Path; text files must be in it already."""
    media_dir = pathlib.Path(media_dir)
    duration = row_["duration"]
    args = ["-hide_banner", "-loglevel", "error", "-nostdin", "-y"]
    maps, index = [], 0
    video = row_.get("video")
    if video:
        args += ["-f", "lavfi", "-i", "%s=size=%s:rate=%s" % (video["source"], video["size"], video["rate"])]
        maps += ["-map", "%d:v" % index]
        index += 1
    subtitles = row_.get("subtitles", [])
    for sub in subtitles:
        args += ["-i", str(media_dir / sub["file"])]
        maps += ["-map", "%d:s" % index]
        index += 1
    audio_graphs = []
    for number, audio in enumerate(row_.get("audio", [])):
        audio_graphs.append(audio_source_graph(audio, duration, "a%d" % number))
        maps += ["-map", "[a%d]" % number]
    if audio_graphs:
        args += ["-filter_complex", ";".join(audio_graphs)]
    args += maps
    if video:
        args += ["-c:v", video["codec"]]
        if video["pix_fmt"]:
            args += ["-pix_fmt", video["pix_fmt"]]
        if video["interlaced"]:
            args += ["-vf", "interlace=scan=tff"]
        args += video["opts"]
    for number, audio in enumerate(row_.get("audio", [])):
        args += ["-c:a:%d" % number, audio["codec"], "-ar:a:%d" % number, str(audio["rate"])] + audio["opts"]
    for number, sub in enumerate(subtitles):
        args += ["-c:s:%d" % number, sub["codec"], "-metadata:s:s:%d" % number, "language=" + sub["language"], "-metadata:s:s:%d" % number, "title=" + sub["title"]]
    args += ["-t", str(duration), "-fflags", "+bitexact", "-flags", "+bitexact", "-metadata", "creation_time=" + CREATION_TIME, "-f", CONTAINERS[row_["container"]][1]]
    if row_["container"] == "hls":
        args += ["-hls_time", "1", "-hls_list_size", "0", "-hls_playlist_type", "vod", "-hls_segment_filename", str(media_dir / row_["name"] / "seg%03d.ts")]
    args.append(str(media_dir / row_file(row_)))
    return args


def derive_variations(seed):
    """Seeded variations of a few rows: frame size, frame rate, GOP length, channel layout, sample rate and cue times. Returns
    (rows, texts, parameters); parameters are written to the report so that a failure can be replayed. Seed 0 gives nothing."""
    import random
    if not seed:
        return [], {}, {}
    rng = random.Random(seed)
    width, height = rng.choice(range(160, 353, 16)), rng.choice(range(96, 201, 8))
    rate, gop = rng.choice([15, 24, 25, 30, 50]), rng.randint(1, 30)
    layout, audio_rate = rng.choice(["stereo", "3.0", "4.0", "5.0", "5.1", "7.1"]), rng.choice([32000, 44100, 48000, 88200, 96000])
    cue_count = rng.randint(4, 9)
    cues, clock = [], 0
    for _ in range(cue_count):
        start = clock + rng.randint(0, 300)
        end = start + rng.choice([0, rng.randint(200, 800)])
        cues.append((start, end, "Seeded cue %d: %s" % (len(cues) + 1, rng.choice(["Hello", "Привет", "你好", "Grüße"]))))
        clock = start + rng.randint(100, 300)
    cues.sort(key=lambda c: c[0])
    if len(cues) > 3 and rng.random() < 0.5:
        cues[1], cues[2] = cues[2], cues[1]  # now and then one cue is out of order
    duration = max(3, (max(c[1] for c in cues) + 999) // 1000 + 1)
    name = "seed%d" % seed
    rows = [
        row("%s-h264" % name, "mp4", V("libx264", opts=FAST + ["-g", str(gop)], size="%dx%d" % (width, height), rate=rate), [A("aac", opts=["-b:a", "64k"], seed=seed % 1000 + 1)]),
        row("%s-flac" % name, "flac", audio=[A("flac", layout, audio_rate, seed=seed % 1000 + 2)]),
        row("%s-mkv-srt" % name, "mkv", V("libx264", opts=FAST, size="160x96"), subtitles=[S("srt", "%s-cues.srt" % name, "eng")], duration=duration),
    ]
    texts = {"%s-cues.srt" % name: srt_text(cues)}
    parameters = {"seed": seed, "width": width, "height": height, "rate": rate, "gop": gop, "layout": layout, "audioRate": audio_rate, "cues": [list(c) for c in cues], "duration": duration}
    return rows, texts, parameters


# --------------------------------------------------------------------------------------------------------------------------------
# Report


def counts(unexplained, explained, tolerated, stale):
    return {"unexplained": len(unexplained), "allowed": len(explained), "tolerated": len(tolerated), "stale": len(stale)}


def verdict(unexplained, stale, problems=(), left_out=()):
    """clean (the full gate ran and nothing differs); different (an unexplained difference or a stale entry); incomplete (nothing differs,
    but the run could not compare what it was asked to: see problems); partial (nothing differs in what was compared, but the run was
    deliberately narrowed: see left_out)."""
    if unexplained or stale:
        return "different"
    if problems:
        return "incomplete"
    return "partial" if left_out else "clean"


def exit_status(unexplained, stale, problems=(), fatal=(), left_out=()):
    """2 for a broken environment (fatal) and, when nothing differs, for an incomplete or a narrowed run (it could not give the full
    answer); 1 for a difference, also in a narrowed run; otherwise 0."""
    if fatal:
        return 2
    if unexplained or stale:
        return 1
    return 2 if (problems or left_out) else 0


def left_out(layers_run, only=(), surround_available=True, rows_not_made_allowed=(), filters_table=None):
    """What a run did not cover of the full gate (all default layers, every row of the table, the surround data, the committed filter table), as sentences.
    filters_table is the name of a filter table other than the committed one (None for the committed one). Empty
    for a full run. The optional suite layer (--test-bundle) is not part of it: its absence is stated separately."""
    items = []
    absent = [layer for layer in LAYERS if layer not in layers_run]
    if absent:
        items.append("layers not run: " + ", ".join(absent))
    if only:
        items.append("only the rows and files named with --only were made: " + ", ".join(only))
    if not surround_available:
        items.append("no surround data file (the sofalizer graphs were not run)")
    if rows_not_made_allowed:
        items.append("rows that the old runtime could not make (allowed by --allow-missing-rows): " + ", ".join(rows_not_made_allowed))
    if filters_table:
        items.append("a filter table other than the committed scripts/runtime-diff-filters.json was used (--filters %s): the filters and mpv graph runs cover what that table names" % filters_table)
    return items


def first_block(report):
    """The lines that open report.md (and the partial lines that go to stdout): which layers or inputs were left out, the allow-list
    entries that could not be evaluated, and whether the optional test-bundle layer ran. Returns (narrowing lines, other lines)."""
    narrowing = []
    if report.get("leftOut"):
        narrowing.append("PARTIAL RUN, not the full gate (what was left out is not covered by this verdict): " + "; ".join(report["leftOut"]))
        if report.get("unevaluatedAllowEntries"):
            narrowing.append("allow-list entries not evaluated (their layer did not run): " + "; ".join(
                "[%s] %s %s %s" % (e["layer"], e["case"], e["change"], e["value"]) for e in report["unevaluatedAllowEntries"]))
    other = []
    if str(report.get("layers", {}).get("suite", {}).get("status", "not requested")).startswith("not requested"):
        other.append("test-bundle layer not run (--test-bundle was not given): the Swift test suites were not compared")
    return narrowing, other


def layer_counts(layer, unexplained, explained, tolerated, cases=None):
    return {"cases": cases, "unexplained": sum(1 for d in unexplained if d["layer"] == layer), "allowed": sum(1 for d, _ in explained if d["layer"] == layer),
            "tolerated": sum(1 for t in tolerated if t["layer"] == layer)}


def build_report(info):
    """The machine readable report. info carries: old, new (ids), allowAny, allowFile, seed, seedParameters, layerStatus {layer: text},
    differences, allowed (the entries), tolerated, information, notCovered, samples, notGenerated, observations, timings, suite; and
    optionally leftOut (what a narrowed run did not cover, see left_out), layerCases {layer: cases compared}, problems (what stopped the run from comparing everything), fatal (an environment
    error that ended the run), warnings (switches that weaken the run), subset (the --only names)."""
    unexplained, explained, stale, unevaluated = apply_allow(info["differences"], info["allowed"], info["layersRun"])
    problems, fatal = list(info.get("problems", [])), list(info.get("fatal", []))
    cases = info.get("layerCases", {})
    for layer in info["layersRun"]:
        if not cases.get(layer):
            problems.append("the layer %s compared no case at all: a clean verdict for it would mean nothing" % layer)
    report = {
        "schema": SCHEMA,
        "verdict": verdict(unexplained, stale, problems + fatal, info.get("leftOut", [])),
        "exitStatus": exit_status(unexplained, stale, problems, fatal, info.get("leftOut", [])),
        "leftOut": list(info.get("leftOut", [])),
        "warnings": list(info.get("warnings", [])),
        "problems": problems,
        "fatal": fatal,
        "subset": list(info.get("subset", [])),
        "allowAnyPair": info["allowAny"],
        "python": info.get("python"),
        "runtimes": {"old": info["old"], "new": info["new"]},
        "allowList": info["allowFile"],
        "seed": info["seed"],
        "seedParameters": info["seedParameters"],
        "layers": {},
        "counts": counts(unexplained, explained, info["tolerated"], stale),
        "unexplained": sort_diffs(unexplained),
        "allowed": [dict(d, reason=e["reason"], decided=e["decided"]) for d, e in sorted(explained, key=lambda p: diff_key(p[0]))],
        "tolerated": info["tolerated"],
        "stale": stale,
        "unevaluatedAllowEntries": unevaluated,
        "information": info["information"],
        "notCovered": sorted(set(info["notCovered"])),
        "samples": info["samples"],
        "notGenerated": info["notGenerated"],
        "timings": info["timings"],
        "observations": info["observations"],
    }
    for layer in LAYERS + ("suite",):
        status = info["layerStatus"].get(layer, "not requested")
        entry = {"status": status}
        if status == "run":
            entry.update(layer_counts(layer, unexplained, explained, info["tolerated"], cases.get(layer)))
        report["layers"][layer] = entry
    return report


def _value(text, limit=300):
    if text is None:
        return "(none)"
    text = str(text)
    return text if len(text) <= limit else text[:limit] + "..."


def render_markdown(report):
    lines = []
    narrowing, other = first_block(report)
    for item in narrowing:
        lines.append("**%s**" % item)
        lines.append("")
    for warning in report.get("warnings", []):
        lines.append("**%s**" % warning)
        lines.append("")
    if report["allowAnyPair"]:
        lines.append("**The allow-list was used with --allow-any-pair: it was not checked against this pair of runtimes.**")
        lines.append("")
    lines.append("# Runtime differential test: %s" % report["verdict"].upper())
    lines.append("")
    for item in other:
        lines.append("**%s**" % item)
        lines.append("")
    lines.append("- old runtime: `%s`" % report["runtimes"]["old"]["id"])
    lines.append("- new runtime: `%s`" % report["runtimes"]["new"]["id"])
    lines.append("- allow-list: %s; seed: %s" % (report["allowList"], report["seed"]))
    lines.append("- run with Python %s (the script supports 3.12 or newer; 3.12 itself has not been run)" % (report.get("python") or "?"))
    c = report["counts"]
    lines.append("- unexplained: %d, allowed: %d, tolerated (rounding): %d, stale allow-list entries: %d" % (c["unexplained"], c["allowed"], c["tolerated"], c["stale"]))
    lines.append("- samples compared: %d; rows not generated: %d%s" % (len(report["samples"]), len(report["notGenerated"]),
                 "" if not report["notGenerated"] else " (" + ", ".join(n["name"] for n in report["notGenerated"]) + ")"))
    if report.get("subset"):
        lines.append("- a subset run (--only %s): the coverage of the full table is not claimed" % ", ".join(report["subset"]))
    lines.append("")
    if report.get("problems") or report.get("fatal"):
        lines.append("## Problems: the run could not compare everything it was asked to")
        lines.append("")
        for item in report.get("fatal", []) + report.get("problems", []):
            lines.append("- %s" % item)
        lines.append("")
    lines.append("## Layers")
    lines.append("")
    lines.append("| layer | status | cases compared | unexplained | allowed | tolerated |")
    lines.append("|---|---|---|---|---|---|")
    for layer, entry in report["layers"].items():
        lines.append("| %s | %s | %s | %s | %s | %s |" % (layer, entry["status"], entry.get("cases", "-") if entry.get("cases") is not None else "-", entry.get("unexplained", "-"),
                                                          entry.get("allowed", "-"), entry.get("tolerated", "-")))
    lines.append("")
    lines.append("## Unexplained differences")
    lines.append("")
    if not report["unexplained"]:
        lines.append("None.")
    for d in report["unexplained"]:
        lines.append("- [%s] %s: %s `%s`" % (d["layer"], d["case"] or "(top level)", d["change"], _value(d["value"], 120)))
        lines.append("  - old: %s" % _value(d["old"]))
        lines.append("  - new: %s" % _value(d["new"]))
        if d.get("detail"):
            lines.append("  - %s" % _value(d["detail"], 700))
    lines.append("")
    lines.append("## Stale allow-list entries")
    lines.append("")
    if not report["stale"]:
        lines.append("None.")
    for e in report["stale"]:
        lines.append("- stale allow-list entry: [%s] %s %s `%s` (%s; decided %s)" % (e["layer"], e["case"], e["change"], e["value"], e["reason"], e["decided"]))
    lines.append("")
    lines.append("## Allowed differences")
    lines.append("")
    if not report["allowed"]:
        lines.append("None.")
    for d in report["allowed"]:
        lines.append("- [%s] %s: %s `%s`: %s (decided %s)" % (d["layer"], d["case"], d["change"], _value(d["value"], 120), d["reason"], d["decided"]))
    lines.append("")
    lines.append("## Tolerated differences (rounding of a lossy float decoder: at most %g step of a 16-bit sample, no bias, RMS at most %g step)" % (ROUNDING_STEPS, ROUNDING_RMS_LIMIT))
    lines.append("")
    if not report["tolerated"]:
        lines.append("None.")
    for t in report["tolerated"]:
        lines.append("- [%s] %s (%s): largest difference %s steps, %s of %s values differ, mean difference %s steps, RMS %s steps" % (
            t["layer"], t["case"], t.get("codec", "?"), t["maxDelta"], t.get("differing", "?"), t["values"], t.get("meanDelta", "?"), t.get("rmsDelta", "?")))
    lines.append("")
    if report["information"]:
        lines.append("## Information (recorded, not compared)")
        lines.append("")
        for item in report["information"]:
            lines.append("- %s" % item)
        lines.append("")
    if report["unevaluatedAllowEntries"]:
        lines.append("## Allow-list entries of layers that did not run")
        lines.append("")
        for e in report["unevaluatedAllowEntries"]:
            lines.append("- [%s] %s %s `%s`" % (e["layer"], e["case"], e["change"], e["value"]))
        lines.append("")
    lines.append("## Not covered")
    lines.append("")
    for item in report["notCovered"]:
        lines.append("- %s" % item)
    lines.append("")
    lines.append("## Samples")
    lines.append("")
    lines.append("| sample | bytes | duration (s) | sha256 |")
    lines.append("|---|---|---|---|")
    for s in report["samples"]:
        lines.append("| %s | %s | %s | %s |" % (s["name"], "-" if s.get("bytes") is None else s["bytes"], "-" if s.get("duration") is None else s["duration"], (s.get("sha256") or "-")[:16]))
    if report["notGenerated"]:
        lines.append("")
        for n in report["notGenerated"]:
            lines.append("- not generated: %s: %s" % (n["name"], n["reason"]))
    if report["seedParameters"]:
        lines.append("")
        lines.append("Seed parameters: `%s`" % canonical(report["seedParameters"]))
    lines.append("")
    return "\n".join(lines)
