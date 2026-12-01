"""Checks of scripts/package-flayer.py that compare records with what is being packaged. Pure functions: nothing here reads the build
machine, so every rule has a unit test (scripts/tests/test_release_records.py).

* the Homebrew record lists bottles under "formulae" and components that the project builds itself under "sourceBuilt"; the set of
  bundled components must equal both lists together;
* a source-built component must be the one the runtime prefix and its own build manifest describe;
* libmpv must have been built against the runtime prefix that is being packaged;
* the surround data file must be the one third_party/audio-data/index.json pins, with its licence text and its attribution;
* the model data (the bundled VAD model) must be the one third_party/model-data/index.json pins, with its licence text and its attribution;
* the libraries that are bundled must come from the runtime prefix, and the sofalizer filter must be present whatever a record says.
"""
import hashlib
import json
import os
import pathlib
import re

AUDIO_DATA_FOLDER = "AudioData"
AUDIO_LICENCE_FOLDER = "AudioData-SADIE-II"
# The folder the application reads the bundled model from (ModelDataLocator.bundleFolderName) and the folder of its licence material.
MODEL_DATA_FOLDER = "ModelData"
MODEL_LICENCE_FOLDER = "ModelData-Silero-VAD"
MODEL_NOTICE_FILE = "NOTICE-Silero-VAD.txt"
SOURCE_BUILT_ORIGIN = "built from source by scripts/build-ffmpeg.py"
# Filters the bundled ffmpeg must list. The record's "requiredFilters" can add to this list but never remove from it: a record edit cannot
# switch the check off (scripts/build-ffmpeg.py, scripts/fetch-runtime-libraries.py and scripts/verify-portable-bundle.py use this one list).
REQUIRED_FILTERS = ("sofalizer",)
# Required phrases of the surround data attribution (the University of York line is the wording its project page asks for).
ATTRIBUTION_PHRASES = ("This product includes data developed at The Audio Lab, University of York, UK.", "University of York", "Apache License, Version 2.0", "modified copy")


def sha256_file(path):
    return hashlib.sha256(pathlib.Path(path).read_bytes()).hexdigest()


def recorded_names(record):
    """Every component the record describes: bottles and source-built components."""
    return set(record["formulae"]) | set(record.get("sourceBuilt", {}))


def bundled_set_problems(bundled, record):
    """The bundled formulae must be exactly the recorded ones (bottles plus source-built)."""
    recorded = recorded_names(record)
    problems = ["bundled formula without an entry in third_party/homebrew-formulae.json: " + name for name in sorted(set(bundled) - recorded)]
    problems += ["third_party/homebrew-formulae.json lists a formula that is not bundled: " + name for name in sorted(recorded - set(bundled))]
    both = sorted(set(record["formulae"]) & set(record.get("sourceBuilt", {})))
    problems += [name + ": listed both as a bottle and as source-built in third_party/homebrew-formulae.json" for name in both]
    return problems


def source_built_problems(name, bundled_version, bundled_source, entry, runtime_entry, build_manifest, build_manifest_sha256, runtime_checked):
    """Problems of one source-built component. bundled_version/bundled_source are read from the keg (its folder name and its SPDX file);
    runtime_entry is the prefix manifest's entry for it (None for a development build without a prefix); build_manifest is the keg's
    .flayer/build-manifest.json and build_manifest_sha256 the digest of that file."""
    problems = []
    if bundled_version != entry["version"]:
        problems.append("%s: bundled %s, recorded %s" % (name, bundled_version, entry["version"]))
    if not bundled_source:
        problems.append("%s: the package names no source archive (no download location in its SPDX file), so the recorded source %s cannot be compared" % (name, entry["source"]))
    elif entry["source"] != bundled_source:
        problems.append("%s: recorded source %s differs from the package's %s" % (name, entry["source"], bundled_source))
    if not runtime_checked:
        return problems
    if runtime_entry is None:
        return problems + ["%s: not in the runtime prefix" % name]
    if runtime_entry.get("origin") != "source":
        problems.append("%s: the runtime prefix holds a bottle (origin %r), the record says it is built from source" % (name, runtime_entry.get("origin")))
    if runtime_entry.get("bottleSHA256") is not None or runtime_entry.get("bottleTag") is not None:
        problems.append("%s: the runtime prefix names a bottle for a source-built component" % name)
    if runtime_entry.get("version") != entry["version"]:
        problems.append("%s: the runtime prefix holds %s, the record pins %s" % (name, runtime_entry.get("version"), entry["version"]))
    if runtime_entry.get("sourceSHA256") != entry["sourceSHA256"]:
        problems.append("%s: the runtime prefix was built from source %s, the record pins %s" % (name, runtime_entry.get("sourceSHA256"), entry["sourceSHA256"]))
    if runtime_entry.get("sourceBuildManifestSHA256") != build_manifest_sha256:
        problems.append("%s: the build manifest in the keg (%s) is not the one the runtime prefix recorded (%s)" % (name, build_manifest_sha256, runtime_entry.get("sourceBuildManifestSHA256")))
    if build_manifest.get("component") != name or build_manifest.get("version") != entry["version"]:
        problems.append("%s: the build manifest in the keg is for %s %s" % (name, build_manifest.get("component"), build_manifest.get("version")))
    if build_manifest.get("sourceSHA256") != entry["sourceSHA256"]:
        problems.append("%s: the build manifest names source %s, the record pins %s" % (name, build_manifest.get("sourceSHA256"), entry["sourceSHA256"]))
    if build_manifest.get("configureArguments") != entry["configure"]:
        problems.append("%s: the build manifest's configure arguments differ from the record's" % name)
    built = {(x.get("name"), x.get("version"), x.get("sourceSHA256")) for x in build_manifest.get("embedded", [])}
    wanted = {(x["name"], x["version"], x["sourceSHA256"]) for x in entry.get("embedded", [])}
    if built != wanted:
        problems.append("%s: embedded libraries in the build manifest %s differ from the record's %s" % (name, sorted(built), sorted(wanted)))
    return problems


def libmpv_prefix_problems(provenance, prefix_manifest_sha256):
    """libmpv's install names are absolute paths into the prefix it was linked against, and the packager bundles whatever they point at.
    A libmpv built against another prefix would silently bring that prefix's libraries along, so its recorded prefix manifest digest must
    be the digest of the manifest of the prefix being packaged."""
    recorded = (provenance.get("runtimeLibraries") or {}) if isinstance(provenance.get("runtimeLibraries"), dict) else {}
    digest = recorded.get("manifestSHA256")
    if not digest:
        return ["the libmpv build manifest does not record the runtime prefix it was built against (runtimeLibraries.manifestSHA256); rebuild libmpv with scripts/build-patched-mpv.py --runtime-prefix"]
    if digest != prefix_manifest_sha256:
        return ["libmpv was built against a runtime prefix with manifest %s, the prefix being packaged has %s; rebuild libmpv against this prefix" % (digest, prefix_manifest_sha256)]
    return []


def audio_data_entries(index):
    return list(index.get("files", []))


def audio_data_problems(index, folder):
    """Problems of the committed data files and licence texts in third_party/audio-data (folder). An empty list of files is a problem."""
    folder = pathlib.Path(folder)
    entries = audio_data_entries(index)
    if not entries:
        return ["third_party/audio-data/index.json lists no data file"]
    problems = []
    for entry in entries:
        for key, size_key, digest_key in (("file", "bytes", "sha256"), ("licenceFile", "licenceFileBytes", "licenceFileSHA256")):
            path = folder / entry[key]
            if not path.is_file():
                problems.append("third_party/audio-data/%s is missing" % entry[key])
            elif path.stat().st_size != entry[size_key] or sha256_file(path) != entry[digest_key]:
                problems.append("third_party/audio-data/%s differs from its recorded size and SHA-256" % entry[key])
        if entry.get("licence") != "Apache-2.0" or not entry.get("copyright") or not entry.get("modification"):
            problems.append("third_party/audio-data/index.json: %s needs its licence, copyright line and statement of change" % entry.get("file"))
    if not index.get("attribution"):
        problems.append("third_party/audio-data/index.json has no attribution lines")
    else:
        text = "\n".join(index["attribution"])
        problems += ["third_party/audio-data/index.json: the attribution lacks the required text %r" % phrase for phrase in ATTRIBUTION_PHRASES if phrase not in text]
    return problems


def notice_text(index):
    return "\n".join(index["attribution"]) + "\n"


def audio_data_bundle_problems(index, resources):
    """Problems of an assembled bundle (resources = Contents/Resources): every data file in AudioData/ with the recorded digest, and the licence
    text and the attribution next to the other licence texts."""
    resources = pathlib.Path(resources)
    problems = []
    for entry in audio_data_entries(index):
        data = resources / AUDIO_DATA_FOLDER / pathlib.Path(entry["dest"]).name
        if not data.is_file():
            problems.append("the bundle has no %s/%s" % (AUDIO_DATA_FOLDER, data.name))
        elif data.stat().st_size != entry["bytes"] or sha256_file(data) != entry["sha256"]:
            problems.append("%s/%s in the bundle differs from the recorded file" % (AUDIO_DATA_FOLDER, data.name))
        licence = resources / "Licenses" / AUDIO_LICENCE_FOLDER / entry["licenceFile"]
        if not licence.is_file() or sha256_file(licence) != entry["licenceFileSHA256"]:
            problems.append("the bundle lacks the licence text Licenses/%s/%s" % (AUDIO_LICENCE_FOLDER, entry["licenceFile"]))
    notice = resources / "Licenses" / AUDIO_LICENCE_FOLDER / "NOTICE-SADIE-II.txt"
    if not notice.is_file() or notice.read_text(encoding="utf-8") != notice_text(index):
        problems.append("the bundle lacks the attribution Licenses/%s/NOTICE-SADIE-II.txt" % AUDIO_LICENCE_FOLDER)
    return problems


def model_data_entries(index):
    return list(index.get("files", []))


def model_data_problems(index, folder):
    """Problems of the committed model files and licence texts in third_party/model-data (folder). An empty list of files is a problem."""
    folder = pathlib.Path(folder)
    entries = model_data_entries(index)
    if not entries:
        return ["third_party/model-data/index.json lists no model file"]
    problems = []
    for entry in entries:
        for key, size_key, digest_key in (("file", "bytes", "sha256"), ("licenceFile", "licenceFileBytes", "licenceFileSHA256")):
            path = folder / entry[key]
            if not path.is_file():
                problems.append("third_party/model-data/%s is missing" % entry[key])
            elif path.stat().st_size != entry[size_key] or sha256_file(path) != entry[digest_key]:
                problems.append("third_party/model-data/%s differs from its recorded size and SHA-256" % entry[key])
        if pathlib.PurePosixPath(entry.get("dest", "")).parts[:1] != (MODEL_DATA_FOLDER,) or pathlib.PurePosixPath(entry["dest"]).name != entry["file"]:
            problems.append("third_party/model-data/index.json: %s must be copied to %s/ under its own name" % (entry.get("file"), MODEL_DATA_FOLDER))
        if entry.get("licence") != "MIT" or not entry.get("copyright") or not entry.get("modification"):
            problems.append("third_party/model-data/index.json: %s needs its licence, copyright line and statement of change" % entry.get("file"))
    if not index.get("attribution"):
        problems.append("third_party/model-data/index.json has no attribution lines")
    else:
        text = "\n".join(index["attribution"])
        problems += ["third_party/model-data/index.json: the attribution lacks the copyright line %r" % entry["copyright"] for entry in entries if entry.get("copyright") and entry["copyright"] not in text]
    return problems


def model_data_bundle_problems(index, resources):
    """Problems of an assembled bundle (resources = Contents/Resources): every model file in ModelData/ with the recorded digest, and the
    licence text and the attribution in Licenses/ModelData-Silero-VAD/."""
    resources = pathlib.Path(resources)
    problems = []
    licences = resources / "Licenses" / MODEL_LICENCE_FOLDER
    for entry in model_data_entries(index):
        data = resources / MODEL_DATA_FOLDER / pathlib.Path(entry["dest"]).name
        if not data.is_file():
            problems.append("the bundle has no %s/%s" % (MODEL_DATA_FOLDER, data.name))
        elif data.stat().st_size != entry["bytes"] or sha256_file(data) != entry["sha256"]:
            problems.append("%s/%s in the bundle differs from the recorded file" % (MODEL_DATA_FOLDER, data.name))
        licence = licences / entry["licenceFile"]
        if not licence.is_file() or sha256_file(licence) != entry["licenceFileSHA256"]:
            problems.append("the bundle lacks the licence text Licenses/%s/%s" % (MODEL_LICENCE_FOLDER, entry["licenceFile"]))
    notice = licences / MODEL_NOTICE_FILE
    if not index.get("attribution") or not notice.is_file() or notice.read_text(encoding="utf-8") != notice_text(index):
        problems.append("the bundle lacks the attribution Licenses/%s/%s" % (MODEL_LICENCE_FOLDER, MODEL_NOTICE_FILE))
    return problems


def required_filters(*entries):
    """The filters the bundled ffmpeg must list: REQUIRED_FILTERS plus whatever the given record entries add."""
    names = set(REQUIRED_FILTERS)
    for entry in entries:
        names |= set(entry.get("requiredFilters") or [])
    return sorted(names)


def missing_filters(listing, required):
    """Problems of an `ffmpeg -hide_banner -filters` output against the required filter names; an output without any filter line is a problem."""
    names = filter_names(listing)
    if not names:
        return ["no filter list found in the ffmpeg -filters output"]
    return ["ffmpeg -filters does not list %s" % name for name in sorted(set(required) - names)]


def runtime_prefix_path(given, manifest_name="runtime-manifest.json"):
    """The path under which a runtime prefix is used. Its Mach-O files carry the absolute path the prefix was created under, so
    that path is the one to work with: when the manifest names another path than the resolved folder and that path still reaches
    this very folder (the tree was moved and a link was left at the old place), the recorded path is returned, unresolved. In every
    other case the resolved folder is returned, and the verification refuses a prefix whose recorded path no longer leads to it."""
    resolved = pathlib.Path(given).expanduser().resolve()
    try:
        recorded = json.loads((resolved / manifest_name).read_text(encoding="utf-8"))["prefix"]
    except (OSError, ValueError, KeyError, TypeError):
        return resolved
    if not isinstance(recorded, str) or recorded == str(resolved) or not os.path.isabs(recorded):
        return resolved
    try:
        if os.path.isdir(recorded) and os.path.samefile(recorded, resolved):
            return pathlib.Path(recorded)
    except OSError:
        pass
    return resolved


def foreign_dependency(resolved, prefix):
    """True when a dependency that the packager would copy lies outside the runtime prefix (after following links). Used for a release
    build, where every library comes from the one prefix: a libmpv linked against another prefix must not bring that prefix along."""
    resolved, prefix = pathlib.Path(resolved).resolve(), pathlib.Path(prefix).resolve()
    return prefix != resolved and prefix not in resolved.parents


def bundle_ffmpeg_problems(component, source_built):
    """Problems of the ffmpeg entry of a finished bundle's dependency manifest against the record's source-built entry."""
    problems = []
    if not str(component.get("origin", "")).startswith("built from source"):
        problems.append("ffmpeg is recorded as %r, not as built from source" % component.get("origin"))
    if component.get("sourceArchiveSHA256") != source_built["sourceSHA256"] or component.get("version") != source_built["version"]:
        problems.append("the manifest ffmpeg does not match the record")
    if "bottle" not in component or component["bottle"] is not None:
        problems.append("the manifest ffmpeg must say that it has no bottle (bottle: null)")
    return problems


GPL_MARKERS = (b"GNU GENERAL PUBLIC LICENSE", b"Version 3")


def bundle_licence_problems(licence_index, pinned_folder, licenses_folder, bundled_versions, required_own):
    """Problems of the licence texts of source-built components in a finished bundle: the pinned texts of third_party/licenses/index.json
    (for example the four libmysofa notices) byte for byte, and the component's own required files (the GPL text) present and plausible.
    bundled_versions: {component: version of the keg}; required_own: {component: [file names]} (requiredOwnFiles of the same index)."""
    pinned_folder, licenses_folder = pathlib.Path(pinned_folder), pathlib.Path(licenses_folder)
    problems = []
    for entry in licence_index.get("texts", []):
        version = bundled_versions.get(entry["component"])
        if version is None:
            continue
        found = licenses_folder / (entry["component"] + "-" + version) / entry["dest"]
        if not found.is_file() or sha256_file(found) != entry["sha256"]:
            problems.append("%s-%s/%s is missing or differs from the pinned text %s" % (entry["component"], version, entry["dest"], entry["file"]))
    for component, version in sorted(bundled_versions.items()):
        for own in required_own.get(component, []):
            found = licenses_folder / (component + "-" + version) / own
            if not found.is_file():
                problems.append("%s-%s/%s is missing" % (component, version, own))
            elif own == "COPYING.GPLv3" and not all(marker in found.read_bytes() for marker in GPL_MARKERS):
                problems.append("%s-%s/%s is not the GPL version 3 text" % (component, version, own))
    return problems


def filter_names(listing):
    """Names in the output of `ffmpeg -hide_banner -filters`: a line is " TS name  A->A  description" (two flag characters, then the name)."""
    names = set()
    for line in listing.splitlines():
        parts = line.split()
        if len(parts) >= 3 and re.fullmatch(r"[TS.]{2}", parts[0]):
            names.add(parts[1])
    return names
