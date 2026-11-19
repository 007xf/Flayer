#!/usr/bin/env python3
"""Build FFmpeg 9.0.2 with libmysofa (the sofalizer filter) from pinned sources, against the libraries of the runtime prefix.

Usage: python3 scripts/build-ffmpeg.py --output /absolute/new/ffmpeg-build --runtime-prefix /absolute/runtime/prefix \\
           --deployment-target 15.0 [--ffmpeg-archive F] [--mysofa-archive F] [--pkgconf-archive F] [--baseline-prefix OLD_PREFIX]

The runtime prefix is a stage 1 prefix made by `scripts/fetch-runtime-libraries.py --without-source-built`: the Homebrew bottles
of the other libraries, with the manifest entry "pendingSourceBuilt". This script

  1. downloads (or takes through --*-archive) the three source archives and refuses any file whose SHA-256 differs from the pin;
  2. builds pkgconf (as scripts/build-patched-mpv.py does) and libmysofa 1.3.5 as a static library (cmake, tests off, hidden symbols);
  3. configures and builds FFmpeg with the option set of the Homebrew formula's bottle plus --enable-libmysofa (see
     configure_arguments and the record third_party/homebrew-formulae.json, section sourceBuilt), finding the ten external
     libraries (dav1d lame libvmaf libvpx openssl@4 opus svt-av1 x264 x265 xz) only inside the runtime prefix;
  4. assembles <output>/keg/ffmpeg/<version>/ (bin, lib, include, pkg-config files, share/ffmpeg, the licence texts of FFmpeg and
     of the four libmysofa notices, an SPDX file and .flayer/ with the build manifest) and checks it;
  5. with --baseline-prefix, compares it with the FFmpeg of an earlier runtime (lists of filters, encoders, ...; exported symbols;
     linked libraries) and stops on any difference that is not one of the documented ones.

Everything stays below --output; nothing is installed anywhere, /opt/homebrew and /usr/local are never read, and the runtime
prefix and the baseline prefix are only read. The Mach-O files of the keg are as built (install names below the neutral build
prefix of the record): `scripts/fetch-runtime-libraries.py --complete PREFIX --source-built ffmpeg=<output>` moves them into
the prefix. The build is not bit-reproducible (the compiler and SDK of the build machine are recorded in the manifest).
The last line of standard output is JSON: {"output": ..., "keg": ..., "sha256": <of the build manifest>}.
"""
from __future__ import annotations

import argparse
import collections
import hashlib
import importlib.util
import json
import os
import pathlib
import platform
import re
import shutil
import subprocess
import sys
import tarfile

sys.dont_write_bytecode = True

SCRIPTS = pathlib.Path(__file__).resolve().parent
RECORD_DEFAULT = SCRIPTS.parent / "third_party" / "homebrew-formulae.json"

COMPONENT = "ffmpeg"
FFMPEG_VERSION = "9.0.2"
KEG_VERSION = "9.0.2_flayer1"
FFMPEG_URL = "https://ffmpeg.org/releases/ffmpeg-9.0.2.tar.xz"
FFMPEG_SHA = "8c3850283eb25fa026482078a04051e0be17347b09ef81a0849bec15a96e002e"
FFMPEG_BYTES = 12040788
FFMPEG_SIGNATURE_URL = "https://ffmpeg.org/releases/ffmpeg-9.0.2.tar.xz.asc"
FFMPEG_KEY_FINGERPRINT = "FCF986EA15E6E293A5644F10B4322F04D67658D8"
MYSOFA_VERSION = "1.3.5"
MYSOFA_URL = "https://github.com/hoene/libmysofa/archive/refs/tags/v1.3.5.tar.gz"
MYSOFA_SHA = "f29508c335c83d8703f943ffc9ca783ac39aca84e851357f13a55af0f8143137"
MYSOFA_BYTES = 208427964
MYSOFA_COMMIT = "6cc5b15a73e9bd97810d03767082edda7f315881"
MYSOFA_LICENSE_SHA = "9c8713ccc5d6d93d20c7a1cfcb876e64baf551bfbe67faa4e60d39cda9ffd023"
NEUTRAL_PREFIX = "/opt/flayer-ffmpeg-build"
SOURCE_DATE_EPOCH = "1767225600"
LINKED_BOTTLES = ["dav1d", "lame", "libvmaf", "libvpx", "openssl@4", "opus", "svt-av1", "x264", "x265", "xz"]
LIBRARY_VERSIONS = {"libavutil": "61.1.102", "libavcodec": "63.1.102", "libavformat": "63.1.102", "libavdevice": "63.1.102",
                    "libavfilter": "12.1.102", "libswscale": "10.1.102", "libswresample": "7.1.102"}
LIBRARY_MAJORS = {name: version.split(".")[0] for name, version in LIBRARY_VERSIONS.items()}
PROGRAMS = ("ffmpeg", "ffprobe")
LICENCE_FILES = ["COPYING.GPLv2", "COPYING.GPLv3", "COPYING.LGPLv2.1", "COPYING.LGPLv3", "LICENSE.md", "README.md", "Changelog"]
LIST_OPTIONS = ["filters", "encoders", "decoders", "muxers", "demuxers", "protocols", "bsfs", "hwaccels", "devices", "pix_fmts", "sample_fmts"]
# The only differences from the bottle of the first trial build (lab/impl/audio-11-trial-build.md section 3): the new filter and
# the filter that needs the Metal compiler of Xcode, which a Command Line Tools machine does not have.
EXPECTED_LIST_DIFFERENCES = {"filters": {"added": ["sofalizer"], "removed": ["yadif_videotoolbox"]}}
# Frameworks the bottle's binaries link and ours do not, for the same reason (the Metal framework is used by yadif_videotoolbox only).
EXPECTED_MISSING_FRAMEWORKS = ("/System/Library/Frameworks/Metal.framework/Versions/A/Metal",)
CONFIG_REQUIRED_ENABLED = ["CONFIG_LIBMYSOFA", "CONFIG_LIBX264", "CONFIG_LIBX265", "CONFIG_LIBDAV1D", "CONFIG_LIBVPX", "CONFIG_LIBOPUS", "CONFIG_LIBMP3LAME", "CONFIG_LIBSVTAV1",
                           "CONFIG_LIBVMAF", "CONFIG_OPENSSL", "CONFIG_LZMA", "CONFIG_VIDEOTOOLBOX", "CONFIG_AUDIOTOOLBOX", "CONFIG_GPL", "CONFIG_VERSION3", "CONFIG_SHARED"]
CONFIG_REQUIRED_DISABLED = ["CONFIG_NONFREE", "CONFIG_FFPLAY", "CONFIG_VULKAN"]
ALLOWED_HOLDERS = ["Christian Hoene", "Symonics", "Jean-Marc Valin", "Thorvald Natvig", "John Tsiombikas", "Tamas Nepusz", "Xiph.org"]
NOTICE_GROUPS = [
    ("speex-resampler", "Speex resampler (Jean-Marc Valin, Thorvald Natvig)", ["src/resampler/speex_resampler.c", "src/resampler/speex_resampler.h"]),
    ("speex-xiph", "Speex support headers (Jean-Marc Valin, Xiph.org Foundation form)", ["src/resampler/arch.h", "src/resampler/stack_alloc.h"]),
    ("kdtree", "kdtree (John Tsiombikas; nearest-neighbour search by Tamas Nepusz)", ["src/hrtf/kdtree.c", "src/hrtf/kdtree.h"]),
]
PUBLIC_DOMAIN_FILES = ["src/hrtf/portable_endian.h"]
CELLAR_PLACEHOLDER = None  # set from the fetch script at load time, so that no placeholder text is written into this file


class Failure(Exception):
    pass


def _load_sibling(module_name: str, filename: str):
    spec = importlib.util.spec_from_file_location(module_name, SCRIPTS / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


fetch = _load_sibling("flayer_runtime_libraries_for_ffmpeg", "fetch-runtime-libraries.py")
mpv_script = _load_sibling("flayer_mpv_build_pins_for_ffmpeg", "build-patched-mpv.py")
CELLAR_PLACEHOLDER = fetch.PLACEHOLDER_CELLAR
PKGCONF_URL, PKGCONF_SHA = mpv_script.PKGCONF_URL, mpv_script.PKGCONF_SHA


# ------------------------------------------------------------------------------------------------ pure helpers: what is built
def configure_arguments() -> list:
    """The configure arguments, in order. The Homebrew bottle's line (ffmpeg -buildconf of the pinned 9.0.2_1 bottle) with a neutral
    prefix, three deviations by subtraction (no ffplay: SDL2 is not bundled; no documentation; no debug information) and
    --enable-libmysofa. Search paths for the libraries go through the environment, never through arguments: the arguments are
    stored in the binaries (ffmpeg -buildconf) and must not name a build folder."""
    return ["--prefix=" + NEUTRAL_PREFIX, "--enable-shared", "--enable-pthreads", "--enable-version3", "--cc=clang", "--host-cflags=", "--host-ldflags=",
            "--disable-ffplay", "--disable-doc", "--disable-debug",
            "--enable-gpl", "--enable-libsvtav1", "--enable-libopus", "--enable-libx264", "--enable-libmp3lame", "--enable-libdav1d", "--enable-libvmaf",
            "--enable-libvpx", "--enable-libx265", "--enable-openssl", "--enable-videotoolbox", "--enable-audiotoolbox", "--enable-neon", "--enable-libmysofa"]


def cmake_options(source: str, build: str, ninja: str, target: str) -> list:
    """Static libmysofa: no tests, hidden symbols (so that libavfilter does not export mysofa_* or speex_*), Release (the project
    sets no optimisation of its own), the SDK's zlib. CMAKE_INSTALL_PREFIX is compiled into the library as the path of its
    fallback data file; it is the neutral prefix of FFmpeg, never a real folder."""
    return ["-G", "Ninja", "-DCMAKE_MAKE_PROGRAM=" + ninja, "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_OSX_DEPLOYMENT_TARGET=" + target,
            "-DCMAKE_C_COMPILER=/usr/bin/clang", "-DCMAKE_CXX_COMPILER=/usr/bin/clang++",
            "-DCMAKE_C_FLAGS=-ffile-prefix-map=%s=libmysofa-%s -ffile-prefix-map=%s=build" % (source, MYSOFA_VERSION, build),
            "-DBUILD_TESTS=OFF", "-DBUILD_SHARED_LIBS=OFF", "-DBUILD_STATIC_LIBS=ON", "-DCMAKE_C_VISIBILITY_PRESET=hidden", "-DCMAKE_POSITION_INDEPENDENT_CODE=ON",
            "-DCMAKE_FIND_USE_SYSTEM_ENVIRONMENT_PATH=OFF", "-DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew;/usr/local", "-DCMAKE_INSTALL_PREFIX=" + NEUTRAL_PREFIX]


def linked_keg_dirs(prefix: str) -> list:
    return [prefix.rstrip("/") + "/opt/" + name for name in LINKED_BOTTLES]


def pkg_config_libdirs(prefix: str, private_pc_dir: str) -> str:
    """Only the private libmysofa folder and the pkg-config folders of the ten linked libraries: with every folder of the prefix on
    the list, configure finds Vulkan in it and builds encoders and a hwaccel the bottle does not have (audio-11 section 2.3)."""
    return ":".join([private_pc_dir] + [k + "/lib/pkgconfig" for k in linked_keg_dirs(prefix)])


def compiler_flags(prefix: str, source: str) -> tuple:
    """(CFLAGS, LDFLAGS). The -I/-L pairs are needed because lame and xz are found by a header/library probe, not by pkg-config;
    -headerpad_max_install_names leaves room for the longer install names of the final prefix."""
    kegs = linked_keg_dirs(prefix)
    cflags = " ".join(["-I" + k + "/include" for k in kegs] + ["-ffile-prefix-map=%s=ffmpeg-%s" % (source, FFMPEG_VERSION)])
    ldflags = " ".join(["-L" + k + "/lib" for k in kegs] + ["-Wl,-headerpad_max_install_names"])
    return cflags, ldflags


def build_environment(base: dict, tools_bin: str, target: str) -> dict:
    """A clean environment: only the variables a compiler needs from the caller, the private tool folder and the system folders on
    PATH (no Homebrew), the deployment target and a fixed SOURCE_DATE_EPOCH."""
    env = {k: base[k] for k in ("HOME", "TMPDIR", "DEVELOPER_DIR") if k in base}
    env.update({"PATH": ":".join([tools_bin, "/usr/bin", "/bin", "/usr/sbin", "/sbin"]), "MACOSX_DEPLOYMENT_TARGET": target, "SOURCE_DATE_EPOCH": SOURCE_DATE_EPOCH,
                "LC_ALL": "C", "TZ": "UTC"})
    return env


def rewrite_libmysofa_pc(text: str, private: str) -> str:
    """The generated libmysofa.pc points at the neutral install prefix and lists -lz -lm only as private libraries, which ffmpeg's
    probe does not use for a static-only install: point it at the private folder and list the libraries in Libs."""
    lines = []
    for line in text.splitlines():
        if line.startswith("includedir="):
            line = "includedir=" + private + "/include"
        elif line.startswith("libdir="):
            line = "libdir=" + private + "/lib"
        elif line.startswith("Libs:"):
            line = "Libs: -L${libdir} -lmysofa -lz -lm"
        lines.append(line)
    return "\n".join(lines) + "\n"


def clean_pkgconfig(text: str, private: str) -> str:
    """A .pc file of the keg: the neutral prefix becomes the keg placeholder that the fetch script relocates, and the
    `-L<private>/lib -lmysofa -lz -lm` group of the static library is dropped (nothing links FFmpeg statically, and neither the
    folder nor the archive is installed). Raises Failure if the private folder is still named afterwards."""
    cleaned = text.replace("-L%s/lib -lmysofa -lz -lm " % private, "").replace("-L%s/lib -lmysofa -lz -lm" % private, "")
    cleaned = cleaned.replace(NEUTRAL_PREFIX, CELLAR_PLACEHOLDER + "/%s/%s" % (COMPONENT, KEG_VERSION))
    if private in cleaned or "-lmysofa" in cleaned:
        raise Failure("a pkg-config file still names the private libmysofa folder or library")
    return cleaned


# ------------------------------------------------------------------------------------------------ pure helpers: the libmysofa notices
def notice_region(text: str):
    """(region, first line, last line) of the licence notice at the top of a C source file: everything up to the end of the
    comment that contains "Redistribution", plus directly following comments that carry a copyright or a credit. None if there is none."""
    lead = text.lstrip()
    if not lead.startswith("/*"):
        return None
    start = len(text) - len(lead)
    marker = text.find("Redistribution")
    if marker < 0:
        return None
    end = text.find("*/", marker)
    if end < 0:
        return None
    end += 2
    while True:
        rest = text[end:]
        stripped = rest.lstrip()
        if not stripped.startswith("/*"):
            break
        close = text.find("*/", end + len(rest) - len(stripped))
        if close < 0:
            break
        comment = text[end + len(rest) - len(stripped):close + 2]
        if re.search(r"copyright|written by", comment, re.IGNORECASE):
            end = close + 2
        else:
            break
    region = text[start:end]
    return region, text.count("\n", 0, start) + 1, text.count("\n", 0, end) + 1


def strip_comment_markers(region: str) -> str:
    """The notice text with only the comment delimiters removed (/* /** */ **/); line content, spacing and order are untouched."""
    return re.sub(r"/\*+|\*+/", "", region).strip("\n")


def normalise_space(text: str) -> str:
    return re.sub(r"\s+", " ", text).strip()


def build_notice(title: str, archive_sha: str, found: list) -> str:
    """The text of one notice file: a short header, then the unchanged notice of every source file; files with the same text share one block.
    `found` is a list of (relative path, first line, last line, text)."""
    blocks = collections.OrderedDict()
    for path, first, last, text in found:
        blocks.setdefault(normalise_space(text), {"text": text, "where": []})["where"].append("%s, lines %d-%d" % (path, first, last))
    out = ["libmysofa %s: %s" % (MYSOFA_VERSION, title), "Source archive: %s (SHA-256 %s)" % (MYSOFA_URL, archive_sha),
           "The text below is copied from the file header named in each block; only the comment delimiters were removed.", ""]
    for block in blocks.values():
        out += ["=== " + "; ".join(block["where"]) + " ===", block["text"], ""]
    return "\n".join(out)


def find_unlisted_holders(files: dict, allowed=ALLOWED_HOLDERS) -> list:
    """Copyright lines ("Copyright (C) 2007 ..." with a year) in the sources whose holder is not on the list; `files` maps a path to its text."""
    problems = []
    for path, text in sorted(files.items()):
        for number, line in enumerate(text.splitlines(), 1):
            if re.search(r"copyright\s*(\(c\)|©)?\s*\d{4}", line, re.IGNORECASE) and not any(name in line for name in allowed):
                problems.append("%s:%d: %s" % (path, number, line.strip()[:100]))
    return problems


def check_notice_files(files: dict) -> list:
    """Every source file that carries a licence text ("Redistribution") must be one the build knows a notice for, and the public-domain file must be the known one."""
    known = {path for _key, _title, paths in NOTICE_GROUPS for path in paths}
    problems = []
    for path, text in sorted(files.items()):
        if "Redistribution" in text and path not in known:
            problems.append("%s carries a licence text that has no notice file" % path)
        if re.search(r"public domain", text, re.IGNORECASE) and path not in PUBLIC_DOMAIN_FILES:
            problems.append("%s mentions the public domain and is not a known file" % path)
    return problems


# ------------------------------------------------------------------------------------------------ pure helpers: checks of the result
def parse_config_h(text: str) -> dict:
    return {m.group(1): int(m.group(2)) for m in re.finditer(r"^#define (CONFIG_[A-Z0-9_]+) ([01])\s*$", text, re.MULTILINE)}


def check_config(config: dict) -> list:
    problems = ["%s is not enabled" % k for k in CONFIG_REQUIRED_ENABLED if config.get(k) != 1]
    return problems + ["%s is enabled" % k for k in CONFIG_REQUIRED_DISABLED if config.get(k, 0) != 0]


def check_buildconf(text: str, forbidden=()) -> list:
    """`ffmpeg -buildconf` must be exactly the configure arguments: it is stored in the binary, so nothing about the build machine may be in it."""
    problems = []
    found = [t for t in text.split() if t.startswith("--")]  # the output is "configuration:" and one switch per line
    expected = configure_arguments()
    if found != expected:
        problems.append("-buildconf differs from the configure arguments: %s" % " ".join(a for a in found + expected if (a in found) != (a in expected)))
    for folder in forbidden:
        if folder and folder in text:
            problems.append("-buildconf names " + folder)
    if "--enable-nonfree" in found:
        problems.append("-buildconf contains --enable-nonfree")
    if "--enable-libmysofa" not in found:
        problems.append("-buildconf lacks --enable-libmysofa")
    return problems


def check_version_text(text: str) -> list:
    """`ffmpeg -version`: the program version and the seven library versions of the pinned release."""
    problems = []
    first = text.splitlines()[0] if text else ""
    if not re.match(r"^ffmpeg version %s\b" % re.escape(FFMPEG_VERSION), first):
        problems.append("ffmpeg -version starts with %r, expected version %s" % (first, FFMPEG_VERSION))
    found = {}
    for m in re.finditer(r"^(lib\w+)\s+(\d+)\.\s*(\d+)\.\s*(\d+)\s*/", text, re.MULTILINE):
        found[m.group(1)] = "%s.%s.%s" % m.group(2, 3, 4)
    for name, version in LIBRARY_VERSIONS.items():
        if found.get(name) != version:
            problems.append("%s is %s, expected %s" % (name, found.get(name), version))
    if "--enable-nonfree" in text or "libmysofa" not in text:
        problems.append("the configuration shown by -version is not the expected one")
    return problems


def filter_names(text: str) -> set:
    """Names from `ffmpeg -filters` (flag column, name, type column, description)."""
    names = set()
    for line in text.splitlines():
        parts = line.split()
        if len(parts) >= 3 and re.fullmatch(r"[T.S]{2}[C.]?", parts[0]) and re.fullmatch(r"[\w|]+->[\w|]+", parts[2]):
            names.add(parts[1])
    return names


def check_filters_text(text: str, required=("sofalizer",)) -> list:
    names = filter_names(text)
    return ["the filter %s is missing" % n for n in required if n not in names] + ([] if names else ["no filter list found"])


def count_oso(nm_output: str) -> int:
    """Debug-map entries (object-file paths) of `nm -ap`: there must be none."""
    return sum(1 for line in nm_output.splitlines() if " OSO " in line)


def exported_symbols(nm_output: str) -> list:
    """Sorted names of `nm -gU`, the exported symbols of a library."""
    return sorted(line.split()[-1] for line in nm_output.splitlines() if line.strip() and len(line.split()) >= 3)


def check_embedded_exports(symbols) -> list:
    """libmysofa and its resampler and kd-tree are linked statically and hidden: libavfilter must not export their symbols."""
    return ["exported symbol %s belongs to a statically linked library" % s for s in symbols if re.match(r"_(mysofa_|speex_|kd_|kdtree_|resampler_)", s)]


def parse_otool_L(text: str) -> list:
    """[(path, compatibility version, current version)] of `otool -L` without the first line (the file name; for a dylib the next line is its own id)."""
    out = []
    for line in text.splitlines()[1:]:
        m = re.match(r"^\s+(\S.*?) \(compatibility version ([\d.]+), current version ([\d.]+)\)", line)
        if m:
            out.append((m.group(1), m.group(2), m.group(3)))
    return out


def normalise_references(entries: list, replacements: list) -> list:
    """Map the install-name prefixes of two different prefixes to common tokens, so that the lists of a new build and of the baseline can be compared."""
    result = []
    for path, compat, current in entries:
        for old, new in replacements:
            if path.startswith(old):
                path = new + path[len(old):]
                break
        result.append((path, compat, current))
    return result


def compare_references(baseline: list, new: list, own_library_prefix: str, missing_ok=EXPECTED_MISSING_FRAMEWORKS) -> list:
    """Differences between the linked libraries of one Mach-O file in the baseline and in the new build (both normalised): the set of
    libraries must be equal except for the frameworks the new build cannot have; compatibility versions must be equal; current versions must
    be equal for the libraries of FFmpeg itself (those of the other libraries are whatever the prefix's dylib reports)."""
    problems = []
    base = {p: (c, v) for p, c, v in baseline}
    mine = {p: (c, v) for p, c, v in new}
    for path in sorted(set(base) - set(mine)):
        if path not in missing_ok:
            problems.append("the baseline links %s, the new build does not" % path)
    for path in sorted(set(mine) - set(base)):
        problems.append("the new build links %s, the baseline does not" % path)
    for path in sorted(set(base) & set(mine)):
        if base[path][0] != mine[path][0]:
            problems.append("%s: compatibility version %s, baseline %s" % (path, mine[path][0], base[path][0]))
        if path.startswith(own_library_prefix) and base[path][1] != mine[path][1]:
            problems.append("%s: current version %s, baseline %s" % (path, mine[path][1], base[path][1]))
    return problems


def compare_lists(kind: str, baseline: str, new: str, expected=EXPECTED_LIST_DIFFERENCES) -> dict:
    """Compare one `ffmpeg -hide_banner -<kind>` output of the baseline and of the new build line by line. Only the documented
    additions and removals are allowed, and each of them must actually be there. Returns the line counts, the differences and the problems."""
    def lines(text):
        return [l.rstrip() for l in text.splitlines() if l.strip()]

    a, b = lines(baseline), lines(new)
    added = [l for l in b if l not in set(a)]
    removed = [l for l in a if l not in set(b)]
    want = expected.get(kind, {"added": [], "removed": []})
    problems = []
    for line in added:
        if not any(name in line.split() for name in want["added"]):
            problems.append("%s: unexpected addition: %s" % (kind, line.strip()))
    for line in removed:
        if not any(name in line.split() for name in want["removed"]):
            problems.append("%s: unexpected removal: %s" % (kind, line.strip()))
    for name in want["added"]:
        if not any(name in l.split() for l in added):
            problems.append("%s: the expected addition %s is not there" % (kind, name))
    for name in want["removed"]:
        if not any(name in l.split() for l in removed):
            problems.append("%s: the expected removal %s did not happen" % (kind, name))
    return {"baselineLines": len(a), "newLines": len(b), "added": added, "removed": removed, "problems": problems}


def compare_symbols(baseline: list, new: list) -> list:
    return ["exported by the baseline only: " + s for s in sorted(set(baseline) - set(new))] + ["exported by the new build only: " + s for s in sorted(set(new) - set(baseline))]


def scan_for_paths(data: bytes, forbidden: list, allowed_prefix: str = "") -> list:
    """Forbidden folders found in a binary or text file. Occurrences of the runtime prefix (install names of the libraries it holds) are
    removed first; what is left may name none of the build folders, the home folder or Homebrew."""
    if allowed_prefix:
        data = data.replace(allowed_prefix.encode(), b"")
    return [f for f in forbidden if f and f.encode() in data]


def check_macho_entry(entry: dict, prefix: str, target: str, keg_files: set) -> list:
    """One Mach-O file of the keg as built: arm64, the exact minimum, no run paths, no libmysofa library, every reference system,
    inside the runtime prefix, or a sibling below the neutral build prefix that exists in the keg."""
    path = entry["path"]
    problems = []
    if entry["arch"] != "arm64":
        problems.append("%s: architecture %s" % (path, entry["arch"]))
    if entry["minos"] != target:
        problems.append("%s: minimum macOS %s, expected %s" % (path, entry["minos"], target))
    if entry["runPaths"]:
        problems.append("%s: run paths %s" % (path, entry["runPaths"]))
    if entry["id"] and not entry["id"].startswith(NEUTRAL_PREFIX + "/"):
        problems.append("%s: install name %s" % (path, entry["id"]))
    for reference in entry["references"]:
        if "mysofa" in reference:
            problems.append("%s links %s: libmysofa must be static" % (path, reference))
        elif fetch.is_system_reference(reference) or fetch.inside(reference, prefix):
            continue
        elif reference.startswith(NEUTRAL_PREFIX + "/"):
            if reference[len(NEUTRAL_PREFIX) + 1:] not in keg_files:
                problems.append("%s links %s, which the keg does not hold" % (path, reference))
        else:
            problems.append("%s links %s, outside the prefix and the system" % (path, reference))
    return problems


def check_library_layout(names: set) -> list:
    """lib<name>.<major>.<version>.dylib, lib<name>.<major>.dylib and lib<name>.dylib for each of the seven libraries."""
    problems = []
    for name, version in LIBRARY_VERSIONS.items():
        for file in ("%s.%s.dylib" % (name, version), "%s.%s.dylib" % (name, LIBRARY_MAJORS[name]), name + ".dylib"):
            if "lib/" + file not in names:
                problems.append("lib/" + file + " is missing")
    for program in PROGRAMS:
        if "bin/" + program not in names:
            problems.append("bin/" + program + " is missing")
    if "bin/ffplay" in names:
        problems.append("bin/ffplay must not be built")
    return problems


def spdx_document(source_sha: str, mysofa_sha: str) -> dict:
    """A minimal SPDX 2.3 document: ffmpeg (GPL-3.0-or-later as built) and the statically linked libmysofa."""
    return {"spdxVersion": "SPDX-2.3", "dataLicense": "CC0-1.0", "SPDXID": "SPDXRef-DOCUMENT", "name": "ffmpeg-" + KEG_VERSION,
            "documentNamespace": "https://spdx.org/spdxdocs/flayer-ffmpeg-%s-%s" % (KEG_VERSION, source_sha[:16]),
            "creationInfo": {"created": "2026-01-01T00:00:00Z", "creators": ["Tool: scripts/build-ffmpeg.py"]},
            "packages": [
                {"SPDXID": "SPDXRef-Package-ffmpeg", "name": "ffmpeg", "versionInfo": FFMPEG_VERSION, "downloadLocation": FFMPEG_URL, "filesAnalyzed": False,
                 "checksums": [{"algorithm": "SHA256", "checksumValue": source_sha}], "licenseConcluded": "GPL-3.0-or-later", "licenseDeclared": "NOASSERTION",
                 "copyrightText": "NOASSERTION", "comment": "built with --enable-gpl --enable-version3 --enable-libmysofa; not --enable-nonfree"},
                {"SPDXID": "SPDXRef-Package-libmysofa", "name": "libmysofa", "versionInfo": MYSOFA_VERSION, "downloadLocation": MYSOFA_URL, "filesAnalyzed": False,
                 "checksums": [{"algorithm": "SHA256", "checksumValue": mysofa_sha}], "licenseConcluded": "BSD-3-Clause", "licenseDeclared": "NOASSERTION",
                 "copyrightText": "NOASSERTION", "comment": "statically linked into libavfilter; includes a Speex resampler and a kd-tree with their own BSD-3-Clause notices"}],
            "relationships": [{"spdxElementId": "SPDXRef-DOCUMENT", "relationshipType": "DESCRIBES", "relatedSpdxElement": "SPDXRef-Package-ffmpeg"},
                              {"spdxElementId": "SPDXRef-Package-ffmpeg", "relationshipType": "STATIC_LINK", "relatedSpdxElement": "SPDXRef-Package-libmysofa"}]}


def check_record_matches_script(record: dict) -> list:
    """The record (third_party/homebrew-formulae.json, sourceBuilt.ffmpeg) and this script state the same pins and the same configure line."""
    entry = (record.get("sourceBuilt") or {}).get(COMPONENT)
    if not entry:
        return ["the record has no sourceBuilt.%s" % COMPONENT]
    problems = []
    for key, mine in (("version", KEG_VERSION), ("upstreamVersion", FFMPEG_VERSION), ("source", FFMPEG_URL), ("sourceSHA256", FFMPEG_SHA), ("sourceBytes", FFMPEG_BYTES),
                      ("buildPrefix", NEUTRAL_PREFIX), ("configure", configure_arguments()), ("linkedBottles", LINKED_BOTTLES)):
        if entry.get(key) != mine:
            problems.append("record %s is %r, the script has %r" % (key, entry.get(key), mine))
    embedded = entry.get("embedded") or []
    if len(embedded) != 1 or (embedded[0].get("source"), embedded[0].get("sourceSHA256"), embedded[0].get("sourceCommit"), embedded[0].get("sourceBytes"), embedded[0].get("version")) != \
            (MYSOFA_URL, MYSOFA_SHA, MYSOFA_COMMIT, MYSOFA_BYTES, MYSOFA_VERSION):
        problems.append("the record's embedded libmysofa differs from the script's pins")
    return problems


# ------------------------------------------------------------------------------------------------ system calls
def sha256_of(path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def download(url: str, path: pathlib.Path, expected: str):
    if path.exists():
        raise FileExistsError(path)
    # The macOS system trust store through the system curl; https only, also after redirects.
    subprocess.run(["/usr/bin/curl", "--fail", "--location", "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "20", "--max-time", "900",
                    "--retry", "2", "--silent", "--show-error", "--output", str(path), url], check=True, timeout=1000)
    if sha256_of(path) != expected:
        path.unlink()
        raise Failure("the downloaded file has a different SHA-256 than the pin: " + url)


def obtain(url: str, expected: str, destination: pathlib.Path, given):
    if given:
        source = pathlib.Path(given).expanduser().resolve()
        if sha256_of(source) != expected:
            raise Failure("%s does not have the pinned SHA-256 %s" % (source, expected))
        shutil.copy2(source, destination)
    else:
        download(url, destination, expected)


def run(command, cwd, env, log: pathlib.Path, nice: int = 0):
    command = [str(x) for x in command]
    if nice:
        command = ["/usr/bin/nice", "-n", str(nice)] + command
    with log.open("w") as output:
        result = subprocess.run(command, cwd=cwd, env=env, stdout=output, stderr=subprocess.STDOUT)
    if result.returncode:
        tail = "\n".join(log.read_text(errors="replace").splitlines()[-25:])
        raise Failure("%s failed with status %d (log: %s)\n%s" % (" ".join(command[:3]), result.returncode, log, tail))


def capture(command, env=None, merge=False) -> str:
    result = subprocess.run([str(c) for c in command], capture_output=True, text=True, env=env)
    if result.returncode and not merge:
        raise Failure("%s failed: %s" % (" ".join(str(c) for c in command[:3]), (result.stderr or result.stdout).strip()[-300:]))
    return (result.stdout + result.stderr) if merge else result.stdout


def tool_versions(env: dict, tools: dict) -> dict:
    def first(command, merge=False):
        try:
            text = capture(command, env=env, merge=merge)
        except (Failure, OSError):
            return None
        return text.strip().splitlines()[0] if text.strip() else None

    versions = {"clang": first(["/usr/bin/clang", "--version"]), "sdkVersion": first(["xcrun", "--show-sdk-version"]), "sdkPath": None,
                "ld": first(["/usr/bin/ld", "-v"], merge=True), "make": first(["/usr/bin/make", "--version"]),
                "cmake": first([tools["cmake"], "--version"]), "ninja": first([tools["ninja"], "--version"]), "pkgconf": first([tools["pkgconf"], "--version"])}
    try:
        capture(["xcrun", "--find", "metal"], env=env)
        versions["metalCompiler"] = "found"
    except (Failure, OSError):
        versions["metalCompiler"] = "not found (yadif_videotoolbox is not built)"
    return versions


def describe_macho(path: pathlib.Path, keg: pathlib.Path) -> dict:
    info = fetch.parse_load_commands(capture(["otool", "-l", path]))
    own = info["id"]
    return {"path": path.relative_to(keg).as_posix(), "sha256": sha256_of(path), "arch": fetch.macho_arch(fetch.read_header(path)), "minos": info["minos"], "platform": info["platform"],
            "id": own, "references": sorted({n for n, _ in info["deps"] if n != own}), "runPaths": info["rpaths"]}


def check_oso(path: pathlib.Path) -> int:
    return count_oso(capture(["nm", "-ap", path], merge=False))


def run_program(path, args, env_extra=None):
    env = {"PATH": "/usr/bin:/bin", "HOME": os.environ.get("TMPDIR", "/tmp")}
    env.update(env_extra or {})
    return subprocess.run([str(path)] + args, capture_output=True, text=True, env=env)


def copy_tree_files(source: pathlib.Path, destination: pathlib.Path, predicate=lambda p: True):
    for path in sorted(source.rglob("*")):
        if path.is_dir() and not path.is_symlink():
            continue
        relative = path.relative_to(source)
        if not predicate(relative):
            continue
        target = destination / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        if path.is_symlink():
            target.symlink_to(os.readlink(path))
        else:
            shutil.copy2(path, target)


def tar_extract(archive: pathlib.Path, destination: pathlib.Path):
    destination.mkdir()
    with tarfile.open(archive) as content:
        content.extractall(destination, filter="data")


# ------------------------------------------------------------------------------------------------ the build
def read_text_files(root: pathlib.Path, relative_to: pathlib.Path) -> dict:
    texts = {}
    for path in sorted(root.rglob("*")):
        relative = path.relative_to(relative_to).as_posix()
        if path.is_file() and path.suffix in (".c", ".h", ".in", ".txt", ".cmake") and "/tests/" not in "/" + relative:
            texts[relative] = path.read_text(encoding="latin-1")
    return texts


def collect_notices(source: pathlib.Path, archive_sha: str, keg: pathlib.Path) -> list:
    """Write the libmysofa licence files into the keg: LICENSE verbatim and one file per notice group; returns the manifest entries."""
    licence = source / "LICENSE"
    if sha256_of(licence) != MYSOFA_LICENSE_SHA:
        raise Failure("libmysofa's LICENSE is not the text that was reviewed (SHA-256 %s)" % sha256_of(licence))
    entries = []
    shutil.copy2(licence, keg / "LICENSE-libmysofa.txt")
    entries.append({"file": "LICENSE-libmysofa.txt", "source": "LICENSE", "sha256": sha256_of(licence)})
    for key, title, paths in NOTICE_GROUPS:
        found = []
        for relative in paths:
            text = (source / relative).read_text(encoding="latin-1")
            region = notice_region(text)
            if region is None:
                raise Failure("no licence notice at the top of %s" % relative)
            body, first, last = region
            found.append((relative, first, last, strip_comment_markers(body)))
        name = "LICENSE-libmysofa-%s.txt" % key
        (keg / name).write_bytes(build_notice(title, archive_sha, found).encode("latin-1"))
        entries.append({"file": name, "source": [f[0] for f in found], "sha256": sha256_of(keg / name)})
    return entries


def compare_with_baseline(baseline_prefix: pathlib.Path, keg: pathlib.Path, prefix: pathlib.Path, env_run: dict) -> dict:
    """Run the lists, the exported symbols and the linked libraries of the new build against the FFmpeg of an earlier runtime (read only)."""
    base_ffmpeg = baseline_prefix / "opt" / "ffmpeg" / "bin" / "ffmpeg"
    new_ffmpeg = keg / "bin" / "ffmpeg"
    result = {"baselinePrefix": "<baseline runtime>", "lists": {}, "symbols": {}, "linkedLibraries": {}}
    problems = []
    for kind in LIST_OPTIONS:
        a = run_program(base_ffmpeg, ["-hide_banner", "-" + kind]).stdout
        b = run_program(new_ffmpeg, ["-hide_banner", "-" + kind], env_run).stdout
        comparison = compare_lists(kind, a, b)
        problems += comparison.pop("problems")
        result["lists"][kind] = comparison
    base_lib = baseline_prefix / "opt" / "ffmpeg" / "lib"
    to_common_new = [(NEUTRAL_PREFIX + "/", "<FFMPEG>/"), (str(prefix) + "/", "<PREFIX>/")]
    to_common_base = [(str(baseline_prefix) + "/opt/ffmpeg/", "<FFMPEG>/"), (str(baseline_prefix) + "/", "<PREFIX>/")]
    for name, major in LIBRARY_MAJORS.items():
        old = base_lib / ("%s.%s.dylib" % (name, major))
        new = keg / "lib" / ("%s.%s.dylib" % (name, major))
        symbols_old, symbols_new = exported_symbols(capture(["nm", "-gU", old])), exported_symbols(capture(["nm", "-gU", new]))
        differences = compare_symbols(symbols_old, symbols_new)
        problems += ["%s: %s" % (name, d) for d in differences]
        result["symbols"][name] = {"baseline": len(symbols_old), "new": len(symbols_new), "differences": differences}
    for relative_old, relative_new in [("lib/%s.%s.dylib" % (n, m), "lib/%s.%s.dylib" % (n, m)) for n, m in LIBRARY_MAJORS.items()] + [("bin/" + p, "bin/" + p) for p in PROGRAMS]:
        a = normalise_references(parse_otool_L(capture(["otool", "-L", baseline_prefix / "opt" / "ffmpeg" / relative_old])), to_common_base)
        b = normalise_references(parse_otool_L(capture(["otool", "-L", keg / relative_new])), to_common_new)
        differences = compare_references(a, b, "<FFMPEG>/")
        problems += ["%s: %s" % (relative_new, d) for d in differences]
        result["linkedLibraries"][relative_new] = {"baseline": len(a), "new": len(b), "differences": differences}
    result["problems"] = problems
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--output", type=pathlib.Path, required=True, help="new folder for the sources, the build and the keg")
    parser.add_argument("--runtime-prefix", type=pathlib.Path, required=True, help="stage 1 prefix of scripts/fetch-runtime-libraries.py (read only)")
    parser.add_argument("--deployment-target", required=True, help="minimum macOS of every file built, for example 15.0")
    parser.add_argument("--record", type=pathlib.Path, default=RECORD_DEFAULT)
    parser.add_argument("--ffmpeg-archive", type=pathlib.Path, help="reuse the FFmpeg source archive after the SHA-256 check")
    parser.add_argument("--mysofa-archive", type=pathlib.Path, help="reuse the libmysofa source archive after the SHA-256 check")
    parser.add_argument("--pkgconf-archive", type=pathlib.Path, help="reuse the pkgconf source archive after the SHA-256 check")
    parser.add_argument("--cmake", type=pathlib.Path, help="cmake (default: on PATH; a build tool, nothing of it is linked)")
    parser.add_argument("--ninja", type=pathlib.Path, help="ninja (default: on PATH)")
    parser.add_argument("--baseline-prefix", type=pathlib.Path, help="an earlier runtime prefix (read only): compare lists, symbols and linked libraries with its FFmpeg and stop on undocumented differences")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--nice", type=int, default=15, help="nice value for the heavy build steps (0 = none)")
    args = parser.parse_args()
    if sys.platform != "darwin" or platform.machine() != "arm64" or sys.version_info < (3, 12):
        parser.error("Requires Apple Silicon macOS and Python >=3.12")
    if not 1 <= args.jobs <= 32 or not 0 <= args.nice <= 20:
        parser.error("--jobs must be 1..32 and --nice 0..20")
    if not re.fullmatch(r"\d+\.\d+(\.\d+)?", args.deployment_target):
        parser.error("--deployment-target must look like 15.0")
    try:
        return build(args, parser)
    except (Failure, fetch.Failure) as error:
        print("build-ffmpeg: " + str(error), file=sys.stderr)
        return 1


def build(args, parser):
    prefix = args.runtime_prefix.expanduser().resolve()
    try:
        runtime = fetch.verify(prefix, args.deployment_target, allow_pending=True)
    except (fetch.Failure, OSError, ValueError, KeyError) as error:
        raise Failure("the runtime prefix %s does not verify: %s" % (prefix, error))
    if runtime.get("prefix") != str(prefix):
        raise Failure("the runtime prefix was created at %s and cannot be used from %s" % (runtime.get("prefix"), prefix))
    if COMPONENT not in (runtime.get("pendingSourceBuilt") or []):
        raise Failure("the runtime prefix is not a stage 1 prefix waiting for %s (make it with --without-source-built)" % COMPONENT)
    record = json.loads(args.record.read_text(encoding="utf-8"))
    problems = fetch.validate_source_built(record) + check_record_matches_script(record)
    if problems:
        raise Failure("the record and the script disagree:\n  " + "\n  ".join(problems))
    for name in LINKED_BOTTLES:
        if name not in runtime["formulae"] or runtime["formulae"][name].get("buildOnly"):
            raise Failure("the runtime prefix has no bundled %s" % name)
    cmake = str(args.cmake.expanduser().resolve()) if args.cmake else shutil.which("cmake")
    ninja = str(args.ninja.expanduser().resolve()) if args.ninja else shutil.which("ninja")
    for label, tool in (("cmake", cmake), ("ninja", ninja)):
        if not tool or not pathlib.Path(tool).is_file():
            raise Failure("%s is required: put it on PATH or pass --%s" % (label, label))
    baseline = args.baseline_prefix.expanduser().resolve() if args.baseline_prefix else None
    if baseline and not (baseline / "opt" / "ffmpeg" / "bin" / "ffmpeg").is_file():
        raise Failure("no ffmpeg in the baseline prefix " + str(baseline))

    root = args.output.expanduser().resolve()
    if root == prefix or prefix in root.parents or root in prefix.parents:
        raise Failure("--output must be a new folder outside the runtime prefix and not one of its parents")
    root.mkdir(parents=False, exist_ok=False)
    logs, archives, sources = root / "logs", root / "archives", root / "src"
    for folder in (logs, archives, sources):
        folder.mkdir()
    ffmpeg_archive, mysofa_archive, pkgconf_archive = archives / "ffmpeg-9.0.2.tar.xz", archives / "libmysofa-1.3.5.tar.gz", archives / "pkgconf-3.0.10.tar.xz"
    obtain(FFMPEG_URL, FFMPEG_SHA, ffmpeg_archive, args.ffmpeg_archive)
    if ffmpeg_archive.stat().st_size != FFMPEG_BYTES:
        raise Failure("the FFmpeg archive has %d bytes, expected %d" % (ffmpeg_archive.stat().st_size, FFMPEG_BYTES))
    obtain(MYSOFA_URL, MYSOFA_SHA, mysofa_archive, args.mysofa_archive)
    if mysofa_archive.stat().st_size != MYSOFA_BYTES:
        raise Failure("the libmysofa archive has %d bytes, expected %d" % (mysofa_archive.stat().st_size, MYSOFA_BYTES))
    obtain(PKGCONF_URL, PKGCONF_SHA, pkgconf_archive, args.pkgconf_archive)
    print("sources: archives present and verified", flush=True)

    # Every source archive goes into its own new folder; nothing is run from inside an archive's own tree except its build system.
    for archive, folder in ((ffmpeg_archive, "ffmpeg-x"), (mysofa_archive, "mysofa-x"), (pkgconf_archive, "pkgconf-x")):
        tar_extract(archive, sources / folder)
    ffmpeg_src = sources / "ffmpeg-x" / ("ffmpeg-" + FFMPEG_VERSION)
    mysofa_src = sources / "mysofa-x" / ("libmysofa-" + MYSOFA_VERSION)
    pkgconf_src = sources / "pkgconf-x" / "pkgconf-3.0.10"
    for path in (ffmpeg_src, mysofa_src, pkgconf_src):
        if not path.is_dir():
            raise Failure("the archive does not contain " + path.name)

    texts = read_text_files(mysofa_src / "src", mysofa_src)
    problems = find_unlisted_holders(texts) + check_notice_files(texts)
    if problems:
        raise Failure("libmysofa has a copyright holder or licence text the build does not know:\n  " + "\n  ".join(problems))

    tools_bin = root / "tools" / "bin"
    tools_bin.mkdir(parents=True)
    (tools_bin / "cmake").symlink_to(cmake)
    (tools_bin / "ninja").symlink_to(ninja)
    env = build_environment(os.environ, str(tools_bin), args.deployment_target)
    run([pkgconf_src / "configure", "--prefix=" + str(prefix), "--disable-shared"], pkgconf_src, env, logs / "pkgconf-configure.log")
    run(["make", "-j%d" % args.jobs, "pkgconf"], pkgconf_src, env, logs / "pkgconf-make.log", args.nice)
    (tools_bin / "pkg-config").symlink_to(pkgconf_src / "pkgconf")
    print("pkgconf built", flush=True)

    # libmysofa, static; installed by hand into a private folder (cmake --install would also install the sample SOFA files)
    mysofa_build, private = root / "mysofa-build", root / "mysofa"
    run([cmake, "-S", mysofa_src, "-B", mysofa_build] + cmake_options(str(mysofa_src), str(mysofa_build), ninja, args.deployment_target), root, env, logs / "mysofa-configure.log")
    run([cmake, "--build", mysofa_build, "-j", str(args.jobs)], root, env, logs / "mysofa-build.log", args.nice)
    archive_file = mysofa_build / "src" / "libmysofa.a"
    export_header = sorted(mysofa_build.rglob("mysofa_export.h"))
    if not archive_file.is_file() or not export_header or not (mysofa_build / "libmysofa.pc").is_file():
        raise Failure("the libmysofa build did not produce libmysofa.a, mysofa_export.h and libmysofa.pc")
    (private / "lib" / "pkgconfig").mkdir(parents=True)
    (private / "include").mkdir()
    shutil.copy2(archive_file, private / "lib" / "libmysofa.a")
    shutil.copy2(mysofa_src / "src" / "hrtf" / "mysofa.h", private / "include" / "mysofa.h")
    shutil.copy2(export_header[0], private / "include" / "mysofa_export.h")
    (private / "lib" / "pkgconfig" / "libmysofa.pc").write_text(rewrite_libmysofa_pc((mysofa_build / "libmysofa.pc").read_text(), str(private)))
    if fetch.macho_arch(fetch.read_header(private / "lib" / "libmysofa.a")) is not None or b"!<arch>" not in (private / "lib" / "libmysofa.a").read_bytes()[:8]:
        raise Failure("libmysofa.a is not a static archive")
    print("libmysofa built (static)", flush=True)

    # FFmpeg
    cflags, ldflags = compiler_flags(str(prefix), str(ffmpeg_src))
    env_ffmpeg = dict(env, PKG_CONFIG_LIBDIR=pkg_config_libdirs(str(prefix), str(private / "lib" / "pkgconfig")), CFLAGS=cflags, LDFLAGS=ldflags)
    run([ffmpeg_src / "configure"] + configure_arguments(), ffmpeg_src, env_ffmpeg, logs / "ffmpeg-configure.log")
    config = parse_config_h((ffmpeg_src / "config.h").read_text())
    problems = check_config(config)
    if problems:
        raise Failure("configure produced an unexpected feature set:\n  " + "\n  ".join(problems))
    print("ffmpeg configured", flush=True)
    run(["make", "-j%d" % args.jobs], ffmpeg_src, env_ffmpeg, logs / "ffmpeg-make.log", args.nice)
    stage = root / "stage"
    run(["make", "install", "DESTDIR=" + str(stage)], ffmpeg_src, env_ffmpeg, logs / "ffmpeg-install.log")
    print("ffmpeg built", flush=True)

    # Keg
    staged = stage / NEUTRAL_PREFIX.lstrip("/")
    keg = root / "keg" / COMPONENT / KEG_VERSION
    keg.mkdir(parents=True)
    copy_tree_files(staged / "bin", keg / "bin", lambda rel: rel.name in PROGRAMS)
    copy_tree_files(staged / "lib", keg / "lib", lambda rel: rel.suffix == ".dylib" or rel.parts[0] == "pkgconfig")
    copy_tree_files(staged / "include", keg / "include")
    if (staged / "share" / "ffmpeg").is_dir():
        copy_tree_files(staged / "share" / "ffmpeg", keg / "share" / "ffmpeg")
    for pc in sorted((keg / "lib" / "pkgconfig").glob("*.pc")):
        pc.write_text(clean_pkgconfig(pc.read_text(), str(private)))
    for name in LICENCE_FILES:
        shutil.copy2(ffmpeg_src / name, keg / name)
    notices = collect_notices(mysofa_src, MYSOFA_SHA, keg)
    (keg / "sbom.spdx.json").write_text(json.dumps(spdx_document(FFMPEG_SHA, MYSOFA_SHA), indent=2) + "\n")
    flayer = keg / ".flayer"
    flayer.mkdir()
    shutil.copy2(pathlib.Path(__file__).resolve(), flayer / "build-ffmpeg.py")
    (flayer / "configure-arguments.txt").write_text("\n".join(configure_arguments()) + "\n")
    (flayer / "config.h").write_text((ffmpeg_src / "config.h").read_text())

    # Checks of the keg as built
    run_env = {"DYLD_LIBRARY_PATH": str(keg / "lib")}
    members = {p.relative_to(keg).as_posix() for p in keg.rglob("*") if not p.is_dir() or p.is_symlink()}
    problems = check_library_layout(members)
    machos = [p for p in sorted(keg.rglob("*")) if p.is_file() and not p.is_symlink() and fetch.read_header(p)[:4] == fetch.MACHO_THIN_64]
    mach_entries = [describe_macho(p, keg) for p in machos]
    if len(mach_entries) != len(LIBRARY_VERSIONS) + len(PROGRAMS):
        problems.append("expected %d Mach-O files in the keg, found %d" % (len(LIBRARY_VERSIONS) + len(PROGRAMS), len(mach_entries)))
    for entry in mach_entries:
        problems += check_macho_entry(entry, str(prefix), args.deployment_target, members)
        if check_oso(keg / entry["path"]):
            problems.append("%s has a debug map (OSO entries)" % entry["path"])
    forbidden = [str(root), str(pathlib.Path.home()), "/opt/homebrew", "/usr/local/Cellar"]
    for path in sorted(keg.rglob("*")):
        if path.is_file() and not path.is_symlink():
            # The copy of this script names the Homebrew folders it forbids; for it only the build and home folders count.
            wanted = forbidden[:2] if path.relative_to(keg).as_posix() == ".flayer/build-ffmpeg.py" else forbidden
            hits = scan_for_paths(path.read_bytes(), wanted, str(prefix))
            if hits:
                problems.append("%s names a build or home folder (%d of the forbidden strings)" % (path.relative_to(keg), len(hits)))
    ffmpeg_bin, ffprobe_bin = keg / "bin" / "ffmpeg", keg / "bin" / "ffprobe"
    version_text = run_program(ffmpeg_bin, ["-version"], run_env).stdout
    problems += check_version_text(version_text)
    problems += check_buildconf(run_program(ffmpeg_bin, ["-hide_banner", "-buildconf"], run_env).stdout, forbidden)
    filters_text = run_program(ffmpeg_bin, ["-hide_banner", "-filters"], run_env).stdout
    problems += check_filters_text(filters_text)
    if "ffprobe version" not in run_program(ffprobe_bin, ["-version"], run_env).stdout:
        problems.append("ffprobe -version failed")
    for name, major in LIBRARY_MAJORS.items():
        symbols = exported_symbols(capture(["nm", "-gU", keg / "lib" / ("%s.%s.dylib" % (name, major))]))
        problems += ["%s: %s" % (name, p) for p in check_embedded_exports(symbols)]
    for pc in sorted((keg / "lib" / "pkgconfig").glob("*.pc")):
        text = pc.read_text().replace(CELLAR_PLACEHOLDER, str(prefix) + "/Cellar")
        for absolute in re.findall(r"(?:^|[\s=]|-[LI])(/[^\s]+)", text, re.MULTILINE):
            if not absolute.startswith((str(prefix) + "/", "/System/", "/usr/lib/")):
                problems.append("%s names %s outside the runtime prefix" % (pc.name, absolute))
    comparison = None
    if baseline:
        comparison = compare_with_baseline(baseline, keg, prefix, run_env)
        problems += comparison["problems"]
    if problems:
        raise Failure("the build does not meet its requirements (the output is left in place for inspection):\n  " + "\n  ".join(problems))
    print("keg checked" + (" and compared with the baseline" if baseline else ""), flush=True)

    # Manifest
    tools = {"cmake": cmake, "ninja": ninja, "pkgconf": str(pkgconf_src / "pkgconf")}
    replacements = [(str(root), "<output>"), (str(prefix), "<runtime-prefix>")]

    def redacted(text):
        for old, new in replacements:
            text = text.replace(old, new)
        return text

    files = fetch.keg_inventory(keg, skip={".flayer/build-manifest.json"})
    manifest = {
        "schema": 1, "component": COMPONENT, "version": KEG_VERSION, "upstreamVersion": FFMPEG_VERSION, "buildPrefix": NEUTRAL_PREFIX,
        "sourceURL": FFMPEG_URL, "sourceSHA256": FFMPEG_SHA, "sourceBytes": FFMPEG_BYTES, "signatureURL": FFMPEG_SIGNATURE_URL, "signingKeyFingerprint": FFMPEG_KEY_FINGERPRINT,
        "signatureVerifiedByScript": False,
        "embedded": [{"name": "libmysofa", "version": MYSOFA_VERSION, "source": MYSOFA_URL, "sourceSHA256": MYSOFA_SHA, "sourceBytes": MYSOFA_BYTES, "sourceCommit": MYSOFA_COMMIT,
                      "linking": "static, into libavfilter", "cmakeOptions": [redacted(o) for o in cmake_options("<source>", "<build>", "<ninja>", args.deployment_target)], "notices": notices}],
        "configureArguments": configure_arguments(),
        "environment": {"variables": sorted(env_ffmpeg), "CFLAGS": redacted(cflags), "LDFLAGS": redacted(ldflags),
                        "PKG_CONFIG_LIBDIR": redacted(env_ffmpeg["PKG_CONFIG_LIBDIR"]).replace(str(private), "<private libmysofa>"), "MACOSX_DEPLOYMENT_TARGET": args.deployment_target,
                        "SOURCE_DATE_EPOCH": SOURCE_DATE_EPOCH},
        "deploymentTarget": args.deployment_target, "buildTools": tool_versions(env, tools),
        "ffmpegVersionOutput": redacted(version_text), "runtimeLibraries": {"bottleTag": runtime["bottleTag"], "formulae": {n: {"version": runtime["formulae"][n]["version"], "bottleSHA256": runtime["formulae"][n]["bottleSHA256"]} for n in LINKED_BOTTLES}},
        "prefixManifestSHA256": sha256_of(prefix / fetch.MANIFEST_NAME),
        "recipeBasis": (record["sourceBuilt"][COMPONENT])["recipeBasis"],
        "knownDifferencesFromBottle": (record["sourceBuilt"][COMPONENT])["deviationsFromBottle"],
        "featureSet": {k: v for k, v in sorted(config.items()) if v == 1},
        "macho": mach_entries,
        "comparisonWithBaseline": comparison,
        "files": files, "bitReproducible": False,
        "scope": "FFmpeg 9.0.2 libraries and the ffmpeg and ffprobe programs, GPL, with libmysofa statically linked; ffplay and the other FFmpeg tools are not built",
    }
    manifest_path = flayer / "build-manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(json.dumps({"output": str(root), "keg": str(keg), "sha256": sha256_of(manifest_path)}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
