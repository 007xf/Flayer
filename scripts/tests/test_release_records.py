"""Unit tests for scripts/flayer_release_records.py (the record checks of scripts/package-flayer.py), the surround data tool, the generated
documents and the wiring of the packager and of verify-portable-bundle.py.

Run: python3 -I scripts/tests/test_release_records.py
Only temporary folders are used; nothing is packaged, built or downloaded.
"""
from __future__ import annotations

import contextlib
import copy
import hashlib
import io
import importlib.util
import json
import pathlib
import re
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
SCRIPTS = pathlib.Path(__file__).resolve().parents[1]
REPO = SCRIPTS.parent


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


records = load("flayer_release_records_test", "flayer_release_records.py")
surround = load("flayer_surround_data_test", "make-surround-data.py")
sources_table = load("flayer_sources_table_records_test", "generate-sources-table.py")
notices = load("flayer_notices_records_test", "generate-third-party-notices.py")
HOME_PREFIX = "/" + "Users" + "/"  # the export guard refuses the literal in a committed file
RECORD = json.loads((REPO / "third_party/homebrew-formulae.json").read_text(encoding="utf-8"))
SOURCE_BUILT = RECORD["sourceBuilt"]["ffmpeg"]


def runtime_entry(**over):
    entry = {"version": SOURCE_BUILT["version"], "bottleTag": None, "bottleSHA256": None, "origin": "source",
             "sourceBuildManifestSHA256": "a" * 64, "sourceSHA256": SOURCE_BUILT["sourceSHA256"]}
    entry.update(over)
    return entry


def build_manifest(**over):
    manifest = {"component": "ffmpeg", "version": SOURCE_BUILT["version"], "sourceSHA256": SOURCE_BUILT["sourceSHA256"],
                "configureArguments": list(SOURCE_BUILT["configure"]),
                "embedded": [{"name": e["name"], "version": e["version"], "sourceSHA256": e["sourceSHA256"]} for e in SOURCE_BUILT["embedded"]]}
    manifest.update(over)
    return manifest


def check(**over):
    arguments = {"name": "ffmpeg", "bundled_version": SOURCE_BUILT["version"], "bundled_source": SOURCE_BUILT["source"], "entry": SOURCE_BUILT,
                 "runtime_entry": runtime_entry(), "build_manifest": build_manifest(), "build_manifest_sha256": "a" * 64, "runtime_checked": True}
    arguments.update(over)
    return records.source_built_problems(arguments.pop("name"), arguments.pop("bundled_version"), arguments.pop("bundled_source"), arguments.pop("entry"),
                                         arguments.pop("runtime_entry"), arguments.pop("build_manifest"), arguments.pop("build_manifest_sha256"), **arguments)


class EqualityRule(unittest.TestCase):
    def test_the_committed_record_lists_ffmpeg_only_as_source_built(self):
        self.assertIn("ffmpeg", RECORD["sourceBuilt"])
        self.assertNotIn("ffmpeg", RECORD["formulae"])
        self.assertEqual(records.recorded_names(RECORD), set(RECORD["formulae"]) | {"ffmpeg"})

    def test_the_bundled_set_must_equal_formulae_plus_source_built(self):
        bundled = set(RECORD["formulae"]) | {"ffmpeg"}
        self.assertEqual(records.bundled_set_problems(bundled, RECORD), [])

    def test_a_missing_source_built_component_is_reported(self):
        problems = records.bundled_set_problems(set(RECORD["formulae"]), RECORD)
        self.assertEqual(problems, ["third_party/homebrew-formulae.json lists a formula that is not bundled: ffmpeg"])

    def test_an_unrecorded_component_is_reported(self):
        problems = records.bundled_set_problems(set(RECORD["formulae"]) | {"ffmpeg", "extra"}, RECORD)
        self.assertEqual(problems, ["bundled formula without an entry in third_party/homebrew-formulae.json: extra"])

    def test_a_name_in_both_lists_is_reported(self):
        record = copy.deepcopy(RECORD)
        record["formulae"]["ffmpeg"] = {"version": "9.0.2_1"}
        self.assertTrue(any("both as a bottle and as source-built" in x for x in records.bundled_set_problems(set(record["formulae"]), record)))

    def test_a_record_without_source_built_still_works(self):
        record = {"formulae": {"a": {}}}
        self.assertEqual(records.bundled_set_problems({"a"}, record), [])


class SourceBuiltComponent(unittest.TestCase):
    def test_a_matching_component_has_no_problem(self):
        self.assertEqual(check(), [])

    def test_a_bottle_in_the_prefix_is_refused(self):
        problems = check(runtime_entry=runtime_entry(origin="bottle", bottleTag="arm64_sequoia", bottleSHA256="b" * 64))
        self.assertTrue(any("holds a bottle" in x for x in problems))
        self.assertTrue(any("names a bottle for a source-built component" in x for x in problems))

    def test_another_version_in_the_bundle_or_the_prefix_is_refused(self):
        self.assertTrue(any("bundled 9.0.2_1" in x for x in check(bundled_version="9.0.2_1")))
        self.assertTrue(any("the runtime prefix holds 9.0.3" in x for x in check(runtime_entry=runtime_entry(version="9.0.3"))))

    def test_another_source_archive_is_refused(self):
        self.assertTrue(any("was built from source" in x for x in check(runtime_entry=runtime_entry(sourceSHA256="c" * 64))))
        self.assertTrue(any("build manifest names source" in x for x in check(build_manifest=build_manifest(sourceSHA256="c" * 64))))
        self.assertTrue(any("differs from the package's" in x for x in check(bundled_source="https://example.invalid/ffmpeg.tar.xz")))

    def test_a_build_manifest_that_is_not_the_recorded_one_is_refused(self):
        self.assertTrue(any("not the one the runtime prefix recorded" in x for x in check(build_manifest_sha256="d" * 64)))
        self.assertTrue(any("is for" in x for x in check(build_manifest=build_manifest(component="other"))))

    def test_other_configure_arguments_or_embedded_libraries_are_refused(self):
        self.assertTrue(any("configure arguments" in x for x in check(build_manifest=build_manifest(configureArguments=["--enable-nonfree"]))))
        self.assertTrue(any("embedded libraries" in x for x in check(build_manifest=build_manifest(embedded=[]))))

    def test_a_component_missing_from_the_prefix_is_refused(self):
        self.assertEqual(check(runtime_entry=None), ["ffmpeg: not in the runtime prefix"])

    def test_a_development_build_is_compared_for_version_only(self):
        self.assertEqual(check(runtime_checked=False, runtime_entry=None, build_manifest={}), [])
        self.assertEqual(len(check(runtime_checked=False, runtime_entry=None, build_manifest={}, bundled_version="9.0.2_1")), 1)


class LibmpvAgainstThePrefix(unittest.TestCase):
    def test_the_recorded_digest_must_equal_the_prefix_digest(self):
        provenance = {"runtimeLibraries": {"manifestSHA256": "e" * 64}}
        self.assertEqual(records.libmpv_prefix_problems(provenance, "e" * 64), [])
        problems = records.libmpv_prefix_problems(provenance, "f" * 64)
        self.assertEqual(len(problems), 1)
        self.assertIn("built against a runtime prefix", problems[0])

    def test_a_libmpv_without_a_recorded_prefix_is_refused(self):
        for provenance in ({}, {"runtimeLibraries": "installed Homebrew"}, {"runtimeLibraries": {}}):
            self.assertEqual(len(records.libmpv_prefix_problems(provenance, "e" * 64)), 1, provenance)


class AudioDataFiles(unittest.TestCase):
    def setUp(self):
        self.index = json.loads((REPO / "third_party/audio-data/index.json").read_text(encoding="utf-8"))
        self.entry = self.index["files"][0]

    def test_the_committed_data_matches_its_record(self):
        self.assertEqual(records.audio_data_problems(self.index, REPO / "third_party/audio-data"), [])

    def test_the_record_names_the_sources_and_the_change(self):
        entry = self.entry
        self.assertEqual(entry["licence"], "Apache-2.0")
        self.assertTrue(entry["modified"] and "193 of its 8802" in entry["modification"])
        self.assertEqual(entry["source"]["doi"], "10.5281/zenodo.12092466")
        self.assertEqual(entry["source"]["memberSHA256"], "9af7cb19531e52fb7ae8ec92621e6ab62b1d5fe584b3742be36699a0ddb0ccd4")
        self.assertEqual(entry["licenceFileSHA256"], "49bbe9114e49214df2ccc324cb3ac8d1d1aa1c3a0947f94c286765e86647b32e")
        self.assertEqual(entry["sha256"], "d9fc9c950eac23e750de7591b37a437fd7e5081fcbc95017172f526d7075ba2e")
        self.assertEqual((entry["positionsKept"], entry["positionsInSource"]), (193, 8802))
        text = "\n".join(self.index["attribution"])
        for needle in ["University of York", "Apache License, Version 2.0", "10.5281/zenodo.12092466", "modified copy", "AS IS"]:
            self.assertIn(needle, text)

    def test_a_missing_or_changed_file_is_reported(self):
        with tempfile.TemporaryDirectory() as scratch:
            folder = pathlib.Path(scratch)
            self.assertEqual(len(records.audio_data_problems(self.index, folder)), 2)  # data and licence missing
            (folder / self.entry["file"]).write_bytes(b"x" * self.entry["bytes"])
            (folder / self.entry["licenceFile"]).write_bytes((REPO / "third_party/audio-data" / self.entry["licenceFile"]).read_bytes())
            problems = records.audio_data_problems(self.index, folder)
            self.assertEqual(problems, ["third_party/audio-data/%s differs from its recorded size and SHA-256" % self.entry["file"]])

    def test_an_empty_record_is_refused(self):
        self.assertEqual(records.audio_data_problems({}, REPO), ["third_party/audio-data/index.json lists no data file"])

    def test_a_record_without_attribution_or_change_statement_is_refused(self):
        index = copy.deepcopy(self.index)
        index["attribution"] = []
        index["files"][0]["modification"] = ""
        problems = records.audio_data_problems(index, REPO / "third_party/audio-data")
        self.assertTrue(any("attribution" in x for x in problems) and any("statement of change" in x for x in problems))

    def assemble(self, resources: pathlib.Path):
        data = resources / records.AUDIO_DATA_FOLDER
        licences = resources / "Licenses" / records.AUDIO_LICENCE_FOLDER
        data.mkdir(parents=True)
        licences.mkdir(parents=True)
        (data / self.entry["file"]).write_bytes((REPO / "third_party/audio-data" / self.entry["file"]).read_bytes())
        (licences / self.entry["licenceFile"]).write_bytes((REPO / "third_party/audio-data" / self.entry["licenceFile"]).read_bytes())
        (licences / "NOTICE-SADIE-II.txt").write_text(records.notice_text(self.index), encoding="utf-8")

    def test_a_complete_bundle_passes(self):
        with tempfile.TemporaryDirectory() as scratch:
            self.assemble(pathlib.Path(scratch))
            self.assertEqual(records.audio_data_bundle_problems(self.index, scratch), [])

    def test_a_bundle_without_the_data_file_fails(self):
        with tempfile.TemporaryDirectory() as scratch:
            resources = pathlib.Path(scratch)
            self.assemble(resources)
            (resources / records.AUDIO_DATA_FOLDER / self.entry["file"]).unlink()
            self.assertEqual(records.audio_data_bundle_problems(self.index, resources), ["the bundle has no AudioData/" + self.entry["file"]])

    def test_a_changed_data_file_or_a_missing_licence_or_notice_fails(self):
        with tempfile.TemporaryDirectory() as scratch:
            resources = pathlib.Path(scratch)
            self.assemble(resources)
            data = resources / records.AUDIO_DATA_FOLDER / self.entry["file"]
            data.write_bytes(data.read_bytes()[:-1] + b"\x00")
            licences = resources / "Licenses" / records.AUDIO_LICENCE_FOLDER
            (licences / self.entry["licenceFile"]).unlink()
            (licences / "NOTICE-SADIE-II.txt").write_text("short", encoding="utf-8")
            problems = records.audio_data_bundle_problems(self.index, resources)
            self.assertEqual(len(problems), 3, problems)

    def test_the_empty_record_makes_every_bundle_fail_the_notice_check(self):
        with tempfile.TemporaryDirectory() as scratch:
            index = {"files": [], "attribution": ["x"]}
            self.assertEqual(len(records.audio_data_bundle_problems(index, scratch)), 1)  # the notice is missing; no file is demanded of an empty record


class ModelDataFiles(unittest.TestCase):
    """third_party/model-data: the bundled VAD model, its MIT text and its record."""

    def setUp(self):
        self.folder = REPO / "third_party/model-data"
        self.index = json.loads((self.folder / "index.json").read_text(encoding="utf-8"))
        self.entry = self.index["files"][0]

    def test_the_committed_model_matches_its_record(self):
        self.assertEqual(records.model_data_problems(self.index, self.folder), [])

    def test_the_record_pins_the_catalogue_file_and_the_upstream_licence(self):
        entry = self.entry
        self.assertEqual((entry["file"], entry["dest"]), ("ggml-silero-v5.1.2.bin", "ModelData/ggml-silero-v5.1.2.bin"))
        self.assertEqual((entry["bytes"], entry["sha256"]), (885098, "29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf"))
        self.assertEqual(entry["source"]["downloadURL"], "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin")
        self.assertEqual(entry["source"]["licenceURL"], "https://raw.githubusercontent.com/snakers4/silero-vad/v5.1.2/LICENSE")
        self.assertEqual((entry["licence"], entry["licenceFileBytes"]), ("MIT", 1075))
        self.assertEqual(entry["licenceFileSHA256"], "2e63e9a38b6e8fc0c7bc37ce174caca1862870856c6daf5697cfb785e925520b")
        self.assertFalse(entry["modified"])
        licence = (self.folder / entry["licenceFile"]).read_text(encoding="utf-8")
        self.assertTrue(licence.startswith("MIT License\n\nCopyright (c) 2020-present Silero Team\n"))
        self.assertIn(entry["copyright"], "\n".join(self.index["attribution"]))

    def test_the_file_is_a_ggml_file(self):
        self.assertEqual((self.folder / self.entry["file"]).read_bytes()[:4], b"lmgg")

    def test_a_missing_or_changed_file_is_reported(self):
        with tempfile.TemporaryDirectory() as scratch:
            folder = pathlib.Path(scratch)
            self.assertEqual(len(records.model_data_problems(self.index, folder)), 2)  # model and licence missing
            (folder / self.entry["file"]).write_bytes(b"x" * self.entry["bytes"])
            (folder / self.entry["licenceFile"]).write_bytes((self.folder / self.entry["licenceFile"]).read_bytes())
            self.assertEqual(records.model_data_problems(self.index, folder),
                             ["third_party/model-data/%s differs from its recorded size and SHA-256" % self.entry["file"]])

    def test_an_empty_record_is_refused(self):
        self.assertEqual(records.model_data_problems({}, REPO), ["third_party/model-data/index.json lists no model file"])

    def test_a_record_without_licence_attribution_or_folder_is_refused(self):
        index = copy.deepcopy(self.index)
        index["files"][0]["licence"] = "unknown"
        index["files"][0]["dest"] = "Other/ggml-silero-v5.1.2.bin"
        problems = records.model_data_problems(index, self.folder)
        self.assertTrue(any("statement of change" in x for x in problems) and any("must be copied to ModelData/" in x for x in problems), problems)
        index = copy.deepcopy(self.index)
        index["attribution"] = [line.replace(self.entry["copyright"], "") for line in index["attribution"]]
        self.assertTrue(any("lacks the copyright line" in x for x in records.model_data_problems(index, self.folder)))
        index["attribution"] = []
        self.assertIn("third_party/model-data/index.json has no attribution lines", records.model_data_problems(index, self.folder))

    def assemble(self, resources: pathlib.Path):
        data = resources / records.MODEL_DATA_FOLDER
        licences = resources / "Licenses" / records.MODEL_LICENCE_FOLDER
        data.mkdir(parents=True)
        licences.mkdir(parents=True)
        (data / self.entry["file"]).write_bytes((self.folder / self.entry["file"]).read_bytes())
        (licences / self.entry["licenceFile"]).write_bytes((self.folder / self.entry["licenceFile"]).read_bytes())
        (licences / records.MODEL_NOTICE_FILE).write_text(records.notice_text(self.index), encoding="utf-8")

    def test_a_complete_bundle_passes(self):
        with tempfile.TemporaryDirectory() as scratch:
            self.assemble(pathlib.Path(scratch))
            self.assertEqual(records.model_data_bundle_problems(self.index, scratch), [])

    def test_a_bundle_without_the_model_fails(self):
        with tempfile.TemporaryDirectory() as scratch:
            resources = pathlib.Path(scratch)
            self.assemble(resources)
            (resources / records.MODEL_DATA_FOLDER / self.entry["file"]).unlink()
            self.assertEqual(records.model_data_bundle_problems(self.index, resources), ["the bundle has no ModelData/" + self.entry["file"]])

    def test_a_changed_model_or_a_missing_licence_or_notice_fails(self):
        with tempfile.TemporaryDirectory() as scratch:
            resources = pathlib.Path(scratch)
            self.assemble(resources)
            data = resources / records.MODEL_DATA_FOLDER / self.entry["file"]
            content = data.read_bytes()
            data.write_bytes(content[:-1] + bytes([content[-1] ^ 0xFF]))  # the model's last byte is already 0, so flip it
            licences = resources / "Licenses" / records.MODEL_LICENCE_FOLDER
            (licences / self.entry["licenceFile"]).unlink()
            (licences / records.MODEL_NOTICE_FILE).write_text("short", encoding="utf-8")
            self.assertEqual(len(records.model_data_bundle_problems(self.index, resources)), 3)

    def test_an_empty_record_makes_every_bundle_fail_the_notice_check(self):
        with tempfile.TemporaryDirectory() as scratch:
            self.assertEqual(len(records.model_data_bundle_problems({}, scratch)), 1)

    def test_the_record_holds_no_machine_path(self):
        self.assertNotIn(HOME_PREFIX, (self.folder / "index.json").read_text(encoding="utf-8"))


class FilterListing(unittest.TestCase):
    LISTING = """Filters:
  T.. = Timeline support
  .S. = Slice threading
  A = Audio input/output
  ------
 TS aap               AA->A      Apply Affine Projection algorithm to first audio stream.
 .S sofalizer         A->A       SOFAlizer (Spatially Oriented Format for Acoustics).
 .. anull             A->A       Pass the source unchanged to the output.
 T. acrossfade        AA->A      Cross fade two input audio streams.
"""

    def test_names_are_read_from_the_two_flag_format(self):
        self.assertEqual(records.filter_names(self.LISTING), {"aap", "sofalizer", "anull", "acrossfade"})

    def test_the_header_lines_are_not_names(self):
        names = records.filter_names(self.LISTING)
        for header in ["=", "Audio", "------", "Filters:"]:
            self.assertNotIn(header, names)


class SurroundDataTool(unittest.TestCase):
    def test_the_rule_keeps_the_named_positions_and_drops_the_others(self):
        self.assertTrue(surround.wanted(0.0, 0.0) and surround.wanted(5.0, 45.0) and surround.wanted(15.0, 30.0) and surround.wanted(45.0, 60.0))
        self.assertTrue(surround.wanted(0.0, 90.0))
        self.assertFalse(surround.wanted(7.5, 0.0) or surround.wanted(10.0, 30.0) or surround.wanted(5.0, 60.0) or surround.wanted(0.0, -90.0) or surround.wanted(0.0, 15.0))

    def test_the_counts_of_the_rule(self):
        self.assertEqual(sum(surround.wanted(a * 5.0, 0.0) for a in range(72)), 72)
        self.assertEqual(sum(surround.wanted(a * 5.0, 45.0) for a in range(72)), 72)
        self.assertEqual(sum(surround.wanted(a * 5.0, 30.0) for a in range(72)), 24)
        self.assertEqual(sum(surround.wanted(a * 5.0, 60.0) for a in range(72)), 24)
        self.assertEqual(72 + 72 + 24 + 24 + 1, surround.POSITIONS_KEPT)

    def test_the_change_note_matches_the_committed_file_text(self):
        note = surround.change_note("2026-11-16", 193, 8802)
        self.assertIn("193 of 8802 source positions kept", note)
        self.assertIn("2026-11-16", note)
        self.assertIn("impulse responses and all other data unchanged", note)

    def test_a_missing_module_gives_a_clear_message(self):
        saved = {name: sys.modules.get(name) for name in ("netCDF4", "numpy")}
        try:
            sys.modules["netCDF4"] = None  # an import of None raises ImportError
            with self.assertRaises(surround.Failure) as raised:
                surround.require_modules()
            text = str(raised.exception)
            self.assertIn("numpy and netCDF4", text)
            self.assertIn("release build never runs this script", text)
        finally:
            for name, module in saved.items():
                if module is None:
                    sys.modules.pop(name, None)
                else:
                    sys.modules[name] = module

    def test_the_arguments(self):
        with contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                surround.parse(["a.sofa", "b.sofa"])  # --date is required when making
            with self.assertRaises(SystemExit):
                surround.parse(["--check", "--date", "2026-11-16", "a.sofa", "b.sofa"])
        args = surround.parse(["--check", "a.sofa", "b.sofa"])
        self.assertTrue(args.check)
        self.assertEqual(surround.parse(["a.sofa", "b.sofa", "--date", "2026-11-16"]).date, "2026-11-16")

    def test_the_tool_does_not_import_the_data_modules_at_load_time(self):
        source = (SCRIPTS / "make-surround-data.py").read_text(encoding="utf-8")
        head = source.split("def ", 1)[0]
        self.assertNotIn("import netCDF4", head)
        self.assertNotIn("import numpy", head)


class GeneratedDocuments(unittest.TestCase):
    def test_the_sources_table_of_source_built_components(self):
        text = sources_table.render_source_built(RECORD)
        self.assertTrue(text.startswith(sources_table.SOURCE_BEGIN) and text.endswith(sources_table.SOURCE_END))
        for needle in [SOURCE_BUILT["sourceSHA256"], SOURCE_BUILT["signingKeyFingerprint"], "--enable-libmysofa", "libmysofa 1.3.5",
                       SOURCE_BUILT["embedded"][0]["sourceSHA256"], SOURCE_BUILT["embedded"][0]["sourceCommit"], "yadif_videotoolbox", "`sofalizer`",
                       SOURCE_BUILT["recipeBasis"]["tapRevision"]]:
            self.assertIn(needle, text)

    def test_the_document_is_up_to_date_and_has_both_regions(self):
        self.assertEqual(sources_table.problems_for(REPO), [])
        document = (REPO / "docs/SOURCES.md").read_text(encoding="utf-8")
        self.assertIn(sources_table.SOURCE_BEGIN, document)
        self.assertIsNone(sources_table.heading_problem(document))

    def test_a_stale_source_built_table_is_detected(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = pathlib.Path(scratch)
            (root / "docs").mkdir()
            (root / "third_party").mkdir()
            (root / "third_party/homebrew-formulae.json").write_text(json.dumps(RECORD), encoding="utf-8")
            document = (REPO / "docs/SOURCES.md").read_text(encoding="utf-8").replace(SOURCE_BUILT["sourceSHA256"], "0" * 64)
            (root / "docs/SOURCES.md").write_text(document, encoding="utf-8")
            self.assertEqual(len(sources_table.problems_for(root)), 1)

    def test_the_sources_document_says_what_the_missing_filter_means(self):
        document = (REPO / "docs/SOURCES.md").read_text(encoding="utf-8")
        for needle in ["yadif_videotoolbox", "Metal compiler", "Metal.framework", "sofalizer", "nothing is copied from the bottle"]:
            self.assertIn(needle.lower(), document.lower())
        build = (REPO / "docs/BUILD.md").read_text(encoding="utf-8")
        for needle in ["yadif_videotoolbox", "Metal compiler", "Metal.framework"]:
            self.assertIn(needle, build)
        notice = (REPO / "THIRD_PARTY_NOTICES.md").read_text(encoding="utf-8")
        for needle in ["yadif_videotoolbox", "Metal"]:
            self.assertIn(needle, notice)

    def test_the_four_libmysofa_notices_are_in_the_notices_exactly_as_pinned(self):
        document = (REPO / "THIRD_PARTY_NOTICES.md").read_text(encoding="utf-8")
        index = json.loads((REPO / "third_party/licenses/index.json").read_text(encoding="utf-8"))
        entries = [e for e in index["texts"] if e["file"].startswith("libmysofa-1.3.5-")]
        self.assertEqual(len(entries), 4)
        for entry in entries:
            data = (REPO / "third_party/licenses" / entry["file"]).read_bytes()
            self.assertEqual(hashlib.sha256(data).hexdigest(), entry["sha256"], entry["file"])
            self.assertEqual(entry["component"], "ffmpeg")
            self.assertEqual(entry["version"], "9.0.2")
            self.assertIn(data.decode("latin-1"), document, entry["file"])
        self.assertEqual(entries[0]["sha256"], "9c8713ccc5d6d93d20c7a1cfcb876e64baf551bfbe67faa4e60d39cda9ffd023")
        self.assertEqual(index["requiredOwnFiles"]["ffmpeg"], ["COPYING.GPLv3"])

    def test_the_notices_generator_reports_a_drifted_region(self):
        block = notices.render_mysofa()
        self.assertTrue(block.startswith(notices.MYSOFA_BEGIN) and block.endswith(notices.MYSOFA_END))
        self.assertEqual(block.count("```text"), 4)
        attribution = notices.render_surround_data()
        self.assertIn("University of York", attribution)
        self.assertIn("modified copy", attribution)

    def test_the_acknowledgements_name_libmysofa_and_the_data(self):
        text = (REPO / "ACKNOWLEDGEMENTS.md").read_text(encoding="utf-8")
        for needle in ["libmysofa", "Christian Hoene", "SADIE II", "University of York", "Apache-2.0"]:
            self.assertIn(needle, text)

    def test_the_licence_texts_are_byte_exact(self):
        lic = (REPO / "third_party/audio-data/LICENSE-SADIE-II.txt").read_bytes()
        self.assertEqual((len(lic), hashlib.sha256(lic).hexdigest()), (11558, "49bbe9114e49214df2ccc324cb3ac8d1d1aa1c3a0947f94c286765e86647b32e"))
        self.assertIn(b"Apache License", lic)


class FailClosedGates(unittest.TestCase):
    """Review findings of the gates: every rule fails closed on a missing or emptied input."""

    def test_a_package_without_a_download_location_is_refused(self):
        for source in (None, ""):
            problems = check(bundled_source=source)
            self.assertTrue(any("names no source archive" in x for x in problems), source)

    def test_the_recorded_source_must_equal_the_package_source_not_just_start_with_it(self):
        self.assertTrue(any("differs from the package's" in x for x in check(bundled_source="https://")))
        self.assertTrue(any("differs from the package's" in x for x in check(bundled_source=SOURCE_BUILT["source"] + ".other")))

    def test_the_required_filters_cannot_be_emptied_by_the_record(self):
        self.assertEqual(records.required_filters({"requiredFilters": []}), ["sofalizer"])
        self.assertEqual(records.required_filters({"requiredFilters": ["volume"]}), ["sofalizer", "volume"])
        self.assertEqual(records.required_filters(), ["sofalizer"])

    def test_build_ffmpeg_checks_the_same_filter_list(self):
        import inspect
        ffb = load("flayer_build_ffmpeg_for_records_test", "build-ffmpeg.py")
        self.assertEqual(tuple(inspect.signature(ffb.check_filters_text).parameters["required"].default), records.REQUIRED_FILTERS)

    def test_the_committed_record_requires_sofalizer(self):
        self.assertIn("sofalizer", SOURCE_BUILT["requiredFilters"])

    def test_a_filter_listing_is_measured(self):
        listing = " TS  sofalizer        N->N       SOFAlizer\n T.  volume           A->A       Change input volume.\n"
        self.assertEqual(records.missing_filters(listing, records.REQUIRED_FILTERS), [])
        self.assertEqual(records.missing_filters(listing.replace("sofalizer", "xofalizer"), records.REQUIRED_FILTERS), ["ffmpeg -filters does not list sofalizer"])
        self.assertEqual(len(records.missing_filters("", records.REQUIRED_FILTERS)), 1, "no filter list at all")
        self.assertEqual(len(records.missing_filters("Filters:\n  T.. = Timeline support\n", records.REQUIRED_FILTERS)), 1, "only the legend")

    def test_a_manifest_entry_must_name_no_bottle_explicitly(self):
        good = {"origin": records.SOURCE_BUILT_ORIGIN, "sourceArchiveSHA256": SOURCE_BUILT["sourceSHA256"], "version": SOURCE_BUILT["version"], "bottle": None}
        self.assertEqual(records.bundle_ffmpeg_problems(good, SOURCE_BUILT), [])
        absent = dict(good)
        del absent["bottle"]
        self.assertTrue(records.bundle_ffmpeg_problems(absent, SOURCE_BUILT), "a missing bottle key is not 'no bottle'")
        self.assertTrue(records.bundle_ffmpeg_problems({**good, "bottle": {"tag": "x"}}, SOURCE_BUILT))
        self.assertTrue(records.bundle_ffmpeg_problems({**good, "origin": "Homebrew bottle"}, SOURCE_BUILT))
        self.assertTrue(records.bundle_ffmpeg_problems({**good, "sourceArchiveSHA256": "0" * 64}, SOURCE_BUILT))
        self.assertTrue(records.bundle_ffmpeg_problems({**good, "version": "9.0.1"}, SOURCE_BUILT))


class RuntimePrefixPath(unittest.TestCase):
    def prefix_at(self, folder, recorded):
        import json
        folder.mkdir(parents=True)
        (folder / "runtime-manifest.json").write_text(json.dumps({"prefix": str(recorded)}), encoding="utf-8")
        return folder

    def test_a_prefix_used_where_it_was_created_is_its_resolved_folder(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = pathlib.Path(scratch).resolve()
            prefix = self.prefix_at(base / "r3" / "prefix", base / "r3" / "prefix")
            self.assertEqual(records.runtime_prefix_path(prefix), prefix)

    def test_a_link_left_at_the_old_place_keeps_the_recorded_path(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = pathlib.Path(scratch).resolve()
            old_place = base / "old" / "tree"
            prefix = self.prefix_at(base / "new" / "tree" / "r3" / "prefix", old_place / "r3" / "prefix")
            old_place.parent.mkdir()
            old_place.symlink_to(base / "new" / "tree")
            found = records.runtime_prefix_path(prefix)
            self.assertEqual(found, old_place / "r3" / "prefix", "the recorded path, not the resolved one")
            self.assertEqual(records.runtime_prefix_path(old_place / "r3" / "prefix"), old_place / "r3" / "prefix", "also when the old path is given")
            self.assertFalse(records.foreign_dependency(old_place / "r3" / "prefix" / "lib" / "libx.dylib", found), "files reached through the link are inside")

    def test_a_moved_prefix_without_a_link_is_not_excused(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = pathlib.Path(scratch).resolve()
            prefix = self.prefix_at(base / "new" / "prefix", base / "gone" / "prefix")
            self.assertEqual(records.runtime_prefix_path(prefix), prefix, "the recorded place does not exist: the verification must refuse it")
            (base / "gone" / "prefix").mkdir(parents=True)
            self.assertEqual(records.runtime_prefix_path(prefix), prefix, "the recorded place is another folder")

    def test_a_missing_or_broken_manifest_gives_the_resolved_folder(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = pathlib.Path(scratch).resolve()
            (base / "empty").mkdir()
            self.assertEqual(records.runtime_prefix_path(base / "empty"), base / "empty")
            (base / "empty" / "runtime-manifest.json").write_text("not json", encoding="utf-8")
            self.assertEqual(records.runtime_prefix_path(base / "empty"), base / "empty")

    def test_the_packager_takes_its_prefix_path_from_this_rule(self):
        text = (SCRIPTS / "package-flayer.py").read_text(encoding="utf-8")
        self.assertIn("RUNTIME_PREFIX = release_records.runtime_prefix_path(a.runtime_prefix)", text)


class DependenciesOutsideThePrefix(unittest.TestCase):
    def test_only_files_below_the_prefix_are_accepted(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = pathlib.Path(scratch).resolve()
            prefix, other = base / "r3" / "prefix", base / "r2" / "prefix"
            for folder in (prefix, other):
                (folder / "lib").mkdir(parents=True)
                (folder / "lib" / "libx.dylib").write_bytes(b"x")
            self.assertFalse(records.foreign_dependency(prefix / "lib" / "libx.dylib", prefix))
            self.assertTrue(records.foreign_dependency(other / "lib" / "libx.dylib", prefix), "another prefix")
            self.assertTrue(records.foreign_dependency(base / "r3" / "prefix-other" / "libx.dylib", prefix), "a folder that only starts with the same name")
            self.assertTrue(records.foreign_dependency(prefix, prefix.parent / "elsewhere"), "the prefix is not inside another folder")
            (prefix / "lib" / "link.dylib").symlink_to(other / "lib" / "libx.dylib")
            self.assertTrue(records.foreign_dependency(prefix / "lib" / "link.dylib", prefix), "a link out of the prefix is followed")

    def test_the_packager_applies_the_rule_to_every_dependency_it_copies(self):
        text = (SCRIPTS / "package-flayer.py").read_text(encoding="utf-8")
        self.assertIn("release_records.foreign_dependency(resolved, RUNTIME_PREFIX)", text)


class BundleLicenceTexts(unittest.TestCase):
    INDEX = json.loads((REPO / "third_party/licenses/index.json").read_text(encoding="utf-8"))

    def assemble(self, scratch, version="9.0.2_flayer1"):
        licences = pathlib.Path(scratch) / "Licenses"
        folder = licences / ("ffmpeg-" + version)
        folder.mkdir(parents=True)
        for entry in self.INDEX["texts"]:
            if entry["component"] == "ffmpeg":
                (folder / entry["dest"]).write_bytes((REPO / "third_party/licenses" / entry["file"]).read_bytes())
        (folder / "COPYING.GPLv3").write_text("GNU GENERAL PUBLIC LICENSE\nVersion 3, 29 June 2007\n" + "x" * 400)
        return licences

    def problems(self, licences, version="9.0.2_flayer1"):
        return records.bundle_licence_problems(self.INDEX, REPO / "third_party/licenses", licences, {"ffmpeg": version}, self.INDEX["requiredOwnFiles"])

    def test_a_complete_bundle_passes(self):
        with tempfile.TemporaryDirectory() as scratch:
            self.assertEqual(self.problems(self.assemble(scratch)), [])

    def test_a_damaged_dropped_or_replaced_text_is_detected(self):
        with tempfile.TemporaryDirectory() as scratch:
            licences = self.assemble(scratch)
            folder = licences / "ffmpeg-9.0.2_flayer1"
            (folder / "LICENSE-libmysofa.txt").write_bytes(b"truncated")
            (folder / "LICENSE-libmysofa-kdtree.txt").unlink()
            (folder / "COPYING.GPLv3").write_text("see the file")
            problems = self.problems(licences)
            self.assertEqual(len(problems), 3, problems)
            (folder / "COPYING.GPLv3").unlink()
            self.assertTrue(any("COPYING.GPLv3 is missing" in x for x in self.problems(licences)))

    def test_a_folder_for_another_version_is_not_enough(self):
        with tempfile.TemporaryDirectory() as scratch:
            self.assertTrue(self.problems(self.assemble(scratch, "9.0.1_flayer1")))

    def test_the_verifier_calls_it(self):
        self.assertIn("records.bundle_licence_problems(", (SCRIPTS / "verify-portable-bundle.py").read_text(encoding="utf-8"))


class AttributionWording(unittest.TestCase):
    def test_the_committed_attribution_uses_the_wording_of_the_project_page(self):
        text = "\n".join(json.loads((REPO / "third_party/audio-data/index.json").read_text(encoding="utf-8"))["attribution"])
        self.assertIn("This product includes data developed at The Audio Lab, University of York, UK.", text)
        self.assertNotIn("Department of Electronic Engineering", text, "that is not in the wording the University asks for")

    def test_the_packager_check_refuses_an_attribution_without_the_required_text(self):
        index = copy.deepcopy(json.loads((REPO / "third_party/audio-data/index.json").read_text(encoding="utf-8")))
        self.assertEqual(records.audio_data_problems(index, REPO / "third_party/audio-data"), [])
        for phrase in records.ATTRIBUTION_PHRASES:
            changed = copy.deepcopy(index)
            changed["attribution"] = [line.replace(phrase, "") for line in changed["attribution"]]
            self.assertTrue(any("lacks the required text" in x for x in records.audio_data_problems(changed, REPO / "third_party/audio-data")), phrase)


class Wiring(unittest.TestCase):
    """package-flayer.py and verify-portable-bundle.py are scripts, not modules: check their source for the wiring."""

    packager = (SCRIPTS / "package-flayer.py").read_text(encoding="utf-8")
    verifier = (SCRIPTS / "verify-portable-bundle.py").read_text(encoding="utf-8")

    def test_the_packager_uses_every_record_check(self):
        for needle in ["release_records.bundled_set_problems(formulas, homebrew_record)", "release_records.source_built_problems(", "release_records.libmpv_prefix_problems(",
                       "release_records.audio_data_problems(", "release_records.audio_data_bundle_problems(", "SOURCE_BUILT_ORIGIN"]:
            self.assertIn(needle, self.packager)

    def test_the_libmpv_gate_reads_the_prefix_manifest_of_the_packaged_prefix(self):
        self.assertRegex(self.packager, r"libmpv_prefix_problems\(native_mpv_provenance, file_sha256\(RUNTIME_PREFIX / 'runtime-manifest\.json'\)\)")

    def test_the_surround_data_is_checked_before_and_after_assembly(self):
        self.assertEqual(self.packager.count("audio_data_bundle_problems("), 2)
        self.assertIn("refuse_bundle('the finished bundle has no valid surround data", self.packager)

    def test_pinned_texts_that_the_keg_carries_are_compared_not_overwritten(self):
        self.assertIn("differs from the pinned text third_party/licenses/", self.packager)

    def test_the_build_provenance_is_copied_redacted(self):
        self.assertIn("copy_redacted(file, build_folder / file.name)", self.packager)
        self.assertIn("'Build'", self.packager)

    def test_no_machine_path_or_user_name_is_written_into_the_new_files(self):
        for name in ["package-flayer.py", "verify-portable-bundle.py", "flayer_release_records.py", "make-surround-data.py", "generate-sources-table.py",
                     "generate-third-party-notices.py", "tests/test_release_records.py"]:
            text = (SCRIPTS / name).read_text(encoding="utf-8")
            self.assertNotIn(HOME_PREFIX, text, name)
        for name in ["docs/BUILD.md", "docs/SOURCES.md", "THIRD_PARTY_NOTICES.md", "ACKNOWLEDGEMENTS.md", "third_party/audio-data/index.json"]:
            self.assertNotIn(HOME_PREFIX, (REPO / name).read_text(encoding="utf-8"), name)

    def test_the_verifier_checks_filter_origin_and_data(self):
        for needle in ["records.missing_filters(", "records.required_filters(", "records.bundle_ffmpeg_problems(", "records.audio_data_bundle_problems(", "records.bundle_licence_problems(", "REQUIRED_FILTERS", "surroundData", "AudioData", "third_party/audio-data/index.json"]:
            self.assertIn(needle, self.verifier)

    def test_the_headline_of_the_packager_names_the_source_built_ffmpeg(self):
        self.assertIn("source-built component of the runtime prefix", self.packager)
        self.assertRegex(self.packager, re.compile(r"surround data file"))


class ModelDataPackagerWiringTextLevel(unittest.TestCase):
    """Text-level wiring checks only (checklist T4): package-flayer.py is a script that cannot run here, so these read its source. They do not
    prove that a bundle was packaged; the copy step has not run on a real package."""

    packager = (SCRIPTS / "package-flayer.py").read_text(encoding="utf-8")

    def test_text_level_the_record_is_checked_before_copying_and_the_bundle_before_and_after_signing(self):
        self.assertIn("release_records.model_data_problems(model_data_index, root / 'third_party/model-data')", self.packager)
        self.assertEqual(self.packager.count("model_data_bundle_problems("), 2)
        self.assertIn("refuse_bundle('the finished bundle has no valid model data", self.packager)
        self.assertLess(self.packager.index("release_records.model_data_problems("), self.packager.index("model_licence_dir = "))

    def test_text_level_the_model_goes_to_the_folder_the_application_reads(self):
        self.assertIn("resources / release_records.MODEL_DATA_FOLDER / pathlib.Path(entry['dest']).name", self.packager)
        self.assertIn("shutil.copy2(root / 'third_party/model-data' / entry['licenceFile'], model_licence_dir / entry['licenceFile'])", self.packager)
        self.assertIn("release_records.MODEL_NOTICE_FILE).write_text(release_records.notice_text(model_data_index)", self.packager)
        self.assertIn("'modelData': [", self.packager)
        locator = (REPO / "Sources/Flayer/Subtitles/ModelDataLocator.swift").read_text(encoding="utf-8")
        self.assertIn('bundleFolderName = "%s"' % records.MODEL_DATA_FOLDER, locator)


if __name__ == "__main__":
    unittest.main()
