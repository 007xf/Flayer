#!/usr/bin/env python3
"""Build a static whisper-cli (whisper.cpp 1.9.5, Metal and Accelerate) from source, without changing Homebrew.

Usage: python3 scripts/build-whisper-cli.py --output '/absolute/new/folder' --deployment-target 15.0
           [--source-archive FILE] [--cmake FILE] [--ninja FILE] [--jobs N]
Requires Apple Silicon macOS, the Command Line Tools, Python >=3.12, cmake and ninja (on PATH or by parameter). cmake and ninja are build
tools only; nothing of them is linked, and their versions are recorded in the manifest. The source archive is downloaded from the address
below (https only, system trust) and checked against a fixed SHA-256, or taken from --source-archive after the same check. Nothing is read
from /opt/homebrew or /usr/local, and nothing is installed globally.
The result is one arm64 file, build/bin/whisper-cli, linked only against Apple system frameworks and /usr/lib. ggml is vendored in the
source and built with it. Metal shaders are embedded as source and compiled by the system at first use (a Command Line Tools machine has no
Metal compiler). The folder "Provenance" beside the build holds the licence, the authors file, a copy of this script and
"00 Build manifest.json"; scripts/package-flayer.py takes the helper and that folder from --whisper-build.
The last line printed is JSON with binary, provenance and sha256.
"""
import argparse
import hashlib
import importlib.util
import json
import os
import platform
from pathlib import Path
import pwd
import re
import shutil
import subprocess
import sys
import tarfile

sys.dont_write_bytecode = True

SOURCE_VERSION = "1.9.5"
SOURCE_REVISION = "v" + SOURCE_VERSION
SOURCE_URL = "https://github.com/ggml-org/whisper.cpp/archive/refs/tags/v1.9.5.tar.gz"
SOURCE_SHA = "ff1a9053feb509ff9d7729703355541ae9690073a6b1c40eb692c962e0dc1720"
SOURCE_FOLDER = "whisper.cpp-" + SOURCE_VERSION
SOURCE_ARCHIVE_NAME = SOURCE_FOLDER + ".tar.gz"
PROVENANCE_FOLDER = "Provenance"
MANIFEST_NAME = "00 Build manifest.json"
BINARY_RELATIVE = "build/bin/whisper-cli"
SOURCE_DATE_EPOCH = "1767225600"  # fixed, 2026-01-01; the build must not depend on the day it runs
SCOPE = "static whisper-cli with Metal and Accelerate; ggml vendored; no Core ML, no SDL, no curl, no server; no global installation"
SYSTEM_LOAD_PREFIXES = ("/System/Library/", "/usr/lib/")
IGNORED_PREFIXES = "/opt/homebrew;/usr/local"
# Folders of other installations: the finished file must not contain them either (a static archive linked from there adds no load command).
FOREIGN_FOLDERS = ("/opt/homebrew", "/usr/local")
# The build runs with the caller's environment minus everything that can steer a compiler, linker or CMake search to another installation.
REMOVED_VARIABLES = ["PKG_CONFIG_PATH", "CMAKE_PREFIX_PATH", "CPATH", "LIBRARY_PATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "DYLD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH",
                     "LDFLAGS", "CPPFLAGS", "CFLAGS", "CXXFLAGS", "OBJCFLAGS", "OBJC_INCLUDE_PATH", "CMAKE_LIBRARY_PATH", "CMAKE_INCLUDE_PATH", "CMAKE_FRAMEWORK_PATH",
                     "CMAKE_PROGRAM_PATH", "CMAKE_APPBUNDLE_PATH", "CMAKE_TOOLCHAIN_FILE", "CMAKE_GENERATOR", "CC", "CXX"]
# CMAKE_IGNORE_PREFIX_PATH exists from this version on; an older cmake would silently ignore it.
MINIMUM_CMAKE = (3, 23)


class BuildFolderError(Exception):
    """A build folder that package-flayer.py must not take the helper from."""


def build_options(target, source, build):
    """Every CMake argument of the configure step, in order. `source` and `build` are the source and build folders (or placeholders)."""
    maps = f"-ffile-prefix-map={source}={SOURCE_FOLDER} -ffile-prefix-map={build}=build"
    return ["-G", "Ninja", "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_OSX_DEPLOYMENT_TARGET=" + target,
            "-DCMAKE_C_COMPILER=/usr/bin/clang", "-DCMAKE_CXX_COMPILER=/usr/bin/clang++",
            "-DCMAKE_C_FLAGS=" + maps, "-DCMAKE_CXX_FLAGS=" + maps, "-DCMAKE_OBJC_FLAGS=" + maps, "-DCMAKE_ASM_FLAGS=" + maps,
            "-DCMAKE_PREFIX_PATH=", "-DCMAKE_FIND_USE_SYSTEM_ENVIRONMENT_PATH=OFF", "-DCMAKE_IGNORE_PREFIX_PATH=" + IGNORED_PREFIXES,
            "-DCMAKE_FIND_USE_PACKAGE_REGISTRY=OFF", "-DCMAKE_FIND_USE_CMAKE_ENVIRONMENT_PATH=OFF",
            "-DBUILD_SHARED_LIBS=OFF", "-DGGML_BACKEND_DL=OFF", "-DGGML_NATIVE=OFF", "-DGGML_LTO=OFF", "-DGGML_CCACHE=OFF", "-DGGML_OPENMP=OFF",
            "-DGGML_ACCELERATE=ON", "-DGGML_METAL=ON", "-DGGML_METAL_EMBED_LIBRARY=ON", "-DGGML_METAL_NDEBUG=ON",
            "-DWHISPER_BUILD_EXAMPLES=ON", "-DWHISPER_BUILD_TESTS=OFF", "-DWHISPER_BUILD_SERVER=OFF", "-DWHISPER_SDL2=OFF", "-DWHISPER_CURL=OFF",
            "-DWHISPER_COREML=OFF", "-DWHISPER_USE_SYSTEM_GGML=OFF", "-DWHISPER_USE_SYSTEM_LLAMA=OFF"]


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def _load_sibling(name, filename):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).resolve().parent / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def macho_audit():
    return _load_sibling("flayer_macho_audit_whisper", "macho_audit.py")


# ---------------------------------------------------------------- checks of the finished file (pure; each returns a list of problems)
def check_architecture(archs):
    """`lipo -archs` output: exactly one slice, arm64."""
    found = archs.split()
    if found != ["arm64"]:
        return ["whisper-cli is not a thin arm64 file (lipo reports: " + (archs.strip() or "nothing") + ")"]
    return []


def check_deployment(info, target):
    """`info` is macho_audit.parse_load_commands output: the minimum macOS must equal the requested target."""
    audit = macho_audit()
    minos = info.get("minos")
    if not minos:
        return ["whisper-cli has no minimum macOS version"]
    if audit.parse_version(minos) != audit.parse_version(target):
        return [f"whisper-cli needs macOS {minos}, the requested deployment target is {target} (the two must be equal)"]
    return []


def is_system_path(path):
    """True for a path under /System/Library/ or /usr/lib/ that stays there: a `..` or `.` component could lead out of it
    (/usr/lib/../../opt/homebrew/lib/x.dylib), so a path with one is not a system path."""
    return path.startswith(SYSTEM_LOAD_PREFIXES) and not {"..", "."} & set(path.split("/"))


def check_load_paths(info):
    """Every library path (and every run path) of the file points into the system; a Homebrew, build or home path is refused."""
    problems = []
    for name, _weak in info.get("deps", []):
        if not is_system_path(name):
            problems.append("whisper-cli links " + name + ", which is not under /System/Library/ or /usr/lib/")
    for path in info.get("rpaths", []):
        if not is_system_path(path):
            problems.append("whisper-cli has the run path " + path + ", which is not under /System/Library/ or /usr/lib/")
    return problems


def check_embedded_paths(data, forbidden):
    """Bytes of the file that contain a folder of the build machine (the output folder, the user's home folder)."""
    problems = []
    for folder in sorted({x for x in forbidden if len(x) >= 8 and x not in ("/", "/Users")}):
        if folder.encode("utf-8") in data:
            problems.append("whisper-cli contains the path " + folder + " of the build machine (the -ffile-prefix-map options did not cover it)")
    return problems


def check_reported_version(output, returncode, version=SOURCE_VERSION):
    """`whisper-cli --version` must exit 0 and name the version (the version as a whole: 1.9.50 or 11.9.5 do not count)."""
    if returncode != 0:
        return [f"whisper-cli --version exited with status {returncode}"]
    if not re.search(r"(?<![\d.])" + re.escape(version) + r"(?!\.?\d)", output):
        return [f"whisper-cli --version reports \"{output.strip()[:80]}\", which does not name version {version}"]
    return []


def binary_problems(archs, info, data, forbidden, target):
    return check_architecture(archs) + check_deployment(info, target) + check_load_paths(info) + check_embedded_paths(data, forbidden)


def forbidden_folders(root, output, homes):
    """The folders whose names must not be inside the finished file: where it was built, the output folder as given, the home folders
    of the user, and the folders of other installations."""
    return [str(root), str(output), *sorted(homes), *FOREIGN_FOLDERS]


def post_build_problems(archs, info, data, root, output, homes, target, version_output, version_status):
    """Everything that is checked about the finished file before the manifest is written; an empty list means it may be recorded."""
    return (binary_problems(archs, info, data, forbidden_folders(root, output, homes), target)
            + check_reported_version(version_output, version_status))


def parse_cmake_version(text):
    """(major, minor) of the first line of `cmake --version` ("cmake version 3.31.2"), None when it cannot be read."""
    found = re.search(r"cmake version (\d+)\.(\d+)", text)
    return (int(found.group(1)), int(found.group(2))) if found else None


def check_cmake_version(text):
    version = parse_cmake_version(text)
    if version is None:
        return ["the version of cmake cannot be read from \"" + text.strip()[:60] + "\""]
    if version < MINIMUM_CMAKE:
        return ["cmake " + ".".join(map(str, version)) + " is older than " + ".".join(map(str, MINIMUM_CMAKE)) + ", which CMAKE_IGNORE_PREFIX_PATH needs"]
    return []


def build_environment(base, tools, target):
    """The environment of every build command: the caller's, without what steers a search to another installation, with only the
    tools folder and the system folders on PATH."""
    env = dict(base)
    env["PATH"] = ":".join([str(tools), "/usr/bin", "/bin", "/usr/sbin", "/sbin"])
    env["MACOSX_DEPLOYMENT_TARGET"] = target
    env["SOURCE_DATE_EPOCH"] = SOURCE_DATE_EPOCH
    for variable in REMOVED_VARIABLES:
        env.pop(variable, None)
    return env


def licence_problems(text):
    """The licence text of the source archive: the MIT licence with the ggml authors' copyright line."""
    problems = []
    if "MIT License" not in text or "Permission is hereby granted, free of charge" not in text:
        problems.append("LICENSE is not the MIT licence text")
    if not re.search(r"Copyright \(c\) [\d\u2013-]+ The ggml authors", text):
        problems.append("LICENSE has no copyright line of the ggml authors")
    return problems


def staged_helper_problems(path, expected_sha, info):
    """The copy of whisper-cli that went into the bundle: the very file that was built (its SHA-256 is the manifest's) and, still, only
    system libraries."""
    problems = []
    if sha(path) != expected_sha:
        problems.append("the copy of whisper-cli in the bundle is not the built file (its SHA-256 differs from binarySHA256 of the build manifest)")
    return problems + check_load_paths(info)


PROVENANCE_FILES = ["LICENSE", "AUTHORS", MANIFEST_NAME, "build-whisper-cli.py"]


def bundle_provenance_problems(folder):
    """The provenance folder as it must stand in the bundle (Licenses/WhisperCLI)."""
    return ["whisper-cli provenance file missing in the bundle: WhisperCLI/" + name for name in PROVENANCE_FILES if not (Path(folder) / name).is_file()]


# ---------------------------------------------------------------- the build folder, as package-flayer.py reads it
def locate_build(folder):
    """(binary, provenance folder) of a build folder: build/bin/whisper-cli and the one folder that holds the build manifest."""
    folder = Path(folder)
    binary = folder / BINARY_RELATIVE
    if not binary.is_file():
        raise BuildFolderError("no " + BINARY_RELATIVE + " in " + str(folder) + "; build it with scripts/build-whisper-cli.py")
    folders = sorted(x for x in folder.glob("*") if (x / MANIFEST_NAME).is_file())
    if not folders:
        raise BuildFolderError("no provenance folder with " + MANIFEST_NAME + " (the build manifest) in " + str(folder))
    if len(folders) != 1:
        raise BuildFolderError("expected exactly one provenance folder (with " + MANIFEST_NAME + ") in " + str(folder) + ", found " + str(len(folders)))
    return binary, folders[0]


def verify_build(folder, claimed_minimum=None):
    """(binary, provenance folder, manifest) when the folder is a sound output of this script; BuildFolderError naming the first fault otherwise."""
    binary, provenance = locate_build(folder)
    try:
        manifest = json.loads((provenance / MANIFEST_NAME).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise BuildFolderError("the whisper-cli build manifest cannot be read: " + str(error))
    missing = [k for k in ["binarySHA256", "sourceURL", "sourceRevision", "sourceArchiveSHA256", "deploymentTarget", "reportedVersion"] if not manifest.get(k)]
    if missing:
        raise BuildFolderError("the whisper-cli build manifest lacks: " + ", ".join(missing))
    if manifest["binarySHA256"] != sha(binary):
        raise BuildFolderError("whisper-cli does not match its build manifest (binarySHA256 differs from the file)")
    if manifest["sourceArchiveSHA256"] != SOURCE_SHA:
        raise BuildFolderError("the whisper-cli build manifest names another source archive (sourceArchiveSHA256 " + manifest["sourceArchiveSHA256"] + ") than the one this tree pins")
    if manifest["sourceRevision"] != SOURCE_REVISION or manifest["sourceURL"] != SOURCE_URL:
        raise BuildFolderError("the whisper-cli build manifest names source " + manifest["sourceRevision"] + " (" + manifest["sourceURL"] + "), this tree pins " + SOURCE_REVISION)
    audit = macho_audit()
    try:
        too_new = claimed_minimum is not None and audit.version_exceeds(manifest["deploymentTarget"], claimed_minimum)
    except audit.AuditError:
        raise BuildFolderError("the whisper-cli build manifest has no usable deploymentTarget (" + str(manifest["deploymentTarget"]) + ")")
    if too_new:
        raise BuildFolderError("whisper-cli was built for macOS " + manifest["deploymentTarget"] + ", above the claimed minimum " + claimed_minimum)
    licence = provenance / "LICENSE"
    if not licence.is_file() or licence.stat().st_size == 0:
        raise BuildFolderError("the licence file LICENSE is missing in " + str(provenance))
    bad_licence = licence_problems(licence.read_text(encoding="utf-8", errors="replace"))
    if bad_licence:
        raise BuildFolderError(bad_licence[0] + " in " + str(provenance))
    authors = provenance / "AUTHORS"
    if not authors.is_file() or authors.stat().st_size == 0:
        raise BuildFolderError("the authors file AUTHORS is missing in " + str(provenance))
    return binary, provenance, manifest


# ---------------------------------------------------------------- the build
def download(url, path, expected):
    if path.exists():
        raise FileExistsError(path)
    # Use macOS system trust; do not disable TLS verification when a standalone Python installation has no populated CA bundle.
    subprocess.run(["/usr/bin/curl", "--fail", "--location", "--proto", "=https", "--proto-redir", "=https",
                    "--connect-timeout", "15", "--max-time", "300", "--retry", "2", "--silent", "--show-error",
                    "--output", str(path), url], check=True, timeout=950)
    if sha(path) != expected:
        path.unlink()  # an archive that failed its check is not left behind
        raise RuntimeError("Downloaded source digest differs: " + path.name)


def stage_source_archive(root, supplied, fetch=None):
    """Puts the source archive into `root` and returns its path. A supplied archive is checked before anything is copied and its copy is
    checked again (it is the copy that gets extracted); a downloaded one is checked by `download`. An archive that fails is removed."""
    archive = root / SOURCE_ARCHIVE_NAME
    if supplied:
        shutil.copy2(supplied, archive)
        if sha(archive) != SOURCE_SHA:
            archive.unlink()
            raise RuntimeError("Cached whisper.cpp source digest differs")
    else:
        (fetch or download)(SOURCE_URL, archive, SOURCE_SHA)
    return archive


def extract_source(archive, root):
    """Extracts the archive with the `data` filter: no absolute path, no `..`, no link that leaves the folder."""
    with tarfile.open(archive) as content:
        content.extractall(root, filter="data")


def run(command, cwd, env, log):
    with log.open("w") as output:
        result = subprocess.run([str(x) for x in command], cwd=cwd, env=env, stdout=output, stderr=subprocess.STDOUT)
    if result.returncode:
        raise RuntimeError(f"{Path(str(command[0])).name} failed with status {result.returncode}; see {log}")


def tool_version(tool, env):
    return subprocess.run([str(tool), "--version"], capture_output=True, text=True, env=env, check=True).stdout.strip().splitlines()[0]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--output", type=Path, required=True, help="new folder that receives the sources, the build and the provenance folder (must not exist)")
    parser.add_argument("--deployment-target", required=True, help="minimum macOS of the program, for example 15.0")
    parser.add_argument("--source-archive", type=Path, help="reuse an existing official whisper.cpp archive after fixed SHA validation")
    parser.add_argument("--cmake", type=Path, help="cmake executable (default: cmake on PATH)")
    parser.add_argument("--ninja", type=Path, help="ninja executable (default: ninja on PATH)")
    parser.add_argument("--jobs", type=int, default=6)
    args = parser.parse_args()
    if sys.platform != "darwin" or platform.machine() != "arm64" or sys.version_info < (3, 12):
        parser.error("Requires Apple Silicon macOS and Python >=3.12")
    if not 1 <= args.jobs <= 32:
        parser.error("--jobs must be 1..32")
    if not re.fullmatch(r"\d+\.\d+(\.\d+)?", args.deployment_target):
        parser.error("--deployment-target must look like 15.0")
    cmake = str(args.cmake.expanduser().resolve()) if args.cmake else shutil.which("cmake")
    ninja = str(args.ninja.expanduser().resolve()) if args.ninja else shutil.which("ninja")
    if not cmake or not Path(cmake).is_file():
        parser.error("cmake is required: put it on PATH or pass --cmake")
    if not ninja or not Path(ninja).is_file():
        parser.error("ninja is required: put it on PATH or pass --ninja")
    if args.source_archive and sha(args.source_archive.expanduser()) != SOURCE_SHA:
        raise RuntimeError("Cached whisper.cpp source digest differs")
    root = args.output.expanduser().resolve()
    root.mkdir(parents=False, exist_ok=False)
    archive = stage_source_archive(root, args.source_archive.expanduser().resolve() if args.source_archive else None)
    extract_source(archive, root)
    source = root / SOURCE_FOLDER
    if not (source / "LICENSE").is_file():
        raise RuntimeError("the source archive has no " + SOURCE_FOLDER + "/LICENSE")
    build = root / "build"
    provenance = root / PROVENANCE_FOLDER
    provenance.mkdir()
    # Tools only: a folder holding links to cmake and ninja, and the system. No Homebrew folder is on the path.
    tools = root / "tools"
    tools.mkdir()
    (tools / "cmake").symlink_to(cmake)
    (tools / "ninja").symlink_to(ninja)
    env = build_environment(os.environ, tools, args.deployment_target)
    cmake_version, ninja_version = tool_version(tools / "cmake", env), tool_version(tools / "ninja", env)
    old_cmake = check_cmake_version(cmake_version)
    if old_cmake:
        raise RuntimeError(old_cmake[0])
    options = build_options(args.deployment_target, source, build)
    run([tools / "cmake", *options, "-DCMAKE_MAKE_PROGRAM=" + str(tools / "ninja"), "-S", source, "-B", build], root, env, root / "01 configure.log")
    run([tools / "cmake", "--build", build, "--target", "whisper-cli", "-j", str(args.jobs)], root, env, root / "02 build.log")
    binary = build / "bin" / "whisper-cli"
    if not binary.is_file():
        raise RuntimeError("the build produced no " + BINARY_RELATIVE + "; see 02 build.log")

    # Checks before the manifest is written: any failure stops here.
    audit = macho_audit()
    archs = subprocess.check_output(["lipo", "-archs", str(binary)], text=True)
    info = audit.parse_load_commands(subprocess.check_output(["otool", "-l", str(binary)], text=True))
    homes = {str(Path.home()), pwd.getpwuid(os.getuid()).pw_dir}
    version_run = subprocess.run([str(binary), "--version"], capture_output=True, text=True, env={"PATH": "/usr/bin:/bin", "HOME": "/var/empty"}, timeout=120)
    reported = (version_run.stdout + version_run.stderr).strip()
    problems = post_build_problems(archs, info, binary.read_bytes(), root, args.output.expanduser().absolute(), homes, args.deployment_target,
                                   reported, version_run.returncode)
    if problems:
        raise RuntimeError("whisper-cli failed its checks:\n  " + "\n  ".join(problems))

    for name in ["LICENSE", "AUTHORS"]:
        shutil.copy2(source / name, provenance / name)
    shutil.copy2(Path(__file__).resolve(), provenance / "build-whisper-cli.py")
    manifest = {
        "binarySHA256": sha(binary), "sourceURL": SOURCE_URL, "sourceRevision": SOURCE_REVISION, "sourceArchiveSHA256": SOURCE_SHA,
        "buildOptions": build_options(args.deployment_target, "<source>", "<build>"), "deploymentTarget": args.deployment_target,
        "buildTools": {"cmake": cmake_version, "ninja": ninja_version}, "architecture": archs.strip(),
        "linkedLibraries": [name for name, _weak in info["deps"]], "reportedVersion": reported,
        "scope": SCOPE, "bitReproducible": False,
    }
    (provenance / MANIFEST_NAME).write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({"binary": str(binary), "provenance": str(provenance), "sha256": sha(binary)}, ensure_ascii=False))


if __name__ == "__main__":
    main()
