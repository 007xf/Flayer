#!/usr/bin/env python3
"""Build mpv 0.41.0 with reviewed upstream fixes, without changing Homebrew.

Usage: python3 scripts/build-patched-mpv.py --output '/absolute/new/01 MPV build' \\
           --runtime-prefix /absolute/runtime/prefix --deployment-target 15.0
Requires Apple Silicon macOS, the Command Line Tools, Python >=3.12 and ninja (on PATH or --ninja). The native
dependencies come from --runtime-prefix, the folder written by scripts/fetch-runtime-libraries.py; nothing is read from
/opt/homebrew or /usr/local, and the pkg-config search path is limited to that prefix and the SDK. The deployment target is
a required parameter: it sets MACOSX_DEPLOYMENT_TARGET and the Swift target of mpv's own Swift files, so the minimum
macOS of the library is exactly the value given.
The output contains sources, logs, build/libmpv.2.dylib and a small provenance
folder for package-flayer.py --libmpv-provenance. No global install is performed.
"""
import argparse
import hashlib
import importlib.util
import json
import os
import platform
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import venv

SOURCE_URL = "https://github.com/mpv-player/mpv/archive/refs/tags/v0.41.0.tar.gz"
SOURCE_SHA = "ee21092a5ee427353392360929dc64645c54479aefdb5babc5cfbb5fad626209"
PKGCONF_URL = "https://distfiles.ariadne.space/pkgconf/pkgconf-3.0.10.tar.xz"
PKGCONF_SHA = "9371b2f6372da574d4c6dc96fe9b1463037bcf6afcb6671c1555afde7b17e2de"
MESON_SHA = "930bc7542cbd9f57009e182fd014eba48cf1a0180a7b9006d2d32d8f168d8b02"
PATCHES = [
    ("01 Vapoursynth compatibility.patch", "75b2ccfeb1ce4ed5a40ac9860fa74f3d1265e13f", "3906b98b02071a0d5747a400406494ca69cef7afd8d3eee4a99fdbe40dc90c1f"),
    ("02 CoreAudio device UAF.patch", "c5d391adba7bd024954d0df1e0405f5749f4d4ca", "769b218df220738cc1cf9f81cf696c16518c5dfe56a5ef028e33b22536e0e924"),
    ("03 ICC BT1886 NaN.patch", "47f81c8d7e5edbb20a5b23c76b33a098335e595a", "7bf07aaffb52a50c2fa93cb17029b0aac39e9ddf4aa8460637963cb41801ba3e"),
]
def build_options(target):
    return ["-Dbuildtype=release", "-Dbuild-date=false", "-Dhtml-build=disabled", "-Dmanpage-build=disabled", "-Djavascript=enabled", "-Dlibmpv=true", "-Dcplayer=false", "-Dlua=luajit",
            "-Dlibarchive=enabled", "-Duchardet=enabled", "-Dlcms2=enabled", "-Dgl=enabled", "-Dplain-gl=enabled", "-Dcocoa=enabled", "-Dgl-cocoa=enabled", "-Dmacos-cocoa-cb=enabled",
            "-Dswift-build=enabled", "-Dswift-flags=-target arm64-apple-macosx" + target, "-Dvulkan=enabled"]


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def download(url, path, expected):
    if path.exists():
        raise FileExistsError(path)
    # Use macOS system trust; do not disable TLS verification when a standalone
    # Python installation has no populated CA bundle.
    subprocess.run(["/usr/bin/curl", "--fail", "--location", "--proto", "=https", "--proto-redir", "=https",
                    "--connect-timeout", "15", "--max-time", "300", "--retry", "2", "--silent", "--show-error",
                    "--output", str(path), url], check=True, timeout=950)
    if sha(path) != expected:
        raise RuntimeError("Downloaded source digest differs: " + path.name)


def run(command, cwd, env, log):
    with log.open("w") as output:
        subprocess.run([str(x) for x in command], cwd=cwd, env=env, stdout=output,
                       stderr=subprocess.STDOUT, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--runtime-prefix", type=Path, required=True, help="prefix written by scripts/fetch-runtime-libraries.py (the dependencies are taken from it only)")
    parser.add_argument("--deployment-target", required=True, help="minimum macOS of the library, for example 15.0")
    parser.add_argument("--ninja", type=Path, help="ninja executable (default: ninja on PATH)")
    parser.add_argument("--jobs", type=int, default=6)
    parser.add_argument("--source-archive", type=Path, help="reuse an existing official mpv archive after fixed SHA validation")
    args = parser.parse_args()
    if sys.platform != "darwin" or platform.machine() != "arm64" or sys.version_info < (3, 12):
        parser.error("Requires Apple Silicon macOS and Python >=3.12")
    if not 1 <= args.jobs <= 32:
        parser.error("--jobs must be 1..32")
    if not re.fullmatch(r"\d+\.\d+(\.\d+)?", args.deployment_target):
        parser.error("--deployment-target must look like 15.0")
    prefix = args.runtime_prefix.expanduser().resolve()
    prefix_manifest = prefix / "runtime-manifest.json"
    if not prefix_manifest.is_file():
        parser.error("no runtime-manifest.json in " + str(prefix) + "; create the prefix with scripts/fetch-runtime-libraries.py")
    # Every file of the prefix (libraries, headers, pkg-config files) is re-checked against its manifest before it is linked against.
    spec = importlib.util.spec_from_file_location("flayer_runtime_libraries", Path(__file__).resolve().parent / "fetch-runtime-libraries.py")
    fetch = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fetch)
    try:
        runtime = fetch.verify(prefix, args.deployment_target)
    except (fetch.Failure, OSError, ValueError, KeyError) as error:
        parser.error("the runtime prefix " + str(prefix) + " does not verify: " + str(error))
    if runtime.get("prefix") != str(prefix):
        parser.error("the runtime prefix was created at " + str(runtime.get("prefix")) + " and cannot be used from " + str(prefix))
    target_tuple = tuple(int(x) for x in args.deployment_target.split("."))
    if tuple(int(x) for x in runtime["maxMinimumMacOS"].split(".")) > target_tuple:
        parser.error("the runtime prefix was verified for macOS " + runtime["maxMinimumMacOS"] + ", above the requested target " + args.deployment_target)
    root = args.output.expanduser().resolve()
    root.mkdir(parents=False, exist_ok=False)
    ninja = str(args.ninja.expanduser().resolve()) if args.ninja else shutil.which("ninja")
    if not ninja or not Path(ninja).is_file():
        parser.error("ninja is required: put it on PATH or pass --ninja")
    source_archive = root / "02 mpv-v0.41.0.tar.gz"
    pkg_archive = root / "03 pkgconf-3.0.10.tar.xz"
    if args.source_archive:
        cached = args.source_archive.expanduser().resolve()
        if sha(cached) != SOURCE_SHA:
            raise RuntimeError("Cached mpv source digest differs")
        shutil.copy2(cached, source_archive)
    else:
        download(SOURCE_URL, source_archive, SOURCE_SHA)
    download(PKGCONF_URL, pkg_archive, PKGCONF_SHA)
    for archive in [source_archive, pkg_archive]:
        with tarfile.open(archive) as content:
            content.extractall(root, filter="data")
    source = root / "mpv-0.41.0"
    provenance = root / "04 发行来源"
    provenance.mkdir()
    env = dict(os.environ)
    env["MACOSX_DEPLOYMENT_TARGET"] = args.deployment_target
    for filename, revision, digest in PATCHES:
        patch = provenance / filename
        local = Path(__file__).resolve().parent / "mpv-patches" / filename
        if local.is_file() and sha(local) == digest:
            shutil.copy2(local, patch)  # the committed copy of the upstream commit, checked against the same digest
        else:
            download("https://github.com/mpv-player/mpv/commit/" + revision + ".patch?full_index=1", patch, digest)
        run(["patch", "-p1", "--forward", "-i", patch], source, env, root / (filename + ".log"))
    tools = root / "01 构建环境"
    venv.EnvBuilder(with_pip=True).create(tools)
    requirements = root / "05 Meson requirements.txt"
    requirements.write_text("meson==1.12.1 --hash=sha256:" + MESON_SHA + "\n")
    run([tools / "bin/python3", "-m", "pip", "install", "--require-hashes", "-r", requirements], root, env, root / "06 Meson安装.log")
    pkg = root / "pkgconf-3.0.10"
    # Tools only: the venv (meson), a folder holding a link to ninja, and the system. No Homebrew folder is on the path, so
    # no dependency, cmake module or header can be found outside the runtime prefix.
    ninja_dir = root / "13 构建工具链接"
    ninja_dir.mkdir()
    (ninja_dir / "ninja").symlink_to(ninja)
    env["PATH"] = ":".join([str(tools / "bin"), str(ninja_dir), "/usr/bin", "/bin", "/usr/sbin", "/sbin"])
    for variable in ["PKG_CONFIG_PATH", "CMAKE_PREFIX_PATH", "CPATH", "LIBRARY_PATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "DYLD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH"]:
        env.pop(variable, None)
    # Autotools embeds the prefix in unquoted compiler defines, so the runtime prefix is the search default.
    # Never invoke make install.
    run([pkg / "configure", "--prefix=" + str(prefix), "--disable-shared"], pkg, env, root / "07 pkgconf配置.log")
    run(["make", "-j" + str(args.jobs), "pkgconf"], pkg, env, root / "08 pkgconf编译.log")
    env["PKG_CONFIG"] = str(pkg / "pkgconf")
    sdk = Path(subprocess.check_output(["xcrun", "--show-sdk-path"], text=True).strip())
    sdk_pc = root / "09 SDK系统库描述"
    sdk_pc.mkdir()
    zversion = re.search(r'#define ZLIB_VERSION "([^"]+)"', (sdk / "usr/include/zlib.h").read_text()).group(1)
    bversion = re.search(r'bzip2/libbzip2 version ([0-9.]+)', (sdk / "usr/include/bzlib.h").read_text()).group(1)
    # Apple supplies these system libraries but no pkg-config descriptions.
    for name, library, version in [("zlib", "z", zversion), ("bzip2", "bz2", bversion)]:
        if not (sdk / ("usr/lib/lib" + library + ".tbd")).is_file():
            raise RuntimeError("Missing SDK system library: " + library)
        (sdk_pc / (name + ".pc")).write_text(f"Name: {name}\nDescription: Apple macOS SDK system {name}\nVersion: {version}\nLibs: -l{library}\nCflags: \n")
    env["PKG_CONFIG_LIBDIR"] = ":".join([str(sdk_pc), str(prefix / "lib/pkgconfig"), str(prefix / "share/pkgconfig")] + [str(p) for p in sorted((prefix / "opt").glob("*/lib/pkgconfig"))])
    options = build_options(args.deployment_target)
    run([tools / "bin/meson", "setup", "build", source, "--prefix=" + str(root / "10 未安装前缀"), *options], root, env, root / "11 mpv配置.log")
    run([ninja, "-C", "build", "-j" + str(args.jobs)], root, env, root / "12 mpv编译.log")
    binary = root / "build/libmpv.2.dylib"
    for name in ["Copyright", "LICENSE.GPL", "LICENSE.LGPL"]:
        shutil.copy2(source / name, provenance / name)
    shutil.copy2(Path(__file__).resolve(), provenance / "build-patched-mpv.py")
    dependencies = json.loads((root / "build/meson-info/intro-dependencies.json").read_text())
    manifest = {
        "binarySHA256": sha(binary), "sourceURL": SOURCE_URL, "sourceRevision": "v0.41.0", "sourceArchiveSHA256": SOURCE_SHA,
        "patchURL": "https://github.com/mpv-player/mpv/commit/" + PATCHES[-1][1], "patchRevision": PATCHES[-1][1],
        "patches": [{"file": name, "revision": revision, "sha256": digest, "url": "https://github.com/mpv-player/mpv/commit/" + revision} for name, revision, digest in PATCHES],
        "buildOptions": options, "deploymentTarget": args.deployment_target,
        "runtimeLibraries": {"bottleTag": runtime["bottleTag"], "manifestSHA256": sha(prefix_manifest), "formulae": {n: f["version"] for n, f in runtime["formulae"].items()}}, "buildTools": {"meson": "1.12.1", "mesonWheelSHA256": MESON_SHA, "pkgconfSourceURL": PKGCONF_URL, "pkgconfSourceSHA256": PKGCONF_SHA},
        "dependencies": [{"name": d["name"], "version": d["version"]} for d in dependencies],
        "architecture": subprocess.check_output(["lipo", "-archs", str(binary)], text=True).strip(),
        "loadCommands": subprocess.check_output(["otool", "-l", str(binary)], text=True),
        "scope": "GPL-enabled libmpv; CLI disabled; native Cocoa/Swift, CoreAudio and VideoToolbox remain enabled; no global installation",
        "bitReproducible": False,
    }
    (provenance / "00 Build manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({"binary": str(binary), "provenance": str(provenance), "sha256": sha(binary)}, ensure_ascii=False))


if __name__ == "__main__":
    main()
