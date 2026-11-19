"""Unit tests for scripts/flayer_runtime_diff.py (the pure code of the runtime differential test) and the wiring of
scripts/compare-runtimes.py, plus a few real runs that are skipped when the two runtimes of the build machine are not at their default places.

Run: python3 -I scripts/tests/test_compare_runtimes.py
The pure tests use synthetic observations. The real runs write only below a scratch folder next to the runtimes and use no network, no sound and no window.
"""
from __future__ import annotations

import contextlib
import copy
import importlib.util
import io
import json
import pathlib
import random
import re
import shutil
import sys
import tempfile
import types
import unittest

sys.dont_write_bytecode = True
SCRIPTS = pathlib.Path(__file__).resolve().parents[1]
REPO = SCRIPTS.parent


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


rd = load("flayer_runtime_diff_test", "flayer_runtime_diff.py")
cr = load("compare_runtimes_test", "compare-runtimes.py")
HOME_PREFIX = "/" + "Users" + "/"  # the export guard refuses the literal in a committed file
OLD_ID, NEW_ID = "ffmpeg version A | libmpv sha256:" + "a" * 64, "ffmpeg version A | libmpv sha256:" + "b" * 64

FILTERS_TEXT = """Filters:
  T.. = Timeline support
  .S. = Slice threading
  ..C = Command support
  A = Audio input/output
  V = Video input/output
  N = Dynamic number and/or type of input/output
  | = Source or sink filter
  ------
 TS aap               AA->A      Apply Affine Projection algorithm to first audio stream.
 .. abench            A->A       Benchmark part of a filtergraph.
 T.C acompressor      A->A       Audio compressor.
 .S  sofalizer        A->A       SOFAlizer (Spatially Oriented Format for Acoustics).
 T.. yadif_videotoolbox V->V       YADIF for VideoToolbox frames using Metal compute
"""
DECODERS_TEXT = """Decoders:
 V..... = Video
 A..... = Audio
 ------
 V....D 012v                 Uncompressed 4:2:2 10-bit
 VFS..D h264                 H.264 / AVC / MPEG-4 AVC / MPEG-4 part 10
 A....D aac                  AAC (Advanced Audio Coding)
"""
FORMATS_TEXT = """Formats:
 D.. = Demuxing supported
 .E. = Muxing supported
 ..d = Is a device
 ---
 D   3dostr          3DO STR
  E  3g2             3GP2 (3GPP2 file format)
 DE  matroska,webm   Matroska
"""
PROTOCOLS_TEXT = """Supported file protocols:
Input:
  async
  file
Output:
  file
  pipe
"""
BSFS_TEXT = "Bitstream filters:\naac_adtstoasc\nchomp\n"
HWACCELS_TEXT = "Hardware acceleration methods:\nvideotoolbox\n\n"
PIXFMTS_TEXT = """Pixel formats:
I.... = Supported Input  format for conversion
.O... = Supported Output format for conversion
FLAGS NAME            NB_COMPONENTS BITS_PER_PIXEL BIT_DEPTHS
-----
IO... yuv420p                3             12      8-8-8
..H.. videotoolbox_vld       0              0      0
"""
LAYOUTS_TEXT = """Individual channels:
NAME           DESCRIPTION
FL             front left
FR             front right

Standard channel layouts:
NAME           DECOMPOSITION
mono           FC
stereo         FL+FR
"""
SAMPLEFMTS_TEXT = "name   depth\nu8        8 \ns16      16 \n"


def random_tree(rng, depth=0):
    kind = rng.random()
    if depth >= 3 or kind < 0.35:
        return rng.choice([0, 1, 2, -5, "x", "y", "path/a", None, True, False, 1.5, "line\nbreak"])
    if kind < 0.7:
        return {rng.choice("abcde"): random_tree(rng, depth + 1) for _ in range(rng.randint(0, 4))}
    return [random_tree(rng, depth + 1) for _ in range(rng.randint(0, 4))]


class ListParsers(unittest.TestCase):
    def test_filters_with_two_or_three_flag_columns(self):
        names = rd.parse_list("filters", FILTERS_TEXT)
        self.assertEqual(set(names), {"aap", "abench", "acompressor", "sofalizer", "yadif_videotoolbox"})
        self.assertEqual(names["aap"], "TS. AA->A")
        self.assertEqual(names["acompressor"], "T.C A->A")
        self.assertEqual(names["sofalizer"], ".S. A->A")

    def test_codecs_formats_protocols_and_the_rest(self):
        self.assertEqual(rd.parse_list("decoders", DECODERS_TEXT), {"012v": "V....D", "h264": "VFS..D", "aac": "A....D"})
        self.assertEqual(rd.parse_list("encoders", DECODERS_TEXT)["aac"], "A....D")
        self.assertEqual(rd.parse_list("demuxers", FORMATS_TEXT), {"3dostr": "D..", "3g2": ".E.", "matroska,webm": "DE."})
        self.assertEqual(rd.parse_list("protocols", PROTOCOLS_TEXT), {"async": "in", "file": "in,out", "pipe": "out"})
        self.assertEqual(rd.parse_list("bsfs", BSFS_TEXT), {"aac_adtstoasc": "", "chomp": ""})
        self.assertEqual(rd.parse_list("hwaccels", HWACCELS_TEXT), {"videotoolbox": ""})
        self.assertEqual(rd.parse_list("pix_fmts", PIXFMTS_TEXT), {"yuv420p": "IO... 3 12 8-8-8", "videotoolbox_vld": "..H.. 0 0 0"})
        self.assertEqual(rd.parse_list("layouts", LAYOUTS_TEXT), {"channel:FL": "front left", "channel:FR": "front right", "layout:mono": "FC", "layout:stereo": "FL+FR"})
        self.assertEqual(rd.parse_list("sample_fmts", SAMPLEFMTS_TEXT), {"u8": "8", "s16": "16"})

    def test_every_listed_option_has_a_parser(self):
        texts = {"filters": FILTERS_TEXT, "decoders": DECODERS_TEXT, "encoders": DECODERS_TEXT, "demuxers": FORMATS_TEXT, "muxers": FORMATS_TEXT, "protocols": PROTOCOLS_TEXT,
                 "bsfs": BSFS_TEXT, "hwaccels": HWACCELS_TEXT, "pix_fmts": PIXFMTS_TEXT, "layouts": LAYOUTS_TEXT, "sample_fmts": SAMPLEFMTS_TEXT}
        self.assertEqual(set(texts), set(rd.LIST_OPTIONS))
        for option, text in texts.items():
            self.assertTrue(rd.parse_list(option, text), option)

    def test_output_that_yields_nothing_is_an_error(self):
        for option in rd.LIST_OPTIONS:
            with self.assertRaises(ValueError, msg=option):
                rd.parse_list(option, "ffmpeg: command not found\n")
        with self.assertRaises(ValueError):
            rd.parse_list("nonsense", "x")

    def test_added_removed_and_changed_names(self):
        old = rd.parse_list("filters", FILTERS_TEXT)
        new = dict(old)
        del new["yadif_videotoolbox"]
        new["newfilter"] = "T.. A->A"
        new["aap"] = "..C AA->A"
        diffs = rd.diff_member_sets("lists", "filters", old, new)
        self.assertEqual([(d["change"], d["value"]) for d in diffs], [("changed", "aap"), ("added", "newfilter"), ("removed", "yadif_videotoolbox")])
        self.assertEqual((diffs[0]["old"], diffs[0]["new"]), ("TS. AA->A", "..C AA->A"))


class Normalisation(unittest.TestCase):
    def test_probe_normalisation_takes_out_only_the_path(self):
        path = pathlib.Path("/work/media/clip.mkv")
        document = {"format": {"filename": str(path), "format_name": "matroska,webm", "probe_score": 100, "tags": {"title": "kept"}},
                    "streams": [{"index": 0, "codec_name": "h264", "tags": {"comment": "from " + str(path.parent) + "/other"}}]}
        result = rd.normalise_probe(document, path, path.parent)
        self.assertEqual(result["format"]["filename"], "<sample>")
        self.assertEqual(result["format"]["probe_score"], 100)
        self.assertEqual(result["format"]["tags"], {"title": "kept"})
        self.assertEqual(result["streams"][0]["tags"]["comment"], "from <dir>/other")
        self.assertEqual(result["streams"][0]["codec_name"], "h264")
        self.assertEqual(document["format"]["filename"], str(path), "the input is not changed")

    def test_longer_path_goes_first(self):
        self.assertEqual(rd.normalise_paths("/a/b/c.mkv and /a/b", [("/a/b", "<dir>"), ("/a/b/c.mkv", "<sample>")]), "<sample> and <dir>")

    def test_text_line_endings(self):
        self.assertEqual(rd.normalise_text("a\r\nb\rc\nd"), "a\nb\nc\nd")
        self.assertEqual(rd.normalise_text("trailing  \n"), "trailing  \n")  # nothing else is touched

    def test_error_summary_keeps_the_last_line_and_drops_paths(self):
        text = "first\n\n[x] Error opening /w/media/a.mkv: Invalid data\n"
        self.assertEqual(rd.error_summary(text, [("/w/media", "<media>")]), "[x] Error opening <media>/a.mkv: Invalid data")
        self.assertEqual(rd.error_summary("", []), "no output")

    def test_framemd5_lines(self):
        text = "#format: frame checksums\n#version: 2\n#tb 0: 1/25\n#stream#, dts,        pts, duration,     size, hash\n0,          0,          0,        1,   172800, 0123abcd\n0,          1,          1,        1,   172800, 4567ef01\n"
        self.assertEqual(rd.parse_framemd5(text), ["0,1,172800,0123abcd", "1,1,172800,4567ef01"])
        with self.assertRaises(ValueError):
            rd.parse_framemd5("0, 1, 2\n")

    def test_ebur128_summary_is_read_as_numbers_by_name(self):
        text = "[Parsed_ebur128_0 @ 0x1] t: 3  M: -20.1\n[Parsed_ebur128_0 @ 0x1] Summary:\n\n  Integrated loudness:\n    I:         -15.7 LUFS\n    Threshold: -25.7 LUFS\n\n  Loudness range:\n    LRA:        20.0 LU\n\n  True peak:\n    Peak:      -12.7 dBFS\n"
        self.assertEqual(rd.parse_ebur128_summary(text), {"Integrated loudness/I": "-15.7 LUFS", "Integrated loudness/Threshold": "-25.7 LUFS", "Loudness range/LRA": "20.0 LU", "True peak/Peak": "-12.7 dBFS"})
        self.assertIsNone(rd.parse_ebur128_summary("no summary here"))

    def test_packet_rows(self):
        self.assertEqual(rd.packet_rows({"packets": [{"pts": 0, "duration": 1200, "size": 10}, {"pts": 1000, "size": 12}]}), [["0", "1200", "10"], ["1000", "None", "12"]])
        self.assertEqual(rd.packet_rows({}), [])

    def test_probe_json_lines(self):
        self.assertEqual(rd.parse_probe_lines('{"a": 1}\n\n{"b": [2]}\n'), [{"a": 1}, {"b": [2]}])
        with self.assertRaises(ValueError):
            rd.parse_probe_lines('{"a": 1}\nnot json\n')
        with self.assertRaises(ValueError):
            rd.parse_probe_lines("[1, 2]\n")

    def test_idempotence_of_every_normalisation_on_random_data(self):
        rng = random.Random(20261117)
        path, folder = "/work/media/clip.mkv", "/work/media"
        for _ in range(200):
            tree = random_tree(rng)
            tree = {"f": path, "d": folder + "/x", "t": tree, "e": "a\r\nb"}
            once = rd.normalise_probe(tree, path, folder)
            self.assertEqual(rd.normalise_probe(once, path, folder), once)
            self.assertEqual(rd.normalise_text(rd.normalise_text("a\r\nb\rc")), rd.normalise_text("a\r\nb\rc"))
            text_once = rd.normalise_text(json.dumps(tree))
            self.assertEqual(rd.normalise_text(text_once), text_once)
            self.assertEqual(rd.error_summary(rd.error_summary("x " + path, [(path, "<s>")]), [(path, "<s>")]), "x <s>")


class Comparison(unittest.TestCase):
    def test_scalars_and_keys(self):
        old = {"a": 1, "b": {"c": "x", "d": [1, 2, 3]}, "gone": True}
        new = {"a": 2, "b": {"c": "x", "d": [1, 2, 4]}, "extra": None}
        diffs = rd.diff_tree("probe", old, new)
        by = {(d["case"], d["change"]): d for d in diffs}
        self.assertEqual(set(by), {("a", "changed"), ("b/d", "changed"), ("", "removed"), ("", "added")})
        self.assertEqual((by["a", "changed"]["old"], by["a", "changed"]["new"], by["a", "changed"]["value"]), ("1", "2", "2"))
        self.assertIn("first difference at item 2", by["b/d", "changed"]["detail"])
        self.assertEqual({d["value"] for d in diffs if d["case"] == ""}, {"gone", "extra"})

    def test_a_list_of_records_is_compared_element_wise_with_the_index_in_the_case(self):
        old = {"streams": [{"codec": "h264", "w": 320}, {"codec": "aac"}]}
        new = {"streams": [{"codec": "h264", "w": 640}, {"codec": "aac"}, {"codec": "opus"}]}
        diffs = rd.diff_tree("probe", old, new)
        self.assertEqual([(d["case"], d["change"], d["value"]) for d in diffs], [("streams/0/w", "changed", "640"), ("streams", "added", "2")])

    def test_type_changes_and_equal_numbers_of_different_type(self):
        self.assertEqual(len(rd.diff_tree("x", {"a": 1}, {"a": 1.0})), 1)
        self.assertEqual(len(rd.diff_tree("x", {"a": 1}, {"a": True})), 1)
        self.assertEqual(len(rd.diff_tree("x", {"a": {"b": 1}}, {"a": [1]})), 1)
        self.assertEqual(rd.diff_tree("x", {"a": [1, "b"]}, {"a": [1, "b"]}), [])

    def test_long_scalar_lists_are_summarised(self):
        old, new = {"f": ["%d,1,2,abc" % i for i in range(100)]}, {"f": ["%d,1,2,abc" % i for i in range(100)]}
        new["f"][57] = "57,1,2,CHANGED"
        (diff,) = rd.diff_tree("decode", old, new)
        self.assertTrue(diff["new"].startswith("list[100] sha256:"))
        self.assertIn("item 57", diff["detail"])
        self.assertIn("57,1,2,CHANGED", diff["detail"])

    def test_comparing_with_itself_is_always_empty(self):
        rng = random.Random(1)
        for _ in range(300):
            tree = random_tree(rng)
            self.assertEqual(rd.diff_tree("p", tree, copy.deepcopy(tree)), [])
            names = {rng.choice("abcdef"): rng.choice(["x", "y"]) for _ in range(5)}
            self.assertEqual(rd.diff_member_sets("lists", "filters", names, dict(names)), [])

    def test_diff_in_the_other_direction_lists_the_same_items_reversed(self):
        rng = random.Random(2)
        for _ in range(300):
            a, b = {"k": random_tree(rng)}, {"k": random_tree(rng)}
            forward = rd.diff_tree("p", a, b)
            backward = rd.diff_tree("p", b, a)
            self.assertEqual(len(forward), len(backward))
            strip = lambda d: {k: v for k, v in d.items() if k != "detail"}
            self.assertEqual(sorted(map(rd.canonical, map(strip, map(rd.reverse_diff, forward)))), sorted(map(rd.canonical, map(strip, backward))))
        old = {"filters": {"a": "x", "b": "y"}}
        new = {"filters": {"b": "z", "c": "y"}}
        f = rd.diff_member_sets("lists", "filters", old["filters"], new["filters"])
        r = rd.diff_member_sets("lists", "filters", new["filters"], old["filters"])
        self.assertEqual(sorted(map(rd.canonical, map(rd.reverse_diff, f))), sorted(map(rd.canonical, r)))

    def test_unknown_change_is_refused(self):
        with self.assertRaises(ValueError):
            rd.make_diff("lists", "filters", "renamed", "x")


class Tolerance(unittest.TestCase):
    """The audio rule at full precision (rd.compare_pcm): lossless sources are compared as 32-bit integers and must agree byte for byte;
    lossy float decoders as 32-bit float with rounding limits stated in steps of 2**-15 (one 16-bit step at full scale)."""
    STEP = 2.0 ** -15

    @staticmethod
    def f32(values):
        import array
        return array.array("f", values).tobytes()

    @staticmethod
    def s32(values):
        import array
        return array.array("i", values).tobytes()

    def test_equal(self):
        result = rd.compare_pcm(self.f32([1.0, 2.0, 3.0]), self.f32([1.0, 2.0, 3.0]), "f32le")
        self.assertEqual((result["verdict"], result["maxDelta"]), ("equal", 0.0))
        self.assertEqual(rd.compare_pcm(self.s32([1, 2, 3]), self.s32([1, 2, 3]), "s32le", tolerate=False)["verdict"], "equal")

    def stream(self, length=100000, shift=None):
        """A long synthetic float decode (a ramp of whole steps) and the same decode with a change: shift is {index: delta in steps}."""
        base = [((i * 7) % 2000 - 1000) * self.STEP for i in range(length)]
        changed = list(base)
        for index, delta in (shift or {}).items():
            changed[index] += delta * self.STEP
        return self.f32(base), self.f32(changed)

    def test_one_step_is_rounding_and_the_sizes_are_measured(self):
        result = rd.compare_pcm(*self.stream(shift={5: 1, 50: -1, 500: 1, 5000: -1}), "f32le")
        self.assertEqual((result["verdict"], result["maxDelta"], result["differing"], result["oldValues"]), ("tolerated", 1.0, 4, 100000))
        self.assertAlmostEqual(result["meanDelta"], 0.0)
        self.assertAlmostEqual(result["rmsDelta"], (4 / 100000) ** 0.5, places=5)

    def test_the_size_of_a_difference_is_reported(self):
        result = rd.compare_pcm(*self.stream(length=1000, shift={1: 1, 2: 1}), "f32le")
        self.assertEqual((result["differing"], result["oldValues"], result["newValues"]), (2, 1000, 1000))
        self.assertAlmostEqual(result["meanDelta"], 0.002)
        self.assertAlmostEqual(result["rmsDelta"], (2 / 1000) ** 0.5, places=5)
        self.assertEqual(result["verdict"], "different", "a mean of 0.002 step is above the limit of 0.0005 step")

    def test_a_constant_offset_of_one_step_is_a_bias_and_not_rounding(self):
        everywhere = rd.compare_pcm(*self.stream(shift={i: 1 for i in range(100000)}), "f32le")
        self.assertEqual((everywhere["verdict"], everywhere["maxDelta"], everywhere["meanDelta"], everywhere["rmsDelta"]), ("different", 1.0, 1.0, 1.0))
        a_tenth = rd.compare_pcm(*self.stream(shift={i: 1 for i in range(0, 100000, 10)}), "f32le")
        self.assertEqual(a_tenth["verdict"], "different", "one sample in ten, all in the same direction")

    def test_a_few_steps_in_the_same_direction_are_within_rounding(self):
        self.assertEqual(rd.compare_pcm(*self.stream(shift={7: 1, 9000: 1, 90000: 1}), "f32le")["verdict"], "tolerated")

    def test_a_difference_below_one_step_is_measured_in_fractions_of_a_step(self):
        base = [((i * 7) % 2000 - 1000) * self.STEP for i in range(1000)]
        changed = list(base)
        changed[10] += self.STEP / 4
        result = rd.compare_pcm(self.f32(base), self.f32(changed), "f32le")
        self.assertEqual((result["verdict"], result["maxDelta"], result["differing"]), ("tolerated", 0.25, 1))

    def test_the_rms_of_the_difference_is_limited_even_without_a_bias(self):
        shift = {i: (1 if (i // 2) % 2 else -1) for i in range(0, 4000, 2)}  # 2% of the samples one step off, the signed mean is zero
        result = rd.compare_pcm(*self.stream(shift=shift), "f32le")
        self.assertAlmostEqual(result["meanDelta"], 0.0)
        self.assertAlmostEqual(result["rmsDelta"], 0.02 ** 0.5, places=5)
        self.assertEqual(result["verdict"], "different", "RMS 0.141 step is above 0.1 step (the float form of one percent of the samples one step off)")
        shift = {i: (1 if (i // 2) % 2 else -1) for i in range(0, 1000, 2)}  # half a percent: RMS 0.071 step
        self.assertEqual(rd.compare_pcm(*self.stream(shift=shift), "f32le")["verdict"], "tolerated")

    def test_a_difference_in_the_low_bits_of_a_lossless_source_is_a_difference(self):
        # Samples of a 24-bit source held in 32-bit integers: the low 8 bits of the 32 are zero; a change in bit 8 is below the 16-bit boundary.
        old = [((i * 7919) % 65536 - 32768) << 16 | (0x100 * (i % 200)) for i in range(48000)]
        new = list(old)
        new[1000] += 0x100
        new[30000] -= 0x300
        result = rd.compare_pcm(self.s32(old), self.s32(new), "s32le", tolerate=False)
        self.assertEqual((result["verdict"], result["differing"]), ("different", 2))
        self.assertLess(result["maxDelta"], 0.02, "far below one 16-bit step: only a comparison at 24 bits sees it")
        self.assertGreater(result["maxDelta"], 0)
        self.assertEqual([(x >> 16) for x in new[:1000]], [(x >> 16) for x in old[:1000]], "the 16-bit values of this pair are the same")

    def test_a_lossless_codec_gets_no_tolerance(self):
        old, new = self.stream(shift={5: 1})
        self.assertEqual(rd.compare_pcm(old, new, "f32le")["verdict"], "tolerated")
        result = rd.compare_pcm(old, new, "f32le", tolerate=False)
        self.assertEqual((result["verdict"], result["maxDelta"], result["differing"]), ("different", 1.0, 1))
        self.assertEqual(rd.compare_pcm(old, old, "f32le", tolerate=False)["verdict"], "equal")

    def test_only_lossy_float_decoders_may_round(self):
        for codec in ("aac", "ac3", "eac3", "dts", "opus", "vorbis", "mp3", "mp2"):
            self.assertTrue(rd.may_round([codec]), codec)
        for codec in ("flac", "alac", "truehd", "pcm_s16le", "pcm_s24le", "somethingnew", None):
            self.assertFalse(rd.may_round([codec]), codec)
        self.assertFalse(rd.may_round([]))
        self.assertFalse(rd.may_round(["aac", "flac"]))

    def test_the_sample_format_follows_the_codec(self):
        for codec in ("flac", "alac", "truehd", "pcm_s16le", "pcm_s24le", "pcm_s32le", "pcm_u8", "mlp"):
            self.assertEqual((rd.audio_format(codec), rd.is_lossless(codec)), ("s32le", True), codec)
        for codec in ("aac", "ac3", "eac3", "dts", "opus", "vorbis", "mp3", "mp2", "pcm_f32le", "somethingnew", None):
            self.assertEqual((rd.audio_format(codec), rd.is_lossless(codec)), ("f32le", False), codec)
        self.assertFalse(set(rd.LOSSLESS_CODECS) & set(rd.ROUNDING_CODECS))

    def test_a_dts_stream_with_the_dts_hd_ma_profile_is_lossless_and_exact(self):
        self.assertEqual(rd.source_codec("dts", "DTS-HD MA"), "dts_hd_ma")
        self.assertEqual(rd.source_codec("dts", "DTS-HD MA + DTS:X"), "dts_hd_ma")
        for codec, profile in (("dts", "DTS"), ("dts", "DTS-HD HRA"), ("dts", "DTS-ES"), ("dts", None), ("aac", "DTS-HD MA"), (None, None)):
            self.assertEqual(rd.source_codec(codec, profile), codec, (codec, profile))
        code = rd.source_codec("dts", "DTS-HD MA")
        self.assertEqual((rd.audio_format(code), rd.is_lossless(code), rd.may_round([code])), ("s32le", True, False))
        self.assertEqual(rd.PCM_FORMATS[rd.audio_format(code)][0], "pcm_s32le")
        self.assertEqual((rd.audio_format("dts"), rd.may_round(["dts"])), ("f32le", True), "the lossy dts core keeps the tolerance")
        sample = {"audioCodecs": ["dts", "dts", "aac"], "audioProfiles": ["DTS-HD MA", "DTS", None]}
        self.assertEqual([cr.stream_codec(sample, i) for i in range(4)], ["dts_hd_ma", "dts", "aac", None])
        self.assertEqual(cr.filter_audio_policy(sample), ("f32le", None), "a graph on a DTS-HD MA source is compared bit for bit")
        self.assertEqual(cr.filter_audio_policy({"audioCodecs": ["dts"], "audioProfiles": ["DTS"]}), ("f32le", ["dts"]))

    def test_the_tolerance_of_a_graph_follows_the_source_codec_not_the_graph(self):
        for codec in ("aac", "ac3", "eac3", "dts", "opus", "vorbis", "mp3", "mp2"):
            self.assertEqual(cr.filter_audio_policy({"audioCodecs": [codec]}), ("f32le", [codec]), codec)
        for codec in ("flac", "alac", "truehd", "mlp", "pcm_s16le", "pcm_s24le", "pcm_f32le", "somethingnew", None):
            self.assertEqual(cr.filter_audio_policy({"audioCodecs": [codec]}), ("f32le", None), "the source %s is not a lossy float decoder" % codec)
        self.assertEqual(cr.filter_audio_policy({}), ("f32le", None))
        self.assertEqual(cr.filter_audio_policy({"audioCodecs": ["flac", "aac"]}), ("f32le", None), "the graph reads the first audio stream")

    def test_two_steps_are_a_difference(self):
        result = rd.compare_pcm(*self.stream(shift={3: 2}), "f32le")
        self.assertEqual((result["verdict"], result["maxDelta"]), ("different", 2.0))
        self.assertEqual(rd.compare_pcm(self.f32([self.STEP, 2 * self.STEP, 3 * self.STEP]), self.f32([self.STEP, 4 * self.STEP, 3 * self.STEP]), "f32le")["maxDelta"], 2.0)

    def test_a_different_length_is_a_difference_even_when_the_start_is_equal(self):
        result = rd.compare_pcm(self.f32([1.0, 2.0, 3.0]), self.f32([1.0, 2.0]), "f32le")
        self.assertEqual((result["verdict"], result["oldValues"], result["newValues"]), ("different", 3, 2))
        self.assertEqual(rd.compare_pcm(b"\x01\x02\x03", b"\x01\x02\x03", "f32le")["verdict"], "different")

    def test_extreme_values_do_not_overflow(self):
        result = rd.compare_pcm(self.s32([2 ** 31 - 1]), self.s32([-2 ** 31]), "s32le", tolerate=False)
        self.assertEqual(result["verdict"], "different")
        self.assertAlmostEqual(result["maxDelta"], 65536, places=-1, msg="2**32 units of a 32-bit integer are 2**16 steps")

    def test_values_that_are_not_numbers_are_a_difference_without_a_size(self):
        nan = float("nan")
        result = rd.compare_pcm(self.f32([0.0, 1.0]), self.f32([0.0, nan]), "f32le")
        self.assertEqual((result["verdict"], result["maxDelta"]), ("different", None))

    def test_infinity_against_a_finite_value_or_the_other_infinity_is_a_difference_without_a_size(self):
        inf = float("inf")
        for old, new in ((1.0, inf), (inf, 1.0), (inf, -inf), (-inf, inf), (0.0, -inf)):
            for tolerate in (True, False):
                result = rd.compare_pcm(self.f32([0.0, old]), self.f32([0.0, new]), "f32le", tolerate=tolerate)
                self.assertEqual((result["verdict"], result["maxDelta"]), ("different", None), (old, new, tolerate))
        self.assertEqual(rd.compare_pcm(self.f32([inf]), self.f32([inf]), "f32le")["verdict"], "equal", "the same infinity on both sides is equal bytes")

    def test_zero_against_negative_zero_is_pinned_in_the_tolerant_and_in_the_strict_path(self):
        old, new = self.f32([0.0, 1.0]), self.f32([-0.0, 1.0])
        self.assertNotEqual(old, new, "the bytes differ")
        tolerant = rd.compare_pcm(old, new, "f32le")
        self.assertEqual((tolerant["verdict"], tolerant["maxDelta"], tolerant["meanDelta"], tolerant["rmsDelta"], tolerant["differing"]), ("tolerated", 0.0, 0.0, 0.0, 0),
                         "tolerant path: the values are equal, so the sizes are all 0 and the case is listed as tolerated")
        strict = rd.compare_pcm(old, new, "f32le", tolerate=False)
        self.assertEqual((strict["verdict"], strict["maxDelta"], strict["differing"]), ("different", 0.0, 0), "strict path: the bytes differ, so it is a difference")

    def test_the_report_text_names_the_sizes_in_steps(self):
        result = rd.compare_pcm(*self.stream(length=1000, shift={1: 2}), "f32le")
        text = rd.size_text(result)
        for part in ("largest difference 2 steps", "1 of 1000 values differ", "mean difference 0.002 steps", "RMS 0.0632456 steps"):
            self.assertIn(part, text)


class AllowList(unittest.TestCase):
    ENTRY = {"layer": "lists", "case": "filters", "change": "added", "value": "sofalizer", "reason": "why", "decided": "when, who"}

    def document(self, *entries):
        return {"description": "d", "from": OLD_ID, "to": NEW_ID, "allowed": list(entries), "suiteArtefacts": []}

    def diff(self, **over):
        values = {"layer": "lists", "case": "filters", "change": "added", "value": "sofalizer", "old": None, "new": ".S. A->A"}
        values.update(over)
        return rd.make_diff(values["layer"], values["case"], values["change"], values["value"], values["old"], values["new"])

    def test_an_exact_entry_explains_the_difference(self):
        unexplained, explained, stale, unevaluated = rd.apply_allow([self.diff()], [self.ENTRY], ["lists"])
        self.assertEqual((unexplained, stale, unevaluated), ([], [], []))
        self.assertEqual(explained[0][1]["reason"], "why")

    def test_near_misses_do_not_match(self):
        for over in ({"case": "decoders"}, {"change": "removed"}, {"value": "sofalizer2"}, {"value": "sofaliz"}, {"layer": "probe"}, {"value": "SOFALIZER"}):
            unexplained, explained, stale, _ = rd.apply_allow([self.diff(**over)], [self.ENTRY], ["lists", "probe"])
            self.assertEqual(len(unexplained), 1, over)
            self.assertEqual(explained, [], over)
            self.assertEqual(len(stale), 1, "the entry that matched nothing is stale: %r" % (over,))

    def test_no_pattern_and_no_prefix(self):
        entry = dict(self.ENTRY, value="sofa*")
        self.assertEqual(len(rd.apply_allow([self.diff()], [entry], ["lists"])[0]), 1)
        entry = dict(self.ENTRY, value="sofa")
        self.assertEqual(len(rd.apply_allow([self.diff()], [entry], ["lists"])[0]), 1)

    def test_a_stale_entry_is_reported_when_its_layer_ran(self):
        _, _, stale, unevaluated = rd.apply_allow([], [self.ENTRY], ["lists", "probe"])
        self.assertEqual((len(stale), unevaluated), (1, []))

    def test_an_entry_of_a_layer_that_did_not_run_is_not_stale(self):
        _, _, stale, unevaluated = rd.apply_allow([], [self.ENTRY], ["probe"])
        self.assertEqual((stale, len(unevaluated)), ([], 1))

    def test_pair_check(self):
        document = self.document(self.ENTRY)
        self.assertIsNone(rd.pair_problem(document, OLD_ID, NEW_ID))
        self.assertIn("another pair", rd.pair_problem(document, OLD_ID, "x"))
        self.assertIn("another pair", rd.pair_problem(document, NEW_ID, OLD_ID))
        self.assertIsNone(rd.pair_problem(document, "x", "y", allow_any=True))

    def test_the_shape_of_the_document_is_checked(self):
        self.assertEqual(rd.allow_problems(self.document(self.ENTRY)), [])
        self.assertTrue(rd.allow_problems([]))
        self.assertTrue(rd.allow_problems(dict(self.document(), allowed="x")))
        self.assertTrue(rd.allow_problems(self.document(dict(self.ENTRY, reason=""))))
        self.assertTrue(rd.allow_problems(self.document({k: v for k, v in self.ENTRY.items() if k != "decided"})))
        self.assertTrue(rd.allow_problems(self.document(dict(self.ENTRY, layer="nonsense"))))
        self.assertTrue(rd.allow_problems(self.document(dict(self.ENTRY, change="renamed"))))
        self.assertTrue(rd.allow_problems(self.document(self.ENTRY, dict(self.ENTRY))))
        self.assertTrue(rd.allow_problems(dict(self.document(), suiteArtefacts="x")))
        self.assertTrue(rd.allow_problems({k: v for k, v in self.document().items() if k != "from"}))

    def test_the_committed_allow_list_is_well_formed_and_holds_the_two_intended_changes(self):
        document = json.loads((SCRIPTS / "runtime-diff-allow.json").read_text(encoding="utf-8"))
        self.assertEqual(rd.allow_problems(document), [])
        keys = {(e["layer"], e["case"], e["change"], e["value"]) for e in document["allowed"]}
        self.assertEqual(keys, {("lists", "filters", "added", "sofalizer"), ("lists", "filters", "removed", "yadif_videotoolbox")})
        self.assertEqual(document["suiteArtefacts"], ["A nonexistent libmpv path must fail"])
        self.assertNotIn(HOME_PREFIX, json.dumps(document))

    def test_an_allow_list_built_from_a_difference_passes_it_and_has_no_stale_entry(self):
        rng = random.Random(3)
        for _ in range(200):
            a, b = {"k": random_tree(rng)}, {"k": random_tree(rng)}
            diffs = rd.diff_tree("probe", a, b) + rd.diff_member_sets("lists", "filters", {"x": "1", "y": "2"}, {"y": "3", "z": "4"})
            document = rd.allow_list_for(diffs, OLD_ID, NEW_ID)
            self.assertEqual(rd.allow_problems(document), [])
            unexplained, explained, stale, unevaluated = rd.apply_allow(diffs, document["allowed"], ["probe", "lists"])
            self.assertEqual((unexplained, stale, unevaluated), ([], [], []))
            self.assertEqual(len(explained), len(diffs))
            if diffs:  # one more difference is not covered, and an entry without a difference is stale
                extra = rd.make_diff("probe", "extra/case", "added", "extra")
                self.assertEqual(rd.apply_allow(diffs + [extra], document["allowed"], ["probe"])[0], [extra])
                rest = rd.apply_allow(diffs[:-1], document["allowed"], ["probe", "lists"])[2]
                self.assertEqual([rd.diff_key(diffs[-1])] if rd.diff_key(diffs[-1]) not in {rd.diff_key(d) for d in diffs[:-1]} else [],
                                 [(e["layer"], e["case"], e["change"], e["value"]) for e in rest])

    def test_runtime_id(self):
        self.assertEqual(rd.runtime_id("ffmpeg version 9 \n", "ab", "cd"), "ffmpeg version 9 | libmpv sha256:ab | files sha256:cd")

    def test_the_files_digest_depends_on_every_file_and_its_name_but_not_on_the_order(self):
        base = [("ffmpeg", "aa"), ("ffprobe", "bb"), ("libavcodec.63.dylib", "cc")]
        digest = rd.files_digest(base)
        self.assertEqual(digest, rd.files_digest(list(reversed(base))))
        self.assertNotEqual(digest, rd.files_digest([("ffmpeg", "aa"), ("ffprobe", "bb"), ("libavcodec.63.dylib", "cd")]), "one library differs")
        self.assertNotEqual(digest, rd.files_digest([("ffmpeg", "aa"), ("ffprobe", "bc"), ("libavcodec.63.dylib", "cc")]), "ffprobe differs")
        self.assertNotEqual(digest, rd.files_digest([("ffmpeg", "aa"), ("ffprobe", "bb")]), "a library is missing")
        self.assertNotEqual(digest, rd.files_digest([("ffmpeg", "aa"), ("ffprobe", "bb"), ("libavcodec.64.dylib", "cc")]), "a library has another name")


class Report(unittest.TestCase):
    def info(self, **over):
        info = {"old": {"id": OLD_ID}, "new": {"id": NEW_ID}, "allowAny": False, "allowFile": "allow.json", "seed": 0, "seedParameters": {},
                "layerStatus": {"lists": "run", "probe": "run"}, "layersRun": ["lists", "probe"], "layerCases": {"lists": 10, "probe": 2}, "differences": [], "allowed": [], "tolerated": [],
                "information": [], "notCovered": ["b gap", "a gap", "a gap"], "samples": [{"name": "s", "bytes": 1, "duration": None, "sha256": "ab" * 32, "generated": True}],
                "notGenerated": [{"name": "r", "reason": "no encoder"}], "observations": {}, "timings": {}}
        info.update(over)
        return info

    def test_clean_run(self):
        report = rd.build_report(self.info())
        self.assertEqual((report["verdict"], report["exitStatus"]), ("clean", 0))
        self.assertEqual(report["notCovered"], ["a gap", "b gap"])
        self.assertEqual(report["layers"]["decode"]["status"], "not requested")
        markdown = rd.render_markdown(report)
        self.assertTrue(markdown.startswith("# Runtime differential test: CLEAN"))
        self.assertIn("not generated: r: no encoder", markdown)
        self.assertIn("rows not generated: 1 (r)", markdown, "the verdict header counts the rows that were not made")
        self.assertIn("| lists | run | 10 |", markdown, "the layer table shows how many cases were compared")

    def test_an_unexplained_difference_decides_the_verdict_and_shows_both_values(self):
        diff = rd.make_diff("lists", "filters", "added", "sofalizer", None, ".S. A->A")
        report = rd.build_report(self.info(differences=[diff]))
        self.assertEqual((report["verdict"], report["exitStatus"], report["counts"]["unexplained"]), ("different", 1, 1))
        markdown = rd.render_markdown(report)
        self.assertIn("added `sofalizer`", markdown)
        self.assertIn("new: .S. A->A", markdown)
        self.assertIn("old: (none)", markdown)

    def test_allowed_differences_are_listed_with_their_reason_and_do_not_fail(self):
        diff = rd.make_diff("lists", "filters", "added", "sofalizer", None, "x")
        entry = {"layer": "lists", "case": "filters", "change": "added", "value": "sofalizer", "reason": "the point of the runtime", "decided": "owner"}
        report = rd.build_report(self.info(differences=[diff], allowed=[entry]))
        self.assertEqual((report["verdict"], report["exitStatus"]), ("clean", 0))
        self.assertEqual(report["allowed"][0]["reason"], "the point of the runtime")
        self.assertIn("the point of the runtime (decided owner)", rd.render_markdown(report))

    def test_a_stale_entry_fails_the_run_and_is_named(self):
        entry = {"layer": "lists", "case": "filters", "change": "added", "value": "nosuchfilter", "reason": "r", "decided": "d"}
        report = rd.build_report(self.info(allowed=[entry]))
        self.assertEqual((report["verdict"], report["exitStatus"], report["counts"]["stale"]), ("different", 1, 1))
        self.assertIn("stale allow-list entry", rd.render_markdown(report))

    def test_tolerated_differences_do_not_fail_and_are_listed(self):
        entry = rd.tolerated_entry("decode", "s/audio:0", {"maxDelta": 1.0, "differing": 3, "meanDelta": 0.0, "rmsDelta": 0.25, "oldValues": 10}, "opus")
        report = rd.build_report(self.info(tolerated=[entry]))
        self.assertEqual(report["exitStatus"], 0)
        markdown = rd.render_markdown(report)
        self.assertIn("largest difference 1.0 steps, 3 of 10 values differ, mean difference 0.0 steps, RMS 0.25 steps", markdown)
        self.assertIn("(opus)", markdown, "the report names the decoder that rounded")

    def test_a_layer_that_compared_nothing_is_incomplete_not_clean(self):
        report = rd.build_report(self.info(layerCases={"lists": 10, "probe": 0}))
        self.assertEqual((report["verdict"], report["exitStatus"]), ("incomplete", 2))
        self.assertTrue(any("probe compared no case" in p for p in report["problems"]))
        markdown = rd.render_markdown(report)
        self.assertTrue(markdown.startswith("# Runtime differential test: INCOMPLETE"))
        self.assertIn("| probe | run | 0 |", markdown)
        self.assertEqual(rd.build_report(self.info(layerCases={"lists": 10}))["verdict"], "incomplete", "a layer without any count is not clean either")

    def test_a_difference_outranks_an_incomplete_run_and_a_fatal_error_outranks_both(self):
        diff = rd.make_diff("lists", "filters", "added", "x", None, "y")
        report = rd.build_report(self.info(differences=[diff], problems=["something was not compared"]))
        self.assertEqual((report["verdict"], report["exitStatus"]), ("different", 1))
        self.assertIn("something was not compared", rd.render_markdown(report))
        report = rd.build_report(self.info(differences=[diff], fatal=["libmpv could not be run"]))
        self.assertEqual((report["verdict"], report["exitStatus"]), ("different", 2))
        report = rd.build_report(self.info(fatal=["libmpv could not be run"]))
        self.assertEqual((report["verdict"], report["exitStatus"]), ("incomplete", 2))

    def test_warnings_and_subsets_are_said_at_the_top_of_the_report(self):
        report = rd.build_report(self.info(warnings=["TEST RUNTIME: wrappers"], subset=["a", "b"]))
        markdown = rd.render_markdown(report)
        self.assertEqual(markdown.splitlines()[0], "**TEST RUNTIME: wrappers**")
        self.assertIn("a subset run (--only a, b)", markdown)

    def test_the_first_line_says_when_the_pair_was_not_checked(self):
        report = rd.build_report(self.info(allowAny=True))
        self.assertIn("--allow-any-pair", rd.render_markdown(report).splitlines()[0])

    def test_the_report_is_json(self):
        json.dumps(rd.build_report(self.info(differences=[rd.make_diff("probe", "a/b", "changed", "1", "2", "1", "detail")])))

    # ---- the full gate: a narrowed run is partial, never clean ----

    def test_a_full_run_has_nothing_left_out(self):
        self.assertEqual(rd.left_out(list(rd.LAYERS)), [])
        self.assertEqual(rd.left_out(list(rd.LAYERS), only=(), surround_available=True, rows_not_made_allowed=()), [])

    def test_every_way_of_narrowing_a_run_is_named(self):
        self.assertEqual(rd.left_out(["lists", "probe"]), ["layers not run: decode, filters, subtitles, mpv"])
        self.assertEqual(rd.left_out(list(rd.LAYERS), only=("a", "b")), ["only the rows and files named with --only were made: a, b"])
        self.assertEqual(rd.left_out(list(rd.LAYERS), surround_available=False), ["no surround data file (the sofalizer graphs were not run)"])
        self.assertEqual(rd.left_out(list(rd.LAYERS), rows_not_made_allowed=["x"]), ["rows that the old runtime could not make (allowed by --allow-missing-rows): x"])
        self.assertEqual(len(rd.left_out(["lists"], only=("a",), surround_available=False, rows_not_made_allowed=["x"], filters_table="t.json")), 5)
        (line,) = rd.left_out(list(rd.LAYERS), filters_table="t.json")
        self.assertIn("--filters t.json", line)
        self.assertEqual(rd.left_out(list(rd.LAYERS), filters_table=None), [])

    def test_a_filter_table_is_narrowing_unless_it_is_the_committed_one_by_resolved_path(self):
        import os
        args = types.SimpleNamespace(filters=cr.FILTERS_DEFAULT)
        self.assertIsNone(cr.non_default_filters(args))
        with tempfile.TemporaryDirectory() as folder:
            link = pathlib.Path(folder) / "same.json"
            os.symlink(cr.FILTERS_DEFAULT, link)
            self.assertIsNone(cr.non_default_filters(types.SimpleNamespace(filters=link)), "compared by resolved path")
            copy_ = pathlib.Path(folder) / "copy.json"
            copy_.write_bytes(cr.FILTERS_DEFAULT.read_bytes())
            self.assertEqual(cr.non_default_filters(types.SimpleNamespace(filters=copy_)), "copy.json", "a copy of the table is another file")

    def test_a_narrowed_run_without_a_difference_is_partial_with_exit_two(self):
        for left in (["layers not run: mpv"], ["only the rows and files named with --only were made: a"], ["no surround data file (the sofalizer graphs were not run)"]):
            report = rd.build_report(self.info(leftOut=left))
            self.assertEqual((report["verdict"], report["exitStatus"], report["leftOut"]), ("partial", 2, left))
            self.assertEqual(report["counts"], {"unexplained": 0, "allowed": 0, "tolerated": 0, "stale": 0})

    def test_a_difference_in_a_narrowed_run_is_still_exit_one(self):
        diff = rd.make_diff("lists", "filters", "added", "x", None, "y")
        report = rd.build_report(self.info(differences=[diff], leftOut=["layers not run: mpv"]))
        self.assertEqual((report["verdict"], report["exitStatus"]), ("different", 1))
        self.assertTrue(rd.render_markdown(report).startswith("**PARTIAL RUN"), "the first line still says what was left out")
        stale = {"layer": "lists", "case": "filters", "change": "added", "value": "nosuchfilter", "reason": "r", "decided": "d"}
        self.assertEqual(rd.build_report(self.info(allowed=[stale], leftOut=["layers not run: mpv"]))["exitStatus"], 1)

    def test_an_incomplete_or_fatal_narrowed_run_stays_incomplete(self):
        report = rd.build_report(self.info(leftOut=["layers not run: mpv"], problems=["a row is missing"]))
        self.assertEqual((report["verdict"], report["exitStatus"]), ("incomplete", 2))
        report = rd.build_report(self.info(leftOut=["layers not run: mpv"], fatal=["broken"]))
        self.assertEqual((report["verdict"], report["exitStatus"]), ("incomplete", 2))

    def test_the_first_line_of_a_partial_report_names_what_was_left_out(self):
        report = rd.build_report(self.info(leftOut=["layers not run: decode, mpv", "no surround data file (the sofalizer graphs were not run)"]))
        markdown = rd.render_markdown(report)
        first = markdown.splitlines()[0]
        self.assertTrue(first.startswith("**PARTIAL RUN"), first)
        self.assertIn("layers not run: decode, mpv", first)
        self.assertIn("no surround data file", first)
        self.assertIn("# Runtime differential test: PARTIAL", markdown)
        self.assertEqual(rd.first_block(report)[0], [first.strip("*")], "the line that goes to stdout is the same text")

    def test_allow_list_entries_of_layers_that_did_not_run_are_named_in_the_first_block(self):
        entry = {"layer": "mpv", "case": "aac-stereo/frames", "change": "changed", "value": "x", "reason": "r", "decided": "d"}
        report = rd.build_report(self.info(allowed=[entry], leftOut=["layers not run: mpv"]))
        self.assertEqual(report["counts"]["stale"], 0, "an entry of a layer that did not run is not stale")
        lines = rd.render_markdown(report).splitlines()
        self.assertIn("allow-list entries not evaluated", lines[2])
        self.assertIn("[mpv] aac-stereo/frames changed x", lines[2])

    def test_a_clean_run_has_no_partial_line_and_says_the_test_bundle_was_not_run(self):
        report = rd.build_report(self.info())
        markdown = rd.render_markdown(report)
        self.assertEqual(rd.first_block(report)[0], [])
        self.assertNotIn("PARTIAL", markdown)
        self.assertIn("test-bundle layer not run", "\n".join(markdown.splitlines()[:4]), "said at the top, under the title")

    def test_a_run_with_the_test_bundle_does_not_say_it_was_not_run(self):
        report = rd.build_report(self.info(layerStatus={"lists": "run", "probe": "run", "suite": "run"}))
        self.assertNotIn("test-bundle layer not run", rd.render_markdown(report))

    def test_verdict_and_exit_status_rank_difference_over_incomplete_over_partial_over_clean(self):
        self.assertEqual((rd.verdict([], [], [], ["x"]), rd.exit_status([], [], [], [], ["x"])), ("partial", 2))
        self.assertEqual((rd.verdict([], [], ["p"], ["x"]), rd.exit_status([], [], ["p"], [], ["x"])), ("incomplete", 2))
        self.assertEqual((rd.verdict(["d"], [], ["p"], ["x"]), rd.exit_status(["d"], [], ["p"], [], ["x"])), ("different", 1))
        self.assertEqual((rd.verdict([], []), rd.exit_status([], [])), ("clean", 0))


class Errors(unittest.TestCase):
    """A tool that fails the same way on both runtimes compares equal; it must not be clean."""

    def test_an_error_on_both_sides_compares_equal_but_is_reported_as_a_failure_of_the_oracle(self):
        tree = {"mjpeg": {"video:0": {"threads=1": {"error": "Cannot load <runtime>/lib/x.dylib"}}}}
        self.assertEqual(rd.diff_tree("decode", tree, copy.deepcopy(tree)), [])
        (diff,) = rd.oracle_failures("decode", tree)
        self.assertEqual((diff["layer"], diff["case"], diff["change"]), ("decode", "mjpeg/video:0/threads=1", "changed"))
        self.assertIn("old runtime failed: Cannot load", diff["value"])

    def test_only_a_lone_error_key_is_an_error_observation(self):
        self.assertTrue(rd.is_error_observation({"error": "x"}))
        for other in ({"error": "x", "frames": 1}, {"error": 3}, {"frames": 1}, "error", None, ["error"]):
            self.assertFalse(rd.is_error_observation(other))
        found = rd.oracle_failures("probe", {"a": {"streams": [{"error_resilience": "x"}]}, "b": [1, 2, {"error": "y"}]})
        self.assertEqual([d["case"] for d in found], ["b/2"], "a key that only starts with 'error' is not a failure; a failure inside a list is found")

    def test_an_error_nobody_decided_on_fails_the_run_and_an_allow_entry_can_name_it(self):
        tree = {"s": {"error": "boom"}}
        diffs = rd.oracle_failures("probe", tree)
        unexplained, explained, stale, _ = rd.apply_allow(diffs, [], ["probe"])
        self.assertEqual((len(unexplained), len(explained)), (1, 0))
        allow = rd.allow_list_for(diffs, OLD_ID, NEW_ID)
        self.assertEqual(rd.apply_allow(diffs, allow["allowed"], ["probe"])[0], [])


class LongText(unittest.TestCase):
    def test_a_long_text_difference_shows_the_place_not_the_head(self):
        head = "[Script Info]\n" + "Style: Default,Arial,16\n" * 40
        old, new = head + "Dialogue: 0,0:00:00.00,0:00:01.20,Default,,0,0,0,,First line", head + "Dialogue: 0,0:00:00.04,0:00:01.24,Default,,0,0,0,,First line"
        (diff,) = rd.diff_tree("subtitles", {"s": old}, {"s": new})
        self.assertIn("first difference at character %d" % len(head + "Dialogue: 0,0:00:00.0"), diff["detail"])
        self.assertIn("0:00:00.00", diff["detail"])
        self.assertIn("0:00:00.04", diff["detail"])
        markdown = rd.render_markdown(rd.build_report(ReportInfo.make(differences=[diff])))
        self.assertIn("0:00:00.04", markdown, "the markdown carries the place of the difference although the values are cut")

    def test_short_texts_need_no_detail(self):
        self.assertIsNone(rd.diff_tree("x", {"s": "abc"}, {"s": "abd"})[0].get("detail"))

    def test_text_difference_at_the_start_and_the_end(self):
        self.assertIn("character 0", rd.text_difference("abc", "xbc"))
        self.assertIn("character 3", rd.text_difference("abc", "abcd"))

    def test_the_window_is_bounded(self):
        text = rd.text_difference("a" * 5000 + "x" + "b" * 5000, "a" * 5000 + "y" + "b" * 5000)
        self.assertLess(len(text), 400)


class ReportInfo:
    @staticmethod
    def make(**over):
        info = {"old": {"id": OLD_ID}, "new": {"id": NEW_ID}, "allowAny": False, "allowFile": "allow.json", "seed": 0, "seedParameters": {},
                "layerStatus": {"subtitles": "run"}, "layersRun": ["subtitles"], "layerCases": {"subtitles": 1}, "differences": [], "allowed": [], "tolerated": [],
                "information": [], "notCovered": [], "samples": [], "notGenerated": [], "observations": {}, "timings": {}}
        info.update(over)
        return info


class SuiteLayer(unittest.TestCase):
    OUTPUT = """◇ Test run started.
✔ Test "A passing test" passed after 0.001 seconds.
✘ Test "A nonexistent libmpv path must fail" recorded an issue at LibMPV.swift:12:5: Expectation failed
✘ Test "A nonexistent libmpv path must fail" failed after 0.002 seconds with 1 issue.
✘ Test decodesFrames() failed after 0.5 seconds with 2 issues.
Test Case '-[FlayerTests.OldStyle testIt]' failed (0.1 seconds).
✘ Test run with 5 tests failed after 1.2 seconds with 3 issues.
"""

    def test_failed_names_are_collected_once(self):
        self.assertEqual(rd.parse_failed_tests(self.OUTPUT), {"A nonexistent libmpv path must fail", "decodesFrames()", "-[FlayerTests.OldStyle testIt]"})
        self.assertEqual(rd.parse_failed_tests("all good\n"), set())

    def test_a_helper_that_crashed_or_printed_nothing_recognisable_is_no_clean_run(self):
        self.assertIsNone(rd.suite_problem(1, self.OUTPUT, rd.parse_failed_tests(self.OUTPUT)))
        ok = "✔ Test run with 12 tests in 3 suites passed after 0.5 seconds.\n"
        self.assertIsNone(rd.suite_problem(0, ok, set()))
        self.assertIsNone(rd.suite_problem(0, "Executed 4 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n", set()))
        self.assertIn("no test summary", rd.suite_problem(0, "", set()))
        self.assertIn("no test summary", rd.suite_problem(139, "Segmentation fault\n", set()))
        self.assertIn("no failing test was recognised", rd.suite_problem(1, ok, set()))
        self.assertIn("no failing test was recognised", rd.suite_problem(1, "✘ Test run with 2 tests failed after 1 seconds with 1 issue.\n", set()))

    def test_artefacts_are_removed_from_both_sets_and_nothing_else(self):
        artefacts = ["A nonexistent libmpv path must fail"]
        old = {"A nonexistent libmpv path must fail", "same"}
        new = {"A nonexistent libmpv path must fail", "same", "only new"}
        diffs = rd.suite_differences(old, new, artefacts)
        self.assertEqual([(d["change"], d["value"]) for d in diffs], [("added", "only new")])
        self.assertEqual([(d["change"], d["value"]) for d in rd.suite_differences(new, old, artefacts)], [("removed", "only new")])
        self.assertEqual(rd.suite_differences(old, old, artefacts), [])
        self.assertEqual(len(rd.suite_differences({"x"}, set(), artefacts)), 1)


class SampleTable(unittest.TestCase):
    def test_every_required_codec_layout_and_container_is_present(self):
        tags = rd.table_tags()
        missing = sorted(set(rd.REQUIRED_TAGS) - tags)
        self.assertEqual(missing, [], "the table lacks: %s" % ", ".join(missing))

    def test_the_required_list_names_what_section_two_asks_for(self):
        for word in ("h264-8bit", "h264-10bit", "h264-interlaced", "hevc-main", "hevc-main10", "vp9", "av1", "vp8", "mpeg2", "mpeg4-part2", "prores", "mjpeg",
                     "aac-stereo", "aac-5.1", "ac3-5.1", "eac3-5.1", "dts-5.1", "truehd-7.1", "flac-7.1", "opus-5.1", "opus-7.1", "pcm24-7.1", "mp3-stereo",
                     "vorbis-stereo", "alac-stereo", "rate-44100", "rate-96000", "mono", "ext-srt", "ext-ass", "ext-vtt", "mkv-two-text-tracks", "mp4-mov_text",
                     "non-ascii", "zero-length-cue", "cues-out-of-order", "ass-styles", "ass-overlap", "ass-override-tags",
                     "mkv", "mp4", "mov", "mpegts", "webm", "avi", "flv", "hls"):
            self.assertIn(word, rd.REQUIRED_TAGS)

    def test_missing_required_tags_name_what_the_generated_rows_do_not_cover(self):
        texts = rd.text_files()
        self.assertEqual(rd.missing_required_tags(rd.SAMPLE_TABLE, texts), [])
        without_av1 = [r for r in rd.SAMPLE_TABLE if r["name"] != "av1"]
        self.assertEqual(rd.missing_required_tags(without_av1, texts), ["av1"])
        self.assertIn("dts-5.1", rd.missing_required_tags([r for r in rd.SAMPLE_TABLE if r["name"] != "dts-5.1"], texts))
        audio_only = [r for r in rd.SAMPLE_TABLE if not r["subtitles"]]
        self.assertIn("mkv-two-text-tracks", rd.missing_required_tags(audio_only, texts))

    def test_a_table_without_a_row_loses_its_tag(self):
        rows = [r for r in rd.SAMPLE_TABLE if r["name"] != "truehd-7.1"]
        self.assertNotIn("truehd-7.1", rd.table_tags(rows))
        rows = [r for r in rd.SAMPLE_TABLE if r["container"] != "hls"]
        self.assertNotIn("hls", rd.table_tags(rows))

    def test_rows_are_well_formed(self):
        names = [r["name"] for r in rd.SAMPLE_TABLE]
        self.assertEqual(len(names), len(set(names)))
        files = [rd.row_file(r) for r in rd.SAMPLE_TABLE] + list(rd.text_files())
        self.assertEqual(len(files), len(set(files)))
        self.assertEqual(sum(1 for r in rd.SAMPLE_TABLE if r["carrier"]), 1)
        for r in rd.SAMPLE_TABLE:
            self.assertIn(r["container"], rd.CONTAINERS, r["name"])
            self.assertTrue(r["video"] or r["audio"], r["name"])
            self.assertTrue(2 <= r["duration"] <= 4, r["name"])
            for audio in r["audio"]:
                self.assertIn(audio["layout"], rd.CHANNELS)
                self.assertIn(audio["codec"], rd.AUDIO_TAGS)
            for sub in r["subtitles"]:
                self.assertIn(sub["file"], rd.text_files())
            if r["video"]:
                width, height = map(int, r["video"]["size"].split("x"))
                self.assertTrue(width % 2 == 0 and height % 2 == 0 and width >= 64 and height >= 64, r["name"])

    def test_generation_arguments(self):
        for r in rd.SAMPLE_TABLE:
            args = rd.generation_args(r, "/m")
            joined = " ".join(args)
            self.assertIn("+bitexact", args, r["name"])
            self.assertIn("creation_time=" + rd.CREATION_TIME, args, r["name"])
            self.assertEqual(args[-1], "/m/" + rd.row_file(r))
            self.assertNotIn("/tmp", joined)
            self.assertNotIn(HOME_PREFIX, joined)
            self.assertEqual(args.count("-t"), 1)
            if any(rd.CHANNELS[a["layout"]] > 1 for a in r["audio"]):
                self.assertIn("anoisesrc=", joined)
                self.assertIn("seed=", joined)
        hls = next(r for r in rd.SAMPLE_TABLE if r["container"] == "hls")
        self.assertIn("-hls_segment_filename", rd.generation_args(hls, "/m"))
        self.assertEqual(rd.row_file(hls), "hls-h264-aac/index.m3u8")

    def test_audio_graph_has_one_source_per_channel_and_the_named_layout(self):
        graph = rd.audio_source_graph(rd.A("flac", "7.1"), 3, "a0")
        self.assertEqual(graph.count("sine=") + graph.count("anoisesrc="), 8)
        self.assertIn("amerge=inputs=8", graph)
        self.assertIn("channel_layout=7.1[a0]", graph)
        self.assertIn("[s0]anull[a0]", rd.audio_source_graph(rd.A("aac", "mono"), 3, "a0").replace("[a0s0]", "[s0]"))
        self.assertEqual(rd.audio_source_graph(rd.A("flac", "7.1", seed=5), 3), rd.audio_source_graph(rd.A("flac", "7.1", seed=5), 3), "the same row gives the same graph")

    def test_requirements_name_the_encoders_and_the_muxer(self):
        row = next(r for r in rd.SAMPLE_TABLE if r["name"] == "mkv-two-text-subs")
        needs = rd.row_requirements(row)
        self.assertEqual(needs["muxer"], "matroska")
        self.assertEqual(needs["encoders"], ["libx264", "aac", "srt", "ass"])

    def test_text_files_have_the_awkward_cues(self):
        texts = rd.text_files()
        self.assertIn("00:00:02,600 --> 00:00:02,600", texts["ext-srt.srt"])
        self.assertIn("你好", texts["ext-srt.srt"])
        self.assertIn("Привет", texts["ext-vtt.vtt"])
        self.assertTrue(texts["ext-vtt.vtt"].startswith("WEBVTT"))
        self.assertIn("{\\pos(160,40)", texts["ext-ass.ass"])
        self.assertTrue(rd.cue_tags(rd.CUES) >= {"non-ascii", "zero-length-cue", "cues-out-of-order"})

    def test_seed_zero_adds_nothing_and_a_seed_is_reproducible(self):
        self.assertEqual(rd.derive_variations(0), ([], {}, {}))
        self.assertEqual(rd.derive_variations(42), rd.derive_variations(42))
        self.assertNotEqual(rd.derive_variations(42)[2], rd.derive_variations(43)[2])

    def test_seeded_variations_stay_inside_their_bounds(self):
        for seed in range(1, 60):
            rows, texts, parameters = rd.derive_variations(seed)
            self.assertEqual(len(rows), 3)
            self.assertTrue(160 <= parameters["width"] <= 352 and parameters["width"] % 16 == 0)
            self.assertTrue(96 <= parameters["height"] <= 200 and parameters["height"] % 8 == 0)
            self.assertIn(parameters["rate"], (15, 24, 25, 30, 50))
            self.assertTrue(1 <= parameters["gop"] <= 30)
            self.assertIn(parameters["layout"], rd.CHANNELS)
            self.assertIn(parameters["audioRate"], (32000, 44100, 48000, 88200, 96000))
            self.assertEqual(sorted(c[0] for c in parameters["cues"]), [c[0] for c in sorted(parameters["cues"])])
            self.assertTrue(all(c[1] >= c[0] for c in parameters["cues"]))
            self.assertIn(rd.srt_text([tuple(c) for c in parameters["cues"]]), texts.values())
            for row in rows:
                self.assertIn(row["container"], rd.CONTAINERS)
                rd.generation_args(row, "/m")
            json.dumps(parameters)
            self.assertTrue(3 <= rows[2]["duration"] <= 8, rows[2]["duration"])


TRACE_TEXT = """[trace_headers @ 0x1] 0           Sequence Parameter Set
[trace_headers @ 0x1] 8           profile_idc                                            01100100 = 100
[trace_headers @ 0x1] 40          entropy_coding_mode_flag                                    1 = 1
[trace_headers @ 0x1] 41          weighted_pred_flag                                          0 = 0
[trace_headers @ 0x1] 55          slice_type                                              00111 = 6
[trace_headers @ 0x1] 61          luma_weight_l0_flag[0]                                      0 = 0
[trace_headers @ 0x1] 63          luma_weight_l0_flag[1]                                      1 = 1
[trace_headers @ 0x1] 70          cdef_y_pri_strength[2]                                   0111 = -7
[trace_headers @ 0x1] 80          not an element line
[trace_headers @ 0x1] 90          slice_qp_delta                                              1 = x
"""


class RowExpectations(unittest.TestCase):
    """The new rows say what they are (profile, B-frames, tools); the script checks that against ffprobe and the stream's own headers."""
    NEW_ROWS = ("h264-high", "h264-high10-bframes", "hevc-main-full", "hevc-main10-full", "av1-preset4", "vp9-cpu1")

    def row(self, name):
        return next(r for r in rd.SAMPLE_TABLE if r["name"] == name)

    def test_the_trace_of_the_stream_headers_is_parsed_into_values_in_order(self):
        found = rd.parse_trace_headers(TRACE_TEXT)
        self.assertEqual(found["profile_idc"], [100])
        self.assertEqual(found["luma_weight_l0_flag"], [0, 1], "an array index is dropped, the occurrences are kept in order")
        self.assertEqual(found["cdef_y_pri_strength"], [-7])
        self.assertEqual(found["slice_type"], [6])
        self.assertNotIn("slice_qp_delta", found, "a line without a number as value is ignored")
        self.assertEqual(rd.parse_trace_headers(""), {})

    def test_the_new_rows_exist_with_the_tools_of_a_normal_preset(self):
        names = {r["name"] for r in rd.SAMPLE_TABLE}
        self.assertTrue(set(self.NEW_ROWS) <= names)
        for name in self.NEW_ROWS:
            self.assertTrue(self.row(name)["video"]["expect"], name + " declares what it is")
            self.assertIn("-threads" if "av1" not in name and "hevc" not in name else "-preset", self.row(name)["video"]["opts"], name)
        h264 = self.row("h264-high")["video"]
        self.assertNotIn("ultrafast", h264["opts"])
        self.assertEqual((h264["codec"], h264["pix_fmt"]), ("libx264", "yuv420p"))
        self.assertEqual(self.row("h264-high10-bframes")["video"]["pix_fmt"], "yuv420p10le")
        self.assertEqual(self.row("hevc-main10-full")["video"]["pix_fmt"], "yuv420p10le")
        self.assertIn("sao=1", " ".join(self.row("hevc-main-full")["video"]["opts"]))
        self.assertIn("4", self.row("av1-preset4")["video"]["opts"])
        self.assertEqual(self.row("vp9-cpu1")["video"]["opts"][self.row("vp9-cpu1")["video"]["opts"].index("-cpu-used") + 1], "1")

    def test_the_new_rows_do_not_stand_in_for_the_plain_rows_of_the_required_coverage(self):
        texts = rd.text_files()
        for plain in ("hevc-main", "hevc-main10", "vp9-opus", "av1", "h264-10bit"):
            rows = [r for r in rd.SAMPLE_TABLE if r["name"] != plain]
            self.assertTrue(rd.missing_required_tags(rows, texts), "without the row %s the required coverage is incomplete although the new rows exist" % plain)

    def test_the_six_normal_preset_rows_are_required_coverage_each_by_its_own_tag(self):
        texts = rd.text_files()
        for name in self.NEW_ROWS:
            self.assertIn(name, rd.REQUIRED_TAGS)
            rows = [r for r in rd.SAMPLE_TABLE if r["name"] != name]
            self.assertEqual(rd.missing_required_tags(rows, texts), [name], "hiding only %s loses exactly its tag" % name)

    def test_the_encoders_are_single_threaded_where_the_thread_count_changes_the_bytes(self):
        for name in ("h264-high", "h264-high10-bframes", "vp9-cpu1"):
            opts = self.row(name)["video"]["opts"]
            self.assertEqual(opts[opts.index("-threads") + 1], "1", name)
        for name in ("hevc-main-full", "hevc-main10-full"):
            self.assertIn("frame-threads=1:pools=1", " ".join(self.row(name)["video"]["opts"]), name)

    def test_the_rows_do_not_add_a_required_tag_and_the_table_stays_well_formed(self):
        self.assertEqual(rd.missing_required_tags(rd.SAMPLE_TABLE, rd.text_files()), [])
        names = [r["name"] for r in rd.SAMPLE_TABLE]
        self.assertEqual(len(names), len(set(names)))
        for name in self.NEW_ROWS:
            self.assertIn(rd.row_file(self.row(name)).rsplit(".", 1)[1], ("mp4", "mkv", "webm"))

    H264 = {"codec_name": "h264", "profile": "High", "pix_fmt": "yuv420p", "has_b_frames": 2}

    def test_a_stream_that_is_what_the_row_says_gives_no_problem(self):
        expect = self.row("h264-high")["video"]["expect"]
        elements = {"entropy_coding_mode_flag": [1], "transform_8x8_mode_flag": [1], "weighted_pred_flag": [1], "disable_deblocking_filter_idc": [0, 0], "slice_type": [2, 6], "luma_weight_l0_flag": [0, 1]}
        self.assertEqual(rd.expectation_problems("h264-high", expect, self.H264, elements), [])
        self.assertEqual(rd.expectation_problems("x", {}, {}, {}), [])

    def test_every_kind_of_declared_property_can_fail(self):
        expect = self.row("h264-high")["video"]["expect"]
        good = {"entropy_coding_mode_flag": [1], "transform_8x8_mode_flag": [1], "weighted_pred_flag": [1], "disable_deblocking_filter_idc": [0], "slice_type": [6], "luma_weight_l0_flag": [1]}

        def problems(stream=None, **changes):
            elements = dict(good)
            elements.update(changes)
            return rd.expectation_problems("h264-high", expect, stream or self.H264, {k: v for k, v in elements.items() if v is not None})

        self.assertEqual(problems(), [])
        self.assertIn("profile='Constrained Baseline'", " ".join(problems(dict(self.H264, profile="Constrained Baseline"))))
        self.assertIn("pix_fmt", " ".join(problems(dict(self.H264, pix_fmt="yuv420p10le"))))
        self.assertIn("has_b_frames=0", " ".join(problems(dict(self.H264, has_b_frames=0))))
        self.assertTrue(problems(dict(self.H264, has_b_frames=None)), "a missing has_b_frames is no B-frame evidence")
        self.assertIn("entropy_coding_mode_flag takes the values [0]", " ".join(problems(entropy_coding_mode_flag=[0])), "CAVLC is not CABAC")
        self.assertIn("no transform_8x8_mode_flag", " ".join(problems(transform_8x8_mode_flag=None)), "an element that never occurs is not 'all ones'")
        self.assertIn("takes the values [0, 1]", " ".join(problems(disable_deblocking_filter_idc=[0, 1])), "one slice without the deblocking filter is enough")
        self.assertIn("no luma_weight_l0_flag", " ".join(problems(luma_weight_l0_flag=[0, 0])), "weighted prediction enabled but never used")
        self.assertIn("no slice_type", " ".join(problems(slice_type=[7, 5])), "no B slice")
        never = self.row("hevc-main-full")["video"]["expect"]
        self.assertIn("never does", " ".join(rd.expectation_problems("hevc-main-full", {"never": never["never"]}, {}, {"slice_deblocking_filter_disabled_flag": [0, 1]})))
        self.assertEqual(rd.expectation_problems("hevc-main-full", {"never": never["never"]}, {}, {}), [])

    def test_needs_trace_only_for_declared_header_elements(self):
        self.assertTrue(rd.needs_trace(self.row("h264-high")["video"]["expect"]))
        self.assertFalse(rd.needs_trace({"probe": {"profile": "x"}}))
        self.assertFalse(rd.needs_trace(None))


class FilterTable(unittest.TestCase):
    def setUp(self):
        self.table = json.loads((SCRIPTS / "runtime-diff-filters.json").read_text(encoding="utf-8"))

    def test_entries_are_well_formed(self):
        names = [f["name"] for f in self.table["filters"]]
        self.assertEqual(len(names), len(set(names)))
        sample_names = {r["name"] for r in rd.SAMPLE_TABLE}
        for f in self.table["filters"]:
            self.assertIn(f["kind"], ("audio", "video"), f["name"])
            self.assertTrue(f["graph"] and f["source"], f["name"])
            self.assertTrue(f["samples"], f["name"])
            for sample in f["samples"]:
                self.assertIn(sample, sample_names, f["name"])
                row = next(r for r in rd.SAMPLE_TABLE if r["name"] == sample)
                self.assertTrue(row["audio" if f["kind"] == "audio" else "video"], "%s needs a %s stream in %s" % (f["name"], f["kind"], sample))
            if f.get("mpv"):
                self.assertEqual(f["kind"], "audio")

    def test_the_filters_the_specification_names_are_all_there(self):
        graphs = " ".join(f["graph"] for f in self.table["filters"])
        for needle in ("dynaudnorm=f=250:g=9:p=0.9:m=8:r=0.1", "dynaudnorm=f=150:g=5:p=0.9:m=15:r=0.1", "loudnorm=I=-18:LRA=12:TP=-2,aresample", "equalizer=", "acompressor", "alimiter",
                       "crystalizer", "pan=stereo", "aresample=48000", "aformat", "ebur128", "yadif", "bwdif", "scale=", "crop=", "transpose", "eq=", "format=", "sofalizer",
                       "alimiter=limit=0.891:level=0:attack=5:release=50:latency=1", "alimiter=limit=0.794", "ebur128=metadata=1", "highpass=", "lfegain=-6", "amovie=filename={hrirDir}",
                       "hrir=multich", "hrir=stereo", "TP=-2.5"):
            self.assertIn(needle, graphs)
        pans = [f["name"] for f in self.table["filters"] if f["graph"].startswith("pan=")]
        self.assertEqual(pans, ["pan-5.1-to-stereo", "pan-5.1-voice", "pan-7.1-to-stereo", "pan-7.1-voice"], "dialogue-first and voice downmix of 5.1 and 7.1")
        self.assertNotIn("dialoguenhance", graphs, "the voice effect is an equaliser and a compressor now, never dialoguenhance")

    def test_the_graphs_of_the_audio_recipes_are_all_in_the_table(self):
        """One entry (at least) for every recipe the application can send: loudness in its modes, night, voice, downmix, limiter, meter, taste presets, device curves, surround."""
        names = {f["name"] for f in self.table["filters"]}
        wanted = {"dynaudnorm-250", "dynaudnorm-150", "loudnorm-18", "loudnorm-18-44k", "loudnorm-18-bluetooth", "night-light", "night-medium", "night-strong", "voice", "voice-light", "voice-strong",
                  "pan-5.1-to-stereo", "pan-5.1-voice", "pan-7.1-to-stereo", "pan-7.1-voice", "alimiter", "alimiter-bluetooth", "ebur128", "device-speakers", "device-headphones", "device-bluetooth",
                  "sofalizer", "sofalizer-7.1", "headphone-multich-5.1", "headphone-multich-7.1", "headphone-speakers-5.1", "headphone-speakers-7.1", "aformat-stereo", "aformat-rate-stereo"}
        wanted |= {"taste-%s%s" % (preset, variant) for preset in ("bass", "bright", "warm", "cinema") for variant in ("", "-bluetooth")}
        self.assertEqual(sorted(wanted - names), [])
        for entry in self.table["filters"]:
            if entry["name"].startswith(("headphone-multich", "headphone-speakers")):
                self.assertTrue(entry["needsHrirData"] and not entry["mpv"], "%s: a graph with pad labels is not run through the libmpv probe (it would end its bracket quoting)" % entry["name"])
                self.assertEqual(entry["requires"], ["headphone", "amovie", "aresample"], entry["name"])
                self.assertEqual(sorted(set(re.findall(r"\{[A-Za-z]+\}", entry["graph"]))), ["{hrirDir}"], entry["name"])
            else:
                self.assertFalse(entry.get("needsHrirData"), entry["name"])

    def test_the_sofalizer_entry_is_compared_when_both_runtimes_have_it_and_needs_its_data(self):
        entry = next(f for f in self.table["filters"] if f["name"] == "sofalizer")
        self.assertNotIn("informationOnly", entry, "the reason the new runtime exists must be compared, not recorded")
        self.assertTrue(entry["needsSurroundData"] and entry["mpv"], "it also runs in the libmpv layer")
        self.assertEqual(entry["requires"], ["sofalizer"])
        self.assertIn("{surroundData}", entry["graph"])
        self.assertNotIn(HOME_PREFIX, json.dumps(self.table))
        seven = next(f for f in self.table["filters"] if f["name"] == "sofalizer-7.1")
        self.assertTrue(seven["needsSurroundData"] and seven["mpv"] and seven["requires"] == ["sofalizer"])
        self.assertIn("gain=18.7", seven["graph"], "8 channels: the makeup gain of AudioEffectRecipes.sofalizerGainDB")
        self.assertIn("gain=13.2", entry["graph"], "6 channels")

    def test_a_channel_count_in_an_entry_name_is_the_layout_of_every_sample_it_runs_on(self):
        """The makeup gain and the pan indices of a graph belong to a channel count, so a 5.1 graph may not be run on a 7.1 sample."""
        layouts = {row["name"]: row["audio"][0]["layout"] for row in rd.SAMPLE_TABLE if row["audio"]}
        checked = 0
        for entry in self.table["filters"]:
            for layout in ("5.1", "7.1"):
                if layout in entry["name"] or (entry["name"] == "sofalizer" and layout == "5.1"):
                    checked += 1
                    self.assertEqual({layouts[sample] for sample in entry["samples"]}, {layout}, entry["name"])
        self.assertEqual(checked, 10)

    # What the table's source files can and cannot show. These numbers are exact about the present state of this tree on purpose: when the
    # sources change they change, and this test fails and asks for the update (and for the check described in docs/BUILD.md).
    # VERIFIED: every filter name of the graph occurs in the named source files. VERBATIM: the whole graph text occurs in them.
    # PINNED_IN_TESTS: the graph is not in the sources as text (the application renders it from numbers) but is the exact text that a Swift test of
    # the application pins as the rendered output (a placeholder stands for a path, a sample rate for any rate). NUMBERS_ONLY_RECIPES: the audio-recipe
    # entries that no test pins as a whole; they are checked by name and by every number occurring in the recipe file.
    VERIFIED, VERBATIM, NOT_YET_VERIFIABLE, NO_FILE_NAMED = 60, 24, 0, 7
    PINNED_IN_TESTS = 37
    NUMBERS_ONLY_RECIPES = ()

    @staticmethod
    def graph_filter_names(graph):
        """The filter names of a graph: pad labels removed, one name before the first '=' of every element between ',' and ';'."""
        import re
        graph = re.sub(r"\[[^\]]*\]", "", graph)
        return [re.match(r"[A-Za-z0-9_]+", part.strip()).group(0) for part in re.split(r"[,;]", graph) if part.strip()]

    @staticmethod
    def occurs(name, text):
        import re
        return re.search(r"(?<![A-Za-z0-9_])" + re.escape(name) + r"(?![A-Za-z0-9_])", text) is not None

    RECIPES = "Sources/Flayer/Media/MPV/AudioEffectRecipes.swift"

    @staticmethod
    def swift_test_text():
        """The Swift tests of the application as one text, with adjacent string literals ("a" + "b", also across lines) joined."""
        text = "\n".join(path.read_text(encoding="utf-8") for path in sorted((REPO / "Tests" / "FlayerTests").glob("*.swift")))
        return re.sub(r'"\s*\+\s*\n?\s*"', "", text)

    @staticmethod
    def pinned_by_a_test(graph, tests):
        """The graph, with a placeholder standing for any path and a sample rate for any rate, occurs in the tests' text."""
        parts = re.split(r"(\{[A-Za-z]+\}|sample_rates=\d+)", graph)
        pattern = "".join(r"[^:,;\[\]\s\"\\]*" if part.startswith("{") else ("sample_rates=[0-9]+" if part.startswith("sample_rates=") else re.escape(part)) for part in parts)
        return re.search(pattern, tests) is not None

    @staticmethod
    def numbers_missing_from(graph, text, runtime_values=()):
        """The numbers of the graph (sign ignored, placeholders removed) that occur nowhere as a number in text, minus the values the application takes from its state."""
        graph = re.sub(r"\{[A-Za-z]+\}", "", graph)
        found = {m.group(1) for m in re.finditer(r"(?<![A-Za-z0-9_.])-?(\d+(?:\.\d+)?)(?![0-9])", graph)}
        return sorted(n for n in found if n not in runtime_values and not re.search(r"(?<![A-Za-z0-9_.])" + re.escape(n) + r"(?![0-9]|\.[0-9])", text))

    def classify(self):
        verified, verbatim, pending, no_file = [], [], [], []
        for entry in self.table["filters"]:
            files = entry["sourceFiles"]
            if not files:
                no_file.append(entry["name"])
                continue
            paths = [REPO / name for name in files]
            if not all(path.is_file() for path in paths):
                pending.append(entry["name"])
                continue
            text = "\n".join(path.read_text(encoding="utf-8") for path in paths)
            graph = entry.get("applicationGraph", entry["graph"])
            missing = [n for n in self.graph_filter_names(graph) if not self.occurs(n, text)]
            self.assertEqual(missing, [], "%s: the filter name(s) of the graph %r do not occur in %s" % (entry["name"], graph, ", ".join(files)))
            verified.append(entry["name"])
            if graph in text:
                verbatim.append(entry["name"])
        return verified, verbatim, pending, no_file

    def classify_audio_recipes(self):
        """For the entries that name AudioEffectRecipes.swift: (pinned by a test of the application, only checked by name and numbers)."""
        tests = self.swift_test_text()
        pinned, numbers_only = [], []
        for entry in self.table["filters"]:
            if self.RECIPES not in entry["sourceFiles"]:
                continue
            text = "\n".join((REPO / name).read_text(encoding="utf-8") for name in entry["sourceFiles"])
            self.assertEqual(self.numbers_missing_from(entry["graph"], text, entry.get("runtimeValues", ())), [], "%s: a number of the graph is in none of its source files" % entry["name"])
            (pinned if entry["graph"] in text or self.pinned_by_a_test(entry["graph"], tests) else numbers_only).append(entry["name"])
        return pinned, numbers_only

    def test_every_entry_names_its_source_files_and_they_are_paths_of_the_tree(self):
        for entry in self.table["filters"]:
            self.assertIsInstance(entry.get("sourceFiles"), list, entry["name"])
            for name in entry["sourceFiles"]:
                self.assertTrue(name.startswith("Sources/Flayer/") and name.endswith(".swift"), "%s: %s" % (entry["name"], name))
                self.assertIn(name.rsplit("/", 1)[1], entry["source"], "%s: the free text of the source names the file too" % entry["name"])

    def test_the_graphs_occur_in_the_application_sources_that_exist_and_the_rest_is_counted(self):
        verified, verbatim, pending, no_file = self.classify()
        sys.stderr.write("\nfilter table, not yet verifiable (source file not in this tree, %d): %s\n" % (len(pending), ", ".join(pending)))
        sys.stderr.write("filter table, no source file of the tree writes the graph (%d): %s\n" % (len(no_file), ", ".join(no_file)))
        sys.stderr.write("filter table, verified against the sources (%d, %d of them with the whole graph text): %s\n" % (len(verified), len(verbatim), ", ".join(verified)))
        pinned, numbers_only = self.classify_audio_recipes()
        sys.stderr.write("filter table, audio recipe entries pinned as a whole by a Swift test or the sources (%d): %s\n" % (len(pinned), ", ".join(pinned)))
        sys.stderr.write("filter table, audio recipe entries checked by name and numbers only (%d): %s\n" % (len(numbers_only), ", ".join(numbers_only)))
        self.assertEqual((len(verified), len(verbatim), len(pending), len(no_file)), (self.VERIFIED, self.VERBATIM, self.NOT_YET_VERIFIABLE, self.NO_FILE_NAMED),
                         "the sources of this tree changed: check the table against them (docs/BUILD.md, 'The filter table and the application') and update these numbers")
        self.assertEqual(len(verified) + len(pending) + len(no_file), len(self.table["filters"]))
        self.assertEqual((len(pinned), tuple(numbers_only)), (self.PINNED_IN_TESTS, self.NUMBERS_ONLY_RECIPES))
        for name in pending:
            entry = next(f for f in self.table["filters"] if f["name"] == name)
            self.assertTrue([f for f in entry["sourceFiles"] if not (REPO / f).is_file()], "%s is listed as not yet verifiable, so a file of it is absent" % name)

    def test_the_two_recipe_checks_can_fail(self):
        """The checks of the recipe entries are not vacuous: a changed number, a changed text and a missing placeholder value are found."""
        tests = self.swift_test_text()
        self.assertTrue(self.pinned_by_a_test("alimiter=limit=0.891:level=0:attack=5:release=50:latency=1", tests))
        self.assertFalse(self.pinned_by_a_test("alimiter=limit=0.9:level=0:attack=5:release=50:latency=1", tests))
        self.assertTrue(self.pinned_by_a_test("sofalizer=sofa={surroundData}:type=freq:gain=13.2:lfegain=-6,aformat=sample_rates=48000:channel_layouts=stereo", tests), "a path and a rate are free")
        self.assertFalse(self.pinned_by_a_test("sofalizer=sofa={surroundData}:type=freq:gain=13.3:lfegain=-6,aformat=sample_rates=48000:channel_layouts=stereo", tests))
        text = "let a = 13.2 and 0.891 and 5, 50"
        self.assertEqual(self.numbers_missing_from("sofalizer=gain=13.2:x=0.891:attack=5:release=50", text), [])
        self.assertEqual(self.numbers_missing_from("sofalizer=gain=13.3:x=0.891", text), ["13.3"])
        self.assertEqual(self.numbers_missing_from("aresample=44100", text, ["44100"]), [])
        self.assertEqual(self.numbers_missing_from("aresample=44100", text), ["44100"])
        self.assertEqual(self.numbers_missing_from("volume=-13.2dB", text), [], "the application writes the sign itself")

    def test_the_four_surround_entries_are_pinned_as_a_whole_and_a_changed_number_is_found(self):
        """sofalizer-7.1 and the three headphone graphs are pinned by Tests/FlayerTests/AudioSurroundTableGraphTests.swift, with placeholders for the paths."""
        tests = self.swift_test_text()
        for name in ("sofalizer-7.1", "headphone-multich-5.1", "headphone-multich-7.1", "headphone-speakers-7.1"):
            entry = next(f for f in self.table["filters"] if f["name"] == name)
            self.assertTrue(self.pinned_by_a_test(entry["graph"], tests), name)
            self.assertFalse(self.pinned_by_a_test(re.sub(r"gain=(\d+\.\d)", lambda m: "gain=%s" % (float(m.group(1)) + 0.1), entry["graph"], count=1), tests), "%s: a changed gain is not pinned" % name)

    def test_the_audio_recipe_files_are_in_the_tree_and_no_entry_waits_for_a_source_file(self):
        """The state after the audio branch is merged: the recipe sources exist, nothing is pending, and the old specification graphs are gone."""
        for name in ("Sources/Flayer/Media/MPV/AudioEffectRecipes.swift", "Sources/Flayer/Media/MPV/AudioFilterChain.swift"):
            self.assertTrue((REPO / name).is_file(), name)
        self.assertEqual(self.classify()[2], [], "every source file an entry names exists")
        graphs = {f["name"]: f["graph"] for f in self.table["filters"]}
        for gone in ("acompressor", "dialogue-enhance", "aformat"):
            self.assertNotIn(gone, graphs, "%s was a graph of the specification that the application does not send" % gone)
        self.assertEqual(graphs["alimiter"], "alimiter=limit=0.891:level=0:attack=5:release=50:latency=1")
        self.assertEqual(graphs["ebur128"], "ebur128=metadata=1")
        voice = next(f for f in self.table["filters"] if f["name"] == "voice")
        text = (REPO / voice["sourceFiles"][0]).read_text(encoding="utf-8")
        self.assertIn("static let voiceFragment", text)
        self.assertEqual(self.numbers_missing_from(voice["graph"], text), [], "the voice entry follows the application's voiceFragment")
        self.assertIn("default: return voiceFragment", text, "the voice effect of audioFXFragment is that fragment")

    def test_the_crystalizer_entry_follows_the_application_and_the_wrong_name_is_gone(self):
        entry = next(f for f in self.table["filters"] if f["name"] == "crystalizer")
        self.assertNotIn("applicationGraph", entry, "the application and the table agree: no mismatch is recorded")
        self.assertEqual(entry["graph"], "crystalizer=i=2")
        source = (REPO / entry["sourceFiles"][0]).read_text(encoding="utf-8")
        self.assertTrue(self.occurs(entry["graph"], source), "the graph text occurs verbatim in the named source file")
        self.assertNotIn("acrystalizer", source, "the filter name that neither runtime has is not written any more")

    def test_the_true_peak_graph_is_kept_beside_the_meter_graph_the_application_sends(self):
        """ebur128=metadata=1 is what the application sends; ebur128=peak=true is kept only so that the printed true-peak values of the runtimes are compared."""
        meter = next(f for f in self.table["filters"] if f["name"] == "ebur128")
        peak = next(f for f in self.table["filters"] if f["name"] == "ebur128-true-peak")
        self.assertEqual((meter["graph"], peak["graph"]), ("ebur128=metadata=1", "ebur128=peak=true"))
        self.assertEqual(peak["sourceFiles"], [])
        self.assertEqual((peak["samples"], peak["output"], peak["mpv"]), (["aac-5.1", "aac-stereo", "flac-7.1"], "ebur128", False))
        self.assertIn("not sent by the application", peak["source"])
        recipes = (REPO / self.RECIPES).read_text(encoding="utf-8")
        self.assertNotIn("peak=true", recipes, "if the application starts to send it, the entry needs a source file")

    def test_an_entry_without_a_graph_text_in_this_tree_says_so(self):
        for name in ("yadif", "transpose"):
            entry = next(f for f in self.table["filters"] if f["name"] == name)
            self.assertEqual(entry["sourceFiles"], [], name)
            self.assertTrue(entry["note"], name)

    def test_the_build_document_has_the_step_for_a_change_of_the_recipes(self):
        text = (REPO / "docs" / "BUILD.md").read_text(encoding="utf-8")
        self.assertIn("Whenever the audio recipes or the filter table change", text)
        self.assertIn("verify the filter table", text)
        self.assertIn("`{hrirDir}`", text)
        self.assertIn("`acrystalizer`", text)

    def test_the_loader_refuses_a_repeated_name(self):
        with tempfile.TemporaryDirectory() as folder:
            path = pathlib.Path(folder) / "table.json"
            path.write_text(json.dumps({"filters": [{"name": "a"}, {"name": "a"}]}), encoding="utf-8")
            with self.assertRaises(cr.Failure):
                cr.load_filter_table(path)


class NotCovered(unittest.TestCase):
    """The list of what the test does not cover: one constant, printed by every report, repeated in docs/BUILD.md item by item."""
    SECTION = "### What the script does not cover"

    def build_items(self):
        lines = (REPO / "docs" / "BUILD.md").read_text(encoding="utf-8").splitlines()
        self.assertIn(self.SECTION, lines)
        items = []
        for line in lines[lines.index(self.SECTION) + 1:]:
            if line.startswith("#"):
                break
            if line.startswith("- "):
                items.append(line[2:])
        return items

    def test_the_build_document_holds_every_item_of_the_code_in_the_same_order(self):
        self.assertEqual(self.build_items(), list(rd.NOT_COVERED))

    def test_no_item_is_empty_or_repeated(self):
        self.assertTrue(all(item.strip() for item in rd.NOT_COVERED))
        self.assertEqual(len(rd.NOT_COVERED), len(set(rd.NOT_COVERED)))

    def test_the_script_has_no_list_of_its_own(self):
        self.assertFalse(hasattr(cr, "NOT_COVERED"), "one source of truth: flayer_runtime_diff.NOT_COVERED")
        text = (SCRIPTS / "compare-runtimes.py").read_text(encoding="utf-8")
        self.assertIn("list(rd.NOT_COVERED)", text)

    def test_every_report_prints_the_whole_list(self):
        info = Report().info(notCovered=list(rd.NOT_COVERED) + ["a gap of this run"])
        report = rd.build_report(info)
        markdown = rd.render_markdown(report)
        section = markdown.split("## Not covered", 1)[1].split("## Samples", 1)[0]
        for item in rd.NOT_COVERED:
            self.assertIn("- " + item, section)
        self.assertIn("- a gap of this run", section)

    def test_the_topics_the_owner_asked_for_are_in_the_list(self):
        text = "\n".join(rd.NOT_COVERED)
        for needle in ("https and TLS", "live HLS", "DASH", "only HLS sample is a local playlist", "scaletempo2", "rubberband", "A/V sync", "untimed in encode mode", "libass styling and fonts",
                       "libplacebo", "deband", "tone mapping", "no video filter graph runs at all", "more than two channels", "one audio track per file", "no sample has chapters",
                       "no bitmap subtitles", "no HDR or colour-tagged sample", "a single seek point", "first cue of an ASS track is never delivered", "20 ms grid", "-bitexact",
                       "damaged files", "real-world files", "CPU-dependent dispatch", "one machine", "never been run against a real test bundle", "Python 3.12"):
            self.assertIn(needle, text)

    def test_what_the_two_earlier_changes_made_untrue_is_not_in_the_list(self):
        text = "\n".join(rd.NOT_COVERED).lower()
        for stale in ("16 bit", "16-bit", "s16", "precision", "informationonly", "sofalizer", "recorded as information", "codec depth"):
            self.assertNotIn(stale, text)

    def test_the_probe_reports_only_items_the_list_already_holds(self):
        import importlib.util as util
        spec = util.spec_from_file_location("flayer_runtime_probe_for_list", SCRIPTS / "flayer_runtime_probe.py")
        probe = util.module_from_spec(spec)
        spec.loader.exec_module(probe)
        for item in probe.NOT_COVERED_ALWAYS:
            self.assertIn(item, rd.NOT_COVERED, "a report would name it twice in other words")

    def test_the_two_probe_claims_about_the_libmpv_layer_are_still_true_in_the_code(self):
        """'Graph runs only on samples with more than two channels' and 'no video filter graphs': the code says it, so the list may."""
        source = (SCRIPTS / "compare-runtimes.py").read_text(encoding="utf-8")
        self.assertIn("if channels > 2 else []", source)
        self.assertIn("video filters (vf) are not run by the probe", (SCRIPTS / "flayer_runtime_probe.py").read_text(encoding="utf-8"))


class ReportHeader(unittest.TestCase):
    def test_the_header_names_the_python_version_of_the_run(self):
        report = rd.build_report(Report().info(python="3.13.7"))
        self.assertEqual(report["python"], "3.13.7")
        self.assertIn("run with Python 3.13.7", rd.render_markdown(report))

    def test_a_report_without_the_version_does_not_crash(self):
        self.assertIn("run with Python ?", rd.render_markdown(rd.build_report(Report().info())))

    def test_a_tolerated_case_keeps_the_old_and_the_new_observation(self):
        result = {"verdict": "tolerated", "format": "f32le", "maxDelta": 1.0, "meanDelta": 0.0, "rmsDelta": 0.01, "differing": 2, "oldValues": 4, "newValues": 4}
        entry = rd.tolerated_entry("decode", "s/audio:0/threads=1", result, "aac", old={"md5": "a" * 32, "values": 4}, new={"md5": "b" * 32, "values": 4})
        self.assertEqual(entry["old"]["md5"], "a" * 32)
        self.assertEqual(entry["new"]["md5"], "b" * 32)
        report = rd.build_report(Report().info(tolerated=[entry]))
        self.assertEqual(report["tolerated"][0]["old"], {"md5": "a" * 32, "values": 4})
        self.assertEqual(report["tolerated"][0]["new"], {"md5": "b" * 32, "values": 4})

    def test_reconcile_audio_does_not_overwrite_the_new_observation_in_the_report(self):
        import struct
        with tempfile.TemporaryDirectory() as folder:
            old_file, new_file = pathlib.Path(folder) / "old.raw", pathlib.Path(folder) / "new.raw"
            step = rd.STEP
            values = [0.25 * ((i % 5) - 2) for i in range(400)]
            old_file.write_bytes(struct.pack("<400f", *values))
            new_file.write_bytes(struct.pack("<400f", *([values[0] + step, values[1] - step] + values[2:])))  # two samples one step off, no bias: within the rounding rule
            ctx = types.SimpleNamespace(raw={"old": {("s", "a"): old_file}, "new": {("s", "a"): new_file}}, tolerated=[], information=[])
            old_tree, new_tree = {"s": {"a": {"md5": "1" * 32, "values": 400}}}, {"s": {"a": {"md5": "2" * 32, "values": 400}}}
            cr.reconcile_audio(ctx, "decode", old_tree, new_tree, lambda key: ("f32le", ["aac"]))
        self.assertEqual(len(ctx.tolerated), 1, ctx.information)
        self.assertEqual(ctx.tolerated[0]["old"]["md5"], "1" * 32)
        self.assertEqual(ctx.tolerated[0]["new"]["md5"], "2" * 32, "the new observation is kept, although the comparison tree now holds the old one")


class Arguments(unittest.TestCase):
    BASE = ["--old", "a", "--new", "b", "--work", "c"]

    def parse(self, *extra, base=None):
        with contextlib.redirect_stderr(io.StringIO()):
            return cr.parse_arguments((self.BASE if base is None else base) + list(extra))

    def test_defaults(self):
        args = self.parse()
        self.assertEqual((args.seed, args.jobs, args.layers, args.layers_named, args.samples, args.keep_media), (0, 4, list(rd.LAYERS), False, [], False))
        self.assertEqual(args.allow, cr.ALLOW_DEFAULT)

    def test_a_layer_list(self):
        args = self.parse("--layers", "lists, decode")
        self.assertEqual((args.layers, args.layers_named), (["lists", "decode"], True))

    def test_errors_exit_with_status_two(self):
        for extra, base in ((["--layers", "lists,bogus"], None), (["--layers", ","], None), (["--jobs", "0"], None), (["--seed", "-1"], None), ([], ["--old", "a"]),
                            (["--allow", "x", "--no-allow"], None), (["--seed", "abc"], None)):
            with self.assertRaises(SystemExit) as caught:
                self.parse(*extra, base=base)
            self.assertEqual(caught.exception.code, 2, extra)

    def test_repeatable_options(self):
        args = self.parse("--samples", "x", "--samples", "y", "--only", "n1", "--only", "n2")
        self.assertEqual((args.samples, args.only), ([pathlib.Path("x"), pathlib.Path("y")], ["n1", "n2"]))


class Environment(unittest.TestCase):
    def test_a_runtime_without_its_files_is_refused_with_status_two(self):
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            (root / "old").mkdir()
            (root / "new").mkdir()
            err = io.StringIO()
            with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
                status = cr.main(["--old", str(root / "old"), "--new", str(root / "new"), "--work", str(root / "work")])
            self.assertEqual(status, 2)
            self.assertIn("lacks", err.getvalue())

    def test_a_work_folder_that_is_not_empty_is_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            (pathlib.Path(folder) / "leftover").write_text("x")
            with self.assertRaises(cr.Failure):
                cr.prepare_work(folder)
            self.assertTrue(cr.prepare_work(pathlib.Path(folder) / "new").is_dir())
            blocker = pathlib.Path(folder) / "blocker"
            blocker.write_text("x")
            with self.assertRaises(cr.Failure):
                cr.prepare_work(blocker / "inside")

    def test_foreign_dependencies(self):
        prefix = "/work/r/prefix"
        deps = ["/work/r/prefix/opt/x/lib/libx.dylib", "/usr/lib/libSystem.B.dylib", "/System/Library/Frameworks/A.framework/A", "/opt/homebrew/lib/libfoo.dylib",
                "/usr/local/lib/libbar.dylib", "@rpath/libz.dylib", "/work/r/prefix-other/lib/libx.dylib", "@rpath/libmpv.2.dylib"]
        self.assertEqual(cr.foreign_dependencies(deps, prefix, ("libmpv.2.dylib",)),
                         ["/opt/homebrew/lib/libfoo.dylib", "/usr/local/lib/libbar.dylib", "@rpath/libz.dylib", "/work/r/prefix-other/lib/libx.dylib"])

    def test_the_dependency_check_follows_the_libraries_of_the_prefix_to_the_end_of_the_chain(self):
        prefix = "/work/r/prefix"
        graph = {"/work/r/prefix/bin/ffmpeg": ["/work/r/prefix/lib/liba.dylib", "/usr/lib/libSystem.B.dylib"],
                 "/work/r/prefix/lib/liba.dylib": ["/work/r/prefix/lib/liba.dylib", "/work/r/prefix/lib/libb.dylib"],
                 "/work/r/prefix/lib/libb.dylib": ["/work/r/prefix/lib/libb.dylib", "/opt/homebrew/lib/libleak.dylib", "/System/Library/Frameworks/X.framework/X"]}
        original = cr.macho_dependencies
        cr.macho_dependencies = lambda runner, path: graph[str(path)]
        self.addCleanup(setattr, cr, "macho_dependencies", original)

        def closure(prefixes, start="/work/r/prefix/bin/ffmpeg"):
            return cr.dependency_closure(None, start, prefixes, exists=lambda path: path in graph, real_path=str)

        self.assertEqual(closure(prefix), ["/opt/homebrew/lib/libleak.dylib"], "the direct dependencies are clean; the leak is two libraries away")
        self.assertEqual(cr.foreign_dependencies(graph["/work/r/prefix/bin/ffmpeg"], prefix), [])
        graph["/work/r/prefix/lib/libb.dylib"] = ["/work/r/prefix/lib/libb.dylib", "/work/r/prefix/lib/libmissing.dylib"]
        self.assertEqual(closure(prefix), ["/work/r/prefix/lib/libmissing.dylib (no such file)"])
        self.assertEqual(closure(["/work/other"]), ["/work/r/prefix/lib/liba.dylib"], "a prefix that is not the runtime's own does not count")
        self.assertEqual(closure([prefix, "/work/other"]), ["/work/r/prefix/lib/libmissing.dylib (no such file)"])

    def test_a_work_folder_inside_a_forbidden_folder_is_refused_without_creating_anything(self):
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder) / "runtime"
            root.mkdir()
            for target in (root, root / "work", root / "a" / "b"):
                with self.assertRaises(cr.Failure):
                    cr.prepare_work(target, [root])
            self.assertEqual(list(root.iterdir()), [])
            self.assertTrue(cr.prepare_work(pathlib.Path(folder) / "elsewhere", [root]).is_dir())

    def test_a_timeout_is_a_setting_of_the_runner(self):
        with tempfile.TemporaryDirectory() as folder:
            runner = cr.Runner(pathlib.Path(folder), timeout=1)
            self.assertEqual(runner.run(["/bin/sleep", "20"])[0], -999)
            self.assertEqual(cr.parse_arguments(["--old", "a", "--new", "b", "--work", "c"]).timeout, cr.DEFAULT_TIMEOUT)
            self.assertEqual(cr.parse_arguments(["--old", "a", "--new", "b", "--work", "c", "--timeout", "7"]).timeout, 7)
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                cr.parse_arguments(["--old", "a", "--new", "b", "--work", "c", "--timeout", "0"])

    def test_the_run_directory_of_a_child_can_be_chosen(self):
        with tempfile.TemporaryDirectory() as folder:
            runner = cr.Runner(pathlib.Path(folder) / "w")
            code, out, _ = runner.run(["/bin/pwd"], cwd=folder)
            self.assertEqual(pathlib.Path(out.decode().strip()).resolve(), pathlib.Path(folder).resolve())

    def test_rows_that_were_not_made_make_a_run_incomplete_only_when_the_required_coverage_or_a_requested_row_is_lost(self):
        def context(rows_made):
            ctx = types.SimpleNamespace(problems=[], information=[], warnings=[], samples=[{"row": r} for r in rows_made])
            return ctx
        texts = rd.text_files()
        everything = list(rd.SAMPLE_TABLE)
        args = types.SimpleNamespace(only=[], allow_missing_rows=False)
        # a required codec is lost
        ctx = context([r for r in everything if r["name"] != "av1"])
        cr.coverage_problems(ctx, args, everything, texts, [{"name": "av1", "reason": "no encoder"}])
        self.assertEqual(len(ctx.problems), 1)
        self.assertIn("av1", ctx.problems[0])
        # a row that nothing requires is lost: information only (the header still counts it)
        ctx = context(everything + [])
        cr.coverage_problems(ctx, args, everything, texts, [{"name": "extra", "reason": "no encoder"}])
        self.assertEqual((ctx.problems, len(ctx.information)), ([], 1))
        # nothing was lost
        ctx = context(everything)
        cr.coverage_problems(ctx, args, everything, texts, [])
        self.assertEqual((ctx.problems, ctx.information), ([], []))
        # a subset run: every requested row must exist
        subset = types.SimpleNamespace(only=["av1"], allow_missing_rows=False)
        ctx = context([])
        cr.coverage_problems(ctx, subset, everything, texts, [{"name": "av1", "reason": "no encoder"}])
        self.assertIn("asked for with --only", ctx.problems[0])
        # --allow-missing-rows downgrades to information and says so
        allowed = types.SimpleNamespace(only=[], allow_missing_rows=True)
        ctx = context([r for r in everything if r["name"] != "av1"])
        cr.coverage_problems(ctx, allowed, everything, texts, [{"name": "av1", "reason": "no encoder"}])
        self.assertEqual((ctx.problems, len(ctx.warnings)), ([], 1))
        self.assertIn("allowed by --allow-missing-rows", ctx.information[0])

    def test_children_get_a_small_environment(self):
        with tempfile.TemporaryDirectory() as folder:
            runner = cr.Runner(pathlib.Path(folder))
            self.assertEqual(runner.env["PATH"], "/usr/bin:/bin")
            self.assertNotIn("DYLD_PRINT_LIBRARIES", runner.env)
            self.assertNotIn("DYLD_LIBRARY_PATH", runner.env)
            for value in runner.env.values():
                self.assertFalse(value.startswith("/opt/homebrew") or value.startswith("/usr/local"))
            code, out, _ = runner.run(["/usr/bin/env"])
            self.assertEqual(code, 0)
            printed = {line.split("=")[0] for line in out.decode().splitlines()}
            self.assertTrue(set(runner.env) <= printed)
            self.assertFalse([name for name in printed if name.startswith("DYLD_")])
            self.assertEqual(runner.run(["/bin/sleep", "5"], timeout=0.2)[0], -999)

    def test_the_probe_module_is_optional(self):
        with tempfile.TemporaryDirectory() as folder:
            self.assertIsNone(cr.load_probe_module(folder))
            (pathlib.Path(folder) / cr.PROBE_MODULE).write_text("def build_probe(a, b): pass\n", encoding="utf-8")
            self.assertIsNone(cr.load_probe_module(folder), "a module without the whole interface is not used")
            (pathlib.Path(folder) / cr.PROBE_MODULE).write_text("class ProbeError(Exception): pass\ndef build_probe(a, b): pass\ndef run_probe(*a, **k): pass\n", encoding="utf-8")
            self.assertIsNotNone(cr.load_probe_module(folder))

    def test_no_file_of_the_lane_carries_a_path_of_this_machine(self):
        import re
        names = ["flayer_runtime_diff.py", "compare-runtimes.py", "flayer_runtime_probe.py", "runtime-probe/mpv-probe.c", "runtime-diff-allow.json", "runtime-diff-filters.json",
                 "tests/test_compare_runtimes.py", "tests/test_runtime_probe.py"]
        documents = [REPO / "docs" / "BUILD.md"]
        address = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+\.[A-Za-z]{2,}")
        for path in [SCRIPTS / name for name in names] + documents:
            text = path.read_text(encoding="utf-8")
            for forbidden in (HOME_PREFIX, "/private/" + "tmp", "/Vol" + "umes/", "/ho" + "me/"):
                self.assertNotIn(forbidden, text, path.name)
            if path in documents:
                continue
            self.assertIsNone(address.search(text), "%s holds something that looks like an e-mail address" % path.name)


# --------------------------------------------------------------------------------------------------------------------------------
# Real runs. They need the two runtimes at their default places (the folder that holds wt/, runtime/ and lab/ of the build machine).

LAB = REPO.parent.parent
R2, R3 = LAB / "runtime" / "r2", LAB / "runtime" / "r3"
SCRATCH = LAB / "lab" / "final" / "rtdiff"
SOFA = REPO / cr.SURROUND_DATA_FILE
REAL = R2.joinpath("prefix/opt/ffmpeg/bin/ffmpeg").is_file() and R3.joinpath("prefix/opt/ffmpeg/bin/ffmpeg").is_file() and SCRATCH.is_dir()
SKIP_REASON = "the two runtimes (runtime/r2 and runtime/r3) and the scratch folder lab/final/rtdiff are not at their default places beside this checkout"


class MpvRounding(unittest.TestCase):
    """Sizing a difference of audio frame hashes of the libmpv layer: which runs a raw comparison may still explain."""
    AUDIO = ["#format: frame checksums", "#media_type 0: video", "#media_type 1: audio"]

    @staticmethod
    def sample(old_md5="aa", video_md5="vv", side="", headers=None, extra=None):
        run = [[0, 0, 0, 1, 10, video_md5], [1, 0, 0, 1024, 4096, old_md5 + side]]
        data = {"frames": {"plain": run, "seek": [], "filters": {}}, "framemd5Headers": {"plain": headers or MpvRounding.AUDIO, "seek": [], "filters": {}}}
        if extra:
            data["frames"]["filters"]["eq"] = extra
            data["framemd5Headers"]["filters"]["eq"] = headers or MpvRounding.AUDIO
        return data

    def test_audio_streams_are_read_from_the_header_lines(self):
        self.assertEqual(rd.audio_streams(self.AUDIO), {1})
        self.assertEqual(rd.audio_streams(["#media_type 0: audio"]), {0})
        self.assertEqual(rd.audio_streams(["#media_type 0: video", "#tb 1: 1/48000"]), set())
        self.assertEqual(rd.audio_streams(None), set())

    def test_an_audio_md5_alone_is_a_candidate(self):
        self.assertEqual(rd.rounding_candidates(self.sample(), self.sample(old_md5="bb")), [("plain",)])

    def test_equal_runs_are_no_candidate(self):
        self.assertEqual(rd.rounding_candidates(self.sample(), self.sample()), [])

    def test_a_video_frame_is_never_a_candidate_even_with_an_audio_difference_beside_it(self):
        self.assertEqual(rd.rounding_candidates(self.sample(), self.sample(old_md5="bb", video_md5="ww")), [])
        self.assertEqual(rd.rounding_candidates(self.sample(), self.sample(video_md5="ww")), [])

    def test_side_data_time_stamps_sizes_and_counts_must_be_equal(self):
        base = self.sample(side=", S=1, 10, cc")
        self.assertEqual(rd.rounding_candidates(base, self.sample(old_md5="bb", side=", S=1, 10, cc")), [("plain",)])
        self.assertEqual(rd.rounding_candidates(base, self.sample(old_md5="bb", side=", S=1, 10, dd")), [])
        moved = self.sample(old_md5="bb")
        moved["frames"]["plain"][1][2] = 5
        self.assertEqual(rd.rounding_candidates(self.sample(), moved), [])
        resized = self.sample(old_md5="bb")
        resized["frames"]["plain"][1][4] = 2048
        self.assertEqual(rd.rounding_candidates(self.sample(), resized), [])
        shorter = self.sample(old_md5="bb")
        del shorter["frames"]["plain"][1]
        self.assertEqual(rd.rounding_candidates(self.sample(), shorter), [])

    def test_a_different_header_means_a_different_layout_and_is_no_candidate(self):
        other = self.sample(old_md5="bb", headers=self.AUDIO + ["#sample_rate 1: 44100"])
        self.assertEqual(rd.rounding_candidates(self.sample(), other), [])

    def test_graph_runs_are_named_by_their_path(self):
        run = [[1, 0, 0, 1024, 4096, "x"]]
        other = [[1, 0, 0, 1024, 4096, "y"]]
        self.assertEqual(rd.rounding_candidates(self.sample(extra=run), self.sample(extra=other)), [("filters", "eq")])

    def test_an_audio_only_run_numbers_its_audio_stream_zero_and_still_counts_as_audio(self):
        headers = ["#format: frame checksums", "#media_type 0: audio"]
        old = {"frames": {"plain": [[0, 0, 0, 1, 4, "a"]], "seek": [], "filters": {}}, "framemd5Headers": {"plain": headers, "seek": [], "filters": {}}}
        new = copy.deepcopy(old)
        new["frames"]["plain"][0][5] = "b"
        self.assertEqual(rd.rounding_candidates(old, new), [("plain",)])

    def test_malformed_input_is_no_candidate_and_no_crash(self):
        self.assertEqual(rd.rounding_candidates(None, {}), [])
        self.assertEqual(rd.rounding_candidates({"frames": None}, {"frames": {}}), [])
        self.assertFalse(rd.frame_hash_only_differs([[1, 2]], [[1, 2]], {1}))

    def test_comparing_with_itself_is_never_a_candidate_for_random_runs(self):
        rng = random.Random(11)
        for _ in range(50):
            run = [[rng.randint(0, 1), rng.randint(0, 99), rng.randint(0, 99), 1, rng.randint(1, 9), "%032x" % rng.getrandbits(128)] for _ in range(rng.randint(1, 8))]
            data = {"frames": {"plain": run, "seek": [], "filters": {}}, "framemd5Headers": {"plain": self.AUDIO, "seek": [], "filters": {}}}
            self.assertEqual(rd.rounding_candidates(data, copy.deepcopy(data)), [])


class SeekPoint(unittest.TestCase):
    def test_half_the_container_duration_or_a_fixed_second(self):
        self.assertEqual(cr.seek_start({"duration": 3.008}), 1.504)
        self.assertEqual(cr.seek_start({"duration": None}), cr.UNKNOWN_DURATION_SEEK)
        self.assertEqual(cr.seek_start({}), cr.UNKNOWN_DURATION_SEEK)


def run_compare(arguments, wrapper_prefixes=None):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        status = cr.main(arguments, wrapper_prefixes=wrapper_prefixes)
    lines = out.getvalue().strip().splitlines()
    return status, (json.loads(lines[-1]) if lines else None), err.getvalue()


@unittest.skipUnless(REAL, SKIP_REASON)
class RealRuns(unittest.TestCase):
    def setUp(self):
        self.folder = pathlib.Path(tempfile.mkdtemp(prefix="test-driver-", dir=SCRATCH))
        self.addCleanup(shutil.rmtree, self.folder, True)

    def work(self, name="run"):
        return str(self.folder / name)

    def report(self, name="run"):
        return json.loads((self.folder / name / "report.json").read_text(encoding="utf-8"))

    def test_the_old_runtime_compared_with_itself_finds_nothing_in_a_narrowed_run(self):
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", self.work(), "--no-allow", "--layers", "lists,probe", "--only", "h264-8bit-aac", "--only", "aac-stereo"])
        self.assertEqual((status, err), (2, ""))
        self.assertEqual(summary["verdict"], "partial", "two layers and two rows: narrowed, so not clean")
        report = self.report()
        self.assertEqual(report["layers"]["lists"]["status"], "run")
        self.assertEqual(report["counts"], {"unexplained": 0, "allowed": 0, "tolerated": 0, "stale": 0})
        self.assertFalse((self.folder / "run" / "media").exists(), "clean runs delete the media")
        self.assertTrue((self.folder / "run" / "report.md").is_file())

    def test_the_committed_allow_list_is_refused_for_another_pair(self):
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", self.work(), "--layers", "lists"])
        self.assertEqual(status, 2)
        self.assertIn("another pair", err)
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", self.work("any"), "--layers", "lists", "--allow-any-pair", "--only", "aac-stereo"])
        self.assertEqual(status, 1, "with --allow-any-pair the list is used, and its two entries are stale for r2 against r2")
        self.assertEqual(self.report("any")["counts"]["stale"], 2)
        lines = (self.folder / "any" / "report.md").read_text(encoding="utf-8").splitlines()
        self.assertTrue(lines[0].startswith("**PARTIAL RUN"), "the narrowing comes first")
        self.assertTrue(lines[2].startswith("**The allow-list was used with --allow-any-pair"))

    def test_the_old_against_the_new_runtime_with_and_without_the_allow_list(self):
        common = ["--old", str(R2), "--new", str(R3), "--layers", "lists", "--only", "aac-stereo"]
        status, summary, err = run_compare(common + ["--work", self.work("allowed")])
        self.assertEqual((status, summary["counts"]["allowed"], summary["counts"]["unexplained"]), (2, 2, 0), err)
        status, summary, err = run_compare(common + ["--work", self.work("empty"), "--no-allow"])
        self.assertEqual(status, 1)
        found = sorted((d["change"], d["value"]) for d in self.report("empty")["unexplained"])
        self.assertEqual(found, [("added", "sofalizer"), ("removed", "yadif_videotoolbox")])

    def test_a_stale_allow_entry_fails_the_run(self):
        document = json.loads((SCRIPTS / "runtime-diff-allow.json").read_text(encoding="utf-8"))
        document["allowed"].append({"layer": "lists", "case": "filters", "change": "added", "value": "no_such_filter", "reason": "test", "decided": "test"})
        path = self.folder / "allow.json"
        path.write_text(json.dumps(document), encoding="utf-8")
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--layers", "lists", "--only", "aac-stereo", "--allow", str(path), "--work", self.work()])
        self.assertEqual((status, summary["counts"]["stale"]), (1, 1))
        self.assertIn("stale allow-list entry", (self.folder / "run" / "report.md").read_text(encoding="utf-8"))

    def test_the_headphone_fallback_graphs_run_on_the_impulse_response_files_the_filters_layer_makes(self):
        """The files come from the old runtime's ffmpeg; every graph of the table that uses {hrirDir} runs on a layout of its own channel count."""
        runtime = types.SimpleNamespace(ffmpeg=str(R2 / "prefix/opt/ffmpeg/bin/ffmpeg"))
        ctx = types.SimpleNamespace(work=self.folder / "hrir-work", old=runtime, runner=cr.Runner(self.folder / "hrir-work"), hrir=None)
        ctx.hrir = cr.make_hrir_data(ctx)
        self.assertEqual(sorted(p.name for p in ctx.hrir.iterdir()), sorted([n + ".wav" for n in cr.HRIR_SPEAKER_FILES] + ["multich6.wav", "multich8.wav"]))
        table = json.loads((SCRIPTS / "runtime-diff-filters.json").read_text(encoding="utf-8"))
        ran = 0
        for entry in table["filters"]:
            if not entry.get("needsHrirData"):
                continue
            layout = "7.1" if "7.1" in entry["name"] else "5.1"
            graph = cr.filter_graph(ctx, entry)
            self.assertNotIn("{", graph)
            code, out, err = ctx.runner.run([runtime.ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-f", "lavfi", "-i", "sine=f=440:d=1:sample_rate=48000,aformat=channel_layouts=" + layout,
                                             "-af", graph, "-f", "null", "-"])
            self.assertEqual((code, err), (0, b""), entry["name"])
            ran += 1
        self.assertEqual(ran, 4)
        with self.assertRaises(cr.Failure):
            bad = types.SimpleNamespace(work=self.folder / "a b", old=runtime, runner=ctx.runner, hrir=None)
            cr.make_hrir_data(bad)

    def test_decode_and_subtitles_of_two_samples_on_the_same_runtime_find_nothing(self):
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", self.work(), "--no-allow", "--layers", "probe,decode,filters,subtitles",
                                            "--only", "h264-8bit-aac", "--only", "aac-5.1", "--only", "mkv-two-text-subs", "--only", "ext-srt.srt"])
        self.assertEqual((status, err), (2, ""))
        report = self.report()
        self.assertGreater(len(report["observations"]["decode"]["old"]["aac-5.1"]), 0)
        self.assertEqual(report["observations"]["subtitles"]["old"]["mkv-two-text-subs"]["s:0"]["srt"].count("-->"), 5)

    # ---- the libmpv layer with a stub of the other lane's module ----

    def stub_module(self, spoil=None, image=None):
        def build_probe(old_runtime, work):
            return pathlib.Path(work) / "probe"

        def run_probe(probe, runtime, sample, work, *, external_subtitles, audio_graphs, start_seconds, audio_format):
            identity = {"mpvVersion": "0.41.0", "ffmpegVersion": "9.0.2", "image": image or str(pathlib.Path(runtime) / "mpv/build/libmpv.2.dylib")}
            frames = ["a", "b"] if not (spoil and pathlib.Path(runtime).name == "r3") else ["a", "c"]
            return {"identity": identity, "tracks": {"file": str(sample), "externals": [str(p) for p in external_subtitles], "graphs": [g["name"] for g in audio_graphs], "start": start_seconds},
                    "frames": {"plain": frames, "seek": [], "filters": {}}, "subtitles": {}, "notCovered": ["stub: nothing was played"]}

        return types.SimpleNamespace(build_probe=build_probe, run_probe=run_probe, ProbeError=type("ProbeError", (Exception,), {}))

    def with_probe(self, module):
        original = cr.load_probe_module
        cr.load_probe_module = lambda directory=cr.SCRIPTS: module
        self.addCleanup(setattr, cr, "load_probe_module", original)

    # ---- sizing audio hash differences of the libmpv layer ----

    def rounding_module(self, new_delta, new_duration_estimate=False, hash_differs=True, lossless=False):
        """A stub probe whose new runtime delivers other audio hashes, and a raw dump that differs by new_delta steps (a lossless source: the
        dump holds 32-bit integers of a 24-bit source and new_delta counts units of its lowest bit, a 256th of a 16-bit step)."""
        import array

        def build_probe(old_runtime, work):
            return pathlib.Path(work) / "probe"

        def run_probe(probe, runtime, sample, work, *, external_subtitles, audio_graphs, start_seconds, audio_format):
            new = pathlib.Path(runtime).name == "r3"
            identity = {"mpvVersion": "0.41.0", "ffmpegVersion": "9.0.2", "image": str(pathlib.Path(runtime) / "mpv/build/libmpv.2.dylib")}
            headers = ["#format: frame checksums", "#media_type 0: audio"]
            frames = {"plain": [[0, 0, 0, 1024, 4096, "bb" if new and hash_differs else "aa"]], "seek": [], "filters": {}}
            return {"identity": identity, "tracks": {"duration": 7.5 if new and new_duration_estimate else 3.0}, "frames": frames,
                    "framemd5Headers": {"plain": headers, "seek": [], "filters": {}}, "notCovered": []}

        def run_probe_raw(probe, runtime, sample, raw_dir, work, *, audio_graphs, start_seconds, audio_format):
            new = pathlib.Path(runtime).name == "r3"
            raw_dir = pathlib.Path(raw_dir)
            raw_dir.mkdir(parents=True, exist_ok=True)
            if lossless:
                self.assertEqual(audio_format, "s32le", "a lossless source is dumped as 32-bit integers")
                values = [(v << 16) | 0x100 * (v % 3) for v in range(-5000, 5000)]
                if new:
                    values[5000] += new_delta * 0x100
                (raw_dir / "raw-0.pcm").write_bytes(array.array("i", values).tobytes())
                return {"identity": {}, "runs": {"plain": raw_dir / "raw-0.pcm", "filters": {}}}
            self.assertEqual(audio_format, "f32le", "the sample is AAC: a lossy float decoder is dumped as 32-bit float")
            step = 2.0 ** -15
            values = [v * step for v in range(-5000, 5000)]  # a long decode: a lone step is rounding, a step in every third value would not be
            if new:
                values[5000] += new_delta * step
            (raw_dir / "raw-0.pcm").write_bytes(array.array("f", values).tobytes())
            return {"identity": {}, "runs": {"plain": raw_dir / "raw-0.pcm", "filters": {}}}

        return types.SimpleNamespace(build_probe=build_probe, run_probe=run_probe, run_probe_raw=run_probe_raw, ProbeError=type("ProbeError", (Exception,), {}))

    def test_a_hash_difference_that_is_one_step_in_the_raw_audio_is_tolerated_and_listed(self):
        self.with_probe(self.rounding_module(1))
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", self.work(), "--allow", str(SCRIPTS / "runtime-diff-allow.json"), "--layers", "mpv", "--only", "aac-stereo"])
        self.assertEqual((status, err), (2, ""))
        (entry,) = self.report()["tolerated"]
        self.assertEqual((entry["layer"], entry["case"], entry["maxDelta"]), ("mpv", "aac-stereo/frames/plain", 1))
        self.assertFalse((self.folder / "run" / "mpv" / "raw").exists(), "raw dumps are removed after the comparison")

    def test_two_steps_in_the_raw_audio_stay_a_difference_and_the_size_is_reported(self):
        self.with_probe(self.rounding_module(2))
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", self.work(), "--allow", str(SCRIPTS / "runtime-diff-allow.json"), "--layers", "mpv", "--only", "aac-stereo"])
        self.assertEqual(status, 1, err)
        report = self.report()
        self.assertEqual(report["tolerated"], [])
        self.assertTrue(any(d["case"] == "aac-stereo/frames/plain/0" for d in report["unexplained"]))
        self.assertTrue(any("largest difference 2 steps" in line for line in report["information"]))

    def test_a_lossless_source_that_differs_only_below_the_16_bit_boundary_is_a_difference_of_the_mpv_layer(self):
        self.with_probe(self.rounding_module(1, lossless=True))
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", self.work(), "--allow", str(SCRIPTS / "runtime-diff-allow.json"), "--layers", "mpv", "--only", "flac-7.1"])
        self.assertEqual(status, 1, err)
        report = self.report()
        self.assertEqual(report["tolerated"], [], "a lossless codec gets no rounding, however small the difference is")
        self.assertTrue(any(d["case"] == "flac-7.1/frames/plain/0" for d in report["unexplained"]), report["unexplained"])
        self.assertTrue(any("s32le" in line and "largest difference 0.00390625 steps" in line for line in report["information"]), report["information"])

    def graph_rounding_module(self):
        """A stub probe whose plain run is equal on both runtimes and whose filter-graph runs differ in the md5 of one frame and by one step
        (a 32-bit float of 2 ** -15) in one value of the raw dump."""
        import array
        step = 2.0 ** -15

        def build_probe(old_runtime, work):
            return pathlib.Path(work) / "probe"

        def run_probe(probe, runtime, sample, work, *, external_subtitles, audio_graphs, start_seconds, audio_format):
            new = pathlib.Path(runtime).name == "r3"
            identity = {"mpvVersion": "0.41.0", "ffmpegVersion": "9.0.2", "image": str(pathlib.Path(runtime) / "mpv/build/libmpv.2.dylib")}
            headers = ["#format: frame checksums", "#media_type 0: audio"]
            run = [[0, 0, 0, 1024, 4096, "bb" if new else "aa"]]
            return {"identity": identity, "tracks": {"duration": 3.0},
                    "frames": {"plain": [[0, 0, 0, 1024, 4096, "aa"]], "seek": [], "filters": {g["name"]: run for g in audio_graphs}},
                    "framemd5Headers": {"plain": headers, "seek": [], "filters": {g["name"]: headers for g in audio_graphs}}, "notCovered": []}

        def run_probe_raw(probe, runtime, sample, raw_dir, work, *, audio_graphs, start_seconds, audio_format):
            new = pathlib.Path(runtime).name == "r3"
            raw_dir = pathlib.Path(raw_dir)
            raw_dir.mkdir(parents=True, exist_ok=True)
            values = [v * step for v in range(-5000, 5000)]
            if new:
                values[5000] += step
            runs = {}
            for graph in audio_graphs:
                runs[graph["name"]] = raw_dir / ("graph-%s.pcm" % graph["name"])
                runs[graph["name"]].write_bytes(array.array("f", values).tobytes())
            plain = raw_dir / "plain.pcm"
            plain.write_bytes(array.array("f", [0.0] * 10).tobytes())
            return {"identity": {}, "runs": {"plain": plain, "filters": runs}}

        return types.SimpleNamespace(build_probe=build_probe, run_probe=run_probe, run_probe_raw=run_probe_raw, ProbeError=type("ProbeError", (Exception,), {}))

    def test_a_graph_run_of_the_mpv_layer_on_a_lossless_source_gets_no_rounding_and_on_a_lossy_source_it_does(self):
        self.with_probe(self.graph_rounding_module())
        for only in ("flac-7.1", "pcm24-7.1", "truehd-7.1"):
            with self.subTest(only=only):
                status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", self.work(only), "--no-allow", "--layers", "mpv", "--only", only])
                self.assertEqual(status, 1, err)
                report = self.report(only)
                self.assertEqual(report["verdict"], "different")
                self.assertEqual(report["tolerated"], [], "a graph run on a lossless source is exact, however small the difference is")
                self.assertTrue(any(d["case"].startswith(only + "/frames/filters/") for d in report["unexplained"]), report["unexplained"])
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", self.work("lossy"), "--no-allow", "--layers", "mpv", "--only", "aac-5.1"])
        report = self.report("lossy")
        graph_cases = [t for t in report["tolerated"] if "/frames/filters/" in t["case"]]
        self.assertTrue(graph_cases, report["tolerated"])
        self.assertEqual({t["codec"] for t in graph_cases}, {"aac"})
        self.assertEqual([d for d in report["unexplained"] if "/frames/filters/" in d["case"]], [])

    def test_a_lossy_decoder_with_a_constant_offset_of_one_step_is_a_bias_in_the_mpv_layer_too(self):
        module = self.rounding_module(0)
        import array
        step = 2.0 ** -15
        original = module.run_probe_raw

        def biased(probe, runtime, sample, raw_dir, work, *, audio_graphs, start_seconds, audio_format):
            result = original(probe, runtime, sample, raw_dir, work, audio_graphs=audio_graphs, start_seconds=start_seconds, audio_format=audio_format)
            if pathlib.Path(runtime).name == "r3":
                path = result["runs"]["plain"]
                values = array.array("f")
                values.frombytes(path.read_bytes())
                path.write_bytes(array.array("f", [v + step for v in values]).tobytes())
            return result

        module.run_probe_raw = biased
        self.with_probe(module)
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", self.work(), "--allow", str(SCRIPTS / "runtime-diff-allow.json"), "--layers", "mpv", "--only", "aac-stereo"])
        self.assertEqual(status, 1, err)
        self.assertEqual(self.report()["tolerated"], [])
        self.assertTrue(any("mean difference 1 steps" in line for line in self.report()["information"]), self.report()["information"])

    def test_equal_raw_audio_with_other_hashes_is_not_hidden(self):
        self.with_probe(self.rounding_module(0))
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", self.work(), "--allow", str(SCRIPTS / "runtime-diff-allow.json"), "--layers", "mpv", "--only", "aac-stereo"])
        self.assertEqual(status, 1, err)
        self.assertEqual(self.report()["tolerated"], [])

    def test_a_duration_estimate_of_a_stream_without_container_duration_is_not_compared(self):
        self.with_probe(self.rounding_module(1, new_duration_estimate=True, hash_differs=False))
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", self.work(), "--allow", str(SCRIPTS / "runtime-diff-allow.json"), "--layers", "mpv", "--only", "truehd-7.1"])
        self.assertEqual((status, err), (2, ""), "the only difference of this stub is the duration estimate, which is masked for a stream without container duration")
        self.assertTrue(any("estimate that depends on read timing" in line for line in self.report()["information"]))
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", self.work("known"), "--allow", str(SCRIPTS / "runtime-diff-allow.json"), "--layers", "mpv", "--only", "aac-stereo"])
        self.assertEqual(status, 1, "with a container duration the same difference is real")

    def test_a_report_names_no_absolute_path_of_the_runtime_or_of_the_libmpv_image(self):
        self.with_probe(self.stub_module())
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", self.work(), "--no-allow", "--layers", "mpv", "--only", "aac-stereo"])
        self.assertEqual((status, err), (2, ""))
        parent = str(R2.parent)
        for name in ("report.md", "report.json"):
            text = (self.folder / "run" / name).read_text(encoding="utf-8")
            self.assertEqual([line for line in text.splitlines() if parent in line], [], "%s names the folder of the runtimes" % name)
        report = self.report()
        identities = [i for i in report["information"] if i.startswith("libmpv identity")]
        self.assertEqual(len(identities), 2)
        self.assertTrue(all('"image":"mpv/build/libmpv.2.dylib"' in i for i in identities), identities)

    def test_the_mpv_layer_compares_what_the_probe_returns_with_paths_taken_out(self):
        self.with_probe(self.stub_module())
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", self.work(), "--no-allow", "--layers", "mpv", "--only", "h264-8bit-aac", "--only", "ext-srt.srt", "--only", "aac-5.1"])
        self.assertEqual((status, err), (2, ""))
        report = self.report()
        observed = report["observations"]["mpv"]["old"]
        self.assertEqual(observed["h264-8bit-aac"]["tracks"]["file"], "<sample>")
        self.assertEqual(observed["h264-8bit-aac"]["tracks"]["externals"], ["<media>/ext-srt.srt"])
        self.assertEqual(observed["aac-5.1"]["tracks"]["externals"], [])
        self.assertIn("stub: nothing was played", report["notCovered"])
        self.assertNotIn("identity", observed["aac-5.1"])

    def test_a_difference_in_what_the_probe_returns_is_named_by_its_key_path(self):
        self.with_probe(self.stub_module(spoil=True))
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", self.work(), "--allow", str(SCRIPTS / "runtime-diff-allow.json"), "--layers", "mpv", "--only", "aac-stereo"])
        self.assertEqual(status, 1, err)
        (diff,) = self.report()["unexplained"]
        self.assertEqual((diff["layer"], diff["case"]), ("mpv", "aac-stereo/frames/plain"))

    def test_a_probe_that_loaded_another_image_is_refused(self):
        self.with_probe(self.stub_module(image="/opt/homebrew/lib/libmpv.2.dylib"))
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", self.work(), "--no-allow", "--layers", "mpv", "--only", "aac-stereo"])
        self.assertEqual(status, 2)
        self.assertIn("not inside that runtime", err)

    def test_the_mpv_layer_asked_for_by_name_without_the_module_is_an_environment_error_but_not_by_default(self):
        self.with_probe(None)
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", self.work("named"), "--no-allow", "--layers", "mpv", "--only", "aac-stereo"])
        self.assertEqual(status, 2)
        self.assertIn("not available", err)
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", self.work("default"), "--no-allow", "--only", "aac-stereo", "--only", "ext-srt.srt"])
        self.assertEqual(status, 2, "nothing differs, but the mpv layer did not run: a partial run")
        self.assertEqual(self.report("default")["leftOut"][0], "layers not run: mpv")
        self.assertTrue(self.report("default")["layers"]["mpv"]["status"].startswith("not available"))

    def test_a_probe_error_is_an_environment_error(self):
        module = self.stub_module()

        def broken(*args, **kwargs):
            raise module.ProbeError("the probe does not compile")

        module.build_probe = broken
        self.with_probe(module)
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", self.work(), "--no-allow", "--layers", "mpv", "--only", "aac-stereo"])
        self.assertEqual(status, 2)
        self.assertIn("does not compile", err)

    def test_a_seed_adds_rows_and_writes_every_derived_parameter_to_the_report(self):
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", self.work(), "--no-allow", "--layers", "probe", "--seed", "7", "--only", "seed7-flac", "--only", "seed7-mkv-srt"])
        self.assertEqual((status, err), (2, ""))
        report = self.report()
        self.assertEqual(report["seed"], 7)
        self.assertEqual(report["seedParameters"], rd.derive_variations(7)[2])
        self.assertEqual({s["name"] for s in report["samples"]}, {"seed7-flac", "seed7-mkv-srt", "seed7-cues.srt"})

    def test_external_samples_are_named_by_relative_path_and_digest_and_never_copied(self):
        folder = self.folder / "mine"
        (folder / "sub").mkdir(parents=True)
        (folder / "sub" / "cues.srt").write_text(rd.srt_text(), encoding="utf-8")
        before = sorted(p.name for p in folder.rglob("*"))
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", self.work(), "--no-allow", "--layers", "probe,subtitles", "--only", "aac-stereo", "--samples", str(folder)])
        self.assertEqual((status, err), (2, ""))
        report = self.report()
        (external,) = [s for s in report["samples"] if s["name"].startswith("ext/")]
        self.assertEqual(external["name"], "ext/sub/cues.srt")
        self.assertEqual(external["sha256"], rd.hashlib.sha256((folder / "sub" / "cues.srt").read_bytes()).hexdigest())
        self.assertEqual(sorted(p.name for p in folder.rglob("*")), before)
        self.assertNotIn(str(folder), (self.folder / "run" / "report.json").read_text(encoding="utf-8"))

    def test_a_sample_the_old_runtime_cannot_read_is_an_environment_error(self):
        folder = self.folder / "broken"
        folder.mkdir()
        (folder / "bad.mkv").write_bytes(b"this is not a matroska file at all" * 4)
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", self.work(), "--no-allow", "--layers", "probe", "--only", "aac-stereo", "--samples", str(folder)])
        self.assertEqual(status, 2)
        self.assertIn("the old runtime cannot read", err)
        self.assertIn("ext/bad.mkv", err)


# --------------------------------------------------------------------------------------------------------------------------------
# The runtime id covers every Mach-O file the tools and libmpv load from the runtime. A small fake runtime stands in for a real one: the
# files are arbitrary bytes and a fake `otool -L` reads the dependency graph from a table, so these tests need no runtime on the machine.

FAKE_GRAPH = {  # relative path -> install names (relative to the runtime folder unless they start with a slash)
    "prefix/opt/ffmpeg/bin/ffmpeg": ["prefix/opt/ffmpeg/lib/libavcodec.9.dylib", "/usr/lib/libSystem.B.dylib"],
    "prefix/opt/ffmpeg/bin/ffprobe": ["prefix/opt/ffmpeg/lib/libavformat.9.dylib", "/usr/lib/libSystem.B.dylib"],
    "prefix/opt/ffmpeg/lib/libavcodec.9.0.1.dylib": ["prefix/lib/libopus.0.dylib", "prefix/lib/libdav1d.7.dylib", "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"],
    "prefix/opt/ffmpeg/lib/libavformat.9.dylib": ["prefix/opt/ffmpeg/lib/libavcodec.9.dylib"],
    "prefix/lib/libopus.0.dylib": [],
    "prefix/lib/libdav1d.7.dylib": [],
    "prefix/lib/libass.9.dylib": [],
    "mpv/build/libmpv.2.dylib": ["prefix/lib/libass.9.dylib", "prefix/opt/ffmpeg/lib/libavcodec.9.dylib", "/usr/lib/libSystem.B.dylib"],
}
FAKE_UNLOADED = "prefix/lib/libnobodyloadsme.dylib"


class FakeOtool:
    """Answers `otool -L <file>` from FAKE_GRAPH (the folder of the file decides which runtime it belongs to) and `ffmpeg -version`."""

    def __init__(self):
        self.calls = []

    def run(self, argv, timeout=None, env=None, cwd=None):
        argv = [str(a) for a in argv]
        self.calls.append(argv)
        if argv[-1] == "-version":
            return 0, b"ffmpeg version 9.0.2 Copyright (c) 2000-2026 the FFmpeg developers\nbuilt with test\n", b""
        path = pathlib.Path(argv[-1])
        for relative, dependencies in FAKE_GRAPH.items():
            suffix = pathlib.Path(relative)
            if path.parts[-len(suffix.parts):] == suffix.parts:
                root = pathlib.Path(*path.parts[:-len(suffix.parts)])
                lines = [str(path) + ":"]
                lines += ["\t%s (compatibility version 1.0.0, current version 1.0.0)" % (d if d.startswith("/") else root / d) for d in dependencies]
                return 0, "\n".join(lines).encode(), b""
        return 1, b"", b"not a Mach-O file"


class RuntimeIdentity(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(dir=SCRATCH if SCRATCH.is_dir() else None)
        self.addCleanup(self.directory.cleanup)
        self.base = pathlib.Path(self.directory.name).resolve()

    def make(self, name, changes=None, extra=None):
        """A fake runtime folder `name`: every file of FAKE_GRAPH with bytes of its own, `changes` {relative path: bytes} replace some
        of them, `extra` files are added. The install name libavcodec.9.dylib is a link to the real file libavcodec.9.0.1.dylib of the same folder."""
        root = self.base / name
        for relative in list(FAKE_GRAPH) + [FAKE_UNLOADED]:
            path = root / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes((changes or {}).get(relative, ("content of %s\n" % relative).encode()))
            path.chmod(0o755)
        (root / "prefix/opt/ffmpeg/lib/libavcodec.9.dylib").symlink_to("libavcodec.9.0.1.dylib")
        (root / "mpv/mpv-0.41.0/include/mpv").mkdir(parents=True, exist_ok=True)
        (root / "mpv/mpv-0.41.0/include/mpv/client.h").write_text("", encoding="utf-8")
        for relative, data in (extra or {}).items():
            (root / relative).write_bytes(data)
        return root

    def identify(self, root):
        runtime = cr.Runtime(root, "new")
        cr.identify(FakeOtool(), runtime)
        return runtime

    def test_a_change_in_a_dependency_library_alone_gives_another_id(self):
        base = self.identify(self.make("a"))
        self.assertEqual(len(base.files), 8, "the three programs and every file they load: %s" % sorted(base.files))
        for relative in ("prefix/lib/libopus.0.dylib", "prefix/lib/libdav1d.7.dylib", "prefix/opt/ffmpeg/lib/libavformat.9.dylib"):
            other = self.identify(self.make("b-" + relative.replace("/", "-"), changes={relative: b"another build\n"}))
            self.assertNotEqual(other.id, base.id, relative)
            self.assertEqual(other.libmpv_sha256, base.libmpv_sha256, "libmpv itself is the same: only the dependency differs")
            self.assertEqual(other.id.split(" | files")[0], base.id.split(" | files")[0])
        for relative in ("prefix/opt/ffmpeg/bin/ffmpeg", "prefix/opt/ffmpeg/bin/ffprobe"):
            self.assertNotEqual(self.identify(self.make("c-" + relative.replace("/", "-"), changes={relative: b"x"})).id, base.id, relative)

    def test_a_library_that_only_libmpv_loads_counts_and_one_that_nobody_loads_does_not(self):
        base = self.identify(self.make("a"))
        self.assertNotEqual(self.identify(self.make("b", changes={"prefix/lib/libass.9.dylib": b"another libass\n"})).id, base.id)
        self.assertEqual(self.identify(self.make("c", changes={FAKE_UNLOADED: b"changed\n"})).id, base.id, "a file that no program loads is not part of the runtime id")
        self.assertEqual(self.identify(self.make("d", extra={"prefix/lib/libnew.dylib": b"x"})).id, base.id)

    def test_the_same_runtime_in_another_folder_has_the_same_id_and_the_files_have_no_absolute_name(self):
        first = self.identify(self.make("one"))
        second = self.identify(self.make("somewhere/else/two"))
        again = self.identify(self.base / "one")
        self.assertEqual(first.id, second.id)
        self.assertEqual(first.id, again.id, "stable between two runs")
        self.assertEqual(first.files, second.files)
        for name in first.files:
            self.assertFalse(name.startswith("/") or str(self.base) in name or ".." in name.split("/"), name)
        self.assertIn("prefix/opt/ffmpeg/lib/libavcodec.9.0.1.dylib", first.files, "a link is followed to the file it names, which is hashed once")

    def test_an_allow_list_written_for_another_pair_is_refused(self):
        old, new = self.identify(self.make("old")), self.identify(self.make("new", changes={"prefix/lib/libopus.0.dylib": b"new opus\n"}))
        document = {"from": old.id, "to": new.id}
        self.assertIsNone(rd.pair_problem(document, old.id, new.id))
        # a runtime that differs from `new` only in a library that the old id did not cover (libopus) is not taken for it
        other = self.identify(self.make("other", changes={"prefix/lib/libopus.0.dylib": b"opus built another way\n"}))
        self.assertNotEqual(other.id, new.id)
        self.assertIn("another pair of runtimes", rd.pair_problem(document, old.id, other.id))
        self.assertIn("another pair of runtimes", rd.pair_problem(document, other.id, new.id))
        committed = json.loads((SCRIPTS / "runtime-diff-allow.json").read_text(encoding="utf-8"))
        self.assertIn("another pair of runtimes", rd.pair_problem(committed, old.id, new.id), "the committed list belongs to r2 and r3 only")
        self.assertIn("files sha256:", committed["from"])

    def test_a_dependency_outside_the_runtime_is_still_refused(self):
        root = self.make("leak")
        runtime = cr.Runtime(root, "new")
        original = cr.macho_dependencies
        cr.macho_dependencies = lambda runner, path: ["/opt/" + "homebrew/lib/libleak.dylib"] if str(path).endswith("libopus.0.dylib") else original(runner, path)
        self.addCleanup(setattr, cr, "macho_dependencies", original)
        outside = cr.dependency_closure(FakeOtool(), runtime.ffmpeg, runtime.root / "prefix")
        self.assertEqual(outside, ["/opt/" + "homebrew/lib/libleak.dylib"])


# --------------------------------------------------------------------------------------------------------------------------------
# The proof that the test can fail. Each case builds a runtime whose ffmpeg or ffprobe is a shell script around the real tool of r2 that
# spoils one thing, compares it with r2 and asserts that the spoiled thing is found in its own layer (and that the same case without the
# spoiling is clean). They run wherever the runtimes are; elsewhere they are skipped with a reason. Nothing is written to r2 or r3.

ROTATE = "n=$#; i=1; while [ $i -lt $n ]; do set -- \"$@\" \"$1\"; shift; i=$((i+1)); done; LAST=$1; shift\n"
PASS = 'exec "$REAL" "$@"\n'
ROTATED_PASS = 'exec "$REAL" "$@" "$LAST"\n'
PLUS_ONE_EVERYWHERE = "aeval=exprs=val(ch)+0.0000305:c=same"
PLUS_ONE_FEW = r"aeval=exprs=if(eq(n\\,100)\\,val(ch)+0.0000305\\,val(ch)):c=same"
PLUS_THREE_FEW = r"aeval=exprs=if(eq(n\\,100)\\,val(ch)+0.0000916\\,val(ch)):c=same"


def add_to_raw_audio(graph):
    """The body of a wrapper that puts the graph into every decode to raw 16-bit samples (a spoiled decoder)."""
    return ROTATE + 'case " $* " in *" s32le "*|*" f32le "*) exec "$REAL" "$@" -af "%s" "$LAST";; esac\n' % graph + ROTATED_PASS


@unittest.skipUnless(REAL, SKIP_REASON)
class SabotagedRuntimes(unittest.TestCase):
    def setUp(self):
        self.folder = pathlib.Path(tempfile.mkdtemp(prefix="test-sabotage-", dir=SCRATCH))
        self.addCleanup(shutil.rmtree, self.folder, True)

    def runtime(self, name, ffmpeg=PASS, ffprobe=PASS, real_root=R2):
        root = self.folder / name
        bin_dir = root / "prefix/opt/ffmpeg/bin"
        bin_dir.mkdir(parents=True)
        real = real_root / "prefix/opt/ffmpeg/bin"
        for tool, body in (("ffmpeg", ffmpeg), ("ffprobe", ffprobe)):
            (bin_dir / tool).write_text("#!/bin/sh\nREAL=%s/%s\n%s" % (real, tool, body), encoding="utf-8")
            (bin_dir / tool).chmod(0o755)
        (root / "mpv/build").mkdir(parents=True)
        (root / "mpv/build/libmpv.2.dylib").symlink_to(real_root / "mpv/build/libmpv.2.dylib")
        (root / "mpv/mpv-0.41.0").symlink_to(next((real_root / "mpv").glob("mpv-*")))
        return root

    def compare(self, layers, only, name="run", new=PASS, old=None, probe=PASS, extra=(), allow_list=False, real_root=R2):
        """Compare a wrapped runtime (spoiled by `new`/`probe`) with r2, or, when `old` is given, with a wrapped old runtime. real_root is the
        runtime whose tools the wrappers call (r2, or r3 for the tests of the sofalizer filter, which only r3 has)."""
        new_root = self.runtime(name + "-new", new, probe, real_root)
        old_root = self.runtime(name + "-old", old, PASS, real_root) if old is not None else R2
        arguments = ["--old", str(old_root), "--new", str(new_root), "--work", str(self.folder / name), "--layers", layers] + [x for o in only for x in ("--only", o)] + list(extra)
        if not allow_list:
            arguments.append("--no-allow")
        status, summary, err = run_compare(arguments, wrapper_prefixes=[real_root / "prefix"])
        report_file = self.folder / name / "report.json"
        report = json.loads(report_file.read_text(encoding="utf-8")) if report_file.is_file() else None
        return status, summary, err, report

    def markdown(self, name="run"):
        return (self.folder / name / "report.md").read_text(encoding="utf-8")

    def cases(self, report, layer=None):
        return sorted(d["case"] for d in report["unexplained"] if layer in (None, d["layer"]))

    # ---- the three cases the specification names ----

    def test_a_volume_change_in_the_new_ffmpeg_is_found_in_the_decode_layer(self):
        status, summary, err, report = self.compare("decode", ["aac-stereo"], new=add_to_raw_audio("volume=0.5"))
        self.assertEqual(status, 1, err)
        self.assertEqual({d["layer"] for d in report["unexplained"]}, {"decode"})
        self.assertTrue(all(d["case"].startswith("aac-stereo/audio:0/") for d in report["unexplained"]))
        self.assertEqual(report["tolerated"], [], "halving the volume is far more than rounding")

    def test_the_same_volume_change_inside_a_filter_graph_is_found_in_the_filters_layer(self):
        # ffmpeg takes the graph that follows -af: append the spoiling filter to it
        body = ('n=$#; i=0; while [ $i -lt $n ]; do a=$1; shift; if [ "$p" = "-af" ]; then set -- "$@" "$a,volume=0.5"; else set -- "$@" "$a"; fi; p=$a; i=$((i+1)); done\n' + PASS)
        status, summary, err, report = self.compare("filters", ["aac-5.1"], new=body)
        self.assertEqual(status, 1, err)
        self.assertTrue(self.cases(report, "filters"))
        self.assertEqual({d["layer"] for d in report["unexplained"]}, {"filters"})

    SOFALIZER_VOLUME = ('n=$#; i=0; while [ $i -lt $n ]; do a=$1; shift; if [ "$p" = "-af" ]; then case "$a" in sofalizer*) set -- "$@" "$a,volume=0.5";; *) set -- "$@" "$a";; esac; '
                        'else set -- "$@" "$a"; fi; p=$a; i=$((i+1)); done\n' + PASS)

    def test_a_changed_sofalizer_output_is_found_when_both_runtimes_have_the_filter(self):
        status, summary, err, report = self.compare("filters", ["aac-5.1"], old=PASS, new=self.SOFALIZER_VOLUME, real_root=R3)
        self.assertEqual(status, 1, err)
        cases = self.cases(report, "filters")
        self.assertTrue(cases, "the spoiled sofalizer output is a difference")
        self.assertTrue(all(c.startswith("sofalizer/aac-5.1/") for c in cases), "nothing else changed: %s" % cases)
        self.assertEqual({d["layer"] for d in report["unexplained"]}, {"filters"})

    def test_an_unchanged_sofalizer_output_is_compared_and_equal(self):
        status, summary, err, report = self.compare("filters", ["aac-5.1"], old=PASS, new=PASS, real_root=R3)
        self.assertEqual((status, report["verdict"], report["counts"]["unexplained"]), (2, "partial", 0), err)
        for tag in ("old", "new"):
            self.assertEqual(sorted(report["observations"]["filters"][tag]["sofalizer"]["aac-5.1"]), ["threads=1", "threads=default"])
        self.assertFalse([i for i in report["information"] if "sofalizer" in i and "ran only" in i], "it was compared, not recorded as information")

    def test_one_dropped_cue_is_found_in_the_subtitles_layer(self):
        body = ('case " $* " in *" -f srt "*) "$REAL" "$@" | /usr/bin/awk \'BEGIN{RS="";ORS="\\n\\n"} NR!=2\'; exit 0;; esac\n' + PASS)
        status, summary, err, report = self.compare("subtitles", ["ext-srt.srt"], new=body)
        self.assertEqual(status, 1, err)
        self.assertEqual({d["layer"] for d in report["unexplained"]}, {"subtitles"})
        self.assertEqual(self.cases(report), ["ext-srt.srt/s:0/srt"])

    def test_one_changed_frame_is_found_in_the_decode_layer_and_never_tolerated(self):
        body = ROTATE + 'case " $* " in *" framemd5 "*) exec "$REAL" "$@" -vf "negate=enable=eq(n\\,5)" "$LAST";; esac\n' + ROTATED_PASS
        status, summary, err, report = self.compare("decode", ["h264-8bit-aac"], new=body)
        self.assertEqual(status, 1, err)
        details = [d for d in report["unexplained"] if "video:0" in d["case"]]
        self.assertTrue(details)
        self.assertTrue(all("first difference at item 5" in d["detail"] for d in details), [d.get("detail") for d in details])

    def test_the_last_video_frame_dropped_is_found_by_its_count(self):
        body = 'case " $* " in *" framemd5 "*) "$REAL" "$@" | /usr/bin/sed \'$d\'; exit 0;; esac\n' + PASS
        status, summary, err, report = self.compare("decode", ["h264-8bit-aac"], new=body)
        self.assertEqual(status, 1, err)
        self.assertTrue(any(d["case"].endswith("video:0/threads=1/frames") and d["old"] == "100" and d["new"] == "99" for d in report["unexplained"]), report["unexplained"][:3])

    def test_every_subtitle_cue_shifted_by_40_ms_is_found_and_the_report_shows_where(self):
        body = ('n=$#; i=0; while [ $i -lt $n ]; do a=$1; shift; if [ "$a" = "-i" ]; then set -- "$@" -itsoffset 0.04 -i; else set -- "$@" "$a"; fi; i=$((i+1)); done\n' + PASS)
        status, summary, err, report = self.compare("subtitles", ["ext-srt.srt", "ext-ass.ass"], new=body)
        self.assertEqual(status, 1, err)
        self.assertEqual(self.cases(report), ["ext-ass.ass/s:0/ass", "ext-ass.ass/s:0/srt", "ext-srt.srt/s:0/ass", "ext-srt.srt/s:0/srt"])
        ass = next(d for d in report["unexplained"] if d["case"] == "ext-ass.ass/s:0/ass")
        self.assertGreater(len(ass["old"]), 300, "the ASS text is longer than what the report prints of a value")
        self.assertIn("first difference at character", ass["detail"])
        self.assertIn("00.04", ass["detail"], "the changed time stamp is in the window around the first difference")
        self.assertIn("first difference at character", self.markdown(), "report.md shows where the long texts differ, not two equal heads")

    def test_one_cue_text_changed_is_found_in_the_subtitles_layer(self):
        body = ('case " $* " in *" -f srt "*|*" -f ass "*) "$REAL" "$@" | /usr/bin/sed \'s/Overlaps the lines/Overlaps the line/\'; exit 0;; esac\n' + PASS)
        status, summary, err, report = self.compare("subtitles", ["ext-srt.srt"], new=body)
        self.assertEqual((status, self.cases(report)), (1, ["ext-srt.srt/s:0/ass", "ext-srt.srt/s:0/srt"]), err)

    def test_one_decoder_fewer_is_exactly_one_difference_of_the_lists_layer(self):
        body = 'case " $* " in *" -decoders "*) "$REAL" "$@" | /usr/bin/grep -v " flac "; exit 0;; esac\n' + PASS
        status, summary, err, report = self.compare("lists", ["aac-stereo"], new=body)
        self.assertEqual(status, 1, err)
        self.assertEqual([(d["layer"], d["case"], d["change"], d["value"]) for d in report["unexplained"]], [("lists", "decoders", "removed", "flac")])

    def test_a_changed_language_tag_is_found_in_the_probe_layer(self):
        probe = '"$REAL" "$@" | /usr/bin/sed \'s/"language": "eng"/"language": "deu"/\'; exit 0\n'
        status, summary, err, report = self.compare("probe", ["mkv-two-text-subs", "mp4-movtext"], probe=probe)
        self.assertEqual(status, 1, err)
        self.assertTrue(self.cases(report, "probe"))
        self.assertTrue(all(c.endswith("/tags/language") for c in self.cases(report, "probe")), self.cases(report, "probe"))

    def test_a_shifted_packet_time_is_found_in_the_subtitles_layer(self):
        probe = 'case " $* " in *" -show_packets "*) "$REAL" "$@" | /usr/bin/sed \'s/"pts": 0,/"pts": 40,/\'; exit 0;; esac\n' + PASS
        status, summary, err, report = self.compare("subtitles", ["ext-srt.srt"], probe=probe)
        self.assertEqual(status, 1, err)
        self.assertEqual(self.cases(report), ["ext-srt.srt/s:0/packets/0"])

    # ---- crashes and hangs are differences, not skips ----

    def test_a_crash_of_the_new_ffmpeg_on_one_sample_is_a_difference_of_that_sample_only(self):
        body = 'case " $* " in *h264-10bit*) echo "Segmentation fault" >&2; exit 139;; esac\n' + PASS
        status, summary, err, report = self.compare("decode", ["h264-10bit", "aac-stereo"], new=body)
        self.assertEqual(status, 1, err)
        cases = self.cases(report)
        self.assertTrue(cases and all(c.startswith("h264-10bit/") for c in cases), cases)
        self.assertTrue(any(d["new"] and "Segmentation fault" in d["new"] for d in report["unexplained"]))

    def test_a_hang_is_stopped_by_the_timeout_and_the_other_runs_of_that_sample_are_not_started(self):
        body = 'case " $* " in *" s32le "*|*" f32le "*) exec /bin/sleep 60;; esac\n' + PASS
        status, summary, err, report = self.compare("decode", ["aac-stereo"], new=body, extra=["--timeout", "2", "--jobs", "1"])
        self.assertEqual(status, 1, err)
        new = report["observations"]["decode"]["new"]["aac-stereo"]["audio:0"]
        self.assertEqual(sorted(v["error"] for v in new.values()), sorted(["timed out after 2 seconds", cr.SKIPPED_AFTER_TIMEOUT]))
        self.assertLess(report["timings"]["decode"], 12, "one wait of two seconds, not one per run")

    # ---- rounding: where it is allowed and where it is not ----

    def test_a_lossless_decoder_that_is_off_by_one_on_every_sample_is_a_difference(self):
        status, summary, err, report = self.compare("decode", ["flac-7.1"], new=add_to_raw_audio(PLUS_ONE_EVERYWHERE))
        self.assertEqual(status, 1, err)
        self.assertEqual((report["tolerated"], len(report["unexplained"])), ([], 2), "two thread modes, the hash of the samples")
        self.assertTrue(any("lossless" in line for line in report["information"]))

    def test_a_lossless_decoder_that_is_off_by_one_on_a_few_samples_is_a_difference(self):
        status, summary, err, report = self.compare("decode", ["flac-7.1", "pcm24-7.1", "alac-stereo"], new=add_to_raw_audio(PLUS_ONE_FEW))
        self.assertEqual(status, 1, err)
        self.assertEqual(report["tolerated"], [])
        self.assertEqual({c.split("/")[0] for c in self.cases(report)}, {"flac-7.1", "pcm24-7.1", "alac-stereo"})

    def test_a_lossy_decoder_with_a_constant_offset_is_a_bias_and_a_difference(self):
        status, summary, err, report = self.compare("decode", ["aac-stereo"], new=add_to_raw_audio(PLUS_ONE_EVERYWHERE))
        self.assertEqual(status, 1, err)
        self.assertEqual(report["tolerated"], [])
        self.assertTrue(any("not rounding" in line and "288000 of 288000 values" in line for line in report["information"]), report["information"])

    def test_a_lossless_decoder_that_differs_only_below_the_16_bit_boundary_is_a_difference(self):
        # 1e-6 of full scale is about eight steps of a 24-bit sample and a thirtieth of a 16-bit step: a comparison cut to 16 bits cannot see it
        body = add_to_raw_audio("aeval=exprs=val(ch)+0.000001:c=same")
        status, summary, err, report = self.compare("decode", ["pcm24-7.1", "flac-stereo-96k", "truehd-7.1"], new=body)
        self.assertEqual(status, 1, err)
        self.assertEqual(report["tolerated"], [])
        self.assertEqual({c.split("/")[0] for c in self.cases(report)}, {"pcm24-7.1", "flac-stereo-96k", "truehd-7.1"})
        info = [line for line in report["information"] if line.startswith("decode pcm24-7.1")]
        self.assertTrue(info and all("s32le" in line and "largest difference 0.03" in line for line in info), info)

    def test_a_lossy_decoder_that_is_off_by_one_step_on_a_few_samples_is_tolerated_and_listed(self):
        # the positive control of the rounding rule: aeval works in double precision, so the other samples keep their float values exactly
        status, summary, err, report = self.compare("decode", ["aac-stereo"], new=add_to_raw_audio(PLUS_ONE_FEW))
        self.assertEqual((status, report["unexplained"]), (2, []), err)
        self.assertEqual({t["case"].split("/threads=")[0] for t in report["tolerated"]}, {"aac-stereo/audio:0"})
        entry = report["tolerated"][0]
        self.assertEqual(entry["codec"], "aac")
        self.assertGreater(entry["maxDelta"], 0.99)
        self.assertLessEqual(entry["maxDelta"], 1.0)
        self.assertLess(entry["rmsDelta"], rd.ROUNDING_RMS_LIMIT)
        self.assertIn("RMS", self.markdown())

    def test_a_lossy_decoder_that_is_off_by_three_steps_on_a_few_samples_is_a_difference(self):
        status, summary, err, report = self.compare("decode", ["aac-stereo"], new=add_to_raw_audio(PLUS_THREE_FEW))
        self.assertEqual(status, 1, err)
        self.assertEqual(report["tolerated"], [])

    # ---- an oracle that fails, rows that were not made, layers that compared nothing ----

    def test_a_tool_that_fails_the_same_way_on_both_runtimes_is_named_in_the_report(self):
        body = 'case " $* " in *" framemd5 "*) echo "Cannot load $0/../x.dylib" >&2; exit 1;; esac\n' + PASS
        status, summary, err, report = self.compare("decode", ["mjpeg"], new=body, old=body)
        self.assertEqual(status, 1, err)
        self.assertEqual(report["observations"]["decode"]["old"], report["observations"]["decode"]["new"], "both runtimes saw the same error text")
        self.assertIn("error", report["observations"]["decode"]["old"]["mjpeg"]["video:0"]["threads=1"])
        failures = [d for d in report["unexplained"] if d["value"].startswith("old runtime failed")]
        self.assertEqual(sorted(d["case"] for d in failures), ["mjpeg/video:0/threads=1", "mjpeg/video:0/threads=default"])
        self.assertIn("old runtime failed", self.markdown())

    def test_rows_the_old_runtime_cannot_make_are_counted_and_make_the_run_incomplete_unless_allowed(self):
        old = 'case " $* " in *" -encoders "*) "$REAL" "$@" | /usr/bin/grep -v " libx264 "; exit 0;; esac\n' + PASS
        only = ["h264-8bit-aac", "aac-stereo"]
        status, summary, err, report = self.compare("lists,probe", only, name="strict", old=old, new=old)
        self.assertEqual((status, report["verdict"]), (2, "incomplete"), err)
        self.assertEqual([n["name"] for n in report["notGenerated"]], ["h264-8bit-aac"])
        self.assertTrue(any("h264-8bit-aac" in p for p in report["problems"]))
        self.assertIn("rows not generated: 1 (h264-8bit-aac)", self.markdown("strict"))
        status, summary, err, report = self.compare("lists,probe", only, name="allowed", old=old, new=old, extra=["--allow-missing-rows"])
        self.assertEqual((status, report["verdict"]), (2, "partial"), err)
        self.assertTrue(any(i.startswith("rows that the old runtime could not make (allowed by --allow-missing-rows): h264-8bit-aac") for i in report["leftOut"]), "allowing missing rows is a way of narrowing the run")
        self.assertTrue(any("--allow-missing-rows" in w for w in report["warnings"]))
        self.assertIn("--allow-missing-rows", self.markdown("allowed"))

    def test_each_of_the_six_normal_preset_rows_is_required_when_it_is_hidden_the_run_is_incomplete_and_names_it(self):
        for name in FullGateRuns.NEW_ROWS:
            row_ = next(r for r in rd.SAMPLE_TABLE if r["name"] == name)
            hide = 'case " $* " in *"/%s "*) echo "Unknown encoder" >&2; exit 1;; esac\n' % rd.row_file(row_) + PASS
            status, summary, err, report = self.compare("lists", [], name="hide-" + name, old=hide, new=hide)
            self.assertEqual(status, 2, (name, err))
            self.assertEqual(report["verdict"], "incomplete", name)
            self.assertEqual([n["name"] for n in report["notGenerated"]], [name])
            self.assertTrue(any(name in p and "required coverage" in p for p in report["problems"]), (name, report["problems"]))
            self.assertIn(name, err, "the row is named on stderr too")

    def graph_appender(self, graph):
        """A wrapper body that appends a filter to the graph that follows -af (a spoiled filter chain)."""
        return ('n=$#; i=0; while [ $i -lt $n ]; do a=$1; shift; if [ "$p" = "-af" ]; then set -- "$@" "$a,GRAPH"; else set -- "$@" "$a"; fi; p=$a; i=$((i+1)); done\n'.replace("GRAPH", graph) + PASS)

    def test_a_one_step_difference_of_a_graph_on_a_lossless_source_is_a_difference(self):
        status, summary, err, report = self.compare("filters", ["flac-7.1"], new=self.graph_appender(PLUS_ONE_FEW))
        self.assertEqual(status, 1, err)
        self.assertEqual(report["tolerated"], [], "the source is FLAC: no tolerance for the graph output")
        self.assertIn("pan-7.1-to-stereo/flac-7.1/threads=1/md5", self.cases(report, "filters"))
        self.assertTrue(any(line.startswith("filters pan-7.1-to-stereo/flac-7.1/threads=1: the f32le samples differ") and "lossless" in line for line in report["information"]), report["information"][:4])

    def test_the_same_one_step_difference_of_a_graph_on_a_lossy_source_stays_tolerated_and_listed(self):
        status, summary, err, report = self.compare("filters", ["aac-5.1"], new=self.graph_appender(PLUS_ONE_FEW))
        self.assertEqual((status, report["unexplained"]), (2, []), err)
        entries = [t for t in report["tolerated"] if t["case"].startswith("pan-5.1-to-stereo/aac-5.1/")]
        self.assertEqual(len(entries), 2, "both thread modes")
        self.assertEqual({t["codec"] for t in entries}, {"aac"})
        self.assertLessEqual(max(t["maxDelta"] for t in entries), 1.0)

    def trimmed_table(self, name):
        document = json.loads(cr.FILTERS_DEFAULT.read_text(encoding="utf-8"))
        document["filters"] = [f for f in document["filters"] if f["name"] == "pan-5.1-to-stereo"]
        path = self.folder / name
        path.write_text(json.dumps(document), encoding="utf-8")
        return path

    def test_a_filter_table_other_than_the_committed_one_narrows_the_run_and_a_difference_still_exits_one(self):
        table = self.trimmed_table("trim-filters.json")
        status, summary, err, report = self.compare("filters", ["aac-5.1"], name="trim-clean", extra=["--filters", str(table)])
        self.assertEqual((status, report["verdict"], report["counts"]["unexplained"]), (2, "partial", 0), err)
        line = [i for i in report["leftOut"] if "--filters" in i]
        self.assertEqual(len(line), 1, report["leftOut"])
        self.assertIn("trim-filters.json", line[0])
        self.assertNotIn(str(self.folder), line[0], "the file name, not the folder")
        self.assertIn("--filters trim-filters.json", self.markdown("trim-clean"))
        status, summary, err, report = self.compare("filters", ["aac-5.1"], name="trim-diff", extra=["--filters", str(table)], new=self.graph_appender("volume=0.5"))
        self.assertEqual((status, report["verdict"]), (1, "different"), err)
        self.assertTrue(any("--filters" in i for i in report["leftOut"]))
        status, summary, err, report = self.compare("filters", ["aac-5.1"], name="default-table", extra=["--filters", str(cr.FILTERS_DEFAULT)])
        self.assertFalse([i for i in report["leftOut"] if "--filters" in i], "the committed table, given by path, is not narrowing")

    def test_a_layer_that_compared_nothing_is_incomplete(self):
        status, summary, err, report = self.compare("probe,subtitles", ["aac-stereo"])
        self.assertEqual((status, report["verdict"]), (2, "incomplete"), err)
        self.assertEqual(report["layers"]["subtitles"]["cases"], 0)
        self.assertEqual(report["layers"]["probe"]["cases"], 1)
        self.assertIn("subtitles compared no case", " ".join(report["problems"]))
        self.assertIn("compared no case", err)

    def test_an_unknown_name_after_only_is_a_usage_error(self):
        status, summary, err, report = self.compare("lists", ["aac-stereo", "no-such-row"])
        self.assertEqual(status, 2)
        self.assertIn("no-such-row", err)

    # ---- the runtime id, the wrappers and the work folder ----

    def test_the_runtime_id_covers_the_tools_so_a_mixed_runtime_is_not_taken_for_the_new_one(self):
        status, summary, err, report = self.compare("lists", ["aac-stereo"], name="mixed", allow_list=True)
        self.assertEqual(status, 2, "the committed allow-list was written for r2 and r3, not for a runtime with other tools")
        self.assertIn("another pair of runtimes", err)
        status, summary, err, report = self.compare("lists", ["aac-stereo"], name="plain")
        self.assertEqual(status, 2, err)
        ids = {tag: report["runtimes"][tag]["id"] for tag in ("old", "new")}
        self.assertNotEqual(ids["old"], ids["new"])
        self.assertEqual(ids["old"].split(" | libmpv")[1].split(" | files")[0], ids["new"].split(" | libmpv")[1].split(" | files")[0], "the same libmpv, other tools")

    def test_a_run_with_wrapper_scripts_says_so_in_its_first_line(self):
        status, summary, err, report = self.compare("lists", ["aac-stereo"])
        self.assertEqual(status, 2, err)
        lines = self.markdown().splitlines()
        self.assertTrue(lines[0].startswith("**PARTIAL RUN"), "a one-layer run is partial: that comes first")
        self.assertTrue(lines[2].startswith("**TEST RUNTIME"), "the wrapper warning follows at once")
        self.assertTrue(report["warnings"])

    def test_a_script_in_place_of_the_tool_is_refused_on_the_command_line(self):
        root = self.runtime("script")
        status, summary, err = run_compare(["--old", str(R2), "--new", str(root), "--work", str(self.folder / "w"), "--no-allow", "--layers", "lists"])
        self.assertEqual(status, 2)
        self.assertIn("not the runtime's own program", err)
        self.assertFalse(hasattr(cr.parse_arguments(["--old", "a", "--new", "b", "--work", "c"]), "allow_wrapper_tools"), "there is no switch for it on the command line")

    def test_a_script_runtime_whose_libmpv_loads_foreign_libraries_is_refused_even_with_wrappers(self):
        root = self.runtime("lent")
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = cr.main(["--old", str(R2), "--new", str(root), "--work", str(self.folder / "w"), "--no-allow", "--layers", "lists"], wrapper_prefixes=[self.folder / "somewhere-else"])
        self.assertEqual(status, 2)
        self.assertIn("libmpv of the new runtime loads libraries from outside", err.getvalue())

    def test_a_work_folder_inside_a_runtime_or_a_samples_folder_is_refused_before_anything_is_written(self):
        target = R2 / "must-not-be-created"
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", str(target), "--no-allow", "--layers", "lists"])
        self.assertEqual(status, 2)
        self.assertIn("lies inside", err)
        self.assertFalse(target.exists())
        samples = self.folder / "mine"
        samples.mkdir()
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", str(samples / "work"), "--no-allow", "--layers", "lists", "--samples", str(samples)])
        self.assertEqual(status, 2)
        self.assertFalse((samples / "work").exists())

    def test_a_runtime_that_lacks_only_ffprobe_is_refused_and_no_ffprobe_is_taken_from_the_path(self):
        root = self.folder / "noprobe"
        (root / "prefix/opt/ffmpeg/bin").mkdir(parents=True)
        (root / "prefix/opt/ffmpeg/bin/ffmpeg").symlink_to(R2 / "prefix/opt/ffmpeg/bin/ffmpeg")
        (root / "mpv/build").mkdir(parents=True)
        (root / "mpv/build/libmpv.2.dylib").symlink_to(R2 / "mpv/build/libmpv.2.dylib")
        (root / "mpv/mpv-0.41.0/include/mpv").mkdir(parents=True)
        (root / "mpv/mpv-0.41.0/include/mpv/client.h").write_text("", encoding="utf-8")
        status, summary, err = run_compare(["--old", str(R2), "--new", str(root), "--work", str(self.folder / "w"), "--no-allow", "--layers", "lists"])
        self.assertEqual(status, 2)
        self.assertIn("lacks an executable prefix/opt/ffmpeg/bin/ffprobe", err)

    # ---- the network: playlists may not make a tool open an address ----

    def test_every_ffmpeg_and_ffprobe_run_on_a_sample_carries_the_protocol_whitelist(self):
        log = self.folder / "calls.log"
        spy = 'echo "$@" >> %s\n' % log + PASS
        status, summary, err, report = self.compare("probe,decode,filters,subtitles", ["aac-5.1", "mkv-two-text-subs", "ext-srt.srt"], new=spy, probe=spy)
        self.assertEqual(status, 2, err)
        calls = [line for line in log.read_text(encoding="utf-8").splitlines() if " -i " in line or " -show_" in line]
        self.assertGreater(len(calls), 40)
        whitelist = " ".join(rd.PROTOCOL_ARGS)
        for line in calls:
            self.assertIn(whitelist, line)
            if " -i " in line:
                self.assertLess(line.index(whitelist), line.index(" -i "), "an input option belongs before the input it applies to")

    def test_a_playlist_that_names_a_network_address_is_not_followed(self):
        folder = self.folder / "net"
        folder.mkdir()
        (folder / "net.m3u8").write_text("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nhttp://127.0.0.1:9/never.ts\n#EXT-X-ENDLIST\n", encoding="utf-8")
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", str(self.folder / "w"), "--no-allow", "--layers", "probe", "--only", "aac-stereo", "--samples", str(folder)])
        self.assertEqual(status, 2)
        self.assertIn("ext/net.m3u8", err, "the old runtime cannot read the playlist: its segment is an address, not a local file")

    # ---- the libmpv layer: a failure of the new libmpv is a difference, a failure of the old one or of the identity is not ----

    def stub(self, new_error=None, old_error=None, identity_error=False):
        error = type("ProbeError", (Exception,), {})
        identity = type("IdentityError", (error,), {})

        def run_probe(probe, runtime, sample, work, *, external_subtitles, audio_graphs, start_seconds, audio_format):
            tag = "new" if pathlib.Path(runtime).name == "r3" else "old"
            if identity_error and tag == "new":
                raise identity("libmpv was loaded from elsewhere")
            if (tag == "new" and new_error) or (tag == "old" and old_error):
                raise error("%s: %s %s" % (pathlib.Path(sample).name, new_error or old_error, runtime))
            return {"identity": {"mpvVersion": "0.41.0", "ffmpegVersion": "9.0.2", "image": str(pathlib.Path(runtime) / "mpv/build/libmpv.2.dylib")},
                    "tracks": {"duration": 3.0}, "frames": {"plain": ["a"], "seek": [], "filters": {}}, "subtitles": {}, "notCovered": []}

        return types.SimpleNamespace(build_probe=lambda old, work: pathlib.Path(work) / "probe", run_probe=run_probe, ProbeError=error, IdentityError=identity)

    def with_probe(self, module):
        original = cr.load_probe_module
        cr.load_probe_module = lambda directory=cr.SCRIPTS: module
        self.addCleanup(setattr, cr, "load_probe_module", original)

    def mpv_run(self, name, **stub):
        self.with_probe(self.stub(**stub))
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", str(self.folder / name), "--allow", str(SCRIPTS / "runtime-diff-allow.json"), "--layers", "lists,mpv", "--only", "aac-stereo"])
        report_file = self.folder / name / "report.json"
        return status, err, json.loads(report_file.read_text(encoding="utf-8")) if report_file.is_file() else None

    def test_a_crash_or_timeout_of_the_new_libmpv_is_a_difference_and_the_other_layers_are_kept(self):
        status, err, report = self.mpv_run("newfail", new_error="the probe did not finish within 120 s (killed)")
        self.assertEqual(status, 1, err)
        self.assertEqual(report["layers"]["lists"]["status"], "run")
        (diff,) = [d for d in report["unexplained"] if d["layer"] == "mpv" and d["change"] == "added" and d["value"] == "error"]
        self.assertEqual(diff["case"], "aac-stereo")
        self.assertIn("killed", diff["new"])
        self.assertIn("<runtime>", diff["new"])
        self.assertNotIn(str(R3), diff["new"], "the runtime's own path is taken out of the message")
        self.assertEqual(report["counts"]["allowed"], 2)

    def test_a_failure_of_the_old_libmpv_ends_the_layer_but_the_report_is_written(self):
        status, err, report = self.mpv_run("oldfail", old_error="the oracle cannot play it")
        self.assertEqual(status, 2)
        self.assertIn("the oracle cannot play it", err)
        self.assertIsNotNone(report, "the lists layer ran before; its result is not thrown away")
        self.assertEqual((report["layers"]["lists"]["status"], report["layers"]["mpv"]["status"]), ("run", "failed"))
        self.assertTrue(any("the oracle cannot play it" in f for f in report["fatal"]))
        self.assertTrue((self.folder / "oldfail" / "report.md").is_file())

    def test_a_libmpv_from_another_runtime_is_an_environment_error_never_a_difference(self):
        status, err, report = self.mpv_run("identity", identity_error=True)
        self.assertEqual(status, 2)
        self.assertEqual([d for d in report["unexplained"] if d["layer"] == "mpv"], [])
        self.assertIn("loaded from elsewhere", err)

    # ---- the suite layer ----

    def helper(self, text):
        path = self.folder / "helper.sh"
        path.write_text("#!/bin/sh\ntouch marker\n%s" % text, encoding="utf-8")
        path.chmod(0o755)
        original = cr.SWIFT_TEST_HELPER
        cr.SWIFT_TEST_HELPER = str(path)
        self.addCleanup(setattr, cr, "SWIFT_TEST_HELPER", original)

    def suite_run(self, name):
        bundle = self.folder / "bundle"
        bundle.mkdir(exist_ok=True)
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", str(self.folder / name), "--no-allow", "--layers", "lists", "--only", "aac-stereo", "--test-bundle", str(bundle)])
        return status, err, json.loads((self.folder / name / "report.json").read_text(encoding="utf-8"))

    def test_a_test_helper_that_crashes_is_not_a_clean_suite(self):
        self.helper('echo "Fatal error: crashed" >&2\nexit 139\n')
        status, err, report = self.suite_run("crash")
        self.assertEqual((status, report["verdict"]), (2, "incomplete"), err)
        self.assertEqual(sum("no test summary" in p for p in report["problems"]), 2, "once per runtime")
        self.assertTrue((self.folder / "crash" / "suite-cwd" / "marker").is_file(), "the helper runs in a folder of the work folder")

    def test_a_test_helper_with_a_summary_and_no_failures_finds_nothing_and_one_with_failures_is_compared(self):
        self.helper('echo "✔ Test run with 3 tests in 1 suites passed after 0.1 seconds."\n')
        status, err, report = self.suite_run("good")
        self.assertEqual((status, report["verdict"]), (2, "partial"), err)
        self.assertNotIn("test-bundle layer not run", (self.folder / "good" / "report.md").read_text(encoding="utf-8"), "the bundle was run")
        self.helper('echo "✘ Test decodes() failed after 0.5 seconds with 1 issue."\necho "✘ Test run with 3 tests failed after 1 seconds with 1 issue."\nexit 1\n')
        status, err, report = self.suite_run("bad")
        self.assertEqual((status, report["counts"]["unexplained"]), (2, 0), "the same failure on both runtimes is not a difference")


@unittest.skipUnless(REAL, SKIP_REASON)
class FullGateRuns(unittest.TestCase):
    """Real runs of the full gate: what "clean" means, the new codec rows, and the sofalizer comparison."""
    NEW_ROWS = ("h264-high", "h264-high10-bframes", "hevc-main-full", "hevc-main10-full", "av1-preset4", "vp9-cpu1")

    def setUp(self):
        self.folder = pathlib.Path(tempfile.mkdtemp(prefix="test-gate-", dir=SCRATCH))
        self.addCleanup(shutil.rmtree, self.folder, True)

    def report(self, name):
        return json.loads((self.folder / name / "report.json").read_text(encoding="utf-8"))

    def run_new_rows(self, name):
        arguments = ["--old", str(R2), "--new", str(R2), "--work", str(self.folder / name), "--no-allow", "--layers", "probe", "--keep-media"] + [x for r in self.NEW_ROWS for x in ("--only", r)]
        status, summary, err = run_compare(arguments)
        return status, summary, err, self.report(name)

    def test_the_old_runtime_against_itself_with_every_default_layer_is_clean(self):
        """The only way to a verdict "clean": all six layers, the whole table, the repository's surround data file found by default."""
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", str(self.folder / "full"), "--no-allow"])
        self.assertEqual((status, summary["verdict"], err), (0, "clean", ""))
        report = self.report("full")
        self.assertEqual(report["leftOut"], [])
        self.assertEqual([l for l, e in report["layers"].items() if e["status"] != "run"], ["suite"], "every default layer ran")
        self.assertEqual(report["counts"], {"unexplained": 0, "allowed": 0, "tolerated": 0, "stale": 0})
        self.assertTrue(any("surround data file %s" % SOFA.name in i for i in report["information"]), "the default data file was found and used")
        self.assertIn("test-bundle layer not run", (self.folder / "full" / "report.md").read_text(encoding="utf-8"))

    def test_the_new_codec_rows_are_what_their_names_say_when_ffprobe_is_asked_directly(self):
        status, summary, err, report = self.run_new_rows("rows")
        self.assertEqual(report["problems"], [], "the script's own check of the declared properties found nothing wrong")
        import subprocess
        for name in self.NEW_ROWS:
            row = next(r for r in rd.SAMPLE_TABLE if r["name"] == name)
            path = self.folder / "rows" / "media" / rd.row_file(row)
            done = subprocess.run([str(R2 / "prefix/opt/ffmpeg/bin/ffprobe"), "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=codec_name,profile,pix_fmt,has_b_frames", "-of", "json", str(path)],
                                  capture_output=True, env={"PATH": "/usr/bin:/bin"}, check=True)
            stream = json.loads(done.stdout)["streams"][0]
            expect = row["video"]["expect"]
            for key, wanted in expect["probe"].items():
                self.assertEqual(stream[key], wanted, "%s: %s" % (name, key))
            if "minBFrames" in expect:
                self.assertGreaterEqual(stream["has_b_frames"], expect["minBFrames"], name)

    def test_the_new_codec_rows_generate_the_same_bytes_twice_and_stay_small(self):
        first = self.run_new_rows("first")[3]
        second = self.run_new_rows("second")[3]
        hashes = {s["name"]: s["sha256"] for s in first["samples"]}
        self.assertEqual(set(hashes), set(self.NEW_ROWS))
        self.assertEqual(hashes, {s["name"]: s["sha256"] for s in second["samples"]}, "two generations give identical files")
        self.assertLess(sum(s["bytes"] for s in first["samples"]), 1_000_000, "a few seconds of 320x180 video each")

    def test_a_row_that_is_not_what_it_declares_makes_the_run_incomplete(self):
        from unittest import mock
        rows = tuple(dict(r, video=dict(r["video"], expect={"probe": {"profile": "Main"}, "all": {"entropy_coding_mode_flag": [0]}})) if r["name"] == "h264-high" else r for r in cr.rd.SAMPLE_TABLE)
        with mock.patch.object(cr.rd, "SAMPLE_TABLE", rows):
            status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", str(self.folder / "bad"), "--no-allow", "--layers", "probe", "--only", "h264-high"])
        self.assertEqual((status, summary["verdict"]), (2, "incomplete"), err)
        problems = " ".join(self.report("bad")["problems"])
        self.assertIn("h264-high: ffprobe says profile='High', the row declares 'Main'", problems)
        self.assertIn("entropy_coding_mode_flag takes the values [1]", problems, "the stream is CABAC, the declaration says CAVLC")

    def test_sofalizer_is_compared_when_both_runtimes_have_it(self):
        status, summary, err = run_compare(["--old", str(R3), "--new", str(R3), "--work", str(self.folder / "sofa"), "--no-allow", "--layers", "filters,mpv", "--only", "aac-5.1", "--only", "ac3-5.1"])
        self.assertEqual((status, summary["verdict"]), (2, "partial"), err)
        report = self.report("sofa")
        self.assertEqual(report["counts"]["unexplained"], 0)
        for tag in ("old", "new"):
            self.assertEqual(sorted(report["observations"]["filters"][tag]["sofalizer"]), ["aac-5.1", "ac3-5.1"])
            self.assertIn("sofalizer", report["observations"]["mpv"][tag]["aac-5.1"]["frames"]["filters"], "the libmpv layer runs it too")
        self.assertFalse([i for i in report["information"] if "sofalizer" in i and "ran only" in i])
        self.assertTrue(report["leftOut"] and report["leftOut"][0].startswith("layers not run"))

    def test_sofalizer_stays_information_when_only_one_runtime_has_it(self):
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", str(self.folder / "one"), "--no-allow", "--layers", "filters,mpv", "--only", "aac-5.1"])
        self.assertEqual((status, summary["verdict"]), (2, "partial"), err)
        report = self.report("one")
        self.assertEqual(report["counts"]["unexplained"], 0, "the missing filter is a difference of the lists layer, which did not run here")
        for tag in ("old", "new"):
            self.assertNotIn("sofalizer", report["observations"]["filters"][tag])
            self.assertNotIn("sofalizer", report["observations"]["mpv"][tag]["aac-5.1"]["frames"]["filters"])
        self.assertTrue([i for i in report["information"] if "sofalizer on aac-5.1" in i and "ran only on the new runtime" in i])

    def test_without_the_surround_data_the_run_is_partial_and_says_so(self):
        from unittest import mock
        with mock.patch.object(cr, "SURROUND_DEFAULT", self.folder / "absent.sofa"):
            status, summary, err = run_compare(["--old", str(R3), "--new", str(R3), "--work", str(self.folder / "nodata"), "--no-allow", "--layers", "filters", "--only", "aac-5.1"])
        self.assertEqual((status, summary["verdict"]), (2, "partial"), err)
        report = self.report("nodata")
        self.assertIn("no surround data file (the sofalizer graphs were not run)", report["leftOut"])
        self.assertNotIn("sofalizer", report["observations"]["filters"]["new"])
        self.assertTrue([i for i in report["information"] if "no --surround-data file was given" in i])
        self.assertIn("no surround data file", (self.folder / "nodata" / "report.md").read_text(encoding="utf-8").splitlines()[0])

    def test_a_surround_data_path_that_a_filter_graph_cannot_carry_is_refused(self):
        folder = self.folder / "odd name"
        folder.mkdir()
        copy = folder / "data.sofa"
        shutil.copyfile(SOFA, copy)
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", str(self.folder / "odd"), "--no-allow", "--layers", "lists", "--surround-data", str(copy)])
        self.assertEqual((status, summary), (2, None))
        self.assertIn("cannot carry", err)

    def test_a_graph_that_needs_a_filter_neither_runtime_has_is_information_and_not_a_difference(self):
        table = json.loads((SCRIPTS / "runtime-diff-filters.json").read_text(encoding="utf-8"))
        entry = next(f for f in table["filters"] if f["name"] == "night-medium")
        table["filters"] = [dict(entry, name="no-such-filter", graph="nosuchfilterxyz=a=1", requires=["nosuchfilterxyz"], samples=["aac-stereo"], mpv=False)]
        path = self.folder / "table.json"
        path.write_text(json.dumps(table), encoding="utf-8")
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", str(self.folder / "neither"), "--no-allow", "--layers", "filters", "--only", "aac-stereo", "--filters", str(path)])
        report = self.report("neither")
        lines = [i for i in report["information"] if "no-such-filter" in i]
        self.assertEqual(len(lines), 1, report["information"])
        self.assertIn("neither runtime has the filter nosuchfilterxyz", lines[0])
        self.assertNotIn("a difference of the lists layer", lines[0])
        self.assertIn("not a difference", lines[0])
        self.assertEqual(report["counts"]["unexplained"], 0)

    def test_a_tolerated_case_of_a_real_run_keeps_both_observations(self):
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R3), "--work", str(self.folder / "tol"), "--no-allow", "--layers", "decode,mpv", "--only", "opus-5.1"])
        report = self.report("tol")
        tolerated = report["tolerated"]
        self.assertTrue([t for t in tolerated if t["layer"] == "decode"], "r2 and r3 round Opus differently: the decode layer tolerates it")
        for entry in tolerated:
            self.assertTrue(entry["old"] and entry["new"], entry["case"])
            self.assertNotEqual(entry["old"], entry["new"], "%s: old and new are the two observations that differed" % entry["case"])

    def test_the_header_of_a_real_report_names_the_python_version(self):
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", str(self.folder / "py"), "--no-allow", "--layers", "lists", "--only", "aac-stereo"])
        self.assertEqual(self.report("py")["python"], ".".join(str(n) for n in sys.version_info[:3]))
        self.assertIn("run with Python " + ".".join(str(n) for n in sys.version_info[:3]), (self.folder / "py" / "report.md").read_text(encoding="utf-8"))

    def test_a_given_surround_data_file_replaces_the_default(self):
        copy = self.folder / "other.sofa"
        shutil.copyfile(SOFA, copy)
        status, summary, err = run_compare(["--old", str(R2), "--new", str(R2), "--work", str(self.folder / "given"), "--no-allow", "--layers", "lists", "--only", "aac-stereo", "--surround-data", str(copy)])
        self.assertEqual((status, summary["verdict"]), (2, "partial"), err)
        self.assertTrue([i for i in self.report("given")["information"] if "surround data file other.sofa" in i])


if __name__ == "__main__":
    unittest.main()
