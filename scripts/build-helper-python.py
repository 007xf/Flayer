#!/usr/bin/env python3
"""Build the CPython (with its own OpenSSL) that scripts/build-live-helpers.py freezes the helper applications with.

Usage: python3 -I scripts/build-helper-python.py --output '/absolute/new/folder' [--deployment-target 15.0] [--jobs 4]
           [--openssl-archive FILE] [--python-archive FILE]
Requires Apple Silicon macOS and the Command Line Tools (clang, make, perl, install_name_tool, codesign, otool). Nothing is read from
/opt/homebrew or /usr/local, nothing is installed globally, PATH is restricted to /usr/bin:/bin:/usr/sbin:/sbin plus the build's own folders.

What it does, in order:
 1. downloads the OpenSSL source archive (the newest release of the long-term-support line that is in support) and the CPython source
    archive (the newest 3.13.x) from the https addresses below, each into its own new empty folder under <output>/downloads, and checks
    the fixed SHA-256 before the archive is opened (--openssl-archive / --python-archive take an archive you already have, after the same check);
 2. builds OpenSSL as shared libraries for arm64 with the deployment target, installed into a staging folder (DESTDIR) under a fixed
    virtual prefix so that no folder of this machine is recorded in the libraries; their install names are then changed to @rpath/...;
 3. builds CPython with --enable-shared against that OpenSSL, also installed into a staging folder under a fixed virtual prefix
    (/opt/flayer-helper-python); libpython and the programs get relocatable install names. The two OpenSSL libraries are copied into
    the Python library folder; the OpenSSL modules (_ssl, _hashlib) get the run path @loader_path/../.. instead of the absolute build path;
    the debug maps (which hold the absolute path of every object file) are stripped;
 4. removes the build folder from the text files that record it (sysconfig data, Makefile), checks the interpreter (ssl, hashlib, sqlite3,
    zlib, ctypes must import; bz2, lzma, curses, readline are recorded) and every Mach-O file of the result (arm64, minimum macOS not above
    the target, no load command into Homebrew, /usr/local, a Python framework or the build folders);
 5. writes <output>/python-runtime.json (versions, URLs, SHA-256, options, missing optional modules) and collects the OpenSSL licence, the
    CPython licence and the notices of the components CPython links statically (expat, libmpdec, mimalloc, HACL*) into <output>/python-licenses.
Every compile runs with -isysroot <Command Line Tools SDK> (CFLAGS, CPPFLAGS, LDFLAGS), so Apple clang does not search /usr/local/include and
/usr/local/lib; the build logs are checked for it.

The last line printed is JSON with the interpreter, the manifest and the licence folder.
Run it with `python3 -I`: the downloaded files are data, the interpreter must not load code from the folders they sit in.
"""
import argparse
import hashlib
import importlib.util
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path

sys.dont_write_bytecode = True

# ---------------------------------------------------------------- what is built (every download: fixed https address, fixed SHA-256)
# OpenSSL 3.5 is the long-term-support line in support today (supported to 2030-04-08); 4.0 and 4.1 are short-lived releases.
OPENSSL_VERSION = "3.5.9"
OPENSSL_URL = "https://github.com/openssl/openssl/releases/download/openssl-3.5.9/openssl-3.5.9.tar.gz"
OPENSSL_SHA = "603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a"
OPENSSL_FOLDER = "openssl-" + OPENSSL_VERSION
OPENSSL_ARCHIVE_NAME = OPENSSL_FOLDER + ".tar.gz"
OPENSSL_VIRTUAL_PREFIX = "/opt/flayer-helper-openssl"  # recorded in the libraries; nothing is ever installed there
PYTHON_VIRTUAL_PREFIX = "/opt/flayer-helper-python"  # recorded in libpython and the sysconfig data; nothing is ever installed there
OPENSSL_CONFIG_DIR = "/private/etc/ssl"  # macOS's own certificate folder: the default place a program without certifi looks in
OPENSSL_OPTIONS = ["darwin64-arm64-cc", "--prefix=" + OPENSSL_VIRTUAL_PREFIX, "--openssldir=" + OPENSSL_CONFIG_DIR, "--libdir=lib",
                   "shared", "no-legacy", "no-engine", "no-tests", "no-docs"]
PYTHON_VERSION = "3.13.18"
PYTHON_SERIES = "3.13"
PYTHON_URL = "https://www.python.org/ftp/python/3.13.18/Python-3.13.18.tgz"
PYTHON_SHA = "99dbc847fb6a3fb26358370fb4c591215864116ebb584f2b89ab0b74c51dfa2a"
PYTHON_FOLDER = "Python-" + PYTHON_VERSION
PYTHON_ARCHIVE_NAME = PYTHON_FOLDER + ".tgz"
SOURCE_DATE_EPOCH = "1767225600"  # fixed, 2026-01-01; the build must not depend on the day it runs
MANIFEST_NAME = "python-runtime.json"
LICENSE_FOLDER = "python-licenses"
OPENSSL_LICENSE_NAME = "OpenSSL-" + OPENSSL_VERSION + "-LICENSE.txt"
PYTHON_LICENSE_NAME = "Python-PSF-LICENSE.txt"  # the name scripts/package-flayer.py expects
# Modules that must import (the helpers and PyInstaller need them), and modules whose state is recorded.
REQUIRED_MODULES = ["ssl", "hashlib", "sqlite3", "zlib", "ctypes"]
CHECKED_MODULES = ["ssl", "hashlib", "sqlite3", "zlib", "bz2", "ctypes", "lzma", "curses", "readline"]
PYTHON_NOTICES_NAME = "Python-bundled-components-NOTICES.txt"
# CPython links these copies statically into libpython (expat, libmpdec, mimalloc: Doc/license.rst of the source; HACL*: the MIT notice in the
# header of its sources, which the source tree has no licence file for). Each needs its notice to travel with the helpers.
NOTICE_SECTIONS = ["expat", "libmpdec", "mimalloc"]
NOTICE_EXPECTED = {"expat": "Copyright (c) 1998, 1999, 2000 Thai Open Source Software Center", "libmpdec": "Stefan Krah",
                   "mimalloc": "Microsoft Corporation, Daan Leijen", "HACL*": "INRIA, CMU and Microsoft Corporation"}
# Folders of other installations: no load command of any file may point into them, and no file may contain the build folders.
FOREIGN_FOLDERS = ("/opt/homebrew", "/usr/local", "/Library/Frameworks/")
REMOVED_VARIABLES = ["PKG_CONFIG_PATH", "PKG_CONFIG_LIBDIR", "CMAKE_PREFIX_PATH", "CPATH", "LIBRARY_PATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH",
                     "DYLD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH", "DYLD_FRAMEWORK_PATH", "LDFLAGS", "CPPFLAGS", "CFLAGS", "CXXFLAGS", "OBJC_INCLUDE_PATH",
                     "CC", "CXX", "SDKROOT", "PYTHONPATH", "PYTHONHOME", "PYTHONSTARTUP", "VIRTUAL_ENV", "OPENSSL_CONF", "SSL_CERT_FILE", "SSL_CERT_DIR"]
SYSTEM_PATH = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
MAXIMUM_JOBS = 4  # other builds run on the same machine


class BuildError(Exception):
    pass


def sha(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def _load_sibling(name, filename):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).resolve().parent / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def macho_audit():
    return _load_sibling("flayer_macho_audit_helper_python", "macho_audit.py")


# ---------------------------------------------------------------- pure checks (each returns a list of problems)
def check_driver_python(executable):
    """The Python that runs this script is only a driver, but it must not be a Homebrew Python (nothing is read from there)."""
    resolved = str(Path(executable).resolve())
    return ["the Python that runs this script lives in " + resolved for prefix in ("/opt/homebrew", "/usr/local/Cellar", "/usr/local/opt") if resolved.startswith(prefix)]


def sdk_flags(sdk):
    """-isysroot makes clang and ld search the SDK instead of the default places, among them /usr/local/include and /usr/local/lib (without
    a sysroot Apple clang adds both; a header or static library found there would leave no load command to show it)."""
    return "-isysroot " + str(sdk)


def build_environment(base, extra_paths, target, sdk=None):
    """The environment of every build command: the caller's without what can steer a compiler, linker, configure or Python to another
    installation, with only the build's own folders and the system folders on PATH. `sdk` (the Command Line Tools SDK) is passed to the
    compiler, the preprocessor and the linker as the sysroot."""
    env = dict(base)
    for variable in REMOVED_VARIABLES:
        env.pop(variable, None)
    for variable in [x for x in env if x.startswith(("PIP_", "PYTHON"))]:
        env.pop(variable)
    env["PATH"] = ":".join([*(str(x) for x in extra_paths), *SYSTEM_PATH])
    env["MACOSX_DEPLOYMENT_TARGET"] = target
    env["SOURCE_DATE_EPOCH"] = SOURCE_DATE_EPOCH
    env["CC"] = "/usr/bin/clang"
    env["CXX"] = "/usr/bin/clang++"
    if sdk:
        env["SDKROOT"] = str(sdk)
        for variable in ("CFLAGS", "CPPFLAGS", "LDFLAGS"):
            env[variable] = sdk_flags(sdk)
    return env


def sdk_path():
    """The SDK of the Command Line Tools (or of the selected Xcode), asked with a clean environment."""
    output, status = capture(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"], {"PATH": ":".join(SYSTEM_PATH)})
    if status or not output.startswith("/") or not Path(output).is_dir():
        raise BuildError("xcrun found no macOS SDK: " + output[:200])
    return Path(output)


def check_sysroot_logs(logs, sdk):
    """Every compile of the build must have run with the sysroot: each build log has to show -isysroot <sdk>. Returns a list of problems."""
    problems = []
    for log in logs:
        text = Path(log).read_text(errors="replace")
        if "-isysroot " + str(sdk) not in text:
            problems.append(Path(log).name + " shows no -isysroot " + str(sdk) + " (the compiler would search /usr/local)")
    return problems


def check_load_info(name, info, folders):
    """`info` is macho_audit.parse_load_commands output. No dependency, install name or run path may point into another installation
    (Homebrew, /usr/local, a Python framework) or into one of the folders of this build that are given in `folders`."""
    problems = []
    candidates = [x for x, _weak in info.get("deps", [])] + list(info.get("rpaths", [])) + ([info["id"]] if info.get("id") else [])
    for path in candidates:
        if path.startswith(FOREIGN_FOLDERS):
            problems.append(name + " refers to " + path + " (another installation)")
        elif any(path.startswith(folder) for folder in folders):
            problems.append(name + " refers to " + path + " (a folder of this build)")
    return problems


def check_embedded_paths(name, data, folders):
    """Bytes of a file that contain a folder of the build machine (the output folder, the user's home folder)."""
    return [name + " contains the path " + folder + " of the build machine" for folder in sorted({x for x in folders if len(x) >= 8 and x not in ("/", "/Users")})
            if folder.encode("utf-8") in data]


def parse_missing_modules(log):
    """The optional modules the CPython build reports as not built, from the log of `make`.

    The summary of Tools/build/check_extension_modules.py reads:
        The necessary bits to build these optional modules were not found:
        _dbm  _gdbm  _tkinter
        To find the necessary bits, look in configure.ac and config.log.
    A second block lists modules that built but could not be imported ("... were removed because they could not be imported:").
    Returns {"notBuilt": [...], "notImportable": [...]}."""
    found = {"notBuilt": [], "notImportable": []}
    lines = log.splitlines()
    for index, line in enumerate(lines):
        key = None
        if "necessary bits to build these optional modules were not found" in line:
            key = "notBuilt"
        elif "could not be imported" in line and "built successfully" in line:
            key = "notImportable"
        if key:
            for follower in lines[index + 1:]:
                if not follower.strip() or follower.startswith(("To find", "Following", "The necessary")):
                    break
                found[key] += follower.split()
    return {key: sorted(set(value)) for key, value in found.items()}


def required_module_problems(results):
    """`results` is {module: {"ok": bool, ...}}: every required module must have imported."""
    return [module + " does not import in the built interpreter" for module in REQUIRED_MODULES if not results.get(module, {}).get("ok")]


def rst_section(text, title):
    """The body of the section `title` of Doc/license.rst (a title line underlined with dashes), up to the next title. None if absent."""
    lines = text.splitlines()
    for index in range(len(lines) - 1):
        if lines[index].strip() == title and re.fullmatch(r"-{3,}", lines[index + 1].strip()):
            body = []
            for follower in range(index + 2, len(lines)):
                if follower + 1 < len(lines) and lines[follower].strip() and re.fullmatch(r"-{3,}", lines[follower + 1].strip()):
                    break
                body.append(lines[follower])
            return "\n".join(body).strip("\n")
    return None


def hacl_notice(header):
    """The licence comment at the top of a HACL* source file, without the comment characters."""
    found = re.match(r"/\*(.*?)\*/", header, re.S)
    if not found:
        return None
    return "\n".join(re.sub(r"^\s*\*? ?", "", line) for line in found.group(1).strip().splitlines()).strip()


def bundled_notices(python_source):
    """One text with the notices of the components CPython links statically: expat (COPYING and its section of Doc/license.rst), libmpdec,
    mimalloc and HACL*. Every part is checked for the copyright line it must carry."""
    rst = (python_source / "Doc" / "license.rst").read_text(encoding="utf-8", errors="replace")
    parts = ["Notices of the components that are linked statically into the CPython " + PYTHON_VERSION + " library of the helper applications.\n"
             "The text of each is taken from the CPython source archive (Doc/license.rst, Modules/expat/COPYING, the header of Modules/_hacl).\n"
             "The CPython licence itself is in Python-PSF-LICENSE.txt, the OpenSSL licence in OpenSSL-" + OPENSSL_VERSION + "-LICENSE.txt.\n"]
    for title in NOTICE_SECTIONS:
        section = rst_section(rst, title)
        if not section:
            raise BuildError("Doc/license.rst of CPython has no section " + title)
        parts.append("=" * 72 + "\n" + title + " (Doc/license.rst)\n" + "=" * 72 + "\n" + section + "\n")
    parts.append("=" * 72 + "\nexpat (Modules/expat/COPYING)\n" + "=" * 72 + "\n" + (python_source / "Modules" / "expat" / "COPYING").read_text(encoding="utf-8", errors="replace").strip() + "\n")
    hacl = hacl_notice((python_source / "Modules" / "_hacl" / "Hacl_Hash_SHA2.c").read_text(encoding="utf-8", errors="replace"))
    if not hacl:
        raise BuildError("the HACL* sources carry no licence comment")
    parts.append("=" * 72 + "\nHACL* (header of Modules/_hacl/Hacl_Hash_SHA2.c)\n" + "=" * 72 + "\n" + hacl + "\n")
    text = "\n".join(parts)
    for component, expected in NOTICE_EXPECTED.items():
        if expected not in text:
            raise BuildError("the notices of " + component + " lack the line " + expected)
    return text


# ---------------------------------------------------------------- download and unpack
def download(url, folder, name, expected):
    """Downloads into `folder` (a new, empty folder of its own) with the system's curl (https only, system trust) and checks the SHA-256."""
    folder.mkdir(parents=True, exist_ok=False)
    path = folder / name
    subprocess.run(["/usr/bin/curl", "--fail", "--location", "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "15",
                    "--max-time", "1500", "--retry", "3", "--silent", "--show-error", "--output", str(path), url], check=True, timeout=1700)
    if sha(path) != expected:
        path.unlink()
        raise BuildError("the downloaded " + name + " does not match its fixed SHA-256")
    return path


def stage_archive(supplied, folder, name, url, expected):
    """The archive in a folder of its own, checked before it is used. A supplied file is checked, copied and the copy is checked again."""
    if supplied:
        if sha(supplied) != expected:
            raise BuildError(str(supplied) + " does not match the fixed SHA-256 of " + name)
        folder.mkdir(parents=True, exist_ok=False)
        path = folder / name
        shutil.copy2(supplied, path)
        if sha(path) != expected:
            path.unlink()
            raise BuildError("the copy of " + name + " does not match its fixed SHA-256")
        return path
    return download(url, folder, name, expected)


def extract(archive, destination):
    """Extracts with the `data` filter: no absolute path, no `..`, no link that leaves the folder. Only after the checksum matched."""
    with tarfile.open(archive) as content:
        content.extractall(destination, filter="data")


# ---------------------------------------------------------------- running things
def run(command, cwd, env, log, append=False):
    with open(log, "a" if append else "w") as output:
        output.write("$ " + " ".join(str(x) for x in command) + "\n")
        output.flush()
        result = subprocess.run([str(x) for x in command], cwd=cwd, env=env, stdout=output, stderr=subprocess.STDOUT)
    if result.returncode:
        raise BuildError(Path(str(command[0])).name + " failed with status " + str(result.returncode) + "; see " + str(log))


def capture(command, env=None):
    result = subprocess.run([str(x) for x in command], capture_output=True, text=True, env=env)
    return (result.stdout + result.stderr).strip(), result.returncode


def load_info(path):
    return macho_audit().parse_load_commands(subprocess.check_output(["/usr/bin/otool", "-l", str(path)], text=True))


def is_macho(path):
    return path.is_file() and not path.is_symlink() and macho_audit().macho_arch(path.read_bytes()[:8]) is not None


def mach_files(root):
    return sorted(x for x in Path(root).rglob("*") if is_macho(x))


def change_rpaths(path, remove_absolute, add, log, env):
    """Replaces absolute run paths of one file by `add`, and signs it again (install_name_tool invalidates the signature)."""
    for rpath in load_info(path)["rpaths"]:
        if remove_absolute and rpath.startswith("/"):
            run(["/usr/bin/install_name_tool", "-delete_rpath", rpath, path], None, env, log, append=True)
    if add and add not in load_info(path)["rpaths"]:
        run(["/usr/bin/install_name_tool", "-add_rpath", add, path], None, env, log, append=True)
    run(["/usr/bin/codesign", "--force", "--sign", "-", path], None, env, log, append=True)


# ---------------------------------------------------------------- the builds
def build_openssl(root, source, jobs, env, logs):
    """OpenSSL into <root>/openssl-root (DESTDIR) under the virtual prefix; returns the folder that holds lib/ and include/."""
    run(["/usr/bin/perl", "./Configure", *OPENSSL_OPTIONS], source, env, logs / "10 openssl configure.log")
    run(["/usr/bin/make", "-j", str(jobs), "build_libs"], source, env, logs / "11 openssl build.log")
    staging = root / "openssl-root"
    run(["/usr/bin/make", "DESTDIR=" + str(staging), "install_dev", "install_runtime_libs"], source, env, logs / "12 openssl install.log")
    prefix = staging / OPENSSL_VIRTUAL_PREFIX.lstrip("/")
    lib = prefix / "lib"
    for name in ("libcrypto.3.dylib", "libssl.3.dylib"):
        if not (lib / name).is_file():
            raise BuildError("the OpenSSL install has no " + name + "; see " + str(logs / "12 openssl install.log"))
    log = logs / "13 openssl install names.log"
    run(["/usr/bin/install_name_tool", "-id", "@rpath/libcrypto.3.dylib", lib / "libcrypto.3.dylib"], None, env, log)
    run(["/usr/bin/install_name_tool", "-id", "@rpath/libssl.3.dylib", "-change", OPENSSL_VIRTUAL_PREFIX + "/lib/libcrypto.3.dylib",
         "@rpath/libcrypto.3.dylib", lib / "libssl.3.dylib"], None, env, log, append=True)
    for name in ("libcrypto.3.dylib", "libssl.3.dylib"):
        run(["/usr/bin/codesign", "--force", "--sign", "-", lib / name], None, env, log, append=True)
    return prefix


def python_configure_options(prefix, openssl_prefix):
    return ["--prefix=" + str(prefix), "--enable-shared", "--with-openssl=" + str(openssl_prefix), "--with-openssl-rpath=auto"]


def build_python(root, source, jobs, env, logs, openssl_prefix):
    """CPython into <root>/python-root (DESTDIR) under the virtual prefix. Returns (configure options, the folder that holds bin/ and lib/)."""
    options = python_configure_options(PYTHON_VIRTUAL_PREFIX, openssl_prefix)
    run(["./configure", *options], source, env, logs / "20 python configure.log")
    run(["/usr/bin/make", "-j", str(jobs)], source, env, logs / "21 python build.log")
    staging = root / "python-root"
    run(["/usr/bin/make", "install", "DESTDIR=" + str(staging)], source, env, logs / "22 python install.log")
    return options, staging / PYTHON_VIRTUAL_PREFIX.lstrip("/")


def relocate_python(prefix, env, logs):
    """The install names of libpython and of the programs that load it name the virtual prefix, where nothing is installed: libpython gets
    @rpath/libpython and the programs load it from the lib folder next to their bin folder."""
    lib = prefix / "lib"
    name = "libpython" + PYTHON_SERIES + ".dylib"
    old = PYTHON_VIRTUAL_PREFIX + "/lib/" + name
    log = logs / "29 install names.log"
    run(["/usr/bin/install_name_tool", "-id", "@rpath/" + name, lib / name], None, env, log)
    for file in mach_files(prefix / "bin"):
        if any(dep == old for dep, _weak in load_info(file)["deps"]):
            run(["/usr/bin/install_name_tool", "-change", old, "@executable_path/../lib/" + name, file], None, env, log, append=True)
    for file in [lib / name, *mach_files(prefix / "bin")]:
        run(["/usr/bin/codesign", "--force", "--sign", "-", file], None, env, log, append=True)


def finish_python(prefix, openssl_prefix, env, logs):
    """OpenSSL's two libraries next to libpython, and the run path of the OpenSSL modules by place instead of by build folder."""
    lib = prefix / "lib"
    for name in ("libcrypto.3.dylib", "libssl.3.dylib"):
        shutil.copy2(openssl_prefix / "lib" / name, lib / name)
    dynload = lib / ("python" + PYTHON_SERIES) / "lib-dynload"
    modules = sorted([*dynload.glob("_ssl.*.so"), *dynload.glob("_hashlib.*.so")])
    if len(modules) != 2:
        raise BuildError("the build has no _ssl and _hashlib extension modules (found: " + ", ".join(x.name for x in modules) + "); see " + str(logs / "21 python build.log"))
    log = logs / "30 rpaths.log"
    for module in modules:
        change_rpaths(module, True, "@loader_path/../..", log, env)
    change_rpaths(lib / "libssl.3.dylib", False, "@loader_path", log, env)
    # The linker's debug map (one entry per object file) holds the absolute path of every object file of the build; the frozen helpers
    # would carry it. strip -S removes it (it keeps every symbol the dynamic linker needs); the files are signed again.
    log = logs / "31 strip.log"
    for file in mach_files(prefix):
        run(["/usr/bin/strip", "-S", file], None, env, log, append=True)
        run(["/usr/bin/codesign", "--force", "--sign", "-", file], None, env, log, append=True)


SCRUBBED_NAMES = ("_sysconfigdata*.py", "Makefile*", "*.pc", "*-config", "Setup*", "config.c*")


def scrub_text(prefix, folders, replacement="/opt/flayer-helper-build"):
    """Removes the folders of this machine from the text files of the install that record the build (sysconfig data, Makefile,
    *-config scripts, pkg-config files). The frozen helpers carry the sysconfig data, so the folder must not stay in it. Scripts with a
    `#!` line (pip, pydoc) are left alone: their interpreter path must keep working. Returns the number of files changed."""
    changed = 0
    for path in sorted({x for pattern in SCRUBBED_NAMES for x in Path(prefix).rglob(pattern)}):
        if not path.is_file() or path.is_symlink() or "__pycache__" in path.parts:
            continue
        data = path.read_bytes()
        if b"\0" in data[:4096] or data.startswith(b"#!"):
            continue
        text = data.decode("utf-8", errors="surrogateescape")
        new = text
        for folder in sorted(folders, key=len, reverse=True):
            new = new.replace(folder, replacement)
        if new != text:
            path.write_bytes(new.encode("utf-8", errors="surrogateescape"))
            changed += 1
    return changed


def module_checks(python, env):
    """Imports each checked module in the built interpreter (isolated mode) and records the result and, for ssl, the OpenSSL it loaded."""
    code = ("import importlib,json,sys\nresults={}\n"
            "for name in " + repr(CHECKED_MODULES) + ":\n"
            "    try:\n        m=importlib.import_module(name);results[name]={'ok':True}\n"
            "    except Exception as e:\n        results[name]={'ok':False,'error':type(e).__name__+': '+str(e)}\n"
            "if results['ssl']['ok']:\n"
            "    import ssl,hashlib\n"
            "    results['ssl']['openssl']=ssl.OPENSSL_VERSION\n"
            "    results['ssl']['file']=sys.modules['_ssl'].__file__.replace(sys.prefix,'<prefix>')\n"
            "    results['hashlib']['sha256']=hashlib.sha256(b'abc').hexdigest()\n"
            "print(json.dumps(results))\n")
    output, status = capture([python, "-I", "-c", code], env)
    if status:
        raise BuildError("the module check failed: " + output[:500])
    return json.loads(output.splitlines()[-1])


def tool_line(command, env):
    output, _status = capture(command, env)
    return output.splitlines()[0] if output else ""


def build_manifest(options, openssl_options, target, missing, checks, tools, extension_problems):
    return {
        "scope": "CPython and OpenSSL built by the project for freezing the helper applications; the Command Line Tools compiler only; nothing read from Homebrew",
        "openssl": {"version": OPENSSL_VERSION, "supportLine": "3.5 (long-term support, supported to 2030-04-08)", "url": OPENSSL_URL, "sha256": OPENSSL_SHA,
                    "licence": "Apache-2.0", "configureOptions": openssl_options, "virtualPrefix": OPENSSL_VIRTUAL_PREFIX, "openssldir": OPENSSL_CONFIG_DIR,
                    "reportedByInterpreter": checks.get("ssl", {}).get("openssl")},
        "cpython": {"version": PYTHON_VERSION, "url": PYTHON_URL, "sha256": PYTHON_SHA, "licence": "PSF-2.0; the statically linked expat, libmpdec, mimalloc and HACL* keep their own notices in " + PYTHON_NOTICES_NAME,
                    "bundledComponentNotices": PYTHON_NOTICES_NAME, "configureOptions": options},
        "deploymentTarget": target, "architecture": "arm64", "sourceDateEpoch": SOURCE_DATE_EPOCH,
        "missingOptionalModules": missing, "moduleChecks": checks, "buildTools": tools, "machOProblems": extension_problems,
        "bitReproducible": False,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--output", type=Path, required=True, help="new folder that receives downloads, sources, the build and the result (must not exist)")
    parser.add_argument("--deployment-target", default="15.0", help="minimum macOS of every file built here (default 15.0)")
    parser.add_argument("--jobs", type=int, default=MAXIMUM_JOBS, help="parallel build jobs, 1.." + str(MAXIMUM_JOBS))
    parser.add_argument("--openssl-archive", type=Path, help="reuse an existing official OpenSSL archive after the fixed SHA-256 check")
    parser.add_argument("--python-archive", type=Path, help="reuse an existing official CPython archive after the fixed SHA-256 check")
    args = parser.parse_args()
    if sys.platform != "darwin" or platform.machine() != "arm64" or sys.version_info < (3, 12):
        parser.error("requires Apple Silicon macOS and Python >=3.12 to drive the build")
    if not 1 <= args.jobs <= MAXIMUM_JOBS:
        parser.error("--jobs must be 1.." + str(MAXIMUM_JOBS))
    if not re.fullmatch(r"\d+\.\d+(\.\d+)?", args.deployment_target):
        parser.error("--deployment-target must look like 15.0")
    if "PLACEHOLDER" in OPENSSL_SHA + PYTHON_SHA:
        parser.error("the fixed SHA-256 values of this script are not filled in")
    problems = check_driver_python(sys.executable)
    if problems:
        parser.error(problems[0])
    root = args.output.expanduser().absolute()
    root.mkdir(parents=False, exist_ok=False)
    root = root.resolve()
    logs = root / "logs"
    logs.mkdir()
    sources = root / "src"
    sources.mkdir()
    sdk = sdk_path()
    env = build_environment(os.environ, [], args.deployment_target, sdk)

    openssl_archive = stage_archive(args.openssl_archive.expanduser().resolve() if args.openssl_archive else None, root / "downloads" / "openssl",
                                    OPENSSL_ARCHIVE_NAME, OPENSSL_URL, OPENSSL_SHA)
    python_archive = stage_archive(args.python_archive.expanduser().resolve() if args.python_archive else None, root / "downloads" / "python",
                                   PYTHON_ARCHIVE_NAME, PYTHON_URL, PYTHON_SHA)
    extract(openssl_archive, sources)
    extract(python_archive, sources)
    openssl_source, python_source = sources / OPENSSL_FOLDER, sources / PYTHON_FOLDER
    for folder in (openssl_source, python_source):
        if not folder.is_dir():
            raise BuildError("the archive did not unpack to " + folder.name)

    openssl_prefix = build_openssl(root, openssl_source, args.jobs, env, logs)
    python_env = build_environment(os.environ, [], args.deployment_target, sdk)
    options, prefix = build_python(root, python_source, args.jobs, python_env, logs, openssl_prefix)
    python = prefix / "bin" / ("python" + PYTHON_SERIES)
    if not python.is_file():
        raise BuildError("the build produced no " + str(python.relative_to(root)) + "; see logs/22 python install.log")
    relocate_python(prefix, python_env, logs)
    finish_python(prefix, openssl_prefix, python_env, logs)

    homes = {str(Path.home()), os.path.expanduser("~")}
    folders = sorted({str(root), str(args.output.expanduser().absolute()), *homes}, key=len, reverse=True)
    scrubbed = scrub_text(prefix, folders)
    scrubbed_openssl = scrub_text(openssl_prefix, folders)

    checks = module_checks(python, python_env)
    failed = required_module_problems(checks)
    if failed:
        raise BuildError("the built interpreter is unusable: " + "; ".join(failed))
    sysroot_problems = check_sysroot_logs([logs / "11 openssl build.log", logs / "21 python build.log"], sdk)
    if sysroot_problems:
        raise BuildError("; ".join(sysroot_problems))
    missing = parse_missing_modules((logs / "21 python build.log").read_text(errors="replace"))

    audit = macho_audit()
    mach_problems = []
    build_folders = [str(root) + "/" + x for x in ("downloads", "src", "openssl-root", "python-root", "logs")] + [OPENSSL_VIRTUAL_PREFIX, PYTHON_VIRTUAL_PREFIX]
    for file in [*mach_files(prefix), *mach_files(openssl_prefix / "lib")]:
        info = load_info(file)
        archs = capture(["/usr/bin/lipo", "-archs", file])[0].split()
        mach_problems += audit.check_slice(file.name, "arm64" if archs == ["arm64"] else "+".join(archs) or "unknown", info["minos"], args.deployment_target)
        # no load command may name a folder of this build or one of the two virtual prefixes (where nothing is installed)
        mach_problems += check_load_info(file.name, info, build_folders)
        # the frozen helpers carry these files: no folder of this machine may be inside them (debug map, __FILE__ strings, recorded paths)
        mach_problems += check_embedded_paths(file.name, file.read_bytes(), folders)
    if mach_problems:
        raise BuildError("the result has Mach-O problems:\n  " + "\n  ".join(mach_problems))

    licence_folder = root / LICENSE_FOLDER
    licence_folder.mkdir()
    shutil.copy2(openssl_source / "LICENSE.txt", licence_folder / OPENSSL_LICENSE_NAME)
    shutil.copy2(python_source / "LICENSE", licence_folder / PYTHON_LICENSE_NAME)
    (licence_folder / PYTHON_NOTICES_NAME).write_text(bundled_notices(python_source), encoding="utf-8")
    for name, expected in ((OPENSSL_LICENSE_NAME, "Apache License"), (PYTHON_LICENSE_NAME, "PYTHON SOFTWARE FOUNDATION LICENSE")):
        if expected not in (licence_folder / name).read_text(errors="replace"):
            raise BuildError(name + " is not the expected licence text")

    tools = {"clang": tool_line(["/usr/bin/clang", "--version"], env), "sdk": tool_line(["/usr/bin/xcrun", "--show-sdk-version"], env),
             "make": tool_line(["/usr/bin/make", "--version"], env), "perl": tool_line(["/usr/bin/perl", "-e", "print $^V"], env)}
    manifest = build_manifest(options, OPENSSL_OPTIONS, args.deployment_target, missing, checks, tools, mach_problems)
    manifest["redactedTextFiles"] = {"python": scrubbed, "openssl": scrubbed_openssl}
    manifest["configureOptions"] = [x.replace(str(root), "<build>") for x in options]
    manifest["cpython"]["configureOptions"] = manifest["configureOptions"]
    manifest["cpython"]["virtualPrefix"] = PYTHON_VIRTUAL_PREFIX
    manifest["sdkSysroot"] = "-isysroot " + str(sdk) + " in CFLAGS, CPPFLAGS and LDFLAGS of every compile (no search of /usr/local)"
    manifest["interpreter"] = python.relative_to(root).as_posix()
    del manifest["configureOptions"]
    (root / MANIFEST_NAME).write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({"python": str(python), "manifest": str(root / MANIFEST_NAME), "licenses": str(licence_folder)}, ensure_ascii=False))


if __name__ == "__main__":
    main()
