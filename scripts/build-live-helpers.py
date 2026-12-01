#!/usr/bin/env python3
"""Build the console-enabled nested helper apps (FlayerYTDLP.app, FlayerStreamlink.app) with stable runtime paths on macOS.

Usage: python3 -I scripts/build-live-helpers.py --output '/absolute/folder' [--deployment-target 15.0] [--jobs 4]
           [--openssl-archive FILE] [--python-archive FILE]
The helpers are frozen with PyInstaller on a CPython that the project builds itself (scripts/build-helper-python.py: the newest 3.13.x
against the newest OpenSSL of the long-term-support line, arm64, the deployment target below, the Command Line Tools compiler only).
Nothing is read from Homebrew or from a python.org installation, and nothing is installed globally. The Python modules come from PyPI at the
versions pinned with == in scripts/live-helper-requirements.txt (network access needed).
Result: <output>/dist with the two applications, the folder licenses and "00 Build manifest.json" (scripts/package-flayer.py --live-helpers
<output>/dist). <output>/python-build holds the interpreter and its own manifest (python-runtime.json). A finished <output>/python-build is reused.
The last line printed is JSON with the dist folder and the manifest.
"""
import argparse
import importlib.util
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True

ROOT = pathlib.Path(__file__).resolve().parent.parent
REQUIREMENTS = ROOT / "scripts" / "live-helper-requirements.txt"
SYSTEM_PATH = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
# Folders no load command of a finished file may name: other installations of Python and Homebrew, and the build folders.
FOREIGN_FOLDERS = ("/opt/homebrew", "/usr/local", "/Library/Frameworks/")
RECIPES = [("streamlink", "FlayerStreamlink.app", "streamlink_cli.main", "main", ["streamlink", "streamlink_cli", "certifi"]),
           ("yt-dlp", "FlayerYTDLP.app", "yt_dlp", "main", ["yt_dlp", "yt_dlp_ejs", "certifi"])]
SPEC = '''from PyInstaller.utils.hooks import collect_all
parts=[collect_all(x) for x in {packages}]
a=Analysis([{entry}],pathex=[],binaries=sum((x[1] for x in parts),[]),datas=sum((x[0] for x in parts),[]),hiddenimports=sum((x[2] for x in parts),[]),optimize=0)
pyz=PYZ(a.pure)
exe=EXE(pyz,a.scripts,[],exclude_binaries=True,name={name},console=True,argv_emulation=False,upx=False)
coll=COLLECT(exe,a.binaries,a.datas,name={name},upx=False)
app=BUNDLE(coll,name={bundle},bundle_identifier={identifier},info_plist={{'LSUIElement':True}})
'''
LICENSE_COLLECTOR = '''import importlib.metadata as m,pathlib,shutil,sys
out=pathlib.Path(sys.argv[1])
for d in m.distributions():
 target=out/(d.metadata['Name']+'-'+d.version)
 for f in d.files or []:
  if any(x in str(f).lower() for x in ['license','copying','notice','copyright']):
   source=pathlib.Path(d.locate_file(f))
   if source.is_file() and '__pycache__' not in source.parts and source.suffix!='.pyc':
    dest=target/str(f).replace('../','parent/');dest.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(source,dest)
'''
# What each helper prints in its debug header about the OpenSSL it loaded; the command makes it print the header without doing anything else.
OPENSSL_PROBES = {"yt-dlp": ["-v", "--ignore-config", "--no-cache-dir"], "streamlink": ["--loglevel", "debug", "--no-config"]}


def parse_requirements(text):
    """{normalised name: version} of a requirements file in which every line is `name==version` (a line without == is a fault)."""
    pins = {}
    for number, raw in enumerate(text.splitlines(), 1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        found = re.fullmatch(r"([A-Za-z0-9][A-Za-z0-9._-]*)==([A-Za-z0-9][A-Za-z0-9.!+_-]*)", line)
        if not found:
            raise ValueError("line " + str(number) + " of the requirements is not name==version: " + raw)
        pins[re.sub(r"[-_.]+", "-", found.group(1)).lower()] = found.group(2)
    return pins


def parse_openssl_version(output):
    """The OpenSSL version string in a helper's debug output ("OpenSSL 3.5.9 7 Apr 2026" or "OpenSSL: OpenSSL 3.5.9 ..."), None if absent."""
    found = re.search(r"OpenSSL (\d+\.\d+\.\d+[^\s,;)]*(?: [0-9]{1,2} [A-Z][a-z]{2} [0-9]{4})?)", output)
    return "OpenSSL " + found.group(1) if found else None


def stale_interpreter_problems(recorded, builder, target):
    """A finished python-build is reused only when its manifest names the OpenSSL and CPython (version and SHA-256) and the deployment target
    that scripts/build-helper-python.py builds now. `builder` is that script as a module."""
    expected = {("openssl", "version"): builder.OPENSSL_VERSION, ("openssl", "sha256"): builder.OPENSSL_SHA,
                ("cpython", "version"): builder.PYTHON_VERSION, ("cpython", "sha256"): builder.PYTHON_SHA}
    problems = [section + "." + key + " is " + str(recorded.get(section, {}).get(key)) + ", the script builds " + value
                for (section, key), value in expected.items() if recorded.get(section, {}).get(key) != value]
    if recorded.get("deploymentTarget") != target:
        problems.append("deploymentTarget is " + str(recorded.get("deploymentTarget")) + ", this run asks for " + target)
    return problems


def load_sibling(name, filename):
    spec = importlib.util.spec_from_file_location(name, ROOT / "scripts" / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def environment(extra, target, caches=None):
    """PATH is the build's own folders and the system folders; nothing that can steer pip or the compilers to another installation."""
    env = {k: v for k, v in os.environ.items() if not k.startswith(("PIP_", "PYTHON", "DYLD_")) and k not in ("VIRTUAL_ENV", "CPATH", "LIBRARY_PATH", "LDFLAGS", "CPPFLAGS", "CFLAGS")}
    env["PATH"] = ":".join([*(str(x) for x in extra), *SYSTEM_PATH])
    env["MACOSX_DEPLOYMENT_TARGET"] = target
    env["PIP_CONFIG_FILE"] = os.devnull
    env["PIP_DISABLE_PIP_VERSION_CHECK"] = "1"
    if caches:  # pip's and PyInstaller's caches stay in the output folder; nothing is written to the account's cache folders
        env["PIP_CACHE_DIR"] = str(caches / "pip")
        env["PYINSTALLER_CONFIG_DIR"] = str(caches / "pyinstaller")
    return env


def run(args, env, **keywords):
    return subprocess.run([str(x) for x in args], check=True, env=env, **keywords)


def helper_problems(dist, claim, build_folders, audit):
    """Every Mach-O file of the dist folder: arm64, minimum macOS not above `claim`, no load command or run path into another installation
    or a build folder. Returns (problems, number of files)."""
    problems = []
    entries = audit.inventory(dist)
    problems += audit.check_inventory(entries, claim)
    for entry in entries:
        info = audit.parse_load_commands(subprocess.check_output(["/usr/bin/otool", "-l", str(dist / entry["path"])], text=True))
        for path in [x for x, _weak in info["deps"]] + info["rpaths"] + ([info["id"]] if info["id"] else []):
            if path.startswith(FOREIGN_FOLDERS) or any(path.startswith(x) for x in build_folders):
                problems.append(entry["path"] + " refers to " + path)
    return problems, len(entries)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--output", type=pathlib.Path, default=pathlib.Path(".build/live-helpers"))
    parser.add_argument("--deployment-target", default="15.0", help="minimum macOS of the interpreter and of every file built here (default 15.0)")
    parser.add_argument("--jobs", type=int, default=4, help="parallel jobs of the interpreter build, at most 4")
    parser.add_argument("--openssl-archive", type=pathlib.Path, help="official OpenSSL archive you already have (checked against the fixed SHA-256)")
    parser.add_argument("--python-archive", type=pathlib.Path, help="official CPython archive you already have (checked against the fixed SHA-256)")
    args = parser.parse_args()
    out = args.output.expanduser().absolute()
    out.mkdir(parents=True, exist_ok=True)
    out = out.resolve()
    pins = parse_requirements(REQUIREMENTS.read_text(encoding="utf-8"))
    for needed in ("streamlink", "yt-dlp", "yt-dlp-ejs", "pyinstaller", "certifi"):
        if needed not in pins:
            parser.error(needed + " is not pinned in " + str(REQUIREMENTS))

    # 1. the interpreter: built by the project, reused when a finished one is there
    runtime = out / "python-build"
    runtime_manifest = runtime / "python-runtime.json"
    if not runtime_manifest.is_file():
        if runtime.exists():
            parser.error(str(runtime) + " is an unfinished interpreter build; remove it and run again")
        command = [sys.executable, "-I", ROOT / "scripts" / "build-helper-python.py", "--output", runtime, "--deployment-target", args.deployment_target,
                   "--jobs", str(args.jobs)]
        for option, value in (("--openssl-archive", args.openssl_archive), ("--python-archive", args.python_archive)):
            if value:
                command += [option, value.expanduser().resolve()]
        run(command, environment([], args.deployment_target), cwd=out)
    interpreter_manifest = json.loads(runtime_manifest.read_text(encoding="utf-8"))
    stale = stale_interpreter_problems(interpreter_manifest, load_sibling("flayer_helper_python_constants", "build-helper-python.py"), args.deployment_target)
    if stale:
        parser.error(str(runtime) + " is not what scripts/build-helper-python.py builds now:\n  " + "\n  ".join(stale) + "\nmove it away and run again")
    base_python = runtime / interpreter_manifest["interpreter"]

    # 2. the environment with the pinned modules
    venv, dist = out / "venv", out / "dist"
    env = environment([venv / "bin"], args.deployment_target, out / "caches")
    if not (venv / "bin" / "python").exists():
        run([base_python, "-I", "-m", "venv", venv], environment([], args.deployment_target, out / "caches"))
    python = venv / "bin" / "python"
    # --only-binary: nothing is compiled during the install (a source distribution would build with whatever the compiler finds in /usr/local)
    run([python, "-m", "pip", "install", "--only-binary=:all:", "-r", REQUIREMENTS], env)

    # 3. the two applications
    for name, bundle, module, function, packages in RECIPES:
        entry = out / (name + "-entry.py")
        entry.write_text(f'from {module} import {function}\nif __name__ == "__main__": {function}()\n')
        spec = out / (name + ".spec")
        spec.write_text(SPEC.format(packages=repr(packages), entry=repr(str(entry)), name=repr(name), bundle=repr(bundle), identifier=repr("app.flayer.helper." + name)))
        run([venv / "bin" / "pyinstaller", "--noconfirm", "--distpath", dist, "--workpath", out / ("build-" + name), spec], env)

    # 4. licences: the modules' own, the CPython text, the notices of the components CPython links statically (expat, libmpdec, mimalloc, HACL*) and the OpenSSL text
    licenses = dist / "licenses"
    licenses.mkdir(exist_ok=True)
    run([python, "-c", LICENSE_COLLECTOR, licenses], env)
    for text in sorted((runtime / "python-licenses").iterdir()):
        shutil.copy2(text, licenses / text.name)

    # 5. what the finished files say about themselves
    audit = load_sibling("flayer_macho_audit_live_helpers", "macho_audit.py")
    build_folders = [str(out) + "/" + x for x in ("python-build/downloads", "python-build/src", "python-build/openssl-root", "python-build/python-root", "python-build/logs", "venv")]
    build_folders += ["/opt/flayer-helper-python", "/opt/flayer-helper-openssl"]
    problems, files = helper_problems(dist, args.deployment_target, build_folders, audit)
    if problems:
        sys.exit("the helpers have Mach-O problems:\n  " + "\n  ".join(problems))
    reported, openssl = {}, {}
    for name, bundle, *_ in RECIPES:
        executable = dist / bundle / "Contents/MacOS" / name
        reported[name] = subprocess.run([str(executable), "--version"], check=True, capture_output=True, text=True).stdout.strip()
        probe = subprocess.run([str(executable), *OPENSSL_PROBES[name]], capture_output=True, text=True, timeout=120, env={"PATH": "/usr/bin:/bin", "HOME": "/var/empty"})
        openssl[name] = parse_openssl_version(probe.stdout + probe.stderr)
        if not openssl[name]:
            sys.exit(name + " reported no OpenSSL version in its debug header")
        if interpreter_manifest["openssl"]["version"] not in openssl[name]:
            sys.exit(name + " loads " + openssl[name] + ", the interpreter was built with OpenSSL " + interpreter_manifest["openssl"]["version"])
    manifest = {
        "streamlink": pins["streamlink"], "pyinstaller": pins["pyinstaller"], "yt-dlp": pins["yt-dlp"],
        "yt-dlp-ejs": pins["yt-dlp-ejs"], "certifi": pins["certifi"], "pins": pins,
        "pythonBuilder": "CPython " + interpreter_manifest["cpython"]["version"] + " built by scripts/build-helper-python.py",
        "cpython": interpreter_manifest["cpython"], "openssl": interpreter_manifest["openssl"],
        "deploymentTarget": args.deployment_target, "architecture": "arm64", "missingOptionalModules": interpreter_manifest["missingOptionalModules"],
        "moduleChecks": interpreter_manifest["moduleChecks"], "buildTools": interpreter_manifest["buildTools"],
        "reportedVersions": reported, "opensslInFrozenHelpers": openssl, "machOFilesChecked": files,
        "layout": "console EXE plus PyInstaller BUNDLE; stable Resources and Frameworks",
        "sourceURLs": ["https://github.com/streamlink/streamlink/tree/" + pins["streamlink"], "https://github.com/yt-dlp/yt-dlp/tree/" + pins["yt-dlp"]],
        "notarized": False,
    }
    (dist / "00 Build manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({"dist": str(dist), "manifest": str(dist / "00 Build manifest.json")}, ensure_ascii=False))


if __name__ == "__main__":
    main()
