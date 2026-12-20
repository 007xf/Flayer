"""Offline moved-bundle read-back tests. The tiny local Mach-O pair is a fixture, never a packaged Flayer."""
import importlib.util
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
SCRIPTS = pathlib.Path(__file__).resolve().parents[1]
REPO = SCRIPTS.parent


def load(name):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


portable = load("flayer_portable_check")
records = load("flayer_release_records")
verifier = SCRIPTS / "verify-portable-bundle.py"
uuid = "00000000-0000-0000-0000-000000000001"


class ModelReadback(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = pathlib.Path(tmp.name)
        self.app = self.root / "有 空格" / "Flayer.app"
        self.resources = self.app / "Contents/Resources"
        self.out = self.root / "evidence"
        self.model_dir = self.resources / records.MODEL_DATA_FOLDER
        self.licences = self.resources / "Licenses" / records.MODEL_LICENCE_FOLDER
        self.model_dir.mkdir(parents=True); self.licences.mkdir(parents=True)
        source = REPO / "third_party/model-data"
        self.index = json.loads((source / "index.json").read_bytes())
        self.ent = self.index["files"][0]
        e = self.ent
        self.model = self.model_dir / e["file"]
        self.licence = self.licences / e["licenceFile"]
        self.notice = self.licences / records.MODEL_NOTICE_FILE
        self.index_copy = self.licences / "00 Record.json"
        shutil.copyfile(source / e["file"], self.model); shutil.copyfile(source / e["licenceFile"], self.licence)
        shutil.copyfile(source / "index.json", self.index_copy)
        self.notice.write_text(records.notice_text(self.index), encoding="utf-8")
        self.row = {"file": "Contents/Resources/" + e["dest"], "bytes": e["bytes"], "sha256": e["sha256"],
                    "licence": e["licence"], "copyright": e["copyright"], "modified": e["modified"],
                    "source": e["source"]["downloadURL"], "licenceSource": e["source"]["licenceURL"],
                    "licenceFile": "Contents/Resources/Licenses/" + records.MODEL_LICENCE_FOLDER + "/" + e["licenceFile"]}

    def check(self, manifest, *extra):
        (self.resources / "01 Dependency manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
        result = subprocess.run([sys.executable, "-I", "-B", str(verifier), "--app", str(self.app),
                                 "--output", str(self.out), "--model-data-only", *extra], capture_output=True, text=True)
        self.assertFalse((self.out / "03 portable-check.json").exists(),
                         "a model-only run must never stamp a whole bundle as portable")
        return result

    def test_cli_accepts_actual_pinned_resources_in_both_editions_without_running_an_app(self):
        for development, helpers in ((True, []), (False, ["whisper-cli"])):
            with self.subTest(development=development):
                result = self.check({"developmentBuild": development, "helpers": helpers, "modelData": [self.row]})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout), {"scope": "model-data-only", "modelDataVerified": 1,
                                                            "fullPortabilityChecked": False})

    def test_neither_edition_can_omit_the_model_even_when_the_whisper_binary_is_not_listed(self):
        self.model.unlink()
        for development in [True, False]:
            result = self.check({"developmentBuild": development, "helpers": [], "modelData": [self.row]})
            self.assertNotEqual(result.returncode, 0); self.assertIn("has no ModelData/", result.stderr)

    def test_real_size_and_fake_receipt_cannot_hide_same_size_damage(self):
        with self.model.open("r+b") as f:
            f.seek(-1, os.SEEK_END)
            old = f.read(1); f.seek(-1, os.SEEK_END); f.write(bytes([old[0] ^ 1]))
        result = self.check({"modelData": [self.row]})
        self.assertNotEqual(result.returncode, 0); self.assertIn("differs from the recorded file", result.stderr)

    def test_license_notice_and_copy_of_index_are_independently_required(self):
        for artifact in [self.licence, self.notice, self.index_copy]:
            with self.subTest(artifact=artifact.name):
                saved = artifact.read_bytes(); artifact.unlink()
                result = self.check({"modelData": [self.row]})
                self.assertNotEqual(result.returncode, 0)
                artifact.write_bytes(saved)
        self.index_copy.write_text("{}")
        self.assertNotEqual(self.check({"modelData": [self.row]}).returncode, 0)

    def test_receipt_cannot_omit_duplicate_repoint_or_change_provenance_of_a_model(self):
        for rows in [None, [], [self.row, self.row], [dict(self.row, file="elsewhere")],
                     [dict(self.row, bytes=1)], [dict(self.row, sha256="0" * 64)],
                     [dict(self.row, modified=0)], [dict(self.row, licence="GPL")], [dict(self.row, licenceSource="different")],
                     [dict(self.row, licenceFile="../outside")]]:
            with self.subTest(rows=rows):
                self.assertNotEqual(self.check({"modelData": rows}).returncode, 0)

    def test_valid_bytes_symlinked_outside_the_bundle_are_not_portable(self):
        target = self.root / "outside-model"
        self.model.rename(target); self.model.symlink_to(target)
        result = self.check({"modelData": [self.row]})
        self.assertNotEqual(result.returncode, 0); self.assertIn("points outside", result.stderr)

    def test_verification_cannot_run_with_optimized_assertions(self):
        result = subprocess.run([sys.executable, "-I", "-O", str(verifier), "--help"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0); self.assertIn("without -O", result.stderr)


class LoaderReadback(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(); self.addCleanup(tmp.cleanup)
        self.root = pathlib.Path(tmp.name).resolve()
        self.app = self.root / "Portable 有空 格" / "Flayer.app"
        self.library = self.app / "Contents/Frameworks/libmpv.2.dylib"
        self.executable = self.app / "Contents/MacOS/Flayer"
        self.library.parent.mkdir(parents=True); self.executable.parent.mkdir(parents=True)

    def line(self, path):
        return "dyld[123]: <%s> %s" % (uuid, path)

    def trace(self, *more):
        return "\n".join(self.line(p) for p in [self.library, self.executable, *more])

    def test_preserves_spaces_accepts_system_and_filters_unrelated_notices(self):
        text = self.trace("/usr/lib/libSystem.B.dylib", "/System/Library/Example Framework.framework/Example Framework")
        text += "\ndyld[123]: move loaded to delayed: example\nother tool: /unrelated/log/diagnostic.so"
        self.assertEqual(portable.verify_image_loads(text, self.app, str(self.library)), 4)

    def test_suffix_prefix_sibling_and_framework_without_dylib_extension_cannot_escape(self):
        bad = [self.root / "外部 目录" / "external.dylib", str(self.app) + "Backup/lib.so",
               self.root / "outside.framework/Versions/A/outside", "/System/Volumes/Data/opt/Home Brew/lib.so"]
        for path in bad:
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "outside"):
                portable.verify_image_loads(self.trace(path), self.app, str(self.library))
        with self.assertRaisesRegex(ValueError, "outside"):
            portable.verify_image_loads(self.trace(), self.app, str(self.library.parent) + ".backup/libmpv.2.dylib")

    def test_missing_or_stripped_loader_evidence_and_a_different_native_library_fail_closed(self):
        for text in ["", self.line(self.library), self.line(self.executable), self.trace().replace("libmpv.2", "other")]:
            with self.subTest(text=text), self.assertRaisesRegex(ValueError, "did not identify"):
                portable.verify_image_loads(text, self.app, str(self.library))

    def test_a_different_process_loading_libmpv_cannot_certify_the_main_executable(self):
        mixed = self.line(self.executable) + "\n" + self.line(self.library).replace("[123]", "[124]")
        with self.assertRaisesRegex(ValueError, "did not identify"):
            portable.verify_image_loads(mixed, self.app, str(self.library))

    def test_loader_follows_links_even_if_the_log_spells_a_bundled_path(self):
        self.library.symlink_to(self.root / "external.dylib")
        with self.assertRaisesRegex(ValueError, "outside"):
            portable.verify_image_loads(self.trace(), self.app, str(self.library))

    def test_child_environment_does_not_inherit_loader_debug_or_user_specific_overrides(self):
        with mock.patch.dict(os.environ, {"DYLD_PRINT_LIBRARIES": "1", "DYLD_LIBRARY_PATH": "untrusted",
                                           "FLAYER_FFMPEG": "other ffmpeg", "MY_SECRET": "synthetic", "PATH": "inherited"}):
            env = portable.helper_environment(self.root)
            self.assertEqual({key for key in env if key.startswith("DYLD_")}, set())
            self.assertNotIn("MY_SECRET", env); self.assertNotIn("FLAYER_FFMPEG", env)
            self.assertEqual(env["PATH"], "/usr/bin:/bin")
            self.assertEqual(env["HOME"], env["CFFIXED_USER_HOME"])
            self.assertTrue(pathlib.Path(env["TMPDIR"]).is_relative_to(self.root))
            self.assertEqual(env["FLAYER_BUNDLED_DEPENDENCIES_ONLY"], "1")
            self.assertEqual(pathlib.Path(env["HOME"]).stat().st_mode & 0o777, 0o700)

    def test_opengl_probe_uses_a_local_generated_png_no_helpers_and_a_private_copy_of_the_environment(self):
        env = portable.helper_environment(self.root)
        with mock.patch.object(portable.subprocess, "run") as run:
            portable.native_gl_load_probe(self.app, self.root, env)
        args = run.call_args.args[0]
        self.assertEqual(args[1:4], ["backend", "shade", "--input"])
        self.assertEqual(args[5:], ["--size", "32x32", "--hwdec", "auto", "--frames", "1"])
        png = pathlib.Path(args[4]).read_bytes()
        self.assertEqual(png[:8], b"\x89PNG\r\n\x1a\n")
        self.assertEqual(png[16:24], b"\0\0\0\x10\0\0\0\x10")
        self.assertEqual(run.call_args.kwargs["env"], {**env, "DYLD_PRINT_LIBRARIES": "1"})
        self.assertNotIn("DYLD_PRINT_LIBRARIES", env)

    @unittest.skipUnless(sys.platform == "darwin" and pathlib.Path("/usr/bin/cc").exists(), "macOS compiler and dyld fixture")
    def test_real_dyld_reports_a_tiny_moved_native_fixture_and_only_short_probe_receives_tracing(self):
        # Native test programs, not Flayer or a distribution. No downloads, signing or installation.
        env = portable.helper_environment(self.root)
        c = self.root / "lib.c"; c.write_text("int fixture(void) { return 42; }")
        subprocess.run(["/usr/bin/cc", "-dynamiclib", str(c), "-install_name", "@executable_path/../Frameworks/" + self.library.name,
                        "-o", str(self.library)], env=env, check=True, capture_output=True)
        c = self.root / "main.c"
        c.write_text('#include <stdlib.h>\n#include <string.h>\n#include <stdio.h>\nextern int fixture(void);\n'
                     'int main(int n, char **v) { if (fixture()!=42) return 10; if (n==1) return getenv("DYLD_PRINT_LIBRARIES")!=NULL; '
                     'if (n!=9 || strcmp(v[1],"backend") || strcmp(v[2],"inspect") || strcmp(v[3],"--input") || '
                     '!getenv("DYLD_PRINT_LIBRARIES")) return 11; FILE *f=fopen(v[4],"rb"); char h[12]; '
                     'if(!f || fread(h,1,12,f)!=12) return 12; fclose(f); return memcmp(h,"RIFF",4)||memcmp(h+8,"WAVE",4); }')
        subprocess.run(["/usr/bin/cc", str(c), str(self.library), "-o", str(self.executable)], env=env, check=True, capture_output=True)
        normal = subprocess.run([str(self.executable)], env=env, capture_output=True)
        self.assertEqual(normal.returncode, 0); self.assertFalse(normal.stderr)
        probed = portable.native_load_probe(self.app, self.root, env)
        self.assertEqual(probed.returncode, 0, probed.stderr.decode())
        self.assertGreaterEqual(portable.verify_image_loads(probed.stderr.decode(), self.app, str(self.library)), 3)
        self.assertNotIn("DYLD_PRINT_LIBRARIES", env)


if __name__ == "__main__":
    unittest.main()
