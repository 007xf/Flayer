"""Tests of scripts/flayer_runtime_probe.py (the libmpv probe of the runtime differential test).

Run: python3 -I scripts/tests/test_runtime_probe.py   (also picked up by `python3 -I -m unittest discover -s tests -p 'test_*.py'`)

Pure parts use synthetic events and paths. The timeout test uses a stand-in executable. One real test builds the probe and runs it
on a generated file against the old runtime of this machine; it is skipped, with its reason, when the runtimes are not at the
places given by FLAYER_RTDIFF_ROOT (default: the folder three levels above scripts/).
"""
from __future__ import annotations

import importlib.util
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

sys.dont_write_bytecode = True
SCRIPTS = pathlib.Path(__file__).resolve().parents[1]


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


probe_module = load("flayer_runtime_probe_test", "flayer_runtime_probe.py")
ProbeError = probe_module.ProbeError

# A runtime that does not exist: realpath of a missing path is the path itself, so these tests touch no file system.
RUNTIME = "/nonexistent-runtime/r-old"
IMAGE = RUNTIME + "/mpv/build/libmpv.2.dylib"
CELLAR = RUNTIME + "/prefix/Cellar/ffmpeg/9.0.2_1/lib/"


def good_identity():
    return {
        "type": "identity", "mpvVersion": "mpv v0.41.0", "ffmpegVersion": "9.0.2", "image": IMAGE,
        "ffmpegImages": {name: CELLAR + "lib%s.dylib" % name for name in probe_module.FFMPEG_LIBRARIES},
    }


def good_tracks(audio=True):
    track_list = [{"id": 1, "type": "video", "codec": "h264"}]
    if audio:
        track_list.append({"id": 1, "type": "audio", "codec": "aac"})
    return {"type": "tracks", "track-list": track_list, "duration": 4.0, "chapter-list": [], "video-params": {"w": 320}, "audio-params": None, "file-format": "mkv"}


def frames_event(name, filter_name=None, start=None, frames=None):
    return {"type": "frames", "name": name, "filter": filter_name, "start": start, "headers": ["#format: frame checksums", "#media_type 0: video"],
            "frames": frames if frames is not None else [[0, 0, 0, 1, 10, "aa"]]}


def lines(*events):
    return "".join(json.dumps(event) + "\n" for event in events)


def scratch_parent():
    """A folder for tests that need real files: `<root>/lab/final/rtdiff` (where `<root>` is
    `FLAYER_RTDIFF_ROOT` or two levels above the repository root), used only when
    `<root>/runtime/r2/mpv/build/libmpv.2.dylib` exists and that folder is present; otherwise
    the temporary folder."""
    root = runtime_root()
    candidate = root / "lab" / "final" / "rtdiff" if root else None
    if candidate and candidate.is_dir():
        return candidate
    return pathlib.Path(tempfile.gettempdir())


def runtime_root():
    configured = os.environ.get("FLAYER_RTDIFF_ROOT")
    root = pathlib.Path(configured) if configured else SCRIPTS.parents[2]
    return root if (root / "runtime" / "r2" / "mpv" / "build" / "libmpv.2.dylib").is_file() else None


class JsonLineParser(unittest.TestCase):
    def test_a_complete_run_returns_its_events_without_the_done_line(self):
        events = probe_module.parse_probe_output(lines(good_identity(), good_tracks(), {"type": "done"}))
        self.assertEqual([event["type"] for event in events], ["identity", "tracks"])

    def test_blank_lines_are_ignored(self):
        text = "\n" + json.dumps(good_identity()) + "\n\n" + json.dumps({"type": "done"}) + "\n\n"
        self.assertEqual(len(probe_module.parse_probe_output(text)), 1)

    def test_a_run_without_the_done_line_has_no_result(self):
        with self.assertRaisesRegex(ProbeError, "done line"):
            probe_module.parse_probe_output(lines(good_identity(), good_tracks()))
        with self.assertRaisesRegex(ProbeError, "done line"):
            probe_module.parse_probe_output("")

    def test_an_error_line_wins_over_everything_else(self):
        text = lines(good_identity(), {"type": "error", "phase": "frames-filter", "message": "Audio filter initialized failed!"}, {"type": "done"})
        with self.assertRaisesRegex(ProbeError, "frames-filter.*Audio filter initialized failed"):
            probe_module.parse_probe_output(text)

    def test_a_line_that_is_not_json_or_not_an_object_is_refused(self):
        with self.assertRaisesRegex(ProbeError, "line 2 .* not JSON"):
            probe_module.parse_probe_output(lines(good_identity()) + "{\"type\": \"tracks\", \n")
        with self.assertRaisesRegex(ProbeError, "not an object with a type"):
            probe_module.parse_probe_output("[1, 2]\n")
        with self.assertRaisesRegex(ProbeError, "not an object with a type"):
            probe_module.parse_probe_output('{"phase": "x"}\n')

    def test_unicode_survives(self):
        cue = {"type": "subtitles", "key": "emb1", "codec": "subrip", "cues": [[0, 5, "中文 Привет"]], "ass": [None]}
        events = probe_module.parse_probe_output(lines(cue, {"type": "done"}))
        self.assertEqual(events[0]["cues"][0][2], "中文 Привет")


class ArgumentBuilding(unittest.TestCase):
    def build(self, **overrides):
        keyword = {"external_subtitles": [], "audio_graphs": [], "start_seconds": None, "audio_format": "s32le"}
        keyword.update(overrides)
        return probe_module.build_arguments("/w/mpv-probe", "/m/sample.mkv", "/w/run", **keyword)

    def test_the_audio_format_has_no_default_and_must_be_a_lossless_one(self):
        with self.assertRaises(TypeError):
            probe_module.build_arguments("/w/mpv-probe", "/m/sample.mkv", "/w/run", external_subtitles=[], audio_graphs=[], start_seconds=None)
        for bad in ("s16le", "pcm_s32le", "", None):
            with self.assertRaisesRegex(ProbeError, "audio_format must be one of"):
                self.build(audio_format=bad)
        self.assertIn("f32le", self.build(audio_format="f32le"))

    def test_defaults(self):
        self.assertEqual(self.build(), ["/w/mpv-probe", "--file", "/m/sample.mkv", "--start", "auto", "--work", "/w/run", "--limit", "120", "--audio-format", "s32le"])

    def test_subtitles_graphs_start_and_limit_keep_their_order(self):
        graphs = [{"name": "dyn", "graph": "dynaudnorm=f=250:g=9:p=0.9:m=8:r=0.1", "kind": "audio", "samples": ["a"]}, {"name": "pan", "graph": "pan=stereo|FL<FL+FC|FR<FR+FC"}]
        arguments = self.build(external_subtitles=[pathlib.Path("/m/a.srt"), "/m/b.ass"], audio_graphs=graphs, start_seconds=1.25, limit_seconds=30)
        self.assertEqual(arguments[3:], ["--sub", "/m/a.srt", "--sub", "/m/b.ass", "--af", "dyn=dynaudnorm=f=250:g=9:p=0.9:m=8:r=0.1",
                                         "--af", "pan=pan=stereo|FL<FL+FC|FR<FR+FC", "--start", "1.250", "--work", "/w/run", "--limit", "30", "--audio-format", "s32le"])

    def test_start_formatting(self):
        self.assertEqual(probe_module.format_start(None), "auto")
        self.assertEqual(probe_module.format_start(0), "0.000")
        self.assertEqual(probe_module.format_start(2), "2.000")
        for bad in (-1, "3", True, float("nan") if False else -0.5):
            with self.assertRaises(ProbeError):
                probe_module.format_start(bad)

    def test_bad_graphs_are_refused_before_anything_runs(self):
        for entry in ({"name": "x"}, {"graph": "volume=2"}, {"name": "a=b", "graph": "volume=2"}, {"name": "", "graph": "volume=2"},
                      {"name": "x", "graph": "  "}, {"name": "x", "graph": "volume=2\nvolume=3"}, "volume=2", {"name": 1, "graph": "volume=2"}):
            with self.assertRaises(ProbeError, msg=repr(entry)):
                probe_module.filter_arguments([entry])
        with self.assertRaisesRegex(ProbeError, "twice"):
            probe_module.filter_arguments([{"name": "x", "graph": "volume=2"}, {"name": "x", "graph": "volume=3"}])

    def test_compile_command_records_no_runtime_path_of_its_own(self):
        arguments = probe_module.compile_arguments("/r/mpv/mpv-1/include", "/r/mpv/build", "/s/mpv-probe.c", "/w/mpv-probe")
        self.assertEqual(arguments[0], "/usr/bin/clang")
        self.assertIn("-std=c99", arguments)
        self.assertIn("-Werror", arguments)
        self.assertFalse([argument for argument in arguments if argument.startswith("-Wl,") or "rpath" in argument])

    def test_child_environment_is_minimal_and_never_prints_libraries(self):
        env = probe_module.child_environment("/r/r2", "/w")
        self.assertEqual(env["PATH"], "/usr/bin:/bin")
        self.assertEqual(env["DYLD_LIBRARY_PATH"], "/r/r2/mpv/build")
        self.assertEqual(sorted(env), ["DYLD_LIBRARY_PATH", "HOME", "LC_ALL", "PATH", "TMPDIR"])
        self.assertNotIn("DYLD_LIBRARY_PATH", probe_module.child_environment("/r/r2", "/w", with_library_path=False))
        self.assertFalse([key for key in env if "PRINT" in key])


class IdentityCheck(unittest.TestCase):
    def test_the_runtime_own_libraries_pass(self):
        probe_module.check_identity(good_identity(), RUNTIME)

    def test_a_libmpv_from_anywhere_else_is_refused(self):
        for image in ("/opt/homebrew/lib/libmpv.2.dylib", "/usr/local/lib/libmpv.2.dylib", RUNTIME + "/mpv/build/other.dylib", "", None, 5):
            identity = good_identity()
            identity["image"] = image
            with self.assertRaisesRegex(ProbeError, "libmpv was loaded from"):
                probe_module.check_identity(identity, RUNTIME)

    def test_a_refused_identity_is_its_own_error_type_so_that_no_caller_takes_it_for_a_crash_of_libmpv(self):
        self.assertTrue(issubclass(probe_module.IdentityError, ProbeError))
        identity = good_identity()
        identity["image"] = "/opt/homebrew/lib/libmpv.2.dylib"
        with self.assertRaises(probe_module.IdentityError):
            probe_module.check_identity(identity, RUNTIME)
        identity = good_identity()
        identity["ffmpegImages"]["avcodec"] = "/opt/homebrew/Cellar/ffmpeg/9.0.2/lib/libavcodec.dylib"
        with self.assertRaises(probe_module.IdentityError):
            probe_module.check_identity(identity, RUNTIME)
        self.assertNotIsInstance(ProbeError("a crash"), probe_module.IdentityError)

    def test_the_other_runtimes_libmpv_is_refused(self):
        identity = good_identity()
        identity["image"] = "/nonexistent-runtime/r-new/mpv/build/libmpv.2.dylib"
        with self.assertRaises(ProbeError):
            probe_module.check_identity(identity, RUNTIME)

    def test_an_ffmpeg_library_outside_the_prefix_is_refused_and_named(self):
        for library in probe_module.FFMPEG_LIBRARIES:
            identity = good_identity()
            identity["ffmpegImages"][library] = "/opt/homebrew/Cellar/ffmpeg/9.0.2/lib/lib%s.dylib" % library
            with self.assertRaisesRegex(ProbeError, "lib%s was loaded from.*outside the runtime prefix" % library):
                probe_module.check_identity(identity, RUNTIME)

    def test_a_sibling_folder_with_the_same_leading_characters_is_outside(self):
        identity = good_identity()
        identity["ffmpegImages"]["avcodec"] = RUNTIME + "/prefix-extra/lib/libavcodec.dylib"
        with self.assertRaises(ProbeError):
            probe_module.check_identity(identity, RUNTIME)
        identity["ffmpegImages"]["avcodec"] = RUNTIME + "/prefix/../outside/libavcodec.dylib"
        with self.assertRaises(ProbeError):
            probe_module.check_identity(identity, RUNTIME)

    def test_missing_or_empty_reports_are_refused(self):
        identity = good_identity()
        identity["ffmpegImages"]["swscale"] = ""
        with self.assertRaisesRegex(ProbeError, "libswscale"):
            probe_module.check_identity(identity, RUNTIME)
        identity = good_identity()
        del identity["ffmpegImages"]
        with self.assertRaisesRegex(ProbeError, "FFmpeg libraries"):
            probe_module.check_identity(identity, RUNTIME)

    def test_a_symlink_that_leads_out_of_the_runtime_is_followed(self):
        with tempfile.TemporaryDirectory(dir=scratch_parent()) as directory:
            base = pathlib.Path(directory).resolve()
            outside = base / "elsewhere"
            outside.mkdir()
            (outside / "libavcodec.dylib").write_bytes(b"")
            runtime = base / "rt"
            (runtime / "prefix" / "lib").mkdir(parents=True)
            (runtime / "mpv" / "build").mkdir(parents=True)
            (runtime / "mpv" / "build" / "libmpv.2.dylib").write_bytes(b"")
            (runtime / "prefix" / "lib" / "libavcodec.dylib").symlink_to(outside / "libavcodec.dylib")
            identity = good_identity()
            identity["image"] = str(runtime / "mpv" / "build" / "libmpv.2.dylib")
            identity["ffmpegImages"] = {name: str(runtime / "prefix" / "lib" / ("lib%s.dylib" % name)) for name in probe_module.FFMPEG_LIBRARIES}
            with self.assertRaisesRegex(ProbeError, "libavcodec"):
                probe_module.check_identity(identity, runtime)


class Assembly(unittest.TestCase):
    def events(self, *extra):
        return [good_identity(), good_tracks(), frames_event("plain"), *extra]

    def test_the_documented_shape(self):
        result = probe_module.assemble_result(self.events(frames_event("seek", start=2.0), frames_event("filter", "dyn"),
                                                          {"type": "subtitles", "key": "emb1", "codec": "subrip", "cues": [[500, 1500, "x"]], "ass": ["x"]},
                                                          {"type": "note", "message": "a note"}), requested_filters=["dyn"])
        self.assertEqual(sorted(result["identity"]), ["ffmpegVersion", "image", "mpvVersion"])
        self.assertEqual(sorted(result["frames"]), ["filters", "plain", "seek"])
        self.assertEqual(list(result["frames"]["filters"]), ["dyn"])
        self.assertEqual(result["subtitles"], {"emb1": [[500, 1500, "x"]]})
        self.assertEqual(result["notCovered"][0], "a note")
        self.assertEqual(result["seekStartSeconds"], 2.0)
        self.assertEqual(json.loads(json.dumps(result)), result)  # plain JSON types only

    def test_stream_numbers_are_canonical_whichever_stream_the_encoder_numbered_first(self):
        video_first = (["#format: frame checksums", "#tb 0: 1/24000", "#media_type 0: video", "#codec_id 0: rawvideo", "#tb 1: 1/44100", "#media_type 1: audio",
                        "#channel_layout_name 1: 5.1", "#stream#, dts,        pts, duration,     size, hash"],
                       [[0, 0, 0, 0, 9, "v0"], [1, 0, 0, 5, 8, "a0"], [0, 1, 1, 0, 9, "v1"], [1, 5, 5, 5, 8, "a1"]])
        audio_first = (["#format: frame checksums", "#tb 0: 1/44100", "#media_type 0: audio", "#channel_layout_name 0: 5.1", "#tb 1: 1/24000", "#media_type 1: video",
                        "#codec_id 1: rawvideo", "#stream#, dts,        pts, duration,     size, hash"],
                       [[1, 0, 0, 0, 9, "v0"], [0, 0, 0, 5, 8, "a0"], [0, 5, 5, 5, 8, "a1"], [1, 1, 1, 0, 9, "v1"]])
        first, second = probe_module.canonical_run(*video_first), probe_module.canonical_run(*audio_first)
        self.assertEqual(first, second)
        headers, frames = first
        self.assertEqual(frames, [[0, 0, 0, 0, 9, "v0"], [0, 1, 1, 0, 9, "v1"], [1, 0, 0, 5, 8, "a0"], [1, 5, 5, 5, 8, "a1"]])
        self.assertEqual(headers[0], "#format: frame checksums")
        self.assertEqual(headers[-1], "#stream#, dts,        pts, duration,     size, hash")
        self.assertIn("#media_type 0: video", headers)
        self.assertIn("#channel_layout_name 1: 5.1", headers)
        self.assertLess(headers.index("#tb 0: 1/24000"), headers.index("#tb 1: 1/44100"))

    def test_canonical_run_keeps_what_is_decoded_visible(self):
        headers = ["#media_type 0: video", "#media_type 1: audio", "#stream#, dts,        pts, duration,     size, hash"]
        base = [[0, 0, 0, 0, 9, "v0"], [1, 0, 0, 5, 8, "a0"], [1, 5, 5, 5, 8, "a1"]]
        reference = probe_module.canonical_run(headers, base)
        for changed in ([[0, 0, 0, 0, 9, "vX"], base[1], base[2]], [base[0], base[2], base[1]], [base[0], [1, 0, 0, 5, 7, "a0"], base[2]], [base[0], base[1]]):
            self.assertNotEqual(probe_module.canonical_run(headers, changed), reference)

    def test_a_frame_of_an_unknown_stream_is_refused(self):
        with self.assertRaisesRegex(ProbeError, "no media type"):
            probe_module.canonical_run(["#media_type 0: video"], [[2, 0, 0, 0, 1, "x"]])
        with self.assertRaisesRegex(ProbeError, "no media type"):
            probe_module.canonical_run(["#media_type 0: video", "#tb 3: 1/25"], [])

    def test_assembly_applies_the_canonical_numbering(self):
        run = frames_event("plain", frames=[[1, 0, 0, 0, 9, "v0"], [0, 0, 0, 5, 8, "a0"]])
        run["headers"] = ["#media_type 0: audio", "#media_type 1: video"]
        result = probe_module.assemble_result([good_identity(), good_tracks(), run])
        self.assertEqual([frame[:1] + frame[5:] for frame in result["frames"]["plain"]], [[0, "v0"], [1, "a0"]])
        self.assertEqual(result["framemd5Headers"]["plain"], ["#media_type 0: video", "#media_type 1: audio"])

    def test_missing_pieces_are_refused(self):
        with self.assertRaisesRegex(ProbeError, "exactly one identity"):
            probe_module.assemble_result([good_tracks(), frames_event("plain")])
        with self.assertRaisesRegex(ProbeError, "exactly one tracks"):
            probe_module.assemble_result([good_identity(), frames_event("plain")])
        with self.assertRaisesRegex(ProbeError, "no plain frame run"):
            probe_module.assemble_result([good_identity(), good_tracks()])
        with self.assertRaisesRegex(ProbeError, "no frame run for the requested audio graph.*dyn"):
            probe_module.assemble_result(self.events(), requested_filters=["dyn"])
        broken = good_tracks()
        del broken["chapter-list"]
        with self.assertRaisesRegex(ProbeError, "chapter-list"):
            probe_module.assemble_result([good_identity(), broken, frames_event("plain")])

    def test_malformed_events_are_refused(self):
        with self.assertRaisesRegex(ProbeError, "malformed"):
            probe_module.assemble_result(self.events({"type": "subtitles", "key": "emb1", "codec": "x", "cues": [[1, 2]], "ass": [None]}))
        with self.assertRaisesRegex(ProbeError, "malformed"):
            probe_module.assemble_result(self.events({"type": "subtitles", "key": "emb1", "codec": "x", "cues": [[1, 2, "t"]], "ass": []}))
        with self.assertRaisesRegex(ProbeError, "twice"):
            cue = {"type": "subtitles", "key": "emb1", "codec": "x", "cues": [], "ass": []}
            probe_module.assemble_result(self.events(cue, dict(cue)))
        with self.assertRaisesRegex(ProbeError, "unknown event types"):
            probe_module.assemble_result(self.events({"type": "surprise"}))
        with self.assertRaisesRegex(ProbeError, "unknown name"):
            probe_module.assemble_result([good_identity(), good_tracks(), frames_event("other")])

    def test_a_graph_for_a_sample_without_audio_is_reported_as_not_covered(self):
        events = [good_identity(), good_tracks(audio=False), frames_event("plain"), frames_event("filter", "dyn")]
        result = probe_module.assemble_result(events, requested_filters=["dyn"], has_audio_track=False)
        self.assertTrue([line for line in result["notCovered"] if "no audio track" in line and "dyn" in line])

    def test_the_not_covered_list_always_names_what_the_probe_does_not_exercise(self):
        result = probe_module.assemble_result(self.events())
        self.assertTrue([line for line in result["notCovered"] if "rendering" in line and "hardware decoding" in line])

    def test_path_leaks_are_found_outside_the_identity_only(self):
        result = probe_module.assemble_result(self.events())
        self.assertEqual(probe_module.path_leaks(result, {"/nonexistent-runtime", "/media/dir"}), [])  # the image is in identity: allowed
        result["tracks"]["track-list"][0]["external-filename"] = "/media/dir/s.srt"
        self.assertEqual(probe_module.path_leaks(result, {"/media/dir", ""}), ["/media/dir"])


class RawAssembly(unittest.TestCase):
    """The raw audio dumps that size a difference of frame hashes (run_probe_raw)."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(dir=scratch_parent())
        self.dir = pathlib.Path(self.directory.name)
        self.addCleanup(self.directory.cleanup)

    def dump(self, name, size=8):
        (self.dir / name).write_bytes(b"\0" * size)

    @staticmethod
    def raw_event(kind, file, size=8, filter_name=None, start=None, fmt="s32le"):
        return {"type": "raw", "name": kind, "filter": filter_name, "start": start, "file": file, "format": fmt, "bytes": size}

    def test_plain_seek_and_graph_runs_are_found_by_name(self):
        for index in range(3):
            self.dump("raw-%d.pcm" % index)
        events = [self.raw_event("plain", "raw-0.pcm"), self.raw_event("seek", "raw-1.pcm", start=1.5), self.raw_event("filter", "raw-2.pcm", filter_name="eq", fmt="f32le")]
        runs = probe_module.assemble_raw(events, self.dir, ["eq"], "s32le")
        self.assertEqual(runs["plain"], self.dir / "raw-0.pcm")
        self.assertEqual(runs["seek"], self.dir / "raw-1.pcm")
        self.assertEqual(runs["filters"], {"eq": self.dir / "raw-2.pcm"})

    def test_a_dump_in_another_format_than_the_requested_one_is_refused(self):
        for index in range(2):
            self.dump("raw-%d.pcm" % index)
        with self.assertRaisesRegex(ProbeError, "has format 's32le', not the requested f32le"):
            probe_module.assemble_raw([self.raw_event("plain", "raw-0.pcm", fmt="s32le")], self.dir, (), "f32le")
        with self.assertRaisesRegex(ProbeError, "has format 's32le', not the requested f32le"):
            probe_module.assemble_raw([self.raw_event("plain", "raw-0.pcm"), self.raw_event("filter", "raw-1.pcm", filter_name="eq", fmt="s32le")], self.dir, ["eq"], "s32le")
        probe_module.assemble_raw([self.raw_event("plain", "raw-0.pcm", fmt="f32le")], self.dir, (), "f32le")

    def test_a_missing_file_a_wrong_size_and_odd_names_are_refused(self):
        self.dump("raw-0.pcm")
        with self.assertRaisesRegex(ProbeError, "missing or does not have the reported size"):
            probe_module.assemble_raw([self.raw_event("plain", "raw-0.pcm", size=9)], self.dir)
        with self.assertRaisesRegex(ProbeError, "missing or does not have"):
            probe_module.assemble_raw([self.raw_event("plain", "raw-7.pcm")], self.dir)
        for bad in ("../raw-0.pcm", "x.s16", "raw-0.s16", "raw-0.wav", "/etc/passwd"):
            with self.assertRaisesRegex(ProbeError, "malformed"):
                probe_module.assemble_raw([self.raw_event("plain", bad)], self.dir)

    def test_a_missing_plain_run_a_requested_graph_a_duplicate_or_a_framemd5_run_is_refused(self):
        self.dump("raw-0.pcm")
        self.dump("raw-1.pcm")
        with self.assertRaisesRegex(ProbeError, "no plain raw run"):
            probe_module.assemble_raw([], self.dir)
        with self.assertRaisesRegex(ProbeError, "no raw run for the requested audio graph"):
            probe_module.assemble_raw([self.raw_event("plain", "raw-0.pcm")], self.dir, ["eq"])
        with self.assertRaisesRegex(ProbeError, "appears twice"):
            probe_module.assemble_raw([self.raw_event("plain", "raw-0.pcm"), self.raw_event("plain", "raw-1.pcm")], self.dir)
        with self.assertRaisesRegex(ProbeError, "framemd5 run was delivered"):
            probe_module.assemble_raw([frames_event("plain")], self.dir)
        with self.assertRaisesRegex(ProbeError, "unknown name"):
            probe_module.assemble_raw([self.raw_event("plain", "raw-0.pcm"), self.raw_event("other", "raw-1.pcm")], self.dir)


class TimeoutAndFailurePaths(unittest.TestCase):
    """The probe is replaced by small shell scripts; the 'runtime' is a folder with the two sub-folders the call needs."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(dir=scratch_parent())
        self.base = pathlib.Path(self.directory.name).resolve()
        self.runtime = self.base / "rt"
        (self.runtime / "mpv" / "build").mkdir(parents=True)
        (self.runtime / "prefix").mkdir()
        self.work = self.base / "work"
        self.sample = self.base / "media" / "clip.mkv"
        self.sample.parent.mkdir()
        self.sample.write_bytes(b"")

    def tearDown(self):
        self.directory.cleanup()

    def stand_in(self, body):
        path = self.base / "stand-in"
        path.write_text("#!/bin/sh\n" + body, encoding="utf-8")
        path.chmod(0o755)
        return path

    def run_it(self, probe, **keyword):
        keyword.setdefault("external_subtitles", [])
        keyword.setdefault("audio_graphs", [])
        keyword.setdefault("start_seconds", None)
        keyword.setdefault("audio_format", "f32le")
        return probe_module.run_probe(probe, self.runtime, self.sample, self.work, **keyword)

    def test_a_probe_that_hangs_is_killed_and_named(self):
        pidfile = self.base / "pid"
        self.work.mkdir()
        other = self.work / "probe-1-0.framemd5"  # belongs to another process: must stay
        other.write_text("x")
        probe = self.stand_in('echo $$ > "%s"\n: > "%s/probe-$$-0.framemd5"\nexec /bin/sleep 60\n' % (pidfile, self.work))
        started = time.monotonic()
        # three seconds: under a heavy machine load the shell needs more than a second to start and write its pid file before the kill
        with self.assertRaisesRegex(ProbeError, r"clip\.mkv: the probe did not finish within 3 s"):
            self.run_it(probe, limit_seconds=3, kill_grace_seconds=1.0)
        self.assertLess(time.monotonic() - started, 20)
        pid = int(pidfile.read_text())
        self.assertEqual(sorted(path.name for path in self.work.iterdir()), ["probe-1-0.framemd5"])
        time.sleep(0.2)
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)

    def test_a_probe_that_exits_with_an_error_line_is_a_probe_error(self):
        probe = self.stand_in('echo \'{"type":"error","phase":"timeout","message":"wall-clock limit reached"}\'\nexit 124\n')
        with self.assertRaisesRegex(ProbeError, r"clip\.mkv: .*timeout: wall-clock limit reached.*exit status 124"):
            self.run_it(probe)

    def test_a_probe_without_a_done_line_has_no_result(self):
        probe = self.stand_in('echo \'{"type":"note","message":"x"}\'\nexit 0\n')
        with self.assertRaisesRegex(ProbeError, "done line"):
            self.run_it(probe)

    def test_a_crash_has_no_result_and_shows_stderr(self):
        probe = self.stand_in('echo "dyld: Library not loaded" >&2\nexit 134\n')
        with self.assertRaisesRegex(ProbeError, "clip\\.mkv.*done line.*134.*Library not loaded"):
            self.run_it(probe)

    def test_a_run_whose_image_is_outside_the_runtime_is_refused(self):
        identity = good_identity()
        identity["image"] = "/opt/homebrew/lib/libmpv.2.dylib"
        body = "cat <<'EOF'\n%s%s%sEOF\n" % (json.dumps(identity) + "\n", json.dumps(good_tracks()) + "\n", json.dumps(frames_event("plain")) + "\n" + json.dumps({"type": "done"}) + "\n")
        with self.assertRaisesRegex(ProbeError, r"clip\.mkv: libmpv was loaded from"):
            self.run_it(self.stand_in(body))

    def test_the_raw_run_asks_for_the_frames_phase_and_a_raw_folder_and_checks_the_image(self):
        record = self.base / "record.json"
        probe = self.base / "stand-in-python"
        raw_dir = self.base / "dumps"
        events = [good_identity(), {"type": "raw", "name": "plain", "filter": None, "start": None, "file": "raw-0.pcm", "format": "s32le", "bytes": 4}, {"type": "done"}]
        lines_ = "\n".join(json.dumps(event) for event in events)
        probe.write_text("#!%s\nimport json, os, sys\njson.dump({'argv': sys.argv[1:]}, open(%r, 'w'))\nopen(os.path.join(%r, 'raw-0.pcm'), 'wb').write(b'abcd')\nprint(%r)\n"
                         % (sys.executable, str(record), str(raw_dir), lines_.replace("nonexistent-runtime/r-old", "x")), encoding="utf-8")
        probe.chmod(0o755)
        raw_dir.mkdir()
        # The stand-in reports an image of another runtime: refused, after it has been asked the documented way.
        with self.assertRaisesRegex(ProbeError, r"clip\.mkv: libmpv was loaded from"):
            probe_module.run_probe_raw(probe, self.runtime, self.sample, raw_dir, self.work, audio_graphs=[{"name": "v", "graph": "volume=0.5"}], start_seconds=1.0, audio_format="s32le")
        argv = json.loads(record.read_text())["argv"]
        self.assertEqual(argv[argv.index("--phases") + 1], "identity,frames")
        self.assertEqual(argv[argv.index("--raw-dir") + 1], str(raw_dir))
        self.assertEqual(argv[argv.index("--audio-format") + 1], "s32le")
        self.assertIn("v=volume=0.5", argv)
        self.assertNotIn("--sub", argv)

    def test_the_stand_in_sees_the_documented_environment_and_arguments(self):
        # A Python stand-in: /bin/sh is protected by SIP, which strips DYLD_* variables before a script could print them.
        record = self.base / "record.json"
        probe = self.base / "stand-in-python"
        probe.write_text("#!%s\nimport json, os, sys\njson.dump({'env': dict(os.environ), 'argv': sys.argv[1:]}, open(%r, 'w'))\nsys.exit(3)\n" % (sys.executable, str(record)), encoding="utf-8")
        probe.chmod(0o755)
        with self.assertRaises(ProbeError):
            self.run_it(probe, external_subtitles=[self.base / "x.srt"], audio_graphs=[{"name": "v", "graph": "volume=0.5"}], start_seconds=1.0, audio_format="s32le")
        seen = json.loads(record.read_text())
        self.assertEqual(seen["env"]["DYLD_LIBRARY_PATH"], str(self.runtime / "mpv" / "build"))
        self.assertEqual(seen["env"]["PATH"], "/usr/bin:/bin")
        self.assertNotIn("DYLD_PRINT_LIBRARIES", seen["env"])
        self.assertEqual(sorted(key for key in seen["env"] if not key.startswith("__CF")), ["DYLD_LIBRARY_PATH", "HOME", "LC_ALL", "PATH", "TMPDIR"])
        self.assertIn("--af", seen["argv"])
        self.assertIn("v=volume=0.5", seen["argv"])
        self.assertIn(str(self.base / "x.srt"), seen["argv"])


@unittest.skipUnless(runtime_root() and (runtime_root() / "runtime" / "r2" / "prefix" / "opt" / "ffmpeg" / "bin" / "ffmpeg").is_file(),
                     "the old runtime (runtime/r2 with libmpv and ffmpeg) is not at the default place; set FLAYER_RTDIFF_ROOT")
class RealRuntime(unittest.TestCase):
    def test_the_probe_builds_and_two_runs_on_the_old_runtime_are_equal(self):
        root = runtime_root()
        old = root / "runtime" / "r2"
        ffmpeg = old / "prefix" / "opt" / "ffmpeg" / "bin" / "ffmpeg"
        with tempfile.TemporaryDirectory(dir=scratch_parent()) as directory:
            base = pathlib.Path(directory)
            subtitle = base / "cues.srt"
            subtitle.write_text("1\n00:00:00,200 --> 00:00:00,600\nfirst\n\n2\n00:00:00,400 --> 00:00:00,900\n中文 overlap\n", encoding="utf-8")
            sample = base / "clip.mkv"
            command = [str(ffmpeg), "-hide_banner", "-loglevel", "error", "-y", "-bitexact", "-f", "lavfi", "-i", "testsrc2=s=64x48:r=10:d=1", "-f", "lavfi", "-i",
                       "sine=f=440:d=1,aformat=channel_layouts=5.1", "-i", str(subtitle), "-map", "0:v", "-map", "1:a", "-map", "2", "-c:v", "mpeg4", "-c:a", "ac3",
                       "-c:s", "srt", "-metadata", "creation_time=2026-01-01T00:00:00Z", str(sample)]
            made = subprocess.run(command, env={"PATH": "/usr/bin:/bin"}, capture_output=True, text=True)
            self.assertEqual(made.returncode, 0, made.stderr)
            work = base / "work"
            probe = probe_module.build_probe(old, work)
            self.assertTrue(probe.is_file())
            keyword = {"external_subtitles": [], "audio_graphs": [{"name": "pan", "graph": "pan=stereo|FL<FL+FC|FR<FR+FC"}, {"name": "vol", "graph": "volume=0.5"}], "start_seconds": None, "audio_format": "f32le"}
            first = probe_module.run_probe(probe, old, sample, work, **keyword)
            second = probe_module.run_probe(probe, old, sample, work, **keyword)
            self.assertEqual(first, second)
            self.assertEqual(first["tracks"]["file-format"], "mkv")
            self.assertGreater(len(first["frames"]["plain"]), 10)
            self.assertGreater(len(first["frames"]["seek"]), 0)
            self.assertEqual(sorted(first["frames"]["filters"]), ["pan", "vol"])
            self.assertNotEqual(first["frames"]["filters"]["vol"], first["frames"]["plain"])
            self.assertTrue([line for line in first["framemd5Headers"]["plain"] if "5.1" in line], "encode mode must keep the 5.1 layout")
            self.assertEqual([cue[2] for cue in first["subtitles"]["emb1"]], ["first", "first\n中文 overlap", "中文 overlap"])
            self.assertEqual(os.path.realpath(first["identity"]["image"]), os.path.realpath(old / "mpv" / "build" / "libmpv.2.dylib"))
            # Nothing is left behind in the work folder but the program.
            self.assertEqual(sorted(path.name for path in work.iterdir()), ["mpv-probe"])
            # A graph that libmpv cannot build is an error and no result.
            with self.assertRaisesRegex(ProbeError, r"clip\.mkv: .*Audio filter"):
                probe_module.run_probe(probe, old, sample, work, external_subtitles=[], audio_graphs=[{"name": "bad", "graph": "nosuchfilter=x"}], start_seconds=None, audio_format="f32le")
            self.assertEqual(sorted(path.name for path in work.iterdir()), ["mpv-probe"], "a failed run must not leave its encode file behind")
            # Raw audio dumps: the same decode and graph chain as the frame runs, written as bare f32le samples, repeatable, no framemd5 file left over.
            dumps = base / "dumps"
            graphs = [{"name": "vol", "graph": "volume=0.5"}]
            first_raw = probe_module.run_probe_raw(probe, old, sample, dumps / "a", work, audio_graphs=graphs, start_seconds=0.5, audio_format="f32le")
            second_raw = probe_module.run_probe_raw(probe, old, sample, dumps / "b", work, audio_graphs=graphs, start_seconds=0.5, audio_format="f32le")
            for key in ("plain", "seek"):
                self.assertEqual(first_raw["runs"][key].read_bytes(), second_raw["runs"][key].read_bytes())
                self.assertGreater(len(first_raw["runs"][key].read_bytes()), 0)
                self.assertEqual(len(first_raw["runs"][key].read_bytes()) % 24, 0, "5.1 f32le frames are 24 bytes")
            self.assertEqual(first_raw["runs"]["filters"]["vol"].read_bytes(), second_raw["runs"]["filters"]["vol"].read_bytes())
            self.assertNotEqual(first_raw["runs"]["filters"]["vol"].read_bytes(), first_raw["runs"]["plain"].read_bytes())
            self.assertLess(len(first_raw["runs"]["seek"].read_bytes()), len(first_raw["runs"]["plain"].read_bytes()))
            shutil.rmtree(dumps)
            with self.assertRaisesRegex(ProbeError, r"clip\.mkv: .*Audio filter"):
                probe_module.run_probe_raw(probe, old, sample, dumps / "c", work, audio_graphs=[{"name": "bad", "graph": "nosuchfilter=x"}], start_seconds=None, audio_format="f32le")
            self.assertEqual(sorted(path.name for path in work.iterdir()), ["mpv-probe"])
            # The probe's own wall-clock limit (--limit, an alarm armed before the first phase, so it counts the whole process: libmpv start, the
            # load of the file, every seek) ends a run that does not finish and says so. The run below cannot finish whatever the machine speed:
            # the file is a named pipe that nothing ever writes to or closes, so libmpv waits for its first bytes for ever and only the limit ends it.
            pipe = base / "never-written.mkv"
            os.mkfifo(pipe)
            arguments = probe_module.build_arguments(probe, pipe, work, external_subtitles=[], audio_graphs=[], start_seconds=None, audio_format="f32le", limit_seconds=1)
            stalled = subprocess.run(arguments, env=probe_module.child_environment(old, work), capture_output=True, text=True, timeout=60)
            self.assertEqual(stalled.returncode, 124)
            with self.assertRaisesRegex(ProbeError, "timeout: wall-clock limit reached"):
                probe_module.parse_probe_output(stalled.stdout)
            # The other direction: a run that ends inside its limit (the default of 120 seconds, about a hundred times what this clip needs) is not reported.
            arguments = probe_module.build_arguments(probe, sample, work, external_subtitles=[], audio_graphs=[], start_seconds=None, audio_format="f32le")
            self.assertEqual(arguments[arguments.index("--limit") + 1], "120")
            finished = subprocess.run(arguments, env=probe_module.child_environment(old, work), capture_output=True, text=True, timeout=120)
            self.assertEqual(finished.returncode, 0, finished.stdout[-400:])
            self.assertNotIn("wall-clock limit", finished.stdout)
            self.assertIn('"type":"done"', finished.stdout)
            self.assertGreater(len(probe_module.parse_probe_output(finished.stdout)), 0)

if __name__ == "__main__":
    unittest.main()
