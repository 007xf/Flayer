"""Unit tests for the pure parts of scripts/build-ffmpeg.py. Nothing is downloaded, built or run.

Run: python3 -I scripts/tests/test_ffmpeg_build.py
"""
from __future__ import annotations

import importlib.util
import json
import pathlib
import re
import sys
import unittest
from urllib.parse import urlparse

sys.dont_write_bytecode = True
SCRIPTS = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("flayer_build_ffmpeg_test", SCRIPTS / "build-ffmpeg.py")
ffb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ffb)
RECORD = SCRIPTS.parent / "third_party" / "homebrew-formulae.json"
PREFIX = "/work/runtime/r3/prefix"
OUT = "/work/runtime/r3/ffmpeg-build"


class Constants(unittest.TestCase):
    def test_pins_are_https_and_digests_are_sha256(self):
        for url in (ffb.FFMPEG_URL, ffb.MYSOFA_URL, ffb.PKGCONF_URL, ffb.FFMPEG_SIGNATURE_URL):
            self.assertEqual(urlparse(url).scheme, "https", url)
        self.assertEqual(urlparse(ffb.FFMPEG_URL).hostname, "ffmpeg.org")
        self.assertEqual(urlparse(ffb.MYSOFA_URL).hostname, "github.com")
        for digest in (ffb.FFMPEG_SHA, ffb.MYSOFA_SHA, ffb.PKGCONF_SHA, ffb.MYSOFA_LICENSE_SHA):
            self.assertRegex(digest, r"^[0-9a-f]{64}$")
        self.assertRegex(ffb.MYSOFA_COMMIT, r"^[0-9a-f]{40}$")
        self.assertRegex(ffb.FFMPEG_KEY_FINGERPRINT, r"^[0-9A-F]{40}$")
        self.assertEqual(ffb.KEG_VERSION.split("_")[0], ffb.FFMPEG_VERSION)

    def test_neutral_prefix_is_not_a_build_or_home_folder(self):
        self.assertTrue(ffb.NEUTRAL_PREFIX.startswith("/opt/"))
        self.assertNotIn("/Users", ffb.NEUTRAL_PREFIX)

    def test_the_record_and_the_script_state_the_same_pins(self):
        record = json.loads(RECORD.read_text(encoding="utf-8"))
        self.assertEqual(ffb.check_record_matches_script(record), [])
        record["sourceBuilt"]["ffmpeg"]["sourceSHA256"] = "0" * 64
        self.assertTrue(ffb.check_record_matches_script(record))
        record = json.loads(RECORD.read_text(encoding="utf-8"))
        record["sourceBuilt"]["ffmpeg"]["configure"].remove("--enable-libmysofa")
        self.assertTrue(ffb.check_record_matches_script(record))
        record = json.loads(RECORD.read_text(encoding="utf-8"))
        record["sourceBuilt"]["ffmpeg"]["embedded"][0]["sourceCommit"] = "0" * 40
        self.assertTrue(ffb.check_record_matches_script(record))
        self.assertTrue(ffb.check_record_matches_script({"sourceBuilt": {}}))


class Arguments(unittest.TestCase):
    BOTTLE = ["--enable-shared", "--enable-pthreads", "--enable-version3", "--cc=clang", "--host-cflags=", "--host-ldflags=", "--enable-gpl", "--enable-libsvtav1",
              "--enable-libopus", "--enable-libx264", "--enable-libmp3lame", "--enable-libdav1d", "--enable-libvmaf", "--enable-libvpx", "--enable-libx265",
              "--enable-openssl", "--enable-videotoolbox", "--enable-audiotoolbox", "--enable-neon"]

    def test_configure_keeps_every_switch_of_the_bottle_and_adds_libmysofa(self):
        arguments = ffb.configure_arguments()
        for switch in self.BOTTLE:
            self.assertIn(switch, arguments)
        self.assertIn("--enable-libmysofa", arguments)
        self.assertEqual(len(arguments), len(self.BOTTLE) + 5, "the neutral prefix, three subtractions and libmysofa are the only differences")
        for switch in ("--disable-ffplay", "--disable-doc", "--disable-debug", "--prefix=" + ffb.NEUTRAL_PREFIX):
            self.assertIn(switch, arguments)
        self.assertNotIn("--enable-ffplay", arguments)
        self.assertEqual(len(arguments), len(set(arguments)))

    def test_configure_has_no_nonfree_and_no_build_folder(self):
        arguments = ffb.configure_arguments()
        self.assertNotIn("--enable-nonfree", arguments)
        for argument in arguments:
            self.assertNotIn("/Users", argument)
            self.assertNotIn("extra-cflags", argument)
            self.assertNotIn("extra-ldflags", argument)
            if "/" in argument:
                self.assertEqual(argument, "--prefix=" + ffb.NEUTRAL_PREFIX)

    def test_cmake_options_build_a_static_hidden_release_without_tests(self):
        options = ffb.cmake_options("/o/src", "/o/build", "/o/ninja", "15.0")
        for wanted in ("-DBUILD_TESTS=OFF", "-DBUILD_SHARED_LIBS=OFF", "-DBUILD_STATIC_LIBS=ON", "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_C_VISIBILITY_PRESET=hidden",
                       "-DCMAKE_OSX_DEPLOYMENT_TARGET=15.0", "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_MAKE_PROGRAM=/o/ninja", "-DCMAKE_FIND_USE_SYSTEM_ENVIRONMENT_PATH=OFF",
                       "-DCMAKE_INSTALL_PREFIX=" + ffb.NEUTRAL_PREFIX, "-DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew;/usr/local"):
            self.assertIn(wanted, options)
        flags = [o for o in options if o.startswith("-DCMAKE_C_FLAGS=")][0]
        self.assertIn("-ffile-prefix-map=/o/src=libmysofa-1.3.5", flags)
        self.assertIn("-ffile-prefix-map=/o/build=build", flags)

    def test_pkg_config_sees_only_the_private_folder_and_the_ten_libraries(self):
        dirs = ffb.pkg_config_libdirs(PREFIX, "/o/private/lib/pkgconfig").split(":")
        self.assertEqual(dirs[0], "/o/private/lib/pkgconfig")
        self.assertEqual(sorted(d.split("/opt/")[1].split("/")[0] for d in dirs[1:]), sorted(ffb.LINKED_BOTTLES))
        for forbidden in ("vulkan-loader", "ffmpeg", "libplacebo"):
            self.assertFalse(any("/opt/%s/" % forbidden in d for d in dirs))
        self.assertTrue(all(d.startswith(PREFIX) or d.startswith("/o/") for d in dirs), "nothing from /opt/homebrew")

    def test_compiler_flags_name_the_ten_libraries_and_the_header_padding(self):
        cflags, ldflags = ffb.compiler_flags(PREFIX, "/o/src/ffmpeg-9.0.2")
        for name in ffb.LINKED_BOTTLES:
            self.assertIn("-I%s/opt/%s/include" % (PREFIX, name), cflags)
            self.assertIn("-L%s/opt/%s/lib" % (PREFIX, name), ldflags)
        self.assertIn("-ffile-prefix-map=/o/src/ffmpeg-9.0.2=ffmpeg-9.0.2", cflags)
        self.assertIn("-Wl,-headerpad_max_install_names", ldflags)

    def test_environment_is_clean(self):
        dirty = {"HOME": "/h", "PATH": "/opt/homebrew/bin:/usr/bin", "CC": "gcc", "CPPFLAGS": "-I/x", "PKG_CONFIG_PATH": "/x", "LIBRARY_PATH": "/x", "SDKROOT": "/x", "DYLD_LIBRARY_PATH": "/x",
                 "DEVELOPER_DIR": "/d", "TMPDIR": "/t"}
        env = ffb.build_environment(dirty, "/o/tools/bin", "15.0")
        self.assertEqual(env["PATH"], "/o/tools/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        self.assertEqual(env["MACOSX_DEPLOYMENT_TARGET"], "15.0")
        self.assertEqual(env["SOURCE_DATE_EPOCH"], ffb.SOURCE_DATE_EPOCH)
        for name in ("CC", "CPPFLAGS", "PKG_CONFIG_PATH", "LIBRARY_PATH", "SDKROOT", "DYLD_LIBRARY_PATH"):
            self.assertNotIn(name, env)
        self.assertEqual((env["HOME"], env["DEVELOPER_DIR"], env["TMPDIR"]), ("/h", "/d", "/t"))
        self.assertNotIn("homebrew", env["PATH"])


class PkgConfigFiles(unittest.TestCase):
    PRIVATE = "/o/mysofa"

    def test_libmysofa_pc_lists_its_libraries_in_libs(self):
        generated = "Name: libmysofa\nVersion: 1.3\nRequires: \nincludedir=/opt/x/include\nlibdir=/opt/x/lib\nLibs: -L${libdir} -lmysofa\nCflags: -I${includedir}\n\nLibs.private: -lz -lm \n"
        text = ffb.rewrite_libmysofa_pc(generated, self.PRIVATE)
        self.assertIn("includedir=/o/mysofa/include\n", text)
        self.assertIn("libdir=/o/mysofa/lib\n", text)
        self.assertIn("Libs: -L${libdir} -lmysofa -lz -lm\n", text)
        self.assertNotIn("/opt/x", text)

    def test_keg_pc_files_lose_the_static_group_and_get_the_keg_placeholder(self):
        text = ("prefix=/opt/flayer-ffmpeg-build\nlibdir=/opt/flayer-ffmpeg-build/lib\nName: libavfilter\nLibs: -L${libdir}  -lavfilter \n"
                "Libs.private: -framework OpenGL -pthread -lm -lz -L/o/mysofa/lib -lmysofa -lz -lm -L/work/runtime/r3/prefix/Cellar/libvmaf/3.2.1/lib -lvmaf\n")
        cleaned = ffb.clean_pkgconfig(text, self.PRIVATE.replace("/o/mysofa", "/o/mysofa"))
        self.assertNotIn("mysofa", cleaned)
        self.assertNotIn(ffb.NEUTRAL_PREFIX, cleaned)
        self.assertIn(ffb.CELLAR_PLACEHOLDER + "/ffmpeg/9.0.2_flayer1/lib", cleaned)
        self.assertIn("-lm -lz -L/work/runtime/r3/prefix/Cellar/libvmaf/3.2.1/lib -lvmaf", cleaned)

    def test_a_remaining_private_folder_is_an_error(self):
        with self.assertRaises(ffb.Failure):
            ffb.clean_pkgconfig("Libs.private: -L/o/mysofa/include/x -lfoo\nincludedir=/o/mysofa/include\n", self.PRIVATE)
        with self.assertRaises(ffb.Failure):
            ffb.clean_pkgconfig("Libs.private: -lmysofa\n", self.PRIVATE)


SPEEX_C = """/* Copyright (C) 2007-2008 Jean-Marc Valin
 Copyright (C) 2008      Thorvald Natvig

 File: resample.c

 Redistribution and use in source and binary forms, with or without
 modification, are permitted provided that the following conditions are
 met:
 3. The name of the author may not be used to endorse or promote products
 */

/*
 The design goals of this code are:
 */
#include <math.h>
"""
ARCH_H = """/* Copyright (C) 2003 Jean-Marc Valin */
/**
 @file arch.h
 */
/*
 Redistribution and use in source and binary forms, with or without
 - Neither the name of the Xiph.org Foundation
 */

#ifndef ARCH_H
"""
KDTREE_C = """/*
 This file is part of ``kdtree'', a library for working with kd-trees.
 Copyright (C) 2007-2011 John Tsiombikas <nuclear@member.fsf.org>

 Redistribution and use in source and binary forms, with or without
 */
/* single nearest neighbor search written by Tamas Nepusz <tamas@cs.rhul.ac.uk>
 */
#include "kdtree.h"
"""


class Notices(unittest.TestCase):
    def test_region_ends_with_the_licence_comment(self):
        region, first, last = ffb.notice_region(SPEEX_C)
        self.assertEqual(first, 1)
        self.assertIn("Thorvald Natvig", region)
        self.assertIn("endorse or promote", region)
        self.assertNotIn("design goals", region, "a comment that is not a notice is not copied")
        self.assertEqual(last, 10)

    def test_separate_copyright_comment_and_following_credit_are_kept(self):
        region, _first, _last = ffb.notice_region(ARCH_H)
        self.assertTrue(region.startswith("/* Copyright (C) 2003 Jean-Marc Valin */"))
        self.assertIn("Xiph.org Foundation", region)
        region, _first, _last = ffb.notice_region(KDTREE_C)
        self.assertIn("Tamas Nepusz", region)
        self.assertNotIn("#include", region)

    def test_no_notice_no_region(self):
        self.assertIsNone(ffb.notice_region("#include <stdio.h>\n/* Redistribution */\n"))
        self.assertIsNone(ffb.notice_region("/* no licence here */\nint x;\n"))

    def test_only_comment_delimiters_are_removed(self):
        region, _first, _last = ffb.notice_region(SPEEX_C)
        text = ffb.strip_comment_markers(region)
        self.assertNotIn("/*", text)
        self.assertNotIn("*/", text)
        self.assertIn(" Copyright (C) 2008      Thorvald Natvig", text, "spacing inside the lines is untouched")
        self.assertEqual(ffb.strip_comment_markers("/** x **/"), " x ")

    def test_identical_headers_share_one_block(self):
        found = [("a.c", 1, 9, "Same text\n here"), ("a.h", 1, 9, "Same  text\n here"), ("b.h", 1, 3, "Other")]
        text = ffb.build_notice("Title", "f" * 64, found)
        self.assertEqual(text.count("Same"), 1)
        self.assertIn("=== a.c, lines 1-9; a.h, lines 1-9 ===", text)
        self.assertIn("=== b.h, lines 1-3 ===", text)
        self.assertIn("f" * 64, text)

    def test_unknown_copyright_holders_are_found(self):
        files = {"src/a.c": "/* Copyright 2016 Christian Hoene, Symonics GmbH */", "src/b.c": "/* Copyright (C) 2019 Someone Else */",
                 "src/c.c": "/* retain the above copyright notice */", "src/d.h": "// Copyright (c) 2016-2017, Symonics GmbH"}
        problems = ffb.find_unlisted_holders(files)
        self.assertEqual(len(problems), 1)
        self.assertIn("src/b.c:1", problems[0])

    def test_unknown_licence_files_are_found(self):
        known = ffb.NOTICE_GROUPS[0][2][0]
        self.assertEqual(ffb.check_notice_files({known: "Redistribution", "src/hrtf/portable_endian.h": "Public Domain", "src/x.c": "int x;"}), [])
        self.assertTrue(ffb.check_notice_files({"src/new.c": "Redistribution and use"}))
        self.assertTrue(ffb.check_notice_files({"src/new.h": "this file is in the public domain"}))

    def test_there_are_four_notices_in_the_plan_of_the_trial_build(self):
        self.assertEqual(len(ffb.NOTICE_GROUPS) + 1, 4, "LICENSE plus three header groups")
        paths = [p for _k, _t, ps in ffb.NOTICE_GROUPS for p in ps]
        self.assertEqual(len(paths), len(set(paths)))


class Checks(unittest.TestCase):
    def test_config_features(self):
        config = {k: 1 for k in ffb.CONFIG_REQUIRED_ENABLED}
        config.update({k: 0 for k in ffb.CONFIG_REQUIRED_DISABLED})
        self.assertEqual(ffb.check_config(config), [])
        config["CONFIG_VULKAN"] = 1
        self.assertTrue(ffb.check_config(config))
        config["CONFIG_VULKAN"] = 0
        del config["CONFIG_LZMA"]
        self.assertTrue(ffb.check_config(config), "a library that disappears silently (lzma) is caught")
        config["CONFIG_LZMA"] = 1
        config["CONFIG_NONFREE"] = 1
        self.assertTrue(ffb.check_config(config))
        self.assertEqual(ffb.parse_config_h("#define CONFIG_GPL 1\n#define CONFIG_NONFREE 0\n#define FOO 1\n#define CONFIG_X 11\n"), {"CONFIG_GPL": 1, "CONFIG_NONFREE": 0})

    def buildconf(self, arguments):
        return "\n    configuration:\n" + "".join("        %s\n" % a for a in arguments)

    def test_buildconf(self):
        good = self.buildconf(ffb.configure_arguments())
        self.assertEqual(ffb.check_buildconf(good, ["/work/build", "/home/x"]), [])
        self.assertTrue(ffb.check_buildconf(self.buildconf([a for a in ffb.configure_arguments() if a != "--enable-libmysofa"])))
        self.assertTrue(ffb.check_buildconf(self.buildconf(ffb.configure_arguments() + ["--enable-nonfree"])))
        self.assertTrue(ffb.check_buildconf(self.buildconf(ffb.configure_arguments()[1:])))
        self.assertTrue(ffb.check_buildconf(good + "        --extra-cflags=-I/work/build/x\n", ["/work/build"]))
        self.assertTrue(ffb.check_buildconf(self.buildconf(["--prefix=/work/build/keg"] + ffb.configure_arguments()[1:]), ["/work/build"]))

    VERSION = ("ffmpeg version 9.0.2 Copyright (c) 2000-2026 the FFmpeg developers\nbuilt with Apple clang version 21.0.0\nconfiguration: --enable-gpl --enable-libmysofa\n"
               "libavutil      61.  1.102 / 61.  1.102\nlibavcodec     63.  1.102 / 63.  1.102\nlibavformat    63.  1.102 / 63.  1.102\nlibavdevice    63.  1.102 / 63.  1.102\n"
               "libavfilter    12.  1.102 / 12.  1.102\nlibswscale     10.  1.102 / 10.  1.102\nlibswresample   7.  1.102 /  7.  1.102\n")

    def test_version_text(self):
        self.assertEqual(ffb.check_version_text(self.VERSION), [])
        self.assertTrue(ffb.check_version_text(self.VERSION.replace("9.0.2", "9.0.1", 1)))
        self.assertTrue(ffb.check_version_text(self.VERSION.replace("12.  1.102 / 12.", "12.  1.101 / 12.")))
        self.assertTrue(ffb.check_version_text(self.VERSION.replace("--enable-libmysofa", "")))
        self.assertTrue(ffb.check_version_text(self.VERSION + "--enable-nonfree"))
        self.assertTrue(ffb.check_version_text(""))

    FILTERS = ("Filters:\n  T.. = Timeline support\n  .S. = Slice threading\n  ..C = Command support\n  A = Audio input/output\n  V = Video input/output\n  N = Dynamic number and/or type of input/output\n  | = Source or sink filter\n"
               " TS sofalizer         A->A       SOFAlizer (Spatially Oriented Format for Acoustics).\n .. aresample        A->A       Resample audio data.\n T. volume           A->A       Change input volume.\n .. anullsrc         |->A       Null audio source.\n TS aap              AA->A      Apply Affine Projection.\n")

    def test_filter_names_skip_the_legend(self):
        self.assertEqual(ffb.filter_names(self.FILTERS), {"sofalizer", "aresample", "volume", "anullsrc", "aap"})
        self.assertEqual(ffb.check_filters_text(self.FILTERS), [])
        self.assertTrue(ffb.check_filters_text(self.FILTERS.replace("sofalizer", "xofalizer")))
        self.assertTrue(ffb.check_filters_text("garbage"))

    def test_debug_maps_and_symbols(self):
        self.assertEqual(ffb.count_oso("0000 - 00 0000 SO /a/\n0000 - 03 0001 OSO /x/y.o\n0000 - 03 0001 OSO /x/z.o\n"), 2)
        self.assertEqual(ffb.count_oso("0000000000001 T _av_foo\n"), 0)
        symbols = ffb.exported_symbols("0000000000001000 T _avfilter_a\n0000000000001010 T _avfilter_b\n\n")
        self.assertEqual(symbols, ["_avfilter_a", "_avfilter_b"])
        self.assertEqual(ffb.check_embedded_exports(symbols), [])
        self.assertEqual(len(ffb.check_embedded_exports(["_mysofa_open", "_speex_resampler_init", "_kd_nearest", "_kdtree_create", "_avfilter_a"])), 4)

    def test_forbidden_folders_in_a_file(self):
        data = b"\0".join([b"/work/runtime/r3/prefix/opt/libvmaf/lib/libvmaf.3.dylib", b"/work/runtime/r3/ffmpeg-build/src/x.c", b"fine"])
        self.assertEqual(ffb.scan_for_paths(data, ["/work/runtime/r3/ffmpeg-build", "/home/x"], PREFIX), ["/work/runtime/r3/ffmpeg-build"])
        self.assertEqual(ffb.scan_for_paths(b"/work/runtime/r3/prefix/opt/x", ["/work"], PREFIX), [], "install names inside the runtime prefix are expected")
        self.assertEqual(ffb.scan_for_paths(b"/work/other", ["/work"], PREFIX), ["/work"])
        self.assertEqual(ffb.scan_for_paths(b"/opt/homebrew/lib", ["/opt/homebrew"], ""), ["/opt/homebrew"])

    def entry(self, **over):
        entry = {"path": "lib/libavfilter.12.dylib", "arch": "arm64", "minos": "15.0", "runPaths": [], "id": ffb.NEUTRAL_PREFIX + "/lib/libavfilter.12.dylib",
                 "references": [ffb.NEUTRAL_PREFIX + "/lib/libavutil.61.dylib", PREFIX + "/opt/libvmaf/lib/libvmaf.3.dylib", "/usr/lib/libz.1.dylib",
                                "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"]}
        entry.update(over)
        return entry

    def test_macho_entry_of_the_keg_as_built(self):
        members = {"lib/libavutil.61.dylib", "lib/libavfilter.12.dylib"}
        self.assertEqual(ffb.check_macho_entry(self.entry(), PREFIX, "15.0", members), [])
        for over in [{"arch": "x86_64"}, {"minos": "15.4"}, {"minos": "14.0"}, {"runPaths": ["@loader_path/../lib"]}, {"id": "/opt/homebrew/lib/x.dylib"},
                     {"references": ["/opt/homebrew/opt/x/lib/libx.dylib"]}, {"references": ["/usr/local/lib/libx.dylib"]},
                     {"references": [ffb.NEUTRAL_PREFIX + "/lib/libnothere.1.dylib"]}, {"references": [PREFIX + "/opt/libmysofa/lib/libmysofa.1.dylib"]},
                     {"references": [ffb.NEUTRAL_PREFIX + "/lib/libmysofa.1.dylib"]}]:
            self.assertTrue(ffb.check_macho_entry(self.entry(**over), PREFIX, "15.0", members), over)

    def test_library_layout(self):
        names = set()
        for name, version in ffb.LIBRARY_VERSIONS.items():
            names |= {"lib/%s.%s.dylib" % (name, version), "lib/%s.%s.dylib" % (name, ffb.LIBRARY_MAJORS[name]), "lib/%s.dylib" % name}
        names |= {"bin/ffmpeg", "bin/ffprobe"}
        self.assertEqual(ffb.check_library_layout(names), [])
        self.assertTrue(ffb.check_library_layout(names - {"lib/libavutil.dylib"}))
        self.assertTrue(ffb.check_library_layout(names - {"bin/ffprobe"}))
        self.assertTrue(ffb.check_library_layout(names | {"bin/ffplay"}))

    def test_sbom(self):
        document = ffb.spdx_document(ffb.FFMPEG_SHA, ffb.MYSOFA_SHA)
        self.assertEqual(document["spdxVersion"], "SPDX-2.3")
        licences = {p["name"]: p["licenseConcluded"] for p in document["packages"]}
        self.assertEqual(licences, {"ffmpeg": "GPL-3.0-or-later", "libmysofa": "BSD-3-Clause"})
        self.assertNotIn("/Users", json.dumps(document))
        self.assertTrue(any(r["relationshipType"] == "STATIC_LINK" for r in document["relationships"]))


class Comparisons(unittest.TestCase):
    BASE = " TSC equalizer A->A  Apply two-pole peaking equalization.\n ... yadif_videotoolbox V->V  Deinterlace.\n ... volume A->A Change volume.\n"

    def test_the_documented_filter_differences_are_accepted(self):
        new = " TSC equalizer A->A  Apply two-pole peaking equalization.\n TSC sofalizer A->A  SOFAlizer.\n ... volume A->A Change volume.\n"
        result = ffb.compare_lists("filters", self.BASE, new)
        self.assertEqual(result["problems"], [])
        self.assertEqual((result["baselineLines"], result["newLines"]), (3, 3))
        self.assertEqual(len(result["added"]), 1)
        self.assertEqual(len(result["removed"]), 1)

    def test_any_other_difference_is_a_problem(self):
        new = " TSC equalizer A->A  Apply two-pole peaking equalization.\n TSC sofalizer A->A  SOFAlizer.\n"
        self.assertTrue(ffb.compare_lists("filters", self.BASE, new)["problems"], "volume was removed")
        new = self.BASE.replace("... yadif_videotoolbox V->V  Deinterlace.\n", "") + " TSC sofalizer A->A x\n ... vulkan_thing V->V y\n"
        self.assertTrue(ffb.compare_lists("filters", self.BASE, new)["problems"], "an extra filter")
        self.assertTrue(ffb.compare_lists("filters", self.BASE, self.BASE)["problems"], "the expected sofalizer is missing")
        self.assertTrue(ffb.compare_lists("encoders", "V....D libx264\n", "V....D libx264\nV....D av1_vulkan\n")["problems"])
        self.assertEqual(ffb.compare_lists("encoders", "V....D libx264\n", "V....D libx264\n")["problems"], [])

    def test_exported_symbols_must_be_equal(self):
        self.assertEqual(ffb.compare_symbols(["_a", "_b"], ["_a", "_b"]), [])
        self.assertEqual(len(ffb.compare_symbols(["_a", "_b"], ["_a", "_c"])), 2)

    def test_linked_libraries(self):
        old = "x:\n\t/old/opt/ffmpeg/lib/libavutil.61.dylib (compatibility version 61.0.0, current version 61.1.102)\n\t/old/opt/x264/lib/libx264.165.dylib (compatibility version 0.0.0, current version 0.0.0)\n" \
              "\t/System/Library/Frameworks/Metal.framework/Versions/A/Metal (compatibility version 1.0.0, current version 370.0.0)\n"
        new = "x:\n\t/opt/flayer-ffmpeg-build/lib/libavutil.61.dylib (compatibility version 61.0.0, current version 61.1.102)\n\t/new/opt/x264/lib/libx264.165.dylib (compatibility version 0.0.0, current version 0.0.1)\n"
        a = ffb.normalise_references(ffb.parse_otool_L(old), [("/old/opt/ffmpeg/", "<FFMPEG>/"), ("/old/", "<PREFIX>/")])
        b = ffb.normalise_references(ffb.parse_otool_L(new), [(ffb.NEUTRAL_PREFIX + "/", "<FFMPEG>/"), ("/new/", "<PREFIX>/")])
        self.assertEqual(ffb.compare_references(a, b, "<FFMPEG>/"), [], "Metal is the documented difference, the current version of another library is not compared")
        extra = b + [("/opt/flayer-ffmpeg-build/lib/libmysofa.1.dylib", "1.0.0", "1.0.0")]
        self.assertTrue(ffb.compare_references(a, extra, "<FFMPEG>/"))
        self.assertTrue(ffb.compare_references(a, b[:1], "<FFMPEG>/"), "a missing library other than Metal")
        changed = [("<FFMPEG>/lib/libavutil.61.dylib", "61.0.0", "61.1.103"), b[1]]
        self.assertTrue(ffb.compare_references(a, changed, "<FFMPEG>/"), "the current version of FFmpeg's own library is compared")
        changed = [("<FFMPEG>/lib/libavutil.61.dylib", "60.0.0", "61.1.102"), b[1]]
        self.assertTrue(ffb.compare_references(a, changed, "<FFMPEG>/"))

    def test_otool_L_parsing(self):
        text = "f:\n\t/a/b.dylib (compatibility version 1.0.0, current version 2.0.0)\n\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1356.0.0)\n"
        self.assertEqual(ffb.parse_otool_L(text), [("/a/b.dylib", "1.0.0", "2.0.0"), ("/usr/lib/libSystem.B.dylib", "1.0.0", "1356.0.0")])


class ScriptHygiene(unittest.TestCase):
    def test_no_home_folder_user_name_or_placeholder_text_in_the_script(self):
        text = (SCRIPTS / "build-ffmpeg.py").read_text(encoding="utf-8")
        self.assertNotIn("/" + "Users/", text)  # the export guard refuses the literal in a committed file
        self.assertNotIn("@@HOMEBREW", text, "the keg carries a copy of this script, which the relocation must not rewrite")
        self.assertIsNone(re.search(r"[\w.+-]+@[\w-]+\.[a-z]{2,}", text), "no e-mail address")


if __name__ == "__main__":
    unittest.main()
