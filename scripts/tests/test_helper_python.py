"""Unit tests for scripts/build-helper-python.py and scripts/build-live-helpers.py (the pure parts).

Run: python3 -I scripts/tests/test_helper_python.py
Only synthetic folders and strings are used: no download, no real build.
"""
from __future__ import annotations

import hashlib
import importlib.util
import pathlib
import re
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
SCRIPTS = pathlib.Path(__file__).resolve().parents[1]


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


hp = load("flayer_helper_python_test", "build-helper-python.py")
lh = load("flayer_live_helpers_test", "build-live-helpers.py")

BUILD_LOG = """\
Checked 110 modules (31 built-in, 71 shared, 1 n/a on darwin, 0 disabled, 7 missing, 0 failed on import)
The necessary bits to build these optional modules were not found:
_dbm                      _gdbm                     _tkinter
_lzma                     _uuid
To find the necessary bits, look in configure.ac and config.log.

Following modules built successfully but were removed because they could not be imported:
_ctypes_test
"""


class FixedDownloads(unittest.TestCase):
    def test_hashes_are_filled_and_well_formed(self):
        for value in (hp.OPENSSL_SHA, hp.PYTHON_SHA):
            self.assertRegex(value, r"^[0-9a-f]{64}$")

    def test_urls_are_https_and_name_the_versions(self):
        self.assertTrue(hp.OPENSSL_URL.startswith("https://") and hp.OPENSSL_VERSION in hp.OPENSSL_URL)
        self.assertTrue(hp.PYTHON_URL.startswith("https://www.python.org/ftp/python/" + hp.PYTHON_VERSION + "/"))

    def test_openssl_is_the_3_5_long_term_support_line_and_python_the_3_13_line(self):
        self.assertTrue(hp.OPENSSL_VERSION.startswith("3.5."))
        self.assertTrue(hp.PYTHON_VERSION.startswith(hp.PYTHON_SERIES + "."))

    def test_download_checks_before_use(self):
        with tempfile.TemporaryDirectory() as folder:
            supplied = pathlib.Path(folder) / "a.tgz"
            supplied.write_bytes(b"not the archive")
            with self.assertRaises(hp.BuildError):
                hp.stage_archive(supplied, pathlib.Path(folder) / "own", "a.tgz", "https://example.invalid/a.tgz", hp.PYTHON_SHA)
            self.assertFalse((pathlib.Path(folder) / "own").exists(), "a file that failed its check must not be staged")
            good = hashlib.sha256(b"not the archive").hexdigest()
            staged = hp.stage_archive(supplied, pathlib.Path(folder) / "own2", "a.tgz", "https://example.invalid/a.tgz", good)
            self.assertEqual(staged.read_bytes(), b"not the archive")


class Environment(unittest.TestCase):
    def test_path_is_restricted_and_steering_variables_are_removed(self):
        base = {"PATH": "/opt/homebrew/bin:/usr/bin", "CPATH": "/opt/homebrew/include", "LDFLAGS": "-L/opt/homebrew/lib", "PYTHONPATH": "/x",
                "PIP_INDEX_URL": "https://example.invalid", "HOME": "/h", "DYLD_LIBRARY_PATH": "/x", "SDKROOT": "/x"}
        env = hp.build_environment(base, ["/build/bin"], "15.0")
        self.assertEqual(env["PATH"], "/build/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        for gone in ("CPATH", "LDFLAGS", "PYTHONPATH", "PIP_INDEX_URL", "DYLD_LIBRARY_PATH", "SDKROOT"):
            self.assertNotIn(gone, env)
        self.assertEqual(env["MACOSX_DEPLOYMENT_TARGET"], "15.0")
        self.assertEqual(env["CC"], "/usr/bin/clang")

    def test_helper_environment_of_the_live_builder(self):
        env = lh.environment(["/venv/bin"], "15.0")
        self.assertEqual(env["PATH"], "/venv/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        self.assertEqual(env["MACOSX_DEPLOYMENT_TARGET"], "15.0")

    def test_homebrew_driver_python_is_refused(self):
        self.assertTrue(hp.check_driver_python("/opt/homebrew/opt/python@3.13/bin/python3.13"))
        self.assertEqual(hp.check_driver_python("/usr/bin/python3"), [])


class Parsing(unittest.TestCase):
    def test_missing_modules(self):
        found = hp.parse_missing_modules(BUILD_LOG)
        self.assertEqual(found["notBuilt"], ["_dbm", "_gdbm", "_lzma", "_tkinter", "_uuid"])
        self.assertEqual(found["notImportable"], ["_ctypes_test"])

    def test_required_modules(self):
        results = {m: {"ok": True} for m in hp.CHECKED_MODULES}
        self.assertEqual(hp.required_module_problems(results), [])
        results["ssl"] = {"ok": False}
        results.pop("zlib")
        self.assertEqual(len(hp.required_module_problems(results)), 2)

    def test_requirements_are_parsed_and_must_be_pinned(self):
        pins = lh.parse_requirements("yt-dlp==2026.10.26\nPySocks==1.7.1  # comment\n\nyt_dlp.ejs==0.8.0\n")
        self.assertEqual(pins, {"yt-dlp": "2026.10.26", "pysocks": "1.7.1", "yt-dlp-ejs": "0.8.0"})
        with self.assertRaises(ValueError):
            lh.parse_requirements("yt-dlp>=2026\n")

    def test_the_real_requirements_file_is_pinned_and_has_what_the_manifest_needs(self):
        pins = lh.parse_requirements((SCRIPTS / "live-helper-requirements.txt").read_text())
        for name in ("streamlink", "yt-dlp", "yt-dlp-ejs", "pyinstaller", "certifi"):
            self.assertIn(name, pins)

    def test_openssl_version_from_debug_headers(self):
        self.assertEqual(lh.parse_openssl_version("[debug] Python 3.13.18 (CPython arm64 64bit) - macOS-15 - OpenSSL 3.5.9 7 Apr 2026"), "OpenSSL 3.5.9 7 Apr 2026")
        self.assertEqual(lh.parse_openssl_version("[cli][debug]  OpenSSL:    OpenSSL 3.5.9 7 Apr 2026\n"), "OpenSSL 3.5.9 7 Apr 2026")
        self.assertIsNone(lh.parse_openssl_version("nothing here"))


class LoadCommands(unittest.TestCase):
    def info(self, deps=(), rpaths=(), ident=None):
        return {"deps": [(d, False) for d in deps], "rpaths": list(rpaths), "id": ident, "minos": "15.0"}

    def test_clean_file(self):
        info = self.info(["/usr/lib/libSystem.B.dylib", "@rpath/libssl.3.dylib"], ["@loader_path/../.."])
        self.assertEqual(hp.check_load_info("x", info, ["/build/src"]), [])

    def test_foreign_and_build_paths_are_refused(self):
        info = self.info(["/opt/homebrew/lib/libssl.3.dylib", "/usr/local/lib/libz.dylib", "/Library/Frameworks/Python.framework/Versions/3.13/Python"],
                         ["/build/src/x"], "/build/openssl-root/lib/libssl.3.dylib")
        problems = hp.check_load_info("x", info, ["/build/src", "/build/openssl-root"])
        self.assertEqual(len(problems), 5)

    def test_live_helper_audit_function_exists(self):
        self.assertTrue(callable(lh.helper_problems))


class EmbeddedPaths(unittest.TestCase):
    def test_build_folder_inside_a_file_is_found(self):
        data = b"\0\0/build/area/src/Python-3.13.18/Modules/_bisectmodule.o\0"
        self.assertEqual(len(hp.check_embedded_paths("x.so", data, ["/build/area", "/Users"])), 1)
        self.assertEqual(hp.check_embedded_paths("x.so", b"/usr/lib/libSystem.B.dylib", ["/build/area"]), [])


class ScrubbedText(unittest.TestCase):
    def test_build_folder_is_removed_from_sysconfig_data_but_not_from_scripts(self):
        with tempfile.TemporaryDirectory() as folder:
            prefix = pathlib.Path(folder) / "python"
            (prefix / "lib/python3.13").mkdir(parents=True)
            (prefix / "bin").mkdir()
            build = "/build/area"
            data = prefix / "lib/python3.13/_sysconfigdata__darwin_darwin.py"
            data.write_text("prefix = '" + build + "/python'\n")
            script = prefix / "bin/pip3"
            script.write_text("#!" + build + "/python/bin/python3.13\n")
            other = prefix / "lib/python3.13/os.py"
            other.write_text("# " + build + "\n")
            self.assertEqual(hp.scrub_text(prefix, [build]), 1)
            self.assertNotIn(build, data.read_text())
            self.assertIn(build, script.read_text())
            self.assertIn(build, other.read_text())


class SysrootAndNotices(unittest.TestCase):
    def test_every_compile_gets_the_sysroot(self):
        sdk = "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
        env = hp.build_environment({"CFLAGS": "-I/usr/local/include", "LDFLAGS": "-L/usr/local/lib"}, [], "15.0", sdk)
        for variable in ("CFLAGS", "CPPFLAGS", "LDFLAGS"):
            self.assertEqual(env[variable], "-isysroot " + sdk, variable)
        self.assertEqual(env["SDKROOT"], sdk)
        self.assertNotIn("/usr/local", " ".join(env.get(v, "") for v in ("CFLAGS", "CPPFLAGS", "LDFLAGS")))

    def test_the_build_logs_must_show_the_sysroot(self):
        sdk = "/sdk/MacOSX.sdk"
        with tempfile.TemporaryDirectory() as folder:
            good, bad = pathlib.Path(folder) / "good.log", pathlib.Path(folder) / "bad.log"
            good.write_text("clang -O2 -isysroot " + sdk + " -c a.c\n")
            bad.write_text("clang -O2 -c a.c\n")
            self.assertEqual(hp.check_sysroot_logs([good], sdk), [])
            self.assertEqual(len(hp.check_sysroot_logs([good, bad], sdk)), 1)

    def test_licence_sections_and_the_hacl_header(self):
        rst = "libmpdec\n--------\n\nCopyright Stefan Krah\n\nmimalloc\n--------\n\nMIT Microsoft Corporation, Daan Leijen\n"
        self.assertEqual(hp.rst_section(rst, "libmpdec"), "Copyright Stefan Krah")
        self.assertEqual(hp.rst_section(rst, "mimalloc"), "MIT Microsoft Corporation, Daan Leijen")
        self.assertIsNone(hp.rst_section(rst, "expat"))
        header = "/* MIT License\n *\n * Copyright (c) 2016-2022 INRIA, CMU and Microsoft Corporation\n */\n\n#include <x.h>\n"
        self.assertIn("INRIA, CMU and Microsoft Corporation", hp.hacl_notice(header))
        self.assertNotIn("#include", hp.hacl_notice(header))

    def test_notices_file_carries_every_statically_linked_component(self):
        with tempfile.TemporaryDirectory() as folder:
            source = pathlib.Path(folder)
            (source / "Doc").mkdir()
            (source / "Modules/expat").mkdir(parents=True)
            (source / "Modules/_hacl").mkdir(parents=True)
            (source / "Doc/license.rst").write_text("expat\n-----\n\nCopyright (c) 1998, 1999, 2000 Thai Open Source Software Center\n\n"
                                                     "libmpdec\n--------\n\nStefan Krah\n\nmimalloc\n--------\n\nMicrosoft Corporation, Daan Leijen\n")
            (source / "Modules/expat/COPYING").write_text("Copyright (c) 1998, 1999, 2000 Thai Open Source Software Center\n")
            (source / "Modules/_hacl/Hacl_Hash_SHA2.c").write_text("/* MIT License\n * Copyright (c) 2016-2022 INRIA, CMU and Microsoft Corporation\n */\n")
            text = hp.bundled_notices(source)
            for name in ("expat", "libmpdec", "mimalloc", "HACL*"):
                self.assertIn(name, text)
            (source / "Modules/_hacl/Hacl_Hash_SHA2.c").write_text("/* nothing */\n")
            with self.assertRaises(hp.BuildError):
                hp.bundled_notices(source)

    def test_a_stale_interpreter_build_is_not_reused(self):
        recorded = {"openssl": {"version": hp.OPENSSL_VERSION, "sha256": hp.OPENSSL_SHA}, "cpython": {"version": hp.PYTHON_VERSION, "sha256": hp.PYTHON_SHA},
                    "deploymentTarget": "15.0"}
        self.assertEqual(lh.stale_interpreter_problems(recorded, hp, "15.0"), [])
        old = {**recorded, "openssl": {"version": "3.0.16", "sha256": "0" * 64}}
        self.assertEqual(len(lh.stale_interpreter_problems(old, hp, "15.0")), 2)
        self.assertEqual(len(lh.stale_interpreter_problems(recorded, hp, "14.0")), 1)


if __name__ == "__main__":
    unittest.main()
