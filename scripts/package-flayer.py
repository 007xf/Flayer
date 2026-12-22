#!/usr/bin/env python3
"""Assemble Flayer.app with a relocatable Mach-O dependency closure, its licence material and a dependency manifest.

Packaging one edition (run from a checkout of the matching tree):

  full tree    python3 scripts/package-flayer.py --edition full   --runtime-prefix DIR --minimum-macos 15.0 --libmpv-build DIR --live-helpers DIR
  public export python3 scripts/package-flayer.py --edition public --runtime-prefix DIR --minimum-macos 15.0 --libmpv-build DIR --live-helpers DIR --name-check-root DIR

--runtime-prefix DIR   the prefix written by scripts/fetch-runtime-libraries.py. Every bundled library and the ffmpeg and ffprobe helper
                       programs are taken from it; /opt/homebrew and /usr/local are not read. This is the only way to package a release.
--minimum-macos X.Y    the macOS version the release claims (15.0 for Flayer 0.3.x and 0.5.x). LSMinimumSystemVersion is set to it. After the bundle is
                       assembled the minimum version and the architecture of EVERY Mach-O file in it (executable, libraries, helper programs and
                       the programs inside the helper applications) are read; the build fails, listing the files, when one needs more than the
                       claim or is not arm64.
--development-use-installed-homebrew
                       local experiments only: take libraries and helper programs from the installed Homebrew (/opt/homebrew, /usr/local)
                       instead of a runtime prefix. The result is marked as a development build in its manifest and is not a release; the
                       claim is then optional and, when absent, derived upward from the files.

--libmpv-build DIR     the output folder of scripts/build-patched-mpv.py (it holds build/libmpv.2.dylib and the
                       provenance folder). Alternatively give --libmpv FILE and --libmpv-provenance DIR, or set
                       FLAYER_MPV_BUILD to the output folder. There is no fallback to an installed libmpv.
--whisper-build DIR    the output folder of scripts/build-whisper-cli.py (it holds build/bin/whisper-cli and the provenance folder). Required with
                       --runtime-prefix, that is for every release: the static whisper-cli goes to Contents/Helpers/whisper-cli, its provenance to
                       Resources/Licenses/WhisperCLI/. Without it (development builds only) the helper is absent and the manifest says so.
--live-helpers DIR     the dist folder written by scripts/build-live-helpers.py (default .build/live-helpers/dist).
--output DIR           where Flayer.app is written (default .app-bundle).
--embed-release-metadata-key
                       release builds only: read the TMDB key from the build machine's login Keychain (service app.flayer.release.tmdb,
                       account flayer) and write it to Contents/Resources/MetadataKeys.json before signing (see
                       scripts/release_metadata_key.py). The key is never printed, logged, recorded in the manifest or passed as an argument
                       or through the environment. Without this option nothing is read and the bundle has no key. A missing or malformed
                       item stops the script with a message that names the service and the account.

Both editions carry the surround data file (third_party/audio-data/, copied to Contents/Resources/AudioData/ with its Apache-2.0 text and attribution); a
bundle without it, or with a file that differs from third_party/audio-data/index.json, is refused. Both editions also carry the speech-detection (VAD)
model (third_party/model-data/, copied to Contents/Resources/ModelData/ with its MIT text and attribution) under the same rule. The FFmpeg libraries and programs come from the
source-built component of the runtime prefix (scripts/build-ffmpeg.py); libmpv must have been built against that same prefix.
Both editions carry the yt-dlp and Streamlink helper applications. The script stops with a message when libmpv, its
provenance, a helper, a licence text or an edition rule is missing; it never packages around a gap.
"""
import argparse, atexit, collections, hashlib, importlib.util, json, os, pathlib, plistlib, pwd, re, shutil, subprocess, sys
sys.dont_write_bytecode = True

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument('--configuration', choices=['debug', 'release'], default='release')
p.add_argument('--runtime-prefix', type=pathlib.Path, help='prefix written by scripts/fetch-runtime-libraries.py (libraries and the ffmpeg/ffprobe helpers come from it)')
p.add_argument('--minimum-macos', help='claimed minimum macOS (for example 15.0); LSMinimumSystemVersion; every Mach-O file of the bundle is checked against it')
p.add_argument('--development-use-installed-homebrew', action='store_true',
               help='local experiments only: take libraries and ffmpeg/ffprobe from the installed Homebrew instead of --runtime-prefix; never a release')
p.add_argument('--no-build', action='store_true')
p.add_argument('--libmpv', help='patched libmpv.2.dylib built by scripts/build-patched-mpv.py (needs --libmpv-provenance)')
p.add_argument('--libmpv-provenance', type=pathlib.Path, help='provenance folder of that build (build manifest, licences, patches, build script)')
p.add_argument('--libmpv-build', type=pathlib.Path, help='output folder of scripts/build-patched-mpv.py; the library and the provenance folder are located inside it')
p.add_argument('--whisper-build', type=pathlib.Path, help='output folder of scripts/build-whisper-cli.py; whisper-cli and its provenance folder are located inside it (required with --runtime-prefix)')
p.add_argument('--live-helpers', type=pathlib.Path, help='dist folder of scripts/build-live-helpers.py with FlayerStreamlink.app, FlayerYTDLP.app and licenses/')
p.add_argument('--output', type=pathlib.Path, help='folder that receives Flayer.app (default .app-bundle)')
p.add_argument('--sign', default='-', help='codesign identity, default ad-hoc; no notarization without user identity')
p.add_argument('--notary-profile', help='existing notarytool Keychain profile; requires a Developer ID --sign identity')
p.add_argument('--embed-release-metadata-key', action='store_true',
               help='read the release TMDB key from the login Keychain (service app.flayer.release.tmdb, account flayer) and write it to the bundle resource; never printed or recorded')
p.add_argument('--edition', choices=['full', 'public'],
               help='full: the tree and the bundle must contain the complete compatibility pack; public: neither may contain any of it')
p.add_argument('--name-check-root', type=pathlib.Path,
               help='checkout of the full tree whose scripts/check-forbidden-names.py and scripts/public-export.json check the finished bundle; '
                    'default: this tree when it has them. Optional for the public edition: an unchanged verified export has no name check and is packaged without one')
p.add_argument('--verify-edition', nargs=2, metavar=('APP', 'EDITION'),
               help='only check an existing Flayer.app (or resource bundle) against an edition (full|public) and exit')
a = p.parse_args()


def _load_sibling(name, filename):
    spec = importlib.util.spec_from_file_location(name, pathlib.Path(__file__).resolve().parent / filename)
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    return module


release_metadata_key = _load_sibling('flayer_release_metadata_key', 'release_metadata_key.py')
flayer_l10n = _load_sibling('flayer_l10n', 'flayer_l10n.py')
release_records = _load_sibling('flayer_release_records', 'flayer_release_records.py')


def fail(message):
    sys.exit('package-flayer: ' + message)


PORT_HEADER = b'Metal shader port of the classic effect'  # first line of every compatibility-pack Metal source
EXPORT_MANIFEST = 'EXPORT-MANIFEST.json'
SKIP_DIRS = {'.build', '.git', '.app-bundle', '__pycache__'}


def check_edition(bundle_dir, edition):
    """Problems (empty list = ok) in a resource bundle (or Sources/Flayer) for the given edition.
    full: all 34 effects (Metal sources + manifest + mpv catalog and GLSL files) and both legacy .ini tables.
    public: only the 20 shared effects (19 MPC-HC ports and the Flayer original bt601To709); the 14
    compatibility-pack effects and the .ini tables must be absent."""
    res = bundle_dir / 'Resources'
    shaders = res / 'Shaders'; mpv = res / 'MPVShaders'; language = res / 'Language'
    metal = {f.name[:-len('.metal.txt')] for f in shaders.glob('*.metal.txt')} if shaders.is_dir() else set()
    manifest_file = shaders / 'shader_manifest.json'
    manifest_ids = set()
    if manifest_file.is_file(): manifest_ids = {e['id'] for e in json.loads(manifest_file.read_text(encoding='utf-8')).get('effects', [])}
    catalog_file = mpv / '01 着色器目录.json'
    entries = []
    if catalog_file.is_file(): entries = json.loads(catalog_file.read_text(encoding='utf-8')).get('ports', [])
    glsl = {e['id'] for e in entries if (mpv / e['resource']).is_file()}
    pack_ids = {e['id'] for e in entries if e.get('kind') == 'local-metal-port'}
    mpc_ids = {e['id'] for e in entries if e.get('kind') == 'mpc-hc-port'}
    original_ids = {e['id'] for e in entries if e.get('kind') == 'flayer-original'}
    shared_ids = mpc_ids | original_ids
    tables = [t for t in ['en.ini', 'zh-Hans.ini'] if (language / t).is_file()]
    problems = []
    expected = 34 if edition == 'full' else 20
    if edition not in ('full', 'public'): return ['unknown edition ' + edition]
    if len(mpc_ids) != 19: problems.append(f'expected 19 mpc-hc-port catalog entries, found {len(mpc_ids)}')
    if original_ids != {'bt601To709'}: problems.append('expected exactly bt601To709 as flayer-original, found ' + ', '.join(sorted(original_ids)))
    layers = {'Metal sources': metal, 'shader manifest': manifest_ids, 'mpv catalog': {e['id'] for e in entries}, 'GLSL files': glsl}
    for name, ids in layers.items():
        if len(ids) != expected: problems.append(f'expected {expected} effects in {name}, found {len(ids)}')
    if edition == 'full':
        if len(pack_ids) != 14: problems.append(f'expected 14 local-metal-port entries, found {len(pack_ids)}')
        if len(tables) != 2: problems.append('Resources/Language needs en.ini and zh-Hans.ini, found ' + (', '.join(tables) or 'none'))
        if problems: problems.append('build the full edition from the full tree, not from the public source export')
    else:
        if pack_ids: problems.append('compatibility-pack effects are still cataloged: ' + ', '.join(sorted(pack_ids)))
        leaked = sorted(pack_ids | (metal - shared_ids) | (manifest_ids - shared_ids) | (glsl - shared_ids))
        if leaked: problems.append('effects other than the 20 shared ports are present: ' + ', '.join(leaked))
        listed = set()
        open_catalog = mpv / '02 开源着色器来源.json'
        if open_catalog.is_file(): listed = {e['resource'] for e in json.loads(open_catalog.read_text(encoding='utf-8')).get('ports', [])}
        listed |= {e['resource'] for e in entries}
        stray = sorted(f.name for f in mpv.glob('*.glsl') if f.name not in listed) if mpv.is_dir() else []
        if stray: problems.append('GLSL files that are not cataloged: ' + ', '.join(stray[:5]))
        if tables: problems.append('legacy language tables present: ' + ', '.join(tables))
    return problems


def scan_for_port_header(root_dir):
    """Files under root_dir that contain the compatibility-pack port header (relative paths)."""
    hits = []
    for current, dirs, files in os.walk(root_dir):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
        for name in sorted(files):
            if name in SKIP_DIRS: continue
            f = pathlib.Path(current) / name
            if f.is_file() and not f.is_symlink() and PORT_HEADER in f.read_bytes(): hits.append(str(f.relative_to(root_dir)))
    return hits


def find_resource_bundle(path):
    path = pathlib.Path(path)
    for candidate in [path, *path.rglob('Flayer_Flayer.bundle')]:
        if (candidate / 'Resources').is_dir() and candidate.name.endswith('.bundle'): return candidate
    return None


def app_edition_issue(app_dir, edition):
    """Check only runtime identity in the written plist; resource-bundle-only verification is unchanged."""
    try:
        with (app_dir / 'Contents' / 'Info.plist').open('rb') as stream:
            info = plistlib.load(stream)
    except (OSError, ValueError, plistlib.InvalidFileException):
        return 'cannot read FlayerEdition from Contents/Info.plist'
    if not isinstance(info, dict) or info.get('FlayerEdition') != edition:
        return 'Contents/Info.plist FlayerEdition does not match ' + edition
    return None


if a.verify_edition:
    target, edition = pathlib.Path(a.verify_edition[0]), a.verify_edition[1]
    bundle_dir = find_resource_bundle(target)
    if bundle_dir is None: sys.exit('No Flayer_Flayer.bundle found under ' + str(target))
    issues = check_edition(bundle_dir, edition)
    if target.suffix == '.app' and (issue := app_edition_issue(target, edition)):
        issues.append(issue)
    metadata_key_state = 'absent'
    for resources_candidate in [target / 'Contents' / 'Resources', bundle_dir.parent]:
        try:
            if release_metadata_key.check_resource(resources_candidate) == 'ok': metadata_key_state = 'present'
        except release_metadata_key.MetadataKeyFailure as error: issues.append(str(error))
    if edition == 'public': issues += ['file contains the compatibility-pack port header: ' + h for h in scan_for_port_header(target)]
    if issues:
        print('edition check FAILED (' + edition + '):', *issues, sep='\n  ', file=sys.stderr); sys.exit(1)
    print('edition check ok (' + edition + '): ' + str(target) + ' (metadata key resource ' + metadata_key_state + ')'); sys.exit(0)

if not a.edition: p.error('--edition full|public is required')
if bool(a.runtime_prefix) == a.development_use_installed_homebrew:
    p.error('give exactly one of --runtime-prefix DIR (a release) and --development-use-installed-homebrew (local experiments)')
if a.runtime_prefix and not a.whisper_build: p.error('--whisper-build DIR is required with --runtime-prefix (the output folder of scripts/build-whisper-cli.py); a release carries whisper-cli')
if a.runtime_prefix and not a.minimum_macos: p.error('--minimum-macos is required with --runtime-prefix (the release value is 15.0)')
if a.minimum_macos and not re.fullmatch(r'\d+\.\d+', a.minimum_macos): p.error('--minimum-macos must look like 15.0')
if a.notary_profile and a.sign == '-': p.error('--notary-profile requires a Developer ID --sign identity')
if a.development_use_installed_homebrew and (a.notary_profile or a.sign.startswith('Developer ID')):
    p.error('a development build (--development-use-installed-homebrew) is never signed with a Developer ID identity or notarized: it has no whisper-cli and carries the installed Homebrew libraries; use --runtime-prefix for a release')
# The release TMDB key: read only with --embed-release-metadata-key, and before the long build so that a missing item stops the run at once.
# It is never printed, logged, recorded in the manifest, passed as an argument or handed on through the environment.
embedded_metadata_key = None
if a.embed_release_metadata_key:
    try: embedded_metadata_key = release_metadata_key.read_release_key()
    except release_metadata_key.MetadataKeyFailure as error: fail(str(error))
root = pathlib.Path(__file__).resolve().parent.parent
os.chdir(root)


def readme_minimum_problems(readme_root, minimum):
    """The minimum system is stated in each document in its own language: the English phrase in README.md and the Chinese phrase in
    README.zh-CN.md (the public edition has both files). A tree with only README.md (the full tree) must carry both phrases in it."""
    english, chinese = 'macOS ' + minimum + ' or later', 'macOS ' + minimum + ' 及以上'
    required = {'README.md': [english]}
    if (readme_root / 'README.zh-CN.md').is_file(): required['README.zh-CN.md'] = [chinese]
    else: required['README.md'].append(chinese)
    problems = []
    for name, needles in required.items():
        text = (readme_root / name).read_text(encoding='utf-8')
        problems += [name + ' does not state the minimum system of this build ("' + needle + '")' for needle in needles if needle not in text]
    return problems


def load_script(name, filename):
    spec = importlib.util.spec_from_file_location(name, root / 'scripts' / filename)
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    return module


macho_audit = load_script('flayer_macho_audit', 'macho_audit.py')
runtime_libraries = load_script('flayer_runtime_libraries', 'fetch-runtime-libraries.py')
CLAIMED_MINIMUM = a.minimum_macos
# The path the prefix was created under when that path still reaches this folder (see runtime_prefix_path); else the resolved folder.
RUNTIME_PREFIX = release_records.runtime_prefix_path(a.runtime_prefix) if a.runtime_prefix else None
runtime_manifest = None
if RUNTIME_PREFIX:
    try: runtime_manifest = runtime_libraries.verify(RUNTIME_PREFIX, CLAIMED_MINIMUM)
    except (runtime_libraries.Failure, OSError, ValueError, KeyError) as error: fail('the runtime prefix ' + str(RUNTIME_PREFIX) + ' does not verify: ' + str(error))
    if runtime_libraries.version_exceeds(runtime_manifest['maxMinimumMacOS'], CLAIMED_MINIMUM):
        fail('the runtime prefix was built for libraries up to macOS ' + runtime_manifest['maxMinimumMacOS'] + ', above the claim ' + CLAIMED_MINIMUM)
LIBRARY_ROOTS = [str(RUNTIME_PREFIX)] if RUNTIME_PREFIX else ['/opt/homebrew', '/usr/local']  # where dependencies may be found, and what must not remain in the bundle
FORBIDDEN_LOAD_ROOTS = ('/opt/homebrew', '/usr/local') + ((str(RUNTIME_PREFIX),) if RUNTIME_PREFIX else ())


def file_sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''): h.update(chunk)
    return h.hexdigest()


def tree_files(directory):
    """Relative posix paths of every file of a tree, without build products and metadata folders."""
    out = []
    for current, dirs, files in os.walk(directory):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
        for name in sorted(files):
            if name == '.DS_Store' or name in SKIP_DIRS: continue
            out.append((pathlib.Path(current) / name).relative_to(directory).as_posix())
    return sorted(out)


def verify_export_manifest(tree):
    """None when the tree has no export manifest; otherwise the problems (empty = it is the export, unchanged)."""
    manifest = tree / EXPORT_MANIFEST
    if not manifest.is_file(): return None
    expected = json.loads(manifest.read_text(encoding='utf-8'))['files']
    problems = []
    present = [f for f in tree_files(tree) if f != EXPORT_MANIFEST]
    for rel in present:
        path = tree / rel
        if rel not in expected: problems.append('file is not part of the export: ' + rel); continue
        digest = ('symlink:' + os.readlink(path)) if path.is_symlink() else file_sha256(path)
        if digest != expected[rel]: problems.append('file differs from the export: ' + rel)
    problems += ['file of the export is missing: ' + rel for rel in sorted(set(expected) - set(present))]
    return problems


def load_name_checker(base=None):
    """The forbidden-name check exists in the full tree only; None where it is not part of the tree."""
    base = base or root
    script = base / 'scripts' / 'check-forbidden-names.py'
    config = base / 'scripts' / 'public-export.json'
    if not (script.is_file() and config.is_file()): return None
    spec = importlib.util.spec_from_file_location('flayer_name_check', script)
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    return module


def source_edition_problems(edition):
    """Refuse a tree of the wrong edition before anything is built."""
    problems = check_edition(root / 'Sources' / 'Flayer', edition)
    export_state = verify_export_manifest(root)
    if edition == 'full':
        if export_state is not None: problems.append('this tree is a public source export; the full edition needs the full tree')
        for required in ['scripts/local', 'Sources/Flayer/Resources/Language/en.ini']:
            if not (root / required).exists(): problems.append('full tree marker is missing: ' + required)
        return problems
    hits = scan_for_port_header(root / 'Sources')
    if hits: problems.append(f'{len(hits)} source files carry the compatibility-pack port header, for example ' + ', '.join(hits[:3]))
    for marker in ['scripts/local', 'docs/Flayer', 'Sources/Flayer/Resources/Language/en.ini', 'Sources/Flayer/Resources/Language/zh-Hans.ini']:
        if (root / marker).exists(): problems.append('local-only path present: ' + marker)
    checker = load_name_checker()
    if checker is not None:
        words, _ = checker.load_config()
        found = checker.check_entries(checker.export_entries(root), words, ())
        if found: problems.append(f'{len(found)} files or names carry a forbidden word, for example ' + ', '.join(x.rsplit(': ', 1)[-1] for x in found[:3]))
    elif export_state is None:
        problems.append('cannot tell that this tree is the public export (no ' + EXPORT_MANIFEST + ' and no name check); export it with the export script')
    else:
        problems += ['export changed after it was verified: ' + x for x in export_state]
    return problems


edition_problems_early = source_edition_problems(a.edition)
if edition_problems_early: fail('refusing to package the ' + a.edition + ' edition from this tree:\n  ' + '\n  '.join(edition_problems_early))
name_check_mode = ('forbidden-name check run on the tree' if load_name_checker() else 'export manifest verified (tree is unchanged since the export verification)') if a.edition == 'public' else 'not applicable (full edition)'
name_check_available = a.edition == 'public' and load_name_checker(a.name_check_root) is not None
if a.edition == 'public':
    if name_check_available:
        name_check_mode += '; the finished bundle is checked with the project name check (exemptions are limited to unmodified third-party helper files)'
    else:
        name_check_mode = 'not available in the public source'


# ---------------------------------------------------------------- libmpv: the patched build, never an installed one
def locate_libmpv():
    build = a.libmpv_build or (pathlib.Path(os.environ['FLAYER_MPV_BUILD']) if os.environ.get('FLAYER_MPV_BUILD') else None)
    if a.libmpv or a.libmpv_provenance:
        if not (a.libmpv and a.libmpv_provenance): fail('--libmpv and --libmpv-provenance must be given together')
        return pathlib.Path(a.libmpv), a.libmpv_provenance
    if build is None:
        fail('the patched libmpv is required. Build it with scripts/build-patched-mpv.py --output DIR and pass --libmpv-build DIR '
             '(or --libmpv FILE --libmpv-provenance DIR, or set FLAYER_MPV_BUILD). No installed libmpv is ever used.')
    library = build / 'build' / 'libmpv.2.dylib'
    folders = sorted(x for x in build.glob('*') if (x / '00 Build manifest.json').is_file())
    if not library.is_file(): fail('no build/libmpv.2.dylib in ' + str(build))
    if len(folders) != 1: fail('expected exactly one provenance folder (with 00 Build manifest.json) in ' + str(build) + ', found ' + str(len(folders)))
    return library, folders[0]


mpv, mpv_provenance_dir = locate_libmpv()
if not mpv.is_file(): fail('libmpv not found: ' + str(mpv))
provenance_file = mpv_provenance_dir / '00 Build manifest.json'
if not provenance_file.is_file(): fail('patched libmpv build manifest is missing in ' + str(mpv_provenance_dir))
native_mpv_provenance = json.loads(provenance_file.read_text(encoding='utf-8'))
native_mpv_provenance['binarySHA256Scope'] = 'Original isolated build, before install-name relocation and signing'
mpv_original_sha = file_sha256(mpv)
if native_mpv_provenance.get('binarySHA256') != mpv_original_sha: fail('patched libmpv binary does not match its build manifest.')
if not all(native_mpv_provenance.get(x) for x in ['sourceURL', 'sourceRevision', 'patchURL', 'patchRevision', 'sourceArchiveSHA256']):
    fail('patched libmpv source/patch provenance is incomplete.')
for patch in native_mpv_provenance.get('patches', []):
    patch_file = mpv_provenance_dir / patch['file']
    if not patch_file.is_file() or file_sha256(patch_file) != patch['sha256']: fail('patch ' + patch['file'] + ' is missing or differs from the build manifest.')
if not native_mpv_provenance.get('patches'): fail('the build manifest lists no patches.')
versions_in_binary = sorted({m.decode() for m in re.findall(rb'\bmpv v(\d+\.\d+\.\d+)\b', mpv.read_bytes())})
if len(versions_in_binary) != 1: fail('cannot read one mpv version from the libmpv binary (found: ' + (', '.join(versions_in_binary) or 'none') + ').')
mpv_version = versions_in_binary[0]
if native_mpv_provenance['sourceRevision'] != 'v' + mpv_version or ('/v' + mpv_version + '.tar.gz') not in native_mpv_provenance['sourceURL']:
    fail(f"libmpv reports version {mpv_version} but its provenance names {native_mpv_provenance['sourceRevision']} ({native_mpv_provenance['sourceURL']}).")
native_mpv_provenance['versionReadFromBinary'] = mpv_version
repo_script_sha = file_sha256(root / 'scripts' / 'build-patched-mpv.py')
used_script = mpv_provenance_dir / 'build-patched-mpv.py'
native_mpv_provenance['buildScriptSHA256AsUsed'] = file_sha256(used_script) if used_script.is_file() else None
native_mpv_provenance['buildScriptSHA256InThisTree'] = repo_script_sha
# libmpv's install names are absolute paths into the prefix it was linked against and the bundle takes whatever they point at: a libmpv built
# against another prefix (for example the one without the surround filter) would bring that prefix's FFmpeg libraries along.
if RUNTIME_PREFIX:
    prefix_problems = release_records.libmpv_prefix_problems(native_mpv_provenance, file_sha256(RUNTIME_PREFIX / 'runtime-manifest.json'))
    if prefix_problems: fail('\n  '.join(prefix_problems))

# ---------------------------------------------------------------- whisper-cli: the project's own static build, never an installed one
# Without --whisper-build (development builds only) the helper is absent. Everything below runs before anything is copied.
whisper_module = load_script('flayer_build_whisper', 'build-whisper-cli.py')
whisper = whisper_binary = whisper_provenance_dir = None
if a.whisper_build:
    try: whisper_binary, whisper_provenance_dir, whisper = whisper_module.verify_build(a.whisper_build.expanduser(), CLAIMED_MINIMUM)
    except whisper_module.BuildFolderError as error: fail(str(error))
    whisper = {**whisper, 'binarySHA256Scope': 'Original isolated build, before the fresh signature in the bundle',
               'buildScriptSHA256AsUsed': file_sha256(whisper_provenance_dir / 'build-whisper-cli.py') if (whisper_provenance_dir / 'build-whisper-cli.py').is_file() else None,
               'buildScriptSHA256InThisTree': file_sha256(root / 'scripts' / 'build-whisper-cli.py')}
    whisper_version = whisper['sourceRevision'].lstrip('v')
    whisper_problems = whisper_module.check_reported_version(whisper['reportedVersion'], 0, whisper_version)
    if whisper_problems: fail('the whisper-cli build manifest is inconsistent: ' + '; '.join(whisper_problems))

# ---------------------------------------------------------------- helper applications
helper_dist = a.live_helpers or root / '.build' / 'live-helpers' / 'dist'
HELPERS = [('streamlink', 'FlayerStreamlink.app'), ('yt-dlp', 'FlayerYTDLP.app')]
for name, bundle_name in HELPERS:
    if not (helper_dist / bundle_name / 'Contents/MacOS' / name).is_file():
        fail('missing helper application ' + bundle_name + ' in ' + str(helper_dist) + '. Build it with scripts/build-live-helpers.py --output DIR and pass --live-helpers DIR/dist.')
for required in ['licenses', '00 Build manifest.json']:
    if not (helper_dist / required).exists(): fail('the helper build lacks ' + required + ' (' + str(helper_dist) + ')')
helper_manifest = json.loads((helper_dist / '00 Build manifest.json').read_text(encoding='utf-8'))

# ---------------------------------------------------------------- the build machine must not end up in the bundle
# HOME can point elsewhere (a scratch home for tests); Homebrew's receipts and the build products carry the account's real home folder
HOME_FOLDERS = {str(pathlib.Path.home()), pwd.getpwuid(os.getuid()).pw_dir}


def build_machine_prefixes():
    """Absolute folders of this machine that the build products may have recorded: the tree, the libmpv build, the helper build, the runtime prefix, the home folder."""
    found = {str(root), str(root.resolve()), str(mpv.resolve().parent.parent), str(mpv.absolute().parent.parent), str(mpv_provenance_dir.resolve().parent),
             str(helper_dist.resolve().parent), str(helper_dist.absolute().parent), *HOME_FOLDERS}
    if RUNTIME_PREFIX:
        found |= {str(RUNTIME_PREFIX), str(a.runtime_prefix.expanduser().absolute()), str(RUNTIME_PREFIX.parent),
                  str(RUNTIME_PREFIX.resolve()), str(RUNTIME_PREFIX.resolve().parent)}
    if whisper_binary:
        found |= {str(whisper_binary.resolve().parents[2]), str(a.whisper_build.expanduser().absolute()), str(whisper_provenance_dir.resolve().parent)}
    return sorted((x for x in found if len(x) >= 8 and x not in ('/', '/Users')), key=len, reverse=True)


BUILD_PREFIXES = build_machine_prefixes()


def redact(value):
    """Text with every build-machine folder replaced: the home folder by ~, the others by <build>."""
    for prefix in BUILD_PREFIXES: value = value.replace(prefix, '~' if prefix in HOME_FOLDERS else '<build>')
    return value


def copy_redacted(source, destination):
    destination.write_text(redact(pathlib.Path(source).read_text(encoding='utf-8')), encoding='utf-8')


def scrub_binary(file):
    """Replaces recorded build-machine folders in a Mach-O file by a path of the same length that cannot exist (a string literal keeps its
    length; the only users are fallback lookups of the resource bundle and mpv's configuration summary). Returns the number of replacements."""
    data = file.read_bytes(); count = 0
    for prefix in BUILD_PREFIXES:
        raw = prefix.encode('utf-8'); hits = data.count(raw)
        if hits:
            data = data.replace(raw, (b'/nonexistent' + b'_' * len(raw))[:len(raw)] if len(raw) >= 12 else b'/' + b'_' * (len(raw) - 1)); count += hits
    if count: file.write_bytes(data)
    return count


native_mpv_provenance['loadCommands'] = redact(native_mpv_provenance['loadCommands'])

# ---------------------------------------------------------------- licence index
license_index = json.loads((root / 'third_party/licenses/index.json').read_text(encoding='utf-8'))
for entry in license_index['texts'] + license_index['helperTexts'] + license_index.get('fontTexts', []):
    text_file = root / 'third_party/licenses' / entry['file']
    if not text_file.is_file() or file_sha256(text_file) != entry['sha256']: fail('licence text ' + entry['file'] + ' is missing or differs from its recorded SHA-256.')

audio_data_index = json.loads((root / 'third_party/audio-data/index.json').read_text(encoding='utf-8')) if (root / 'third_party/audio-data/index.json').is_file() else {}
audio_data_problems = release_records.audio_data_problems(audio_data_index, root / 'third_party/audio-data')
if audio_data_problems: fail('the surround data is not in order:\n  ' + '\n  '.join(audio_data_problems))
model_data_index = json.loads((root / 'third_party/model-data/index.json').read_text(encoding='utf-8')) if (root / 'third_party/model-data/index.json').is_file() else {}
model_data_problems = release_records.model_data_problems(model_data_index, root / 'third_party/model-data')
if model_data_problems: fail('the model data is not in order:\n  ' + '\n  '.join(model_data_problems))

branding = root / 'Sources/Flayer/Resources/Branding'
icon_manifest = branding / '00 图标资产清单.json'
icon_assets = json.loads(icon_manifest.read_text(encoding='utf-8'))
icon_source = branding / '03 Flayer.icns'
for entry in [icon_assets['sourceImage'], *icon_assets['iconset'], icon_assets['icns']]:
    file = branding / entry['path']
    if not file.is_file() or hashlib.sha256(file.read_bytes()).hexdigest() != entry['sha256']:
        sys.exit('Branding asset identity mismatch: ' + entry['path'])
if len(icon_assets['iconset']) != 10 or icon_assets['icon1024']['width'] != 1024 or icon_assets['icon1024']['height'] != 1024:
    sys.exit('Branding requires all ten standard representations and a1024px image.')
icon_identity = {'file': 'Flayer.icns', 'sha256': hashlib.sha256(icon_source.read_bytes()).hexdigest(), 'sourceImage': icon_assets['sourceImage'], 'icon1024': icon_assets['icon1024'],
                 'assetManifestSHA256': hashlib.sha256(icon_manifest.read_bytes()).hexdigest(), 'iconsetRepresentationCount': 10}
app_info_source = (root / 'Sources/Flayer/App/AppState.swift').read_text(encoding='utf-8')
copyright_match = re.search(r'static let copyright = "([^"]+)"', app_info_source)
version_match = re.search(r'enum AppInfo \{\s*public static let version = "(\d+\.\d+\.\d+)"', app_info_source)
if not copyright_match or not version_match: fail('AppInfo.copyright or AppInfo.version not found in Sources/Flayer/App/AppState.swift')
build_match = re.search(r'enum AppInfo \{.*?static let build = "(\d+)"', app_info_source, re.S)
if not build_match: fail('AppInfo.build not found in Sources/Flayer/App/AppState.swift')
app_copyright, app_version, app_build = copyright_match.group(1), version_match.group(1), build_match.group(1)


def run(args, capture=False, check=True, timeout=None):
    r = subprocess.run([str(x) for x in args], check=check, text=True, stdout=subprocess.PIPE if capture else None, stderr=subprocess.PIPE if capture else None, timeout=timeout)
    return r.stdout if capture else ''


def source_identity():
    digest = hashlib.sha256(); count = 0
    files = [root / 'Package.swift', *sorted((root / 'Sources').rglob('*'))]
    for file in files:
        if file.is_file():
            digest.update(file.relative_to(root).as_posix().encode() + b'\0')
            digest.update(hashlib.sha256(file.read_bytes()).digest()); count += 1
    return {'sha256': digest.hexdigest(), 'files': count, 'scope': 'Package.swift and all Sources files, paths plus content digests'}


if a.edition == 'public' and not name_check_available and verify_export_manifest(root) != []:
    fail('the public edition needs either the project name check (--name-check-root DIR) or an unchanged, verified source export ('
         + EXPORT_MANIFEST + ' matching every file); this tree is neither.')
build_source = source_identity()
if not a.no_build: run(['swift', 'build', '--build-system', 'native', '-c', a.configuration])
if source_identity() != build_source: sys.exit('Sources changed during the build; rebuild a stable source checkout.')
bin_dir = root / '.build' / a.configuration
binary = bin_dir / 'Flayer'
if not binary.exists(): sys.exit('Build executable is missing.')
output_dir = (a.output or root / '.app-bundle').resolve()
final_app = output_dir / 'Flayer.app'
# The bundle is assembled in a staging folder next to the output and moved to it only after every check has passed, so a
# failed run never leaves a half-built, unsigned bundle at the output path (and keeps a bundle from an earlier run intact).
staging = output_dir / '.Flayer-staging'
if staging.exists(): shutil.rmtree(staging)
atexit.register(lambda: shutil.rmtree(staging, ignore_errors=True))
app = staging / 'Flayer.app'
mac = app / 'Contents' / 'MacOS'; frameworks = app / 'Contents' / 'Frameworks'; helpers = app / 'Contents' / 'Helpers'; resources = app / 'Contents' / 'Resources'
for directory in [mac, frameworks, helpers, resources]: directory.mkdir(parents=True, exist_ok=True)
shutil.copy2(binary, mac / 'Flayer')
shutil.copy2(icon_source, resources / 'Flayer.icns')
bundle = bin_dir / 'Flayer_Flayer.bundle'
if not bundle.is_dir(): fail('the resource bundle ' + str(bundle) + ' is missing')
shutil.copytree(bundle, resources / bundle.name)
edition_problems = check_edition(resources / bundle.name, a.edition)
if edition_problems: sys.exit('Refusing to package the ' + a.edition + ' edition: ' + '; '.join(edition_problems))

# The release TMDB key (read at the start of the run) goes into the bundle before anything is signed.
if embedded_metadata_key is not None: metadata_key_file = release_metadata_key.write_resource(resources, embedded_metadata_key)

queue = collections.deque(); copied = {}; original = {}; graph = {}; receipts = {}


def add_lib(source, name=None):
    source = pathlib.Path(source); name = name or source.name
    dest = frameworks / name
    if dest.exists():
        if hashlib.sha256(dest.read_bytes()).digest() != hashlib.sha256(source.read_bytes()).digest():
            sys.exit('Dylib filename collision: ' + name)
        return dest
    shutil.copy2(source, dest); os.chmod(dest, 0o755)
    original[dest] = source; copied[str(source)] = dest; queue.append(dest)
    return dest


add_lib(mpv, 'libmpv.2.dylib')
for name in ['ffmpeg', 'ffprobe']:
    tool = str(RUNTIME_PREFIX / 'opt' / 'ffmpeg' / 'bin' / name) if RUNTIME_PREFIX else shutil.which(name)
    if not tool or not pathlib.Path(tool).is_file(): sys.exit(name + ' required for portable helper packaging' + (' (not in the runtime prefix)' if RUNTIME_PREFIX else '') + '.')
    dest = helpers / name; shutil.copy2(tool, dest); os.chmod(dest, 0o755); original[dest] = pathlib.Path(tool); queue.append(dest)
# whisper-cli is one static file that links only system libraries: it is deliberately not put in the queue, so the dependency walk below never
# looks at it (and cannot pull a library in for it). Its install names are checked here, and again with the other helper programs before signing.
if whisper:
    whisper_staged = helpers / 'whisper-cli'
    shutil.copy2(whisper_binary, whisper_staged); os.chmod(whisper_staged, 0o755)
    whisper_load_problems = whisper_module.staged_helper_problems(whisper_staged, whisper['binarySHA256'], macho_audit.parse_load_commands(run(['otool', '-l', str(whisper_staged)], True)))
    if whisper_load_problems: sys.exit('whisper-cli is not self-contained: ' + '; '.join(whisper_load_problems))
live_helpers = []
for name, bundle_name in HELPERS:
    shutil.copytree(helper_dist / bundle_name, helpers / bundle_name, symlinks=True)
    live_helpers.append(name)
original[mac / 'Flayer'] = binary; queue.append(mac / 'Flayer')


def dep_entries(path):
    """[(install name, compatibility version)] of every load command of a Mach-O file; the first one is its own id for dylibs."""
    out = []
    for line in run(['otool', '-L', str(path)], True).splitlines()[1:]:
        line = line.strip()
        if not line: continue
        name, _, rest = line.partition(' (compatibility version ')
        out.append((name, rest.split(',', 1)[0] if rest else None))
    return out


def deps(path): return [name for name, _ in dep_entries(path)]


def rpaths(path):
    lines = run(['otool', '-l', str(path)], True).splitlines(); output = []
    for i, line in enumerate(lines):
        if line.strip() == 'cmd LC_RPATH':
            for other in lines[i + 1:i + 5]:
                if other.strip().startswith('path '): output.append(other.strip()[5:].split(' (offset', 1)[0]); break
    return output


def cellar_sibling(dep, compat):
    """A Homebrew opt path points at the formula's newest version. When a build was linked against an older one
    that is still in the Cellar, take the library from the one version that has this file at this compatibility version."""
    m = re.match('(' + '|'.join(re.escape(x) for x in LIBRARY_ROOTS) + ')/opt/([^/]+)/(.+)$', dep)
    if not m: return None
    cellar = pathlib.Path(m.group(1)) / 'Cellar' / m.group(2)
    hits = [v / m.group(3) for v in sorted(cellar.glob('*')) if (v / m.group(3)).is_file()]
    hits = [h for h in hits if compat is None or dep_entries(h)[0][1] == compat]
    if len(hits) != 1: sys.exit('Missing dependency ' + dep + ' (compatibility ' + str(compat) + '): ' + ('no installed version provides it' if not hits else 'several installed versions provide it'))
    return hits[0]


def resolve(dep, source, compat=None):
    if dep.startswith('@loader_path/'):
        return source.resolve().parent / dep[len('@loader_path/'):]
    if dep.startswith('@executable_path/'):
        return source.resolve().parent / dep[len('@executable_path/'):]
    if dep.startswith('@rpath/'):
        suffix = dep[len('@rpath/'):]
        for base in rpaths(source) + [str(source.resolve().parent)] + [x + '/lib' for x in LIBRARY_ROOTS]:
            candidate = pathlib.Path(base.replace('@loader_path', str(source.resolve().parent))) / suffix
            if candidate.exists(): return candidate
        sys.exit('Cannot resolve ' + dep + ' from ' + str(source))
    path = pathlib.Path(dep)
    if not path.exists():
        sibling = cellar_sibling(dep, compat)
        if sibling: return sibling
    return path


while queue:
    dest = queue.popleft(); source = original[dest]; graph[dest] = []
    for dep, compat in dep_entries(source):
        if dep.startswith('/System/') or dep.startswith('/usr/lib/'): continue
        resolved = resolve(dep, source, compat)
        # A dylib's own install name is the first line in otool -L; don't recurse it.
        if resolved.exists() and resolved.resolve() == source.resolve(): continue
        if not resolved.exists(): sys.exit('Missing dependency: ' + dep)
        # A release takes every library from the one runtime prefix. A load command that points elsewhere (another prefix, a build folder) would bring
        # a library of that place along, whatever libmpv's recorded manifest digest says; a file that is already bundled under this name is compared by add_lib.
        if RUNTIME_PREFIX and release_records.foreign_dependency(resolved, RUNTIME_PREFIX) and not (frameworks / resolved.name).exists():
            sys.exit('Dependency outside the runtime prefix ' + str(RUNTIME_PREFIX) + ': ' + dep + ' (resolved to ' + str(resolved) + ', needed by ' + str(source) + '); rebuild it against this prefix')
        target = add_lib(resolved, resolved.name)
        graph[dest].append((dep, target.name))
for dest, references in graph.items():
    if dest.parent == frameworks: run(['install_name_tool', '-id', '@rpath/' + dest.name, str(dest)])
    for old, new in references:
        prefix = '@loader_path/' if dest.parent == frameworks else '@executable_path/../Frameworks/'
        run(['install_name_tool', '-change', old, prefix + new, str(dest)])
    for value in rpaths(dest):
        if value.startswith(FORBIDDEN_LOAD_ROOTS):
            run(['install_name_tool', '-delete_rpath', value, str(dest)])
    # Fail closed if anything in the dependency closure still relies on Homebrew or on the build prefix.
    if any(x.startswith(FORBIDDEN_LOAD_ROOTS) for x in deps(dest)):
        sys.exit('Non-relocatable dependency remains: ' + str(dest))

# ---------------------------------------------------------------- licence texts: every component needs a real one
LICENSE_NAME = re.compile(r'^(licen[cs]e|copying|copyright|notice|unlicense|patents|lgpl|gpl)', re.I)
MINIMUM_TEXT_BYTES = 300  # a pointer such as "see the file LICENCE" (97 bytes in pcre2) is shorter; the shortest real text here, the WTFPL of zimg, is 484
license_dir = resources / 'Licenses'; license_dir.mkdir()
formulas = {}; cellars = {}; component_libraries = collections.defaultdict(list)
for dest, source in original.items():
    if dest.parent != frameworks: continue
    parts = source.resolve().parts
    if 'Cellar' in parts: component_libraries[parts[parts.index('Cellar') + 1]].append(dest.name)
for source in sorted(set(original.values()), key=str):
    resolved = source.resolve(); parts = resolved.parts
    if 'Cellar' not in parts: continue
    idx = parts.index('Cellar')
    cellar = pathlib.Path(*parts[:idx + 3]); package = parts[idx + 1]; version = parts[idx + 2]
    if package in formulas: continue
    target = license_dir / (package + '-' + version); target.mkdir()
    cellars[package] = cellar
    names = []
    for candidate in sorted(list(cellar.iterdir()) + list((cellar / 'share' / 'licenses').glob('**/*'))):
        if candidate.is_file() and LICENSE_NAME.match(candidate.name):
            name = candidate.name if not (target / candidate.name).exists() else candidate.relative_to(cellar).as_posix().replace('/', '__')
            shutil.copy2(candidate, target / name); names.append(name)
    for name in ['INSTALL_RECEIPT.json', 'sbom.spdx.json']:
        if (cellar / name).exists(): copy_redacted(cellar / name, target / name)
    spdx = download = None
    sbom = cellar / 'sbom.spdx.json'
    if sbom.exists():
        for entry in json.loads(sbom.read_text(encoding='utf-8')).get('packages', []):
            if entry.get('name') == package or entry.get('name', '').split('@')[0] == package.split('@')[0]:
                spdx = entry.get('licenseConcluded'); download = entry.get('downloadLocation'); break
    homebrew_version = None
    if (cellar / 'INSTALL_RECEIPT.json').exists():
        homebrew_version = json.loads((cellar / 'INSTALL_RECEIPT.json').read_text(encoding='utf-8')).get('homebrew_version')
    formulas[package] = {'version': version, 'licenseFiles': names, 'spdxConcluded': spdx, 'sourceArchive': download, 'bottleBuiltWithHomebrew': homebrew_version,
                         'libraries': sorted(component_libraries.get(package, [])),
                         'buildFormula': 'https://github.com/Homebrew/homebrew-core/blob/HEAD/Formula/' + package.split('@')[0][0] + '/' + package.split('@')[0] + '.rb'}
spec = importlib.util.spec_from_file_location('flayer_sources_table', root / 'scripts' / 'generate-sources-table.py')
sources_table = importlib.util.module_from_spec(spec); spec.loader.exec_module(sources_table)
homebrew_record = sources_table.load_record()
record_problems = []
source_built_record = homebrew_record.get('sourceBuilt', {})
source_built_manifests = {}  # name -> (build manifest of the keg, SHA-256 of that file)
if homebrew_record['release'] != app_version: record_problems.append(f"third_party/homebrew-formulae.json is for release {homebrew_record['release']}, this is {app_version}")
# The bundled set must equal the record: the bottles under "formulae" and the components the project builds itself under "sourceBuilt".
record_problems += release_records.bundled_set_problems(formulas, homebrew_record)
for name in sorted(set(formulas) & set(homebrew_record['formulae'])):
    recorded = homebrew_record['formulae'][name]
    if recorded['version'] != formulas[name]['version']: record_problems.append(f"{name}: bundled {formulas[name]['version']}, recorded {recorded['version']}")
    if formulas[name]['sourceArchive'] and not recorded['source'].startswith(formulas[name]['sourceArchive']): record_problems.append(f"{name}: recorded source {recorded['source']} differs from the package's {formulas[name]['sourceArchive']}")
if runtime_manifest:
    for name in sorted(set(formulas) & set(homebrew_record['formulae'])):
        recorded, built = homebrew_record['formulae'][name], runtime_manifest['formulae'].get(name)
        if not built: record_problems.append(f'{name}: not in the runtime prefix'); continue
        if (built['version'], built['bottleTag'], built['bottleSHA256']) != (recorded['version'], recorded['bottle']['tag'], recorded['bottle']['sha256']):
            record_problems.append(f"{name}: the runtime prefix holds {built['version']} / {built['bottleTag']} / {built['bottleSHA256']}, the record pins {recorded['version']} / {recorded['bottle']['tag']} / {recorded['bottle']['sha256']}")
# A development build takes the installed Homebrew package, which is never the source-built one: those components are not compared (and are marked as such).
for name in (sorted(set(formulas) & set(source_built_record)) if runtime_manifest else []):
    keg_manifest_file = cellars[name] / '.flayer' / 'build-manifest.json'
    if not keg_manifest_file.is_file(): record_problems.append(f'{name}: the keg has no .flayer/build-manifest.json (it was not made by scripts/build-ffmpeg.py)'); continue
    source_built_manifests[name] = (json.loads(keg_manifest_file.read_text(encoding='utf-8')), file_sha256(keg_manifest_file))
    record_problems += release_records.source_built_problems(name, formulas[name]['version'], formulas[name]['sourceArchive'], source_built_record[name],
                                                             runtime_manifest['formulae'].get(name), *source_built_manifests[name], runtime_checked=True)
record_problems += sources_table.problems_for(root)
if RUNTIME_PREFIX and source_built_record:
    # The filters are measured on the ffmpeg of the prefix, not read from a record: the list is release_records.REQUIRED_FILTERS plus the record's additions.
    listing = subprocess.run([str(RUNTIME_PREFIX / 'opt' / 'ffmpeg' / 'bin' / 'ffmpeg'), '-hide_banner', '-filters'], capture_output=True, text=True,
                             env={'PATH': '/usr/bin:/bin', 'HOME': str(RUNTIME_PREFIX)})
    record_problems += ['the ffmpeg of the runtime prefix failed to list its filters'] if listing.returncode else release_records.missing_filters(
        listing.stdout, release_records.required_filters(*source_built_record.values()))
if record_problems: fail('the Homebrew record and docs/SOURCES.md do not describe this build:\n  ' + '\n  '.join(record_problems))
for package, info in formulas.items():
    if package in source_built_record:
        built_here = package in source_built_manifests
        info['buildFormula'] = sources_table.formula_link({**homebrew_record, 'formulae': {package: source_built_record[package]['recipeBasis']}}, package)
        info['tapRevision'] = source_built_record[package]['recipeBasis']['tapRevision']
        info['patches'] = source_built_record[package]['patches']
        info['bottle'] = None
        info['origin'] = release_records.SOURCE_BUILT_ORIGIN if built_here else 'installed Homebrew (development build, not the source-built component)'
        # A development build bundles the installed Homebrew package: the source-built pin and its embedded libraries are not recorded for it.
        info['sourceArchiveSHA256'] = source_built_record[package]['sourceSHA256'] if built_here else None
        info['embedded'] = source_built_record[package].get('embedded', []) if built_here else []
        continue
    info['buildFormula'] = sources_table.formula_link(homebrew_record, package)
    info['tapRevision'] = homebrew_record['formulae'][package]['tapRevision']
    info['patches'] = homebrew_record['formulae'][package]['patches']
    info['bottle'] = {'tag': homebrew_record['formulae'][package]['bottle']['tag'], 'sha256': homebrew_record['formulae'][package]['bottle']['sha256'],
                      'url': homebrew_record['formulae'][package]['bottle']['url']}
added_texts = []
for entry in license_index['texts']:
    if entry['component'] not in formulas: continue
    bundled_version = formulas[entry['component']]['version']
    if bundled_version.split('_')[0] != entry['version']:
        fail(f"licence text {entry['file']} is pinned for {entry['component']} {entry['version']} but this build bundles {bundled_version}; refresh third_party/licenses/index.json")
    destination = license_dir / (entry['component'] + '-' + bundled_version) / entry['dest']
    if destination.exists():
        # The keg of a source-built component already carries this text (the libmysofa notices, written by scripts/build-ffmpeg.py from the pinned
        # archive): it must be the pinned text, byte for byte; a difference stops the packaging instead of being overwritten.
        if destination.read_bytes() != (root / 'third_party/licenses' / entry['file']).read_bytes():
            fail(f"{entry['component']} {bundled_version}: the package's {entry['dest']} differs from the pinned text third_party/licenses/{entry['file']}; rebuild the component or refresh the pinned text")
    else:
        shutil.copy2(root / 'third_party/licenses' / entry['file'], destination)
        formulas[entry['component']]['licenseFiles'].append(entry['dest'])
    added_texts.append({'component': entry['component'], 'version': bundled_version, 'file': str(destination.relative_to(license_dir)), 'sha256': entry['sha256'], 'sourceURL': entry['sourceURL']})
# Build provenance of every source-built component: the build manifest, the configure line, the feature set and the script that made it.
for package in sorted(source_built_manifests):
    build_folder = license_dir / (package + '-' + formulas[package]['version']) / 'Build'; build_folder.mkdir()
    for file in sorted((cellars[package] / '.flayer').iterdir()):
        if file.is_file(): copy_redacted(file, build_folder / file.name)
    if not (build_folder / 'build-manifest.json').is_file() or not (build_folder / 'build-ffmpeg.py').is_file(): fail(f'{package}: the keg lacks its build manifest or build script')
# The surround data file (HRTF data of the sofalizer filter) and the licence text and attribution that Apache-2.0 requires with it.
audio_licence_dir = license_dir / release_records.AUDIO_LICENCE_FOLDER; audio_licence_dir.mkdir()
(resources / release_records.AUDIO_DATA_FOLDER).mkdir()
for entry in release_records.audio_data_entries(audio_data_index):
    shutil.copy2(root / 'third_party/audio-data' / entry['file'], resources / release_records.AUDIO_DATA_FOLDER / pathlib.Path(entry['dest']).name)
    shutil.copy2(root / 'third_party/audio-data' / entry['licenceFile'], audio_licence_dir / entry['licenceFile'])
(audio_licence_dir / 'NOTICE-SADIE-II.txt').write_text(release_records.notice_text(audio_data_index), encoding='utf-8')
shutil.copy2(root / 'third_party/audio-data/index.json', audio_licence_dir / '00 Record.json')
audio_bundle_problems = release_records.audio_data_bundle_problems(audio_data_index, resources)
if audio_bundle_problems: fail('the surround data is not in the bundle:\n  ' + '\n  '.join(audio_bundle_problems))
# The bundled VAD model (Contents/Resources/ModelData/, read by ModelDataLocator) and the licence text and attribution that MIT requires with it.
model_licence_dir = license_dir / release_records.MODEL_LICENCE_FOLDER; model_licence_dir.mkdir()
(resources / release_records.MODEL_DATA_FOLDER).mkdir()
for entry in release_records.model_data_entries(model_data_index):
    shutil.copy2(root / 'third_party/model-data' / entry['file'], resources / release_records.MODEL_DATA_FOLDER / pathlib.Path(entry['dest']).name)
    shutil.copy2(root / 'third_party/model-data' / entry['licenceFile'], model_licence_dir / entry['licenceFile'])
(model_licence_dir / release_records.MODEL_NOTICE_FILE).write_text(release_records.notice_text(model_data_index), encoding='utf-8')
shutil.copy2(root / 'third_party/model-data/index.json', model_licence_dir / '00 Record.json')
model_bundle_problems = release_records.model_data_bundle_problems(model_data_index, resources)
if model_bundle_problems: fail('the model data is not in the bundle:\n  ' + '\n  '.join(model_bundle_problems))
missing = []; problems = []
for package, info in formulas.items():
    folder = license_dir / (package + '-' + info['version'])
    real = [n for n in info['licenseFiles'] if (folder / n).stat().st_size >= MINIMUM_TEXT_BYTES]
    if not real and package not in license_index.get('exemptions', {}): missing.append(package)
    for own in license_index.get('requiredOwnFiles', {}).get(package, []):
        if own not in info['licenseFiles']: problems.append(f'{package} {info["version"]}: required licence file {own} not found in the installed package')
if missing: problems.append('components without a licence text: ' + ', '.join(sorted(missing)))
shutil.copy2(root / 'LICENSE', resources / 'LICENSE')
for name, source_name in [('THIRD_PARTY_NOTICES.md', 'THIRD_PARTY_NOTICES.md'), ('ACKNOWLEDGEMENTS.md', 'ACKNOWLEDGEMENTS.md'), ('SOURCES.md', 'docs/SOURCES.md')]:
    if not (root / source_name).is_file(): problems.append('missing document ' + source_name)
    else: shutil.copy2(root / source_name, resources / name)
shutil.copytree(mpv_provenance_dir, license_dir / 'PatchedMPV', symlinks=False)
(license_dir / 'PatchedMPV' / '00 Build manifest.json').write_text(json.dumps({**json.loads(provenance_file.read_text(encoding='utf-8')), 'loadCommands': native_mpv_provenance['loadCommands']}, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
if whisper: shutil.copytree(whisper_provenance_dir, license_dir / 'WhisperCLI', symlinks=False)
shutil.copytree(helper_dist / 'licenses', license_dir / 'LiveHelpers', ignore=shutil.ignore_patterns('__pycache__', '*.pyc'))
shutil.copy2(helper_dist / '00 Build manifest.json', license_dir / 'LiveHelpers-build.json')
helper_texts = license_dir / 'LiveHelpers-native'; helper_texts.mkdir()
for entry in license_index['helperTexts']:
    shutil.copy2(root / 'third_party/licenses' / entry['file'], helper_texts / entry['dest'])
    added_texts.append({'component': entry['component'] + ' (inside the helper applications)', 'version': entry['version'], 'file': 'LiveHelpers-native/' + entry['dest'], 'sha256': entry['sha256'], 'sourceURL': entry['sourceURL']})
font_texts = license_dir / 'Fonts'; font_texts.mkdir()
for entry in license_index.get('fontTexts', []):
    shutil.copy2(root / 'third_party/licenses' / entry['file'], font_texts / entry['dest'])
    added_texts.append({'component': entry['component'] + ' (outline of the wordmark)', 'version': entry['version'], 'file': 'Fonts/' + entry['dest'], 'sha256': entry['sha256'], 'sourceURL': entry['sourceURL']})
helper_licence_folders = sorted(x for x in (license_dir / 'LiveHelpers').iterdir() if x.is_dir() or x.name.endswith('.txt'))
for folder in helper_licence_folders:
    if folder.is_dir() and not any(f.is_file() for f in folder.rglob('*')): problems.append('empty licence folder for helper component ' + folder.name)
for expected_component in ['streamlink-' + helper_manifest['streamlink'], 'yt-dlp-' + helper_manifest['yt-dlp'], 'Python-PSF-LICENSE.txt']:
    if not (license_dir / 'LiveHelpers' / expected_component).exists(): problems.append('helper licence missing: ' + expected_component)
if whisper:
    problems += whisper_module.bundle_provenance_problems(license_dir / 'WhisperCLI')
if problems: sys.exit('Licence check failed:\n  ' + '\n  '.join(problems))

# helper versions: what the helpers report must be what their build manifest states
helper_versions = {}
for name, bundle_name in HELPERS:
    reported = run([helpers / bundle_name / 'Contents/MacOS' / name, '--version'], True, timeout=120).strip().splitlines()[-1]
    helper_versions[name] = reported
    if helper_manifest[name] not in reported: sys.exit(f'{name} reports "{reported}" but its build manifest says {helper_manifest[name]}')

# whisper-cli reports what it is: the version of its build manifest must be what the program in the bundle says.
whisper_reported = None
if whisper:
    whisper_run = subprocess.run([str(helpers / 'whisper-cli'), '--version'], capture_output=True, text=True, timeout=120, env={'PATH': '/usr/bin:/bin', 'HOME': '/var/empty'})
    whisper_reported = (whisper_run.stdout + whisper_run.stderr).strip()
    whisper_version_problems = whisper_module.check_reported_version(whisper_reported, whisper_run.returncode, whisper_version)
    if whisper_version_problems: sys.exit('whisper-cli: ' + '; '.join(whisper_version_problems))

REPLACEMENT = ('The libraries in Contents/Frameworks (and libmpv) are separate dynamic libraries loaded by relative paths. To use a modified library, '
               'build it from the source named in SOURCES.md (the FFmpeg libraries with scripts/build-ffmpeg.py, which fixes the configure options and the libraries they link, and with the same major versions as the ones in the bundle), copy it over the file of the same name in Contents/Frameworks, then sign again: '
               'codesign --force --sign - Contents/Frameworks/<library> and codesign --force --deep --sign - Flayer.app (or your own identity). '
               'The helper applications are frozen Python programs; rebuild them with scripts/build-live-helpers.py. '
               'Contents/Helpers/whisper-cli is one static program: rebuild it from the source named in SOURCES.md with scripts/build-whisper-cli.py, copy it over the file of the same name, then sign again.')
notes = [
    'Flayer ' + app_version + ' (' + a.edition + ' edition). Free software under the GNU General Public License, version 3 or (at your option) any later version.',
    'This folder holds the licence texts of the components in this application and the records of how they were obtained. It is not a notarized release; the signature is ad hoc.',
    '',
    'Top level of Contents/Resources: LICENSE, THIRD_PARTY_NOTICES.md, ACKNOWLEDGEMENTS.md, SOURCES.md (where the source of every component is, and the written offer for it), 01 Dependency manifest.json.',
    '',
    'libmpv: mpv ' + mpv_version + ', built by scripts/build-patched-mpv.py with three upstream patches; the source archive, the patches, the build script and the build manifest are in PatchedMPV/.',
    'mpv source: ' + native_mpv_provenance['sourceURL'] + ' (SHA-256 ' + native_mpv_provenance['sourceArchiveSHA256'] + ')',
    'FFmpeg (the avcodec, avdevice, avfilter, avformat, avutil, swresample and swscale libraries and the ffmpeg and ffprobe programs): built from source by scripts/build-ffmpeg.py, with libmysofa statically linked into libavfilter for the sofalizer filter; it is not the Homebrew bottle. '
    'The source archives, the configure options, the differences from the Homebrew bottle (among them: no yadif_videotoolbox filter, because the build machine has no Metal compiler) and the licence notices of libmysofa are in ffmpeg-<version>/ (Build/ holds the build manifest, the configure arguments and the build script).',
    'Other libraries: Homebrew bottles (' + (runtime_manifest['bottleTag'] if runtime_manifest else 'installed Homebrew, development build') + ' at the versions pinned in third_party/homebrew-formulae.json), unchanged apart from the rewritten install names and a fresh ad-hoc signature; one folder per component, name-version, with its licence texts and its SPDX inventory.',
    'Surround data: Contents/Resources/AudioData/ holds the HRTF data file of the sofalizer filter, a modified subset of the SADIE II database (University of York), Apache-2.0; its licence text, attribution and record are in AudioData-SADIE-II/. The data is separate from the program and not covered by the GNU General Public License.',
    'Model data: Contents/Resources/ModelData/ holds the speech-detection (VAD) model that whisper-cli uses to skip parts without speech, Silero VAD v5.1.2 (Silero Team) in the ggml conversion of the whisper.cpp project, unchanged, MIT; its licence text, attribution and record are in ModelData-Silero-VAD/. The model is separate from the program and not covered by the GNU General Public License.',
    'Requirements: Apple Silicon (arm64) and macOS ' + (CLAIMED_MINIMUM or '(development build: the highest minimum of its files)') + ' or later. Every Mach-O file in this bundle was checked for that (see machOInventory in 01 Dependency manifest.json).',
    ('whisper-cli: whisper.cpp ' + whisper_version + ' with ggml (MIT), built by scripts/build-whisper-cli.py as one static program with Metal and Accelerate in Contents/Helpers/whisper-cli; it carries no model. The source archive address, its SHA-256, the build script and the build manifest are in WhisperCLI/.'
     if whisper else 'whisper-cli: not included in this development build.'),
    'Helper applications: FlayerYTDLP.app (yt-dlp ' + helper_manifest['yt-dlp'] + ') and FlayerStreamlink.app (streamlink ' + helper_manifest['streamlink'] + '), frozen with PyInstaller; licences in LiveHelpers/ and LiveHelpers-native/.',
    'Licence texts that the packages do not carry were added from upstream at the bundled version; each file, its SHA-256 and its address are listed under licenseTextsAdded in 01 Dependency manifest.json.',
    '',
    REPLACEMENT,
]
(license_dir / '00 Third-party source and distribution notes.txt').write_text('\n'.join(notes) + '\n', encoding='utf-8')


def macho_files(directory):
    magic = {b'\xfe\xed\xfa\xce', b'\xce\xfa\xed\xfe', b'\xfe\xed\xfa\xcf', b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca'}
    for file in directory.rglob('*'):
        if file.is_file() and not file.is_symlink():
            with file.open('rb') as f: header = f.read(4)
            if header in magic: yield file


helper_binaries = list(macho_files(helpers))
# The claim is checked against EVERY Mach-O file of the bundle: the executable, the libraries, ffmpeg and ffprobe, and every program inside the
# helper applications. A file above the claim, or one that is not arm64, stops the build and is listed. LSMinimumSystemVersion is the claim; it is
# never derived upward. Without a claim (development builds only) the highest minimum found is used, and at least the one of Package.swift.
app_inventory = macho_audit.inventory(app)
highest_minimum = macho_audit.highest_minimum(app_inventory)
derived_minimum = '.'.join(str(x) for x in max(macho_audit.parse_version(highest_minimum)[:2], (14, 0)))
minimum_system = CLAIMED_MINIMUM or derived_minimum
inventory_problems = macho_audit.check_inventory(app_inventory, minimum_system)
if inventory_problems:
    sys.exit(f'The bundle does not meet the claimed minimum, macOS {minimum_system} on Apple Silicon ({len(inventory_problems)} files):\n  ' + '\n  '.join(inventory_problems))
readme_problems = readme_minimum_problems(root, minimum_system)
if readme_problems: sys.exit('\n'.join(readme_problems) + '\ncorrect it in scripts/public-export-stubs/README.md and README.zh-CN.md')
component_minimum = {}
for entry in app_inventory:
    if entry['path'].startswith('Contents/Frameworks/'): component_minimum[entry['path'].split('/')[-1]] = max((sl['minos'] for sl in entry['slices']), key=macho_audit.parse_version)
for info_ in formulas.values():
    info_['minimumMacOS'] = max((component_minimum[x] for x in info_['libraries']), key=macho_audit.parse_version) if info_['libraries'] else None
helper_app_paths = tuple('Contents/Helpers/' + name + '/' for _, name in HELPERS)
inventory_summary = {'files': len(app_inventory), 'byMinimumAndArchitecture': macho_audit.summarise(app_inventory), 'highestMinimum': highest_minimum,
                     'claimedMinimum': CLAIMED_MINIMUM,
                     'helperApplications': {name: sum(1 for e in app_inventory if e['path'].startswith('Contents/Helpers/' + name + '/')) for _, name in HELPERS},
                     'perFile': [{'path': e['path'], 'minos': e['slices'][0]['minos'], 'arch': ','.join(sl['arch'] for sl in e['slices'])}
                                 for e in app_inventory if not e['path'].startswith(helper_app_paths)],
                     'perFileScope': 'every Mach-O file outside the two helper applications; inside them only the counts above (all files were checked)'}
# Extensions in PlaylistStore.mediaExtensions that resolve to a dynamic type on a stock
# macOS 27 (checked with UTType(filenameExtension:)). Disc images and playlists that have a
# system type are claimed by that type below. An import only applies while no installed app
# exports a type for the same extension (some sequence editors claim .ape/.dat); .spx always
# resolves to System Profiler documents, and .dat to whatever claims it, so neither is declared.
imported_media_types = [
    ('app.flayer.media.mpeg1-video', 'MPEG-1 视频', ['m1v'], 'public.movie'),
    ('app.flayer.media.mpeg-audio', 'MPEG 音频', ['mpa'], 'public.audio'),
    ('app.flayer.media.monkeys-audio', "Monkey's Audio", ['ape'], 'public.audio'),
    ('app.flayer.media.wavpack', 'WavPack 音频', ['wv'], 'public.audio'),
    ('app.flayer.media.musepack', 'Musepack 音频', ['mpc'], 'public.audio'),
    ('app.flayer.media.tak', 'TAK 无损音频', ['tak'], 'public.audio'),
    ('app.flayer.media.tta', 'True Audio', ['tta'], 'public.audio'),
    ('app.flayer.media.alac-raw', 'ALAC 原始音频', ['alac'], 'public.audio'),
    ('app.flayer.media.dsd', 'DSD 音频', ['dsf', 'dff'], 'public.audio'),
    ('app.flayer.media.dvd-ifo', 'DVD 信息文件', ['ifo'], 'public.data'),
    ('app.flayer.playlist.cue', 'CUE 曲目表', ['cue'], 'public.playlist'),
    ('app.flayer.playlist.wpl', 'Windows Media 播放列表', ['wpl'], 'public.playlist'),
    ('app.flayer.playlist.xspf', 'XSPF 播放列表', ['xspf'], 'public.playlist'),
]
info = {'CFBundleName': 'Flayer', 'CFBundleDisplayName': 'Flayer', 'CFBundleIdentifier': 'app.flayer.Flayer', 'CFBundleExecutable': 'Flayer',
        'FlayerEdition': a.edition,
        'CFBundleIconFile': 'Flayer.icns', 'CFBundleDevelopmentRegion': 'en', 'CFBundleLocalizations': flayer_l10n.bundle_localizations(root / flayer_l10n.TABLE_DIRECTORY),
        'CFBundlePackageType': 'APPL', 'CFBundleShortVersionString': app_version, 'CFBundleVersion': app_build, 'LSMinimumSystemVersion': minimum_system,
        'NSHumanReadableCopyright': app_copyright,
        'NSHighResolutionCapable': True, 'NSPrincipalClass': 'NSApplication',
        'CFBundleURLTypes': [{'CFBundleURLName': 'Flayer media link', 'CFBundleURLSchemes': ['flayer']}],
        # Content types, not extension lists: with LSItemContentTypes present the system ignores
        # CFBundleTypeExtensions. Formats macOS has no type for are declared below.
        'CFBundleDocumentTypes': [
            {'CFBundleTypeName': '影片', 'CFBundleTypeRole': 'Viewer', 'LSHandlerRank': 'Alternate', 'LSItemContentTypes': ['public.movie', 'public.audiovisual-content']},
            {'CFBundleTypeName': '音频', 'CFBundleTypeRole': 'Viewer', 'LSHandlerRank': 'Alternate', 'LSItemContentTypes': ['public.audio']},
            {'CFBundleTypeName': '光盘映像与蓝光目录', 'CFBundleTypeRole': 'Viewer', 'LSHandlerRank': 'Alternate', 'LSItemContentTypes': ['public.iso-image', 'public.avchd-content']},
            {'CFBundleTypeName': '播放列表', 'CFBundleTypeRole': 'Viewer', 'LSHandlerRank': 'Alternate', 'LSItemContentTypes': ['public.m3u-playlist', 'public.pls-playlist']},
            {'CFBundleTypeName': '其他音视频格式', 'CFBundleTypeRole': 'Viewer', 'LSHandlerRank': 'Default', 'LSItemContentTypes': [t[0] for t in imported_media_types]}],
        'UTImportedTypeDeclarations': [{'UTTypeIdentifier': identifier, 'UTTypeDescription': description, 'UTTypeConformsTo': [conforms, 'public.data'],
                                        'UTTypeTagSpecification': {'public.filename-extension': extensions}} for identifier, description, extensions, conforms in imported_media_types],
        'NSServices': [{'NSMenuItem': {'default': '用 Flayer 打开链接'}, 'NSMessage': 'openFlayerLink', 'NSPortName': 'Flayer', 'NSSendTypes': ['NSStringPboardType', 'public.utf8-plain-text']}],
        'NSSpeechRecognitionUsageDescription': '将所选媒体的语音转写为字幕。', 'NSMicrophoneUsageDescription': '在用户选择录制麦克风时采集音频。',
        'NSCameraUsageDescription': '在“打开 › 摄像头/其他设备”中播放摄像头或采集卡画面。',
        'NSAppleEventsUsageDescription': '在“收尾处理”设定的关机操作倒计时结束后，请求系统关机。',
        'NSLocalNetworkUsageDescription': '连接您添加的局域网中的媒体服务器、WebDAV 和 SMB 共享，并播放其中的媒体。',
        'NSNetworkVolumesUsageDescription': '读取已连接的 SMB 共享中的媒体文件。',
        # The system engine (AVPlayer) reads remote files through the byte cache's plain-http loopback server
        # (http://127.0.0.1:<port>/...). NSAllowsLocalNetworking exempts only local addresses from App Transport
        # Security; every other connection keeps the default rules.
        'NSAppTransportSecurity': {'NSAllowsLocalNetworking': True}}
with (app / 'Contents' / 'Info.plist').open('wb') as f: plistlib.dump(info, f)
if issue := app_edition_issue(app, a.edition): sys.exit(issue)
# Localizations: Chinese source strings are the keys (Sources/Flayer/Core/FlayerL10n.swift).
# One <code>.lproj per language, built from Sources/Flayer/Resources/Localization/<code>.json (scripts/flayer_l10n.py);
# zh-Hans.lproj only declares the source language.
try:
    l10n_tables = flayer_l10n.load_tables(root / flayer_l10n.TABLE_DIRECTORY)
    flayer_l10n.validate(l10n_tables)
except flayer_l10n.LocalizationError as error:
    fail(str(error))
l10n = l10n_tables['en']
cjk = re.compile('[㐀-鿿豈-﫿　-〿＀-￯]')
for section in ['strings', 'infoPlist', 'servicesMenu']:
    bad = [k for k, v in l10n[section].items() if not isinstance(v, str) or not v.strip() or cjk.search(v)]
    if bad: sys.exit('English localization has empty or Chinese values in ' + section + ': ' + ', '.join(bad[:5]))


def display_strings(value, key=None):
    if isinstance(value, dict): return [s for k, v in value.items() for s in display_strings(v, k)]
    if isinstance(value, list): return [s for v in value for s in display_strings(v, key)]
    return [value] if isinstance(value, str) and key in ('CFBundleTypeName', 'UTTypeDescription') else []


plist_keys = [k for k in info if k.endswith('UsageDescription')]
missing_l10n = [s for s in display_strings(info) if s not in l10n['infoPlist'] and cjk.search(s)] + [k for k in plist_keys if k not in l10n['infoPlist']]
missing_l10n += [s['NSMenuItem']['default'] for s in info.get('NSServices', []) if s['NSMenuItem']['default'] not in l10n['servicesMenu']]
if missing_l10n: sys.exit('Info.plist strings without an English entry: ' + ', '.join(missing_l10n))
for language in flayer_l10n.languages(root / flayer_l10n.TABLE_DIRECTORY):
    for written in flayer_l10n.write_lproj(resources, language, l10n_tables):
        run(['plutil', '-lint', '-s', str(written)])


def brew_version():
    if RUNTIME_PREFIX: return None  # a release never reads the installed Homebrew
    try: return run(['brew', '--version'], True, timeout=60).strip().splitlines()[0]
    except Exception: return None


components = [{'name': 'mpv (libmpv)', 'version': mpv_version, 'origin': 'built by scripts/build-patched-mpv.py, patches listed in nativeMPV', 'spdxConcluded': 'GPL-2.0-or-later',
               'sourceArchive': native_mpv_provenance['sourceURL'], 'sourceArchiveSHA256': native_mpv_provenance['sourceArchiveSHA256'], 'libraries': ['libmpv.2.dylib'],
               'minimumMacOS': component_minimum.get('libmpv.2.dylib'), 'deploymentTarget': native_mpv_provenance.get('deploymentTarget')}]
components += [{'name': package, 'version': info_['version'], 'origin': info_.get('origin', 'Homebrew bottle'), 'spdxConcluded': info_['spdxConcluded'], 'sourceArchive': info_['sourceArchive'],
                'libraries': info_['libraries'], 'licenseFiles': info_['licenseFiles'], 'bottle': info_.get('bottle'), 'minimumMacOS': info_.get('minimumMacOS'),
                **({'sourceArchiveSHA256': info_['sourceArchiveSHA256'], 'configure': source_built_record[package]['configure'], 'embeddedLibraries': info_['embedded'],
                    'recipeBasis': source_built_record[package]['recipeBasis'], 'differencesFromBottle': source_built_record[package]['deviationsFromBottle'],
                    'requiredFilters': release_records.required_filters(source_built_record[package]),
                    'buildManifestSHA256': source_built_manifests[package][1],
                    'provenance': 'Licenses/' + package + '-' + info_['version'] + '/Build/'} if package in source_built_manifests
                   else {'sourceArchiveSHA256': None} if package in source_built_record else {})}
               for package, info_ in sorted(formulas.items())]
if whisper:
    components.append({'name': 'whisper.cpp (whisper-cli)', 'version': whisper_version, 'origin': 'built by scripts/build-whisper-cli.py', 'spdxConcluded': 'MIT',
                       'sourceArchive': whisper['sourceURL'], 'sourceArchiveSHA256': whisper['sourceArchiveSHA256'], 'minimumMacOS': next((e['slices'][0]['minos'] for e in app_inventory if e['path'] == 'Contents/Helpers/whisper-cli'), None),
                       'deploymentTarget': whisper['deploymentTarget'], 'helper': 'Contents/Helpers/whisper-cli', 'reportedVersion': whisper_reported, 'provenance': 'Licenses/WhisperCLI/'})
components += [{'name': name, 'version': helper_manifest[name], 'origin': 'frozen with PyInstaller by scripts/build-live-helpers.py', 'reportedVersion': helper_versions[name],
                'helperApplication': bundle_name, 'sourceArchive': [u for u in helper_manifest['sourceURLs'] if name in u][0]} for name, bundle_name in HELPERS]
components.append({'name': 'PyInstaller', 'version': helper_manifest['pyinstaller'], 'origin': 'runtime of both helper applications', 'sourceArchive': 'https://github.com/pyinstaller/pyinstaller/tree/v' + helper_manifest['pyinstaller']})
manifest = {'bundle': 'Flayer.app', 'version': app_version, 'edition': a.edition, 'architecture': run(['lipo', '-archs', str(mac / 'Flayer')], True).strip(),
            'sourceIdentity': build_source, 'nameCheck': name_check_mode,
            'applicationIcon': icon_identity,
            'embeddedMetadataKey': embedded_metadata_key is not None,
            'minimumMacOS': minimum_system, 'minimumMacOSClaimed': bool(CLAIMED_MINIMUM), 'supportedArchitectures': ['arm64'], 'machOInventory': inventory_summary,
            'developmentBuild': RUNTIME_PREFIX is None,
            'runtimeLibraries': ({'bottleTag': runtime_manifest['bottleTag'], 'manifestFormulae': len(runtime_manifest['formulae']),
                                  'sourceBuilt': sorted(source_built_manifests),
                                  'manifestSHA256': file_sha256(RUNTIME_PREFIX / 'runtime-manifest.json'),
                                  'note': 'Homebrew bottles for this tag at the versions pinned in third_party/homebrew-formulae.json, relocated and signed again by scripts/fetch-runtime-libraries.py; the components listed under sourceBuilt were built by the project from source (scripts/build-ffmpeg.py) and installed into the prefix by its second stage'}
                                 if runtime_manifest else 'installed Homebrew (development build, not a release)'),
            'libraries': sorted(x.name for x in frameworks.iterdir()), 'helpers': ['ffmpeg', 'ffprobe'] + (['whisper-cli'] if whisper else []) + live_helpers,
            'surroundData': [{'file': 'Contents/Resources/AudioData/' + pathlib.Path(e['dest']).name, 'bytes': e['bytes'], 'sha256': e['sha256'], 'licence': e['licence'], 'copyright': e['copyright'],
                              'modified': e['modified'], 'modification': e['modification'], 'source': e['source']['recordURL'], 'doi': e['source']['doi'],
                              'licenceFile': 'Contents/Resources/Licenses/' + release_records.AUDIO_LICENCE_FOLDER + '/' + e['licenceFile']} for e in release_records.audio_data_entries(audio_data_index)],
            'modelData': [{'file': 'Contents/Resources/' + release_records.MODEL_DATA_FOLDER + '/' + pathlib.Path(e['dest']).name, 'bytes': e['bytes'], 'sha256': e['sha256'], 'licence': e['licence'],
                           'copyright': e['copyright'], 'modified': e['modified'], 'source': e['source']['downloadURL'], 'licenceSource': e['source']['licenceURL'],
                           'licenceFile': 'Contents/Resources/Licenses/' + release_records.MODEL_LICENCE_FOLDER + '/' + e['licenceFile']} for e in release_records.model_data_entries(model_data_index)],
            'components': components, 'formulas': formulas, 'licenseTextsAdded': added_texts, 'missingLicenseTexts': missing,
            'homebrew': brew_version(),
            'replacement': REPLACEMENT,
            'signingIdentity': 'ad-hoc' if a.sign == '-' else a.sign,
            'notarized': False, 'noHomebrewAccountTested': False}
manifest['nativeMPV'] = native_mpv_provenance
manifest['nativeWhisper'] = whisper  # None in a development build without --whisper-build: the helper is absent
(resources / '01 Dependency manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
scrubbed = {file.relative_to(app).as_posix(): n for file in [mac / 'Flayer', *sorted(frameworks.iterdir())] if (n := scrub_binary(file))}
manifest['buildPathsReplaced'] = scrubbed
(resources / '01 Dependency manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
sign_options = [] if a.sign == '-' else ['--options', 'runtime', '--timestamp']
for file in helper_binaries:
    if any(dep.startswith((*FORBIDDEN_LOAD_ROOTS, '/Library/Frameworks')) for dep in deps(file)):
        sys.exit('External dependency in standalone helper: ' + str(file))
for file in [*frameworks.iterdir(), *helper_binaries]:
    run(['codesign', '--force', '--sign', a.sign, *sign_options, str(file)])
for nested in sorted(helpers.rglob('*.app'), key=lambda x: len(x.parts), reverse=True):
    run(['codesign', '--force', '--sign', a.sign, *sign_options, str(nested)])
manifest['bundledLibrarySHA256'] = {file.name: hashlib.sha256(file.read_bytes()).hexdigest() for file in sorted(frameworks.iterdir())}
(resources / '01 Dependency manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
run(['codesign', '--force', '--sign', a.sign, *sign_options, str(app)])
run(['codesign', '--verify', '--deep', '--strict', str(app)])
if whisper:
    # After the final signature: the program of the staged bundle, as signed, still runs and still names the version of its manifest.
    final_run = subprocess.run([str(helpers / 'whisper-cli'), '--version'], capture_output=True, text=True, timeout=120, env={'PATH': '/usr/bin:/bin', 'HOME': '/var/empty'})
    final_problems = whisper_module.check_reported_version(final_run.stdout + final_run.stderr, final_run.returncode, whisper_version)
    if final_problems: sys.exit('whisper-cli after the final signature: ' + '; '.join(final_problems))


def scan_for_build_paths(directory):
    needles = [p.encode('utf-8') for p in BUILD_PREFIXES]
    hits = []
    for file in sorted(directory.rglob('*')):
        if file.is_file() and not file.is_symlink():
            data = file.read_bytes()
            if any(n in data for n in needles): hits.append(file.relative_to(directory).as_posix())
    return hits


def refuse_bundle(message):
    fail(message)  # the staging folder is removed on exit


# The metadata key resource is present exactly when it was asked for, is well formed, and the key is in no other file of the bundle.
try: metadata_key_state = release_metadata_key.check_resource(resources)
except release_metadata_key.MetadataKeyFailure as error: refuse_bundle(str(error) + ' (the bundle was removed)')
if (metadata_key_state is not None) != (embedded_metadata_key is not None):
    refuse_bundle('the metadata key resource is ' + ('present although --embed-release-metadata-key was not given' if metadata_key_state else 'missing although --embed-release-metadata-key was given') + ' (the bundle was removed)')
if embedded_metadata_key is not None:
    copies = release_metadata_key.files_containing(app, embedded_metadata_key, except_path=metadata_key_file)
    if copies: refuse_bundle(f'the metadata key appears in {len(copies)} files besides its resource, for example ' + ', '.join(copies[:5]) + ' (the bundle was removed)')
audio_final_problems = release_records.audio_data_bundle_problems(audio_data_index, resources)
if audio_final_problems: refuse_bundle('the finished bundle has no valid surround data: ' + '; '.join(audio_final_problems) + ' (the bundle was removed)')
model_final_problems = release_records.model_data_bundle_problems(model_data_index, resources)
if model_final_problems: refuse_bundle('the finished bundle has no valid model data: ' + '; '.join(model_final_problems) + ' (the bundle was removed)')
leaks = scan_for_build_paths(app)
if leaks: refuse_bundle(f'{len(leaks)} files of the bundle still carry a folder of the build machine, for example ' + ', '.join(leaks[:5]) + ' (the bundle was removed)')
if a.edition == 'public' and name_check_available:
    checker = load_name_checker(a.name_check_root)
    words, _ = checker.load_config()
    found = checker.check_entries(checker.export_entries(app), words, list(checker.load_bundle_exempt()))
    if found: refuse_bundle(f'the finished public bundle fails the forbidden-name check ({len(found)}), for example ' + '; '.join(x.rsplit(': ', 1)[-1] for x in found[:5]) + ' (the bundle was removed)')
if hashlib.sha256((resources / 'Flayer.icns').read_bytes()).hexdigest() != icon_identity['sha256']:
    sys.exit('Packaged icon differs from the verified branding asset.')
if plistlib.loads((app / 'Contents/Info.plist').read_bytes()).get('CFBundleIconFile') != 'Flayer.icns':
    sys.exit('Packaged icon Info.plist entry is missing.')
if a.edition == 'public':
    leaked = scan_for_port_header(app)
    if leaked: sys.exit('Public edition contains the compatibility-pack port header: ' + ', '.join(leaked[:5]))
if final_app.exists(): shutil.rmtree(final_app)
os.replace(app, final_app)
app = final_app
run(['codesign', '--verify', '--deep', '--strict', str(app)])
if a.notary_profile:
    archive = app.parent / 'Flayer-notarization.zip'
    if archive.exists(): archive.unlink()
    run(['ditto', '-c', '-k', '--keepParent', str(app), str(archive)])
    run(['xcrun', 'notarytool', 'submit', str(archive), '--keychain-profile', a.notary_profile, '--wait'])
    run(['xcrun', 'stapler', 'staple', str(app)])
    run(['xcrun', 'stapler', 'validate', str(app)])
print(json.dumps({'app': str(app), 'version': app_version, 'edition': a.edition, 'libmpv': mpv_version, 'whisperCLI': whisper_version if whisper else None, 'libraries': len(copied), 'components': len(components),
                  'licenseTextsAdded': len(added_texts), 'missingLicenseTexts': missing, 'notarized': bool(a.notary_profile)}, ensure_ascii=False))
