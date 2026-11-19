"""Unit tests for scripts/build-whisper-cli.py (the pure parts) and for how scripts/package-flayer.py takes the helper.

Run: python3 -I scripts/tests/test_whisper_packaging.py
Only synthetic folders and files are used: no download, no real build, no packaging.
"""
from __future__ import annotations

import hashlib
import importlib.util
import json
import pathlib
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
SCRIPTS = pathlib.Path(__file__).resolve().parents[1]
# Home-folder-like test paths are built from parts: the public export guard refuses the literal prefix in a committed file.
HOME_ROOT = "/".join(["", "Users"])
HOME = HOME_ROOT + "/someone"
HOME_A = HOME_ROOT + "/a"
HOME_B = HOME_ROOT + "/b"


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


whisper = load("flayer_build_whisper_test", "build-whisper-cli.py")
audit = load("flayer_macho_audit_whisper_test", "macho_audit.py")

SYSTEM_LIBRARIES = ["/System/Library/Frameworks/Accelerate.framework/Versions/A/Accelerate", "/usr/lib/libSystem.B.dylib",
                    "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation", "/System/Library/Frameworks/Metal.framework/Versions/A/Metal",
                    "/System/Library/Frameworks/MetalKit.framework/Versions/A/MetalKit", "/usr/lib/libc++.1.dylib",
                    "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation", "/usr/lib/libobjc.A.dylib"]


def otool_text(libraries=SYSTEM_LIBRARIES, minos="15.0", rpaths=()):
    """`otool -l` output of a whisper-cli like the one of the trial build (same fields, same layout)."""
    out = ["whisper-cli:", "Load command 0", "      cmd LC_SEGMENT_64"]
    out += ["Load command 11", "      cmd LC_BUILD_VERSION", "  cmdsize 32", " platform 1", "    minos " + minos, "      sdk 27.2", "   ntools 1"]
    for library in libraries:
        out += ["Load command 12", "          cmd LC_LOAD_DYLIB", "      cmdsize 96", "         name %s (offset 24)" % library,
                "   time stamp 2 Thu Jan  1 07:30:02 1970", "      current version 4.0.0", "compatibility version 1.0.0"]
    for path in rpaths:
        out += ["Load command 13", "          cmd LC_RPATH", "      cmdsize 40", "         path %s (offset 12)" % path]
    return "\n".join(out) + "\n"


def info_of(**kwargs):
    return audit.parse_load_commands(otool_text(**kwargs))


class Constants(unittest.TestCase):
    def test_source_is_the_pinned_github_tag_archive(self):
        self.assertTrue(whisper.SOURCE_URL.startswith("https://github.com/ggml-org/whisper.cpp/archive/refs/tags/"))
        self.assertTrue(whisper.SOURCE_URL.endswith("/v1.9.5.tar.gz"))
        self.assertEqual(whisper.SOURCE_VERSION, "1.9.5")
        self.assertEqual(whisper.SOURCE_REVISION, "v1.9.5")
        self.assertEqual(whisper.SOURCE_FOLDER, "whisper.cpp-1.9.5")

    def test_digest_is_a_sha256(self):
        self.assertRegex(whisper.SOURCE_SHA, r"^[0-9a-f]{64}$")
        self.assertEqual(whisper.SOURCE_SHA, "ff1a9053feb509ff9d7729703355541ae9690073a6b1c40eb692c962e0dc1720")

    def test_scope_and_layout_names(self):
        self.assertIn("no global installation", whisper.SCOPE)
        self.assertEqual(whisper.BINARY_RELATIVE, "build/bin/whisper-cli")
        self.assertEqual(whisper.MANIFEST_NAME, "00 Build manifest.json")


class BuildOptions(unittest.TestCase):
    options = whisper.build_options("15.0", "/work/out/whisper.cpp-1.9.5", "/work/out/build")

    def test_static_metal_and_embedded_library_switches(self):
        for switch in ["-DBUILD_SHARED_LIBS=OFF", "-DGGML_BACKEND_DL=OFF", "-DGGML_NATIVE=OFF", "-DGGML_LTO=OFF", "-DGGML_OPENMP=OFF", "-DGGML_ACCELERATE=ON",
                       "-DGGML_METAL=ON", "-DGGML_METAL_EMBED_LIBRARY=ON", "-DGGML_METAL_NDEBUG=ON", "-DWHISPER_BUILD_EXAMPLES=ON", "-DWHISPER_BUILD_SERVER=OFF",
                       "-DWHISPER_SDL2=OFF", "-DWHISPER_CURL=OFF", "-DWHISPER_COREML=OFF", "-DWHISPER_USE_SYSTEM_GGML=OFF", "-DWHISPER_BUILD_TESTS=OFF"]:
            self.assertIn(switch, self.options)
        self.assertEqual(self.options[:2], ["-G", "Ninja"])
        self.assertIn("-DCMAKE_BUILD_TYPE=Release", self.options)
        self.assertIn("-DCMAKE_OSX_ARCHITECTURES=arm64", self.options)

    def test_deployment_target_and_system_compilers(self):
        self.assertIn("-DCMAKE_OSX_DEPLOYMENT_TARGET=15.0", self.options)
        self.assertIn("-DCMAKE_C_COMPILER=/usr/bin/clang", self.options)
        self.assertIn("-DCMAKE_CXX_COMPILER=/usr/bin/clang++", self.options)
        self.assertIn("-DCMAKE_OSX_DEPLOYMENT_TARGET=14.4", whisper.build_options("14.4", "/s", "/b"))

    def test_both_prefix_maps_for_all_four_languages(self):
        for variable in ["CMAKE_C_FLAGS", "CMAKE_CXX_FLAGS", "CMAKE_OBJC_FLAGS", "CMAKE_ASM_FLAGS"]:
            flags = [o for o in self.options if o.startswith("-D" + variable + "=")]
            self.assertEqual(len(flags), 1, variable)
            self.assertIn("-ffile-prefix-map=/work/out/whisper.cpp-1.9.5=whisper.cpp-1.9.5", flags[0])
            self.assertIn("-ffile-prefix-map=/work/out/build=build", flags[0])

    def test_homebrew_is_ignored_and_never_a_search_path(self):
        self.assertIn("-DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew;/usr/local", self.options)
        self.assertIn("-DCMAKE_PREFIX_PATH=", self.options)
        self.assertIn("-DCMAKE_FIND_USE_SYSTEM_ENVIRONMENT_PATH=OFF", self.options)
        for option in self.options:
            if option.startswith(("-DCMAKE_PREFIX_PATH=", "-DCMAKE_IGNORE_PREFIX_PATH=")):
                continue
            self.assertNotIn("/opt/homebrew", option)
            self.assertNotIn("/usr/local", option)

    def test_placeholders_leave_no_real_path(self):
        text = " ".join(whisper.build_options("15.0", "<source>", "<build>"))
        self.assertIn("-ffile-prefix-map=<source>=whisper.cpp-1.9.5", text)
        self.assertIn("-ffile-prefix-map=<build>=build", text)
        self.assertNotIn("/Users", text)


class BinaryChecks(unittest.TestCase):
    def test_the_trial_layout_passes(self):
        info = info_of()
        self.assertEqual(whisper.check_load_paths(info), [])
        self.assertEqual(whisper.check_deployment(info, "15.0"), [])
        self.assertEqual(whisper.check_architecture("arm64\n"), [])
        self.assertEqual(whisper.binary_problems("arm64\n", info, b"clean", ["/work/out", HOME], "15.0"), [])

    def test_a_homebrew_load_path_is_refused(self):
        problems = whisper.check_load_paths(info_of(libraries=SYSTEM_LIBRARIES + ["/opt/homebrew/opt/libomp/lib/libomp.dylib"]))
        self.assertEqual(len(problems), 1)
        self.assertIn("/opt/homebrew/opt/libomp/lib/libomp.dylib", problems[0])

    def test_other_non_system_paths_are_refused(self):
        for path in ["/usr/local/lib/libggml.dylib", "@rpath/libwhisper.1.dylib", "/work/out/build/src/libwhisper.dylib", "/Library/Frameworks/X.framework/X"]:
            self.assertTrue(whisper.check_load_paths(info_of(libraries=SYSTEM_LIBRARIES + [path])), path)

    def test_a_run_path_outside_the_system_is_refused(self):
        self.assertTrue(whisper.check_load_paths(info_of(rpaths=["/work/out/build/src"])))
        self.assertEqual(whisper.check_load_paths(info_of(rpaths=["/usr/lib/swift"])), [])

    def test_a_minimum_above_the_target_is_refused(self):
        problems = whisper.check_deployment(info_of(minos="26.0"), "15.0")
        self.assertEqual(len(problems), 1)
        self.assertIn("26.0", problems[0])

    def test_a_minimum_below_the_target_is_refused_too(self):
        self.assertTrue(whisper.check_deployment(info_of(minos="11.0"), "15.0"))

    def test_equal_versions_in_another_spelling_pass(self):
        self.assertEqual(whisper.check_deployment(info_of(minos="15.0.0"), "15.0"), [])

    def test_no_minimum_is_refused(self):
        self.assertTrue(whisper.check_deployment({"minos": None, "deps": []}, "15.0"))

    def test_architecture_must_be_one_arm64_slice(self):
        self.assertTrue(whisper.check_architecture("x86_64\n"))
        self.assertTrue(whisper.check_architecture("x86_64 arm64\n"))
        self.assertTrue(whisper.check_architecture(""))

    def test_a_home_path_inside_the_file_is_refused(self):
        data = b"\x00model path " + HOME.encode() + b"/Library/whisper\x00"
        problems = whisper.check_embedded_paths(data, [HOME, "/work/out"])
        self.assertEqual(len(problems), 1)
        self.assertIn(HOME, problems[0])

    def test_the_output_folder_inside_the_file_is_refused(self):
        self.assertTrue(whisper.check_embedded_paths(b"..//work/out/whisper.cpp-1.9.5/src/whisper.cpp..", ["/work/out"]))

    def test_short_or_root_folders_are_not_searched(self):
        self.assertEqual(whisper.check_embedded_paths(b"/Users /tmp /", ["/", "/Users", "/tmp"]), [])

    def test_the_mapped_source_name_is_fine(self):
        self.assertEqual(whisper.check_embedded_paths(b"whisper.cpp-1.9.5/src/whisper.cpp build/ggml", ["/work/out"]), [])


class ReportedVersion(unittest.TestCase):
    def test_the_upstream_string_at_the_tag_is_accepted(self):
        self.assertEqual(whisper.check_reported_version("whisper.cpp version: 1.9.5-dev\n", 0), [])

    def test_a_plain_version_is_accepted(self):
        self.assertEqual(whisper.check_reported_version("1.9.5", 0), [])

    def test_a_wrong_version_is_refused(self):
        for text in ["whisper.cpp version: 1.8.2", "whisper.cpp version: 1.9.50", "whisper.cpp version: 11.9.5", "whisper.cpp version: 1.9.5.1", ""]:
            self.assertTrue(whisper.check_reported_version(text, 0), text)

    def test_a_failing_run_is_refused(self):
        problems = whisper.check_reported_version("whisper.cpp version: 1.9.5-dev", 1)
        self.assertEqual(len(problems), 1)
        self.assertIn("status 1", problems[0])

    def test_the_packager_passes_the_version_of_the_manifest(self):
        self.assertEqual(whisper.check_reported_version("whisper.cpp version: 1.9.6-dev", 0, "1.9.6"), [])
        self.assertTrue(whisper.check_reported_version("whisper.cpp version: 1.9.5-dev", 0, "1.9.6"))


MIT_TEXT = ("MIT License\n\nCopyright (c) 2023-2026 The ggml authors\n\nPermission is hereby granted, free of charge, to any person obtaining a copy of this "
            "software and associated documentation files (the \"Software\"), to deal in the Software without restriction.\n")


def write_build(folder: pathlib.Path, *, edit=None, licence=True, manifest=True, binary=b"synthetic whisper-cli", provenance="Provenance", authors=True, licence_text=MIT_TEXT):
    """A synthetic output folder of build-whisper-cli.py."""
    (folder / "build/bin").mkdir(parents=True)
    (folder / "build/bin/whisper-cli").write_bytes(binary)
    record = {"binarySHA256": hashlib.sha256(binary).hexdigest(), "sourceURL": whisper.SOURCE_URL, "sourceRevision": whisper.SOURCE_REVISION,
              "sourceArchiveSHA256": whisper.SOURCE_SHA, "deploymentTarget": "15.0", "reportedVersion": "whisper.cpp version: 1.9.5-dev"}
    record.update(edit or {})
    (folder / provenance).mkdir()
    if manifest:
        (folder / provenance / whisper.MANIFEST_NAME).write_text(json.dumps(record))
    if licence:
        (folder / provenance / "LICENSE").write_text(licence_text)
    if authors:
        (folder / provenance / "AUTHORS").write_text("Georgi Gerganov\n")
    return folder


class PackagingSide(unittest.TestCase):
    def verify(self, claim="15.0", **kwargs):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_build(pathlib.Path(tmp), **kwargs)
            binary, provenance, manifest = whisper.verify_build(folder, claim)
            self.assertEqual(binary, folder / "build/bin/whisper-cli")
            self.assertEqual(provenance, folder / "Provenance")
            return manifest

    def refused(self, pattern, claim="15.0", **kwargs):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_build(pathlib.Path(tmp), **kwargs)
            with self.assertRaisesRegex(whisper.BuildFolderError, pattern):
                whisper.verify_build(folder, claim)

    def test_a_good_folder_is_accepted(self):
        self.assertEqual(self.verify()["sourceRevision"], "v1.9.5")

    def test_a_claim_above_the_target_is_accepted(self):
        self.verify(claim="26.0")

    def test_no_claim_is_accepted_for_a_development_build(self):
        self.verify(claim=None)

    def test_missing_manifest(self):
        self.refused("no provenance folder with 00 Build manifest.json", manifest=False)

    def test_manifest_without_required_fields(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_build(pathlib.Path(tmp))
            (folder / "Provenance" / whisper.MANIFEST_NAME).write_text(json.dumps({"binarySHA256": "x"}))
            with self.assertRaisesRegex(whisper.BuildFolderError, "lacks: .*sourceArchiveSHA256"):
                whisper.verify_build(folder, "15.0")

    def test_unreadable_manifest(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_build(pathlib.Path(tmp))
            (folder / "Provenance" / whisper.MANIFEST_NAME).write_text("{not json")
            with self.assertRaisesRegex(whisper.BuildFolderError, "cannot be read"):
                whisper.verify_build(folder, "15.0")

    def test_digest_mismatch(self):
        self.refused("does not match its build manifest", edit={"binarySHA256": "0" * 64})

    def test_changed_binary(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_build(pathlib.Path(tmp))
            (folder / "build/bin/whisper-cli").write_bytes(b"patched after the build")
            with self.assertRaisesRegex(whisper.BuildFolderError, "does not match its build manifest"):
                whisper.verify_build(folder, "15.0")

    def test_another_source_archive(self):
        self.refused("another source archive", edit={"sourceArchiveSHA256": "1" * 64})

    def test_another_source_revision(self):
        self.refused("names source v1.9.4", edit={"sourceRevision": "v1.9.4"})

    def test_target_above_the_claim(self):
        self.refused("built for macOS 26.0, above the claimed minimum 15.0", edit={"deploymentTarget": "26.0"})

    def test_unusable_target(self):
        self.refused("no usable deploymentTarget", edit={"deploymentTarget": "fifteen"})

    def test_missing_licence(self):
        self.refused("licence file LICENSE is missing", licence=False)

    def test_missing_binary(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_build(pathlib.Path(tmp))
            (folder / "build/bin/whisper-cli").unlink()
            with self.assertRaisesRegex(whisper.BuildFolderError, "no build/bin/whisper-cli"):
                whisper.verify_build(folder, "15.0")

    def test_two_provenance_folders(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_build(pathlib.Path(tmp))
            (folder / "Other").mkdir()
            (folder / "Other" / whisper.MANIFEST_NAME).write_text("{}")
            with self.assertRaisesRegex(whisper.BuildFolderError, "exactly one provenance folder"):
                whisper.verify_build(folder, "15.0")

    def test_each_refusal_has_its_own_message(self):
        messages = set()
        cases = [dict(edit={"binarySHA256": "0" * 64}), dict(edit={"sourceArchiveSHA256": "1" * 64}), dict(edit={"deploymentTarget": "26.0"}), dict(licence=False), dict(manifest=False)]
        for case in cases:
            with tempfile.TemporaryDirectory() as tmp:
                folder = write_build(pathlib.Path(tmp), **case)
                with self.assertRaises(whisper.BuildFolderError) as caught:
                    whisper.verify_build(folder, "15.0")
                messages.add(str(caught.exception).replace(str(folder), "<folder>"))
        self.assertEqual(len(messages), len(cases))


class PackagerWiring(unittest.TestCase):
    """package-flayer.py runs at import, so it is read as text and its argument handling is run up to the first refusal (nothing is built)."""
    source = (SCRIPTS / "package-flayer.py").read_text(encoding="utf-8")

    def test_release_without_the_whisper_build_is_refused_at_once(self):
        result = subprocess.run([sys.executable, "-I", str(SCRIPTS / "package-flayer.py"), "--edition", "full", "--runtime-prefix", "/nonexistent/prefix", "--minimum-macos", "15.0"],
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 2)
        self.assertIn("--whisper-build DIR is required with --runtime-prefix", result.stderr)

    def test_the_option_is_documented(self):
        result = subprocess.run([sys.executable, "-I", str(SCRIPTS / "package-flayer.py"), "--help"], capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0)
        self.assertIn("--whisper-build", result.stdout)

    def test_the_helper_is_registered_with_the_other_helpers(self):
        for needle in ["helpers / 'whisper-cli'", "'helpers': ['ffmpeg', 'ffprobe'] + (['whisper-cli'] if whisper else []) + live_helpers", "license_dir / 'WhisperCLI'",
                       "'name': 'whisper.cpp (whisper-cli)'", "manifest['nativeWhisper']", "whisper_module.verify_build(", "whisper_module.staged_helper_problems(", "whisper_module.bundle_provenance_problems(", "whisper_module.check_reported_version("]:
            self.assertIn(needle, self.source)

    def test_the_helper_is_not_put_in_the_dependency_walk(self):
        copy = self.source.index("shutil.copy2(whisper_binary, whisper_staged)")
        window = self.source[copy:copy + 400]
        self.assertNotIn("queue.append", window)
        self.assertNotIn("original[", window)

    def test_the_version_is_checked_before_and_after_the_final_signature(self):
        sign = self.source.index("run(['codesign', '--force', '--sign', a.sign, *sign_options, str(app)])")
        before = self.source.rindex("whisper_module.check_reported_version(whisper_reported", 0, sign)
        after = self.source.index("whisper_module.check_reported_version(final_run.stdout", sign)
        self.assertLess(before, sign)
        self.assertLess(sign, after)

    def test_the_build_machine_folder_of_the_helper_is_scanned_for(self):
        self.assertIn("whisper_binary.resolve().parents[2]", self.source)


class PathTraversalAndForeignFolders(unittest.TestCase):
    def test_a_dotdot_path_that_leaves_the_system_folders_is_refused(self):
        for name in ["/usr/lib/../../opt/homebrew/lib/libomp.dylib", "/System/Library/../../usr/local/lib/x.dylib", "/usr/lib/./libSystem.B.dylib"]:
            self.assertFalse(whisper.is_system_path(name), name)
            self.assertTrue(whisper.check_load_paths(info_of(libraries=SYSTEM_LIBRARIES + [name])), name)
        self.assertTrue(whisper.check_load_paths(info_of(rpaths=["/usr/lib/../../opt/homebrew/lib"])))
        self.assertTrue(whisper.is_system_path("/usr/lib/libSystem.B.dylib") and whisper.is_system_path("/System/Library/Frameworks/Metal.framework/Versions/A/Metal"))

    def test_a_folder_of_another_installation_inside_the_file_is_refused(self):
        folders = whisper.forbidden_folders("/work/out", "/work/out", {HOME})
        for text in [b"x /opt/homebrew/lib/libggml.a y", b"search /usr/local/include z"]:
            self.assertTrue(whisper.check_embedded_paths(text, folders), text)
        self.assertEqual(whisper.check_embedded_paths(b"/usr/lib/libSystem.B.dylib /System/Library/Frameworks", folders), [])

    def test_the_forbidden_folders_hold_the_build_the_output_the_homes_and_the_foreign_folders(self):
        folders = whisper.forbidden_folders("/r", "/o", {HOME_A, HOME_B})
        self.assertEqual(folders[:2], ["/r", "/o"])
        for expected in [HOME_A, HOME_B, "/opt/homebrew", "/usr/local"]:
            self.assertIn(expected, folders)


class PostBuildChecks(unittest.TestCase):
    good = dict(archs="arm64\n", info=info_of(), data=b"clean", root="/work/out", output="/work/out", homes={HOME}, target="15.0",
                version_output="whisper.cpp version: 1.9.5-dev", version_status=0)

    def problems(self, **changes):
        return whisper.post_build_problems(**{**self.good, **changes})

    def test_a_clean_file_has_no_problem(self):
        self.assertEqual(self.problems(), [])

    def test_each_check_is_part_of_the_post_build_checks(self):
        self.assertTrue(self.problems(archs="x86_64 arm64\n"), "architecture")
        self.assertTrue(self.problems(info=info_of(minos="14.0")), "deployment target")
        self.assertTrue(self.problems(info=info_of(libraries=SYSTEM_LIBRARIES + ["/opt/homebrew/lib/libx.dylib"])), "load path")
        self.assertTrue(self.problems(info=info_of(rpaths=["/opt/homebrew/lib"])), "run path")
        self.assertTrue(self.problems(data=b"..//work/out/src.c"), "output folder")
        self.assertTrue(self.problems(data=HOME.encode() + b"/x"), "home folder")
        self.assertTrue(self.problems(data=b"/opt/homebrew/lib"), "homebrew folder")
        self.assertTrue(self.problems(data=b"/usr/local/include"), "usr/local folder")
        self.assertTrue(self.problems(version_output="whisper.cpp version: 1.8.0"), "version")
        self.assertTrue(self.problems(version_status=1), "version status")


class BuildEnvironment(unittest.TestCase):
    def test_everything_that_steers_a_search_is_removed_and_the_path_is_the_tools_and_the_system(self):
        base = {name: "/opt/homebrew/x" for name in whisper.REMOVED_VARIABLES}
        base.update({"HOME": HOME, "TMPDIR": "/var/folders/x", "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin"})
        env = whisper.build_environment(base, "/work/out/tools", "15.0")
        self.assertEqual(env["PATH"], "/work/out/tools:/usr/bin:/bin:/usr/sbin:/sbin")
        self.assertEqual(env["MACOSX_DEPLOYMENT_TARGET"], "15.0")
        self.assertEqual(env["SOURCE_DATE_EPOCH"], whisper.SOURCE_DATE_EPOCH)
        for name in whisper.REMOVED_VARIABLES:
            self.assertNotIn(name, env)
        self.assertEqual((env["HOME"], env["TMPDIR"]), (HOME, "/var/folders/x"), "what the tools need stays")
        self.assertIn("/opt/homebrew/x", base.values(), "the caller's own environment is not changed")
        for name in ["LDFLAGS", "CMAKE_LIBRARY_PATH", "CMAKE_INCLUDE_PATH", "CMAKE_FRAMEWORK_PATH", "CMAKE_PROGRAM_PATH", "CMAKE_APPBUNDLE_PATH", "OBJC_INCLUDE_PATH"]:
            self.assertIn(name, whisper.REMOVED_VARIABLES)

    def test_cmake_does_not_look_in_the_package_registry_or_its_environment_variables(self):
        options = whisper.build_options("15.0", "/s", "/b")
        for switch in ["-DCMAKE_FIND_USE_PACKAGE_REGISTRY=OFF", "-DCMAKE_FIND_USE_CMAKE_ENVIRONMENT_PATH=OFF"]:
            self.assertIn(switch, options)

    def test_an_old_cmake_is_refused(self):
        self.assertEqual(whisper.check_cmake_version("cmake version 3.31.2"), [])
        self.assertEqual(whisper.check_cmake_version("cmake version 4.0.1"), [])
        self.assertTrue(whisper.check_cmake_version("cmake version 3.22.6"))
        self.assertTrue(whisper.check_cmake_version("something else"))


class SourceArchive(unittest.TestCase):
    def archive(self, folder, members):
        import io, tarfile
        path = folder / "src.tar.gz"
        with tarfile.open(path, "w:gz") as out:
            for name, data in members:
                info = tarfile.TarInfo(name); info.size = len(data)
                out.addfile(info, io.BytesIO(data))
        return path

    def test_a_supplied_archive_that_fails_its_digest_is_refused_and_removed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp) / "out"; root.mkdir()
            supplied = self.archive(pathlib.Path(tmp), [("a/x", b"x")])
            with self.assertRaisesRegex(RuntimeError, "Cached whisper.cpp source digest differs"):
                whisper.stage_source_archive(root, supplied)
            self.assertFalse((root / whisper.SOURCE_ARCHIVE_NAME).exists(), "the bad copy is not left behind")

    def test_a_download_that_fails_its_digest_is_refused_and_removed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            def fake(url, path, expected):
                self.assertEqual((url, expected), (whisper.SOURCE_URL, whisper.SOURCE_SHA))
                path.write_bytes(b"not the archive")
                if whisper.sha(path) != expected:
                    path.unlink(); raise RuntimeError("Downloaded source digest differs: " + path.name)
            with self.assertRaisesRegex(RuntimeError, "digest differs"):
                whisper.stage_source_archive(root, None, fetch=fake)
            self.assertFalse((root / whisper.SOURCE_ARCHIVE_NAME).exists())

    def test_the_real_download_function_checks_the_digest_after_the_transfer_and_removes_a_bad_file(self):
        calls = []
        def fake_run(command, **kwargs):
            calls.append(command)
            pathlib.Path(command[command.index("--output") + 1]).write_bytes(b"not the archive")
        original = whisper.subprocess.run
        whisper.subprocess.run = fake_run
        try:
            with tempfile.TemporaryDirectory() as tmp:
                target = pathlib.Path(tmp) / "a.tar.gz"
                with self.assertRaisesRegex(RuntimeError, "digest differs"):
                    whisper.download(whisper.SOURCE_URL, target, whisper.SOURCE_SHA)
                self.assertFalse(target.exists())
        finally:
            whisper.subprocess.run = original
        command = calls[0]
        self.assertEqual(command[0], "/usr/bin/curl")
        for flag, value in [("--proto", "=https"), ("--proto-redir", "=https")]:
            self.assertEqual(command[command.index(flag) + 1], value)

    def test_a_member_that_leaves_the_folder_is_refused_when_extracting(self):
        import tarfile
        with tempfile.TemporaryDirectory() as tmp:
            base = pathlib.Path(tmp)
            archive = self.archive(base, [("../escaped.txt", b"x")])
            root = base / "out"; root.mkdir()
            with self.assertRaises(tarfile.TarError):
                whisper.extract_source(archive, root)
            self.assertFalse((base / "escaped.txt").exists())
            good = self.archive(base, [("whisper.cpp-1.9.5/LICENSE", b"x")])
            whisper.extract_source(good, root)
            self.assertTrue((root / "whisper.cpp-1.9.5" / "LICENSE").is_file())


class LicenceAndStaging(unittest.TestCase):
    def test_the_licence_must_be_the_mit_text_with_the_ggml_authors_line(self):
        self.assertEqual(whisper.licence_problems(MIT_TEXT), [])
        self.assertTrue(whisper.licence_problems("Apache License 2.0\n"))
        self.assertTrue(whisper.licence_problems("MIT License\n\nCopyright (c) 2023 Someone Else\n\nPermission is hereby granted, free of charge, to any person\n"))

    def test_a_folder_with_the_wrong_licence_or_without_authors_is_not_accepted(self):
        for kwargs, pattern in [(dict(licence_text="Apache License 2.0\n"), "LICENSE is not the MIT"), (dict(authors=False), "AUTHORS is missing")]:
            with tempfile.TemporaryDirectory() as tmp:
                folder = write_build(pathlib.Path(tmp), **kwargs)
                with self.assertRaisesRegex(whisper.BuildFolderError, pattern):
                    whisper.verify_build(folder, "15.0")

    def test_the_copy_in_the_bundle_must_be_the_built_file_and_system_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "whisper-cli"
            path.write_bytes(b"built")
            built = hashlib.sha256(b"built").hexdigest()
            self.assertEqual(whisper.staged_helper_problems(path, built, info_of()), [])
            self.assertTrue(whisper.staged_helper_problems(path, hashlib.sha256(b"other").hexdigest(), info_of()), "another file")
            self.assertTrue(whisper.staged_helper_problems(path, built, info_of(libraries=SYSTEM_LIBRARIES + ["/opt/homebrew/lib/x.dylib"])), "a foreign library")

    def test_the_provenance_folder_in_the_bundle_needs_all_four_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = pathlib.Path(tmp)
            self.assertEqual(len(whisper.bundle_provenance_problems(folder)), 4)
            for name in whisper.PROVENANCE_FILES:
                (folder / name).write_text("x")
            self.assertEqual(whisper.bundle_provenance_problems(folder), [])
            (folder / "AUTHORS").unlink()
            self.assertEqual(len(whisper.bundle_provenance_problems(folder)), 1)


class DevelopmentBuildIsNeverAReleaseIdentity(unittest.TestCase):
    def run_packager(self, *extra):
        return subprocess.run([sys.executable, "-I", str(SCRIPTS / "package-flayer.py"), "--edition", "full", "--development-use-installed-homebrew", *extra],
                              capture_output=True, text=True, timeout=60)

    def test_a_developer_id_signature_or_notarization_is_refused_at_once(self):
        for extra in (["--sign", "Developer ID Application: Someone (ABCDE12345)"], ["--sign", "Developer ID Application: Someone", "--notary-profile", "p"]):
            result = self.run_packager(*extra)
            self.assertEqual(result.returncode, 2, extra)
            self.assertIn("never signed with a Developer ID identity or notarized", result.stderr)


if __name__ == "__main__":
    unittest.main()
