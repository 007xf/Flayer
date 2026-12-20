"""Checks for the moved macOS bundle. The native loader probe opens synthetic local audio only."""
import json
import os
import pathlib
import re
import struct
import subprocess
import wave
import zlib


def helper_environment(scratch):
    """Allowlist; neither the caller's loader/debug variables nor real account settings reach children."""
    home, tmp = scratch / "home", scratch / "tmp"
    home.mkdir(mode=0o700); tmp.mkdir(mode=0o700)
    return {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "TMPDIR": str(tmp) + "/",
            "PATH": "/usr/bin:/bin", "LC_ALL": "C", "FLAYER_BUNDLED_DEPENDENCIES_ONLY": "1"}


def native_load_probe(app, scratch, helper_env):
    # backend capabilities runs ffmpeg/other helper version commands, so NEVER trace that process.
    # backend inspect on a plain local WAV opens libmpv directly; no online resolver or helper.
    sample = scratch / "loader probe.wav"
    with wave.open(str(sample), "wb") as out:
        out.setparams((1, 2, 8000, 0, "NONE", "not compressed"))
        out.writeframes(bytes(4000))
    return subprocess.run([str(app / "Contents/MacOS/Flayer"), "backend", "inspect", "--input", str(sample),
                           "--width", "32", "--height", "32"], env={**helper_env, "DYLD_PRINT_LIBRARIES": "1"},
                          capture_output=True, timeout=45)


def native_gl_load_probe(app, scratch, helper_env):
    # Capabilities opens the OpenGL renderer, unlike inspect's software renderer. Trace that path too,
    # through the existing no-window/no-helpers shade command, so separating the environments cannot mask
    # a renderer-only dependency. Encode one deterministic 16x16 PNG without requiring a host media tool.
    def chunk(kind, payload):
        return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", zlib.crc32(kind + payload))
    sample = scratch / "loader GL probe.png"
    sample.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 16, 16, 8, 2, 0, 0, 0))
                       + chunk(b"IDAT", zlib.compress((b"\0" + b"\x20\x50\xa0" * 16) * 16)) + chunk(b"IEND", b""))
    return subprocess.run([str(app / "Contents/MacOS/Flayer"), "backend", "shade", "--input", str(sample),
                           "--size", "32x32", "--hwdec", "auto", "--frames", "1"],
                          env={**helper_env, "DYLD_PRINT_LIBRARIES": "1"}, capture_output=True, timeout=45)


# The image path (including internal spaces) starts after dyld's UUID, not after its last whitespace.
# Ignore unrelated dyld notices, e.g. "move loaded to delayed: ...".
_IMAGE = re.compile(r"^dyld(?:\[(\d+)\])?:\s+(?:<[-0-9a-fA-F]{36}>\s+|loaded:\s*)(/.*)$")


def _path(path):
    path = pathlib.Path(path).resolve()
    # The writable Data volume is not a system allowlist just because it has a /System/ alias.
    data = pathlib.Path("/System/Volumes/Data")
    if path.is_relative_to(data):
        path = pathlib.Path("/") / path.relative_to(data)
    return path


def _inside(path, root):
    return path == root or root in path.parents


def checked_framework(app, reported):
    if not isinstance(reported, str) or not os.path.isabs(reported):
        raise ValueError("capabilities did not report an absolute native library path")
    native = _path(reported)
    if not _inside(native, _path(app) / "Contents/Frameworks"):
        raise ValueError("capabilities loaded its native library from outside the bundle frameworks")
    return native


def verify_image_loads(text, app, reported_library):
    root = _path(app)
    native = checked_framework(app, reported_library)
    processes = {}
    for line in text.splitlines():
        if match := _IMAGE.match(line):
            processes.setdefault(match[1], set()).add(_path(match[2]))
    required = {_path(root / "Contents/MacOS/Flayer"), native}
    if not any(required.issubset(images) for images in processes.values()):
        raise ValueError("loader trace did not identify both Flayer and its actual bundled native library; no portability proof")
    loaded = set().union(*processes.values())
    system = tuple(map(pathlib.Path, ["/System/Library", "/System/DriverKit", "/System/iOSSupport",
                                       "/System/Cryptexes", "/System/Volumes/Preboot", "/usr/lib", "/Library/Apple",
                                       "/private/preboot"]))
    outside = sorted(path for path in loaded if not _inside(path, root) and not any(_inside(path, prefix) for prefix in system))
    if outside:
        raise ValueError("libraries loaded from outside the bundle and the system: " + ", ".join(map(str, outside[:5])))
    return len(loaded)


def verified_model_count(index, manifest, app, records):
    """Both editions ship the pinned VAD (whisper-cli itself is optional in a development bundle)."""
    resources = app / "Contents/Resources"
    if not _inside(_path(resources), _path(app)):
        raise ValueError("model resources folder points outside the bundle")
    entries = records.model_data_entries(index)
    if not entries:
        raise ValueError("model-data source index lists no files")
    listed = manifest.get("modelData")
    if not isinstance(listed, list) or len(listed) != len(entries) or not all(isinstance(row, dict) for row in listed):
        raise ValueError("dependency manifest must list each bundled model exactly once")
    by_file = {row.get("file"): row for row in listed}
    if len(by_file) != len(listed):
        raise ValueError("duplicate model in dependency manifest")
    licence_folder = pathlib.PurePosixPath("Licenses", records.MODEL_LICENCE_FOLDER)
    paths = [licence_folder / records.MODEL_NOTICE_FILE, licence_folder / "00 Record.json"]
    expected_files = set()
    for entry in entries:
        name, licence = entry["file"], entry["licenceFile"]
        dest = pathlib.PurePosixPath(records.MODEL_DATA_FOLDER, name)
        if any(not value or pathlib.PurePosixPath(value).name != value or value in (".", "..") for value in (name, licence)) or str(dest) != entry["dest"]:
            raise ValueError("invalid model or licence path in the source index")
        paths += [dest, licence_folder / licence]
        full = str(pathlib.PurePosixPath("Contents/Resources") / dest)
        expected_files.add(full)
        required = {"file": full, "bytes": entry["bytes"], "sha256": entry["sha256"], "licence": entry["licence"],
                    "copyright": entry["copyright"], "modified": entry["modified"], "source": entry["source"]["downloadURL"],
                    "licenceSource": entry["source"]["licenceURL"],
                    "licenceFile": str(pathlib.PurePosixPath("Contents/Resources") / licence_folder / licence)}
        if any(type(by_file.get(full, {}).get(key)) is not type(value) or by_file[full][key] != value
               for key, value in required.items()):
            raise ValueError("dependency manifest disagrees with the source model record: " + name)
    if len(expected_files) != len(entries) or expected_files != by_file.keys():
        raise ValueError("model file set differs from the source index")
    for rel in paths:
        if not _inside(_path(resources / rel), _path(resources)):
            raise ValueError("model resource points outside Contents/Resources: " + str(rel))
    problems = records.model_data_bundle_problems(index, resources)
    if problems:
        raise ValueError("; ".join(problems))
    record = resources / licence_folder / "00 Record.json"
    if not record.is_file() or record.stat().st_size > 1024 * 1024 or json.loads(record.read_bytes()) != index:
        raise ValueError("packaged model source/licence record is missing or differs from the source index")
    return len(entries)
