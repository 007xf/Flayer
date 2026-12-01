# Building Flayer

## Requirements

- **Building and running from source:** macOS 15 or newer (`Package.swift` sets the 15.0 deployment target, and the
  compiler enforces the availability of every API the source uses at that target), on Apple Silicon. Intel Macs are not
  supported: the scripts that build the runtime components require arm64.
- **The packaged release (disk image):** Apple Silicon (arm64) only, macOS 15.0 or later. Intel is not supported in this
  release. Every Mach-O file in the bundle (the executable, libmpv, the libraries, `ffmpeg`, `ffprobe` and `whisper-cli`, and the
  programs inside the two helper applications) is arm64 with a minimum system version of at most 15.0; the packaging
  script checks that and sets `LSMinimumSystemVersion` and `minimumMacOS` in the dependency manifest to the claimed value.
- **What was tested:** the application was run and tested on macOS 27.2 only (Apple Silicon). Support for macOS 15 and 26
  rests on build settings and static checks (see "Static check for older systems" below), not on having run it there.
  No older system can be started on the build machine. On macOS before 26 the interface uses standard material
  backgrounds instead of the newer glass material; Apple's on-device translation needs macOS 15.
- Swift 5.9+ (tested with Swift 6.4 from Command Line Tools)
- Full Xcode **not** required for the shipping AppKit UI
- **Building the release runtime:** CMake 3.5 or newer and Ninja as build tools (not bundled, nothing of them is linked), the
  Command Line Tools, and Python 3. FFmpeg is built by the project (see "Packaging a release"); without Xcode's Metal compiler
  the build leaves out one filter, `yadif_videotoolbox` (see "What the FFmpeg build differs in").

## Command Line Tools specifics

Two environment quirks are handled by the build:

1. Swift 6.4 defaults to the SwiftBuild/XCBuild backend, which is unavailable with
   CLT only:
   `error: Could not initialize build system / Unknown error parsing property list`
   → always pass `--build-system native`.

2. `Testing.framework` ships inside CLT but outside the default framework search
   path. The Makefile adds it explicitly:
   ```bash
   make test
   ```
   which expands to:
   ```bash
   swift test --build-system native --no-parallel \
     -Xswiftc -F/Library/Developer/CommandLineTools/Library/Developer/Frameworks \
     -Xlinker -F/Library/Developer/CommandLineTools/Library/Developer/Frameworks \
     -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks
   ```

3. `make test` runs one test at a time (`--no-parallel`), and that run is the one that counts. All tests share one
   process and about half of the test files are bound to the main actor; with tests in parallel, each test's wall time
   includes its wait for the main actor, so a bound such as "returns within two seconds" measures the queue instead of
   the code under test. Measured on the build machine on 2026-11-17 (1723 tests): one at a time, about 235 seconds, two
   runs out of two passed; in parallel, 86 to 139 seconds, two runs out of four failed, each time on time bounds of
   tests that take 0.2 to 1.6 seconds when run one at a time. `make test-parallel` runs the same suite in parallel as a
   quicker, informational check; a failure there is decided by the one-at-a-time run. What the one-at-a-time run cannot
   show is interference between tests that share static state, which only appears in parallel.

## Commands

```bash
make build      # swift build --build-system native
make test       # all tests (Swift Testing), one at a time: the run that counts
make test-parallel  # the same tests in parallel: quicker, informational
make release    # optimized build
make app        # assemble .app-bundle/Flayer.app
make clean
./.build/debug/Flayer --self-test   # media-layer diagnostics
```

The Python tests of `scripts/` run with `cd scripts && python3 -I -m unittest discover -s tests -p 'test_*.py'`. The four
`test_real_upstream_*` tests in `test_flayer_streamget.py` need the optional `streamget` module, which lives in an isolated
environment built from `scripts/requirements-streamget.txt`; without it they are skipped (reported as skipped, not passed).
To run them, use that environment's interpreter: `cd scripts && <env>/bin/python3 -I -m unittest discover -s tests -p 'test_*.py'`.

## Xcode / SwiftUI variant

With full Xcode installed, the optional SwiftUI UI lives in
`Sources/Flayer/UISwiftUI/` (excluded from the SwiftPM target). To build it:

1. Remove `exclude: ["UISwiftUI"]` from Package.swift.
2. Replace the AppKit entry point (`App/main.swift`) with
   `UISwiftUI/FlayerApp.swift`.
3. Delete or exclude the AppKit `UI/AppKit` window shell that duplicates it.

The SwiftUI variant covers the same AppState API and relies on SwiftUI macros that
require the Xcode toolchain.

## Bundled resources

`Sources/Flayer/Resources` is copied into the SwiftPM resource bundle
(`Flayer_Flayer.bundle`). `scripts/build-app.sh` places that bundle in
`Contents/Resources/` so `Bundle.module` resolves at runtime.

## Troubleshooting

- `no such module 'XCTest'/'Testing'` → you ran plain `swift test`; use `make test`.
- `plugin for module 'SwiftUIMacros' not found` → you are compiling the optional
  SwiftUI UI with CLT; use the AppKit UI or full Xcode.
- App window opens but no video → AVFoundation may not demux the container. Flayer
  then needs libmpv (mpv engine) or a host FFmpeg (transcode fallback); install one of them.

## Packaging a release

A release is the output of these scripts, run in this order. Paths in angle brackets are folders you choose; each script that
writes a folder wants a new, empty one.

```bash
# 1a. The runtime library prefix, first stage: the pinned Homebrew bottles (tag arm64_sequoia), checked against their published
#     SHA-256, relocated into <prefix> and signed again. Reads and writes nothing outside <prefix> and <bottles>;
#     /opt/homebrew is never read. Existing bottle files are taken from --cache folders when their checksum matches.
#     Components that the project builds itself (FFmpeg) are left out and listed as pending.
python3 scripts/fetch-runtime-libraries.py --output <prefix> --download-dir <bottles> --without-source-built

# 1b. FFmpeg 9.0.2 with libmysofa, built from the pinned source archives against the bottles in <prefix>
python3 scripts/build-ffmpeg.py --output <ffmpeg-build> --runtime-prefix <prefix> --deployment-target 15.0

# 1c. The runtime library prefix, second stage: install that FFmpeg into <prefix>, record it, check the whole prefix
python3 scripts/fetch-runtime-libraries.py --complete <prefix> --source-built ffmpeg=<ffmpeg-build> --self-check

# 2. libmpv 0.41.0 with the three upstream patches, built against the finished prefix for the claimed minimum system
python3 scripts/build-patched-mpv.py --output <mpv-build> --runtime-prefix <prefix> --deployment-target 15.0

# 2b. the static whisper-cli (whisper.cpp 1.9.5 with Metal and Accelerate) for offline AI subtitles; needs cmake and ninja as build tools
#     and downloads the pinned source archive (--source-archive FILE uses one you already have; the SHA-256 is checked either way)
python3 scripts/build-whisper-cli.py --output <whisper-build> --deployment-target 15.0

# 3. the yt-dlp and Streamlink helper applications. It first builds the CPython 3.13.18 and the OpenSSL 3.5.9 (long-term-support line)
#    that the helpers are frozen with (scripts/build-helper-python.py: arm64, deployment target 15.0, Command Line Tools compiler only,
#    at most 4 jobs, 20 to 60 minutes), then installs the pinned PyPI modules (network access to PyPI, python.org and github.com).
#    Both source archives are checked against a fixed SHA-256 before they are opened (--openssl-archive FILE / --python-archive FILE
#    use archives you already have). Run it with `python3 -I`; the driver Python must be 3.12 or later (the Command Line Tools `/usr/bin/python3` is 3.9 and cannot run it) and must not be a
#    Homebrew Python, and Homebrew is never read.
python3 -I scripts/build-live-helpers.py --output <helpers> [--deployment-target 15.0] [--jobs 4]

# 4. the application: the full edition from the full tree, the public edition from the public source export.
#    The script verifies that the tree is the unchanged export (EXPORT-MANIFEST.json) and needs nothing else. The
#    project's own release build also runs an internal name check on the finished bundle (--name-check-root);
#    third parties can leave that out.
python3 scripts/package-flayer.py --edition public --runtime-prefix <prefix> --minimum-macos 15.0 \
  --libmpv-build <mpv-build> --whisper-build <whisper-build> --live-helpers <helpers>/dist --output <pkg>

# 5. the disk image
scripts/make-dmg.sh --app <pkg>/Flayer.app --output <dist>
```

The prefix is made in two stages because the FFmpeg build needs the other libraries inside the prefix it will live in, and the
prefix cannot hold the thing being built. A prefix of the first stage has `pendingSourceBuilt` in its manifest and cannot be
packaged or used to build libmpv (`--verify` refuses it); the second stage verifies the build, copies the keg, relocates its install
names, signs again and recomputes the manifest. It requires `sofalizer` in `ffmpeg -filters` on every run (the record's `requiredFilters` can
add filters, never remove `sofalizer`), refuses a build whose manifest has no comparison with a baseline prefix or records problems in it
(build with `--baseline-prefix`), and with `--self-check` also loads every library. It reads the finished prefix back and restores the
first-stage prefix (keg, link and manifest) when any check fails, that read-back included. libmpv must be built after the second stage: its install names point into the
prefix, and a libmpv built against another prefix is refused by the packager (below).

`scripts/fetch-runtime-libraries.py` needs Python 3 (standard library only) and the macOS command line tools. It stops, and
removes the half-built prefix, when a bottle's SHA-256 differs from `third_party/homebrew-formulae.json`, when a Mach-O file
is not arm64 or requires a macOS newer than `--max-minimum` (default 15.0), when a Mach-O file in the closure of the files
libmpv and the helpers load references anything outside the prefix and the system, or when a placeholder remains. It writes
`<prefix>/runtime-manifest.json` (formula, version, bottle tag and checksum, for every Mach-O file its SHA-256,
architecture, minimum system version and references, and one digest over every other file: headers, pkg-config files,
licence texts and receipts). `--verify <prefix>` re-reads a finished prefix. A prefix is not
movable: its install names are absolute paths into it. The folders `include`, `lib/pkgconfig` and the Vulkan headers of the
`buildOnly` formulae in the record are extracted so that libmpv can be configured; they are not bundled.

`scripts/build-ffmpeg.py` takes the three source archives (FFmpeg 9.0.2, libmysofa 1.3.5 and pkgconf) from the addresses and
SHA-256 values pinned in the script and in `third_party/homebrew-formulae.json` (`sourceBuilt`); `--ffmpeg-archive`, `--mysofa-archive` and
`--pkgconf-archive` use files you already have after the same checks. It extracts each archive into a folder of its own, builds
libmysofa as a static library (CMake and Ninja, tests off, hidden symbols; its installation step is not used, because it would install
sample data files that are not shipped) and FFmpeg with the configure options of the Homebrew formula plus `--enable-libmysofa`,
with a restricted environment (a `PATH` of system folders and a private `pkgconf`; a pkg-config search path that holds only the ten
external libraries the bottle used, because anything else in the prefix would be picked up and change the feature set). It stops
when the feature set in `config.h`, the build configuration, the version text, the list of filters, a link or an install name,
the minimum system, or a build folder or home folder inside a binary is not what the record says, and writes
the keg with the licence texts (including the four libmysofa notices), an SPDX file and `.flayer/` (build manifest, configure
arguments, feature set, the script). With `--baseline-prefix OLD_PREFIX` (read only) it compares the filter, encoder, decoder, muxer,
demuxer, protocol, bitstream-filter, hardware-acceleration, device, pixel-format and sample-format lists, the exported symbols of the
seven libraries and the libraries each file links with those of the FFmpeg in the earlier prefix, and stops on every difference
except the two listed below; the second stage refuses a build that was made without it. The compile step of FFmpeg took about eight minutes with four jobs on the build machine; the script runs the heavy steps at low priority (`--nice`, `--jobs`).

### What the FFmpeg build differs in

Compared with the Homebrew bottle the build is made after: `ffplay`, the documentation and debug information are not built (ffplay needs
SDL2, which is not bundled; the formula's extra `tools/` programs, the static libraries and the man pages are not in the keg either; nothing
in the build of libmpv or in the packager reads them); the install prefix is a neutral path; `--enable-libmysofa` is added, which adds the
**`sofalizer` filter**; and **the `yadif_videotoolbox` filter is missing**. That filter deinterlaces VideoToolbox frames with a Metal compute shader
and needs the Metal compiler (`xcrun metal`) of Xcode, which a Command Line Tools machine does not have, so FFmpeg's configure disables
it. The consequences: `libavfilter`, `libavdevice`, `ffmpeg` and `ffprobe` do not link `Metal.framework` (the bottle's do), and
`ffmpeg -filters` prints the same number of lines as the bottle's, with `sofalizer` in place of `yadif_videotoolbox`. Nothing in Flayer
or in mpv 0.41.0 refers to the filter; Flayer deinterlaces through mpv's own path. On a machine with Xcode's Metal compiler configure is
expected to enable the filter; no build with that compiler has been run, so this is not verified. Nothing is copied from the bottle to
make up for it. The build records the presence of the Metal compiler in its manifest. All other
lists and the exported symbols of the seven libraries are equal to the bottle's.

`scripts/build-whisper-cli.py` takes the deployment target as a parameter and needs no runtime prefix: it builds whisper.cpp 1.9.5 (pinned archive,
fixed SHA-256, no patches) statically with Metal and Accelerate, with `PATH` limited to links to `cmake` and `ninja` and the system folders, and
`/opt/homebrew` and `/usr/local` excluded from CMake's search (cmake 3.23 or newer, which the build checks; CMake's package registry and its
environment variables are switched off too, and the variables that steer a compiler, linker or CMake search - `LDFLAGS`, `CMAKE_LIBRARY_PATH` and the
like - are removed from the environment). The source archive is checked against its fixed SHA-256 before and, for the copy that is extracted, after it
is copied; an archive that fails is removed. `-ffile-prefix-map` keeps the build machine's folders out of the program. Before it
writes the build manifest it checks that the file is thin arm64, that its minimum macOS equals the target, that it links only `/System/Library/` and
`/usr/lib/` libraries (a path with a `..` component does not count as one), that it contains neither the output folder, the home folder, `/opt/homebrew`
nor `/usr/local`, that the licence is the MIT text with the ggml authors' copyright line, and that `--version` exits 0 and names 1.9.5. The Metal
shaders are embedded as source and compiled by the system on first use, because a Command Line Tools machine has no Metal compiler. The program carries
no model.

`scripts/build-patched-mpv.py` takes the deployment target and the prefix as parameters. Its pkg-config search path is the
prefix and the SDK, its `PATH` holds only the Meson virtual environment, a link to `ninja` and the system folders, and
nothing is read from `/opt/homebrew`. It re-verifies the whole prefix against its manifest before linking. The build manifest records the target, the bottle tag and the prefix manifest's checksum.

`package-flayer.py` assembles the bundle in a staging folder beside the output and moves it to `<pkg>/Flayer.app` only after every check has passed, so a failed run leaves no half-built bundle. It never falls back to an installed libmpv or to the installed Homebrew, and never omits a helper. A release
needs both `--runtime-prefix` and `--minimum-macos`; `--development-use-installed-homebrew` exists for local experiments and
marks the manifest as a development build (it refuses a Developer ID signature and notarization). It stops, with a message, when

- the patched libmpv or its provenance folder is missing, does not match its build manifest, or the version read from
  the binary differs from the one the manifest names (`FLAYER_MPV_BUILD` can name the build folder instead of the option);
- `--whisper-build` is missing with `--runtime-prefix` (a release carries `whisper-cli`), or its folder has no `build/bin/whisper-cli` or no
  single provenance folder with the build manifest, or the file differs from the manifest's SHA-256, or the manifest names another source archive
  than `scripts/build-whisper-cli.py` pins, or the program was built for a later macOS than `--minimum-macos`, or its licence file or authors file is
  missing or the licence is not the MIT text of the ggml authors, or the copy in the bundle is not the file the manifest's SHA-256 names, or
  it links anything outside `/System/Library/` and `/usr/lib/`, or (also after the final signature) `Contents/Helpers/whisper-cli --version`
  does not exit 0 and name the version of the manifest;
- the runtime prefix does not verify, or holds a bottle other than the one `third_party/homebrew-formulae.json` pins, or its
  source-built component (FFmpeg) is not the one the record, the prefix manifest and the build manifest in the keg all describe
  (version, source SHA-256, configure arguments, embedded libraries);
- libmpv was built against another runtime prefix than the one being packaged (the digest of the prefix manifest recorded in the
  libmpv build manifest differs from the prefix's): libmpv's install names are absolute paths into its prefix, so a mismatch would
  bundle that other prefix's libraries;
- a dependency of any bundled file points outside the runtime prefix (another prefix, a build folder): in a release build every
  library comes from the one prefix, whatever libmpv's recorded digest says;
- the `ffmpeg` of the runtime prefix does not list the `sofalizer` filter (measured by running `ffmpeg -hide_banner -filters`; the
  record can add required filters but never remove `sofalizer`);
- the surround data file `third_party/audio-data/SADIE-II-D1-KU100-48k-subset.sofa`, its licence text or its record
  `third_party/audio-data/index.json` is missing or differs from the recorded size and SHA-256, or the finished bundle lacks
  `Contents/Resources/AudioData/<file>` with that digest or its licence text and attribution in
  `Contents/Resources/Licenses/AudioData-SADIE-II/` (both editions carry the file);
- the speech-detection model `third_party/model-data/ggml-silero-v5.1.2.bin`, its licence text or its record
  `third_party/model-data/index.json` is missing or differs from the recorded size and SHA-256, or the finished bundle lacks
  `Contents/Resources/ModelData/<file>` with that digest or its licence text and attribution in
  `Contents/Resources/Licenses/ModelData-Silero-VAD/` (both editions carry the file);
- a Mach-O file of the finished bundle needs a macOS newer than `--minimum-macos`, or is not arm64. All files are listed
  in the message; the claim is never derived upward. `README.md` must state the claimed version (`macOS 15.0 or later`);
- a helper application or its licence folder is missing, or a helper reports a version other than the one in its manifest;
- a bundled component has no real licence text, or a text pinned in `third_party/licenses/index.json` does not match its
  SHA-256 or the bundled version;
- the tree is of the wrong edition: the public edition refuses a tree with any file of the compatibility pack and any
  tree that is not an unchanged, verified public export (the export writes `EXPORT-MANIFEST.json`); the full edition
  refuses a tree without the pack;
- `third_party/homebrew-formulae.json` (the Homebrew component versions of the release, the bottle of each and the
  `homebrew-core` revision of each formula, and the components built by the project under `sourceBuilt`) differs from the
  libraries it bundles, or the tables in `docs/SOURCES.md` are out of date;
- a file of the finished bundle still carries a folder of the build machine (the Flayer executable and the libraries get
  such strings replaced by a path that cannot exist; the receipts copied into `Licenses` are rewritten). The project's own
  release build additionally runs an internal forbidden-name check on the finished public bundle; it is not part of the
  public source, and the build record then says `nameCheck: not available in the public source`.

`--embed-release-metadata-key` (release builds of the project only) adds the TMDB key to the bundle: the script reads it from the
build machine's login Keychain (service `app.flayer.release.tmdb`, account `flayer`) at the start of the run, checks that it is
32 hexadecimal digits and writes `Contents/Resources/MetadataKeys.json` (`{"format": 1, "tmdb": "<key>"}`) before signing. The key
is not printed, logged, passed as an argument or through the environment, or recorded in the manifest (which only says
`embeddedMetadataKey: true`); a missing or malformed item stops the run with a message that names the service and the account.
Without the option nothing is read and the bundle has no key. The finished bundle is checked: the resource exists exactly when
the option was given, and the key is in no other file. The source tree and the public export never contain a key or this file;
the export refuses a 32-hexadecimal-digit value assigned to a key-like name.

The application gets `LICENSE`, `THIRD_PARTY_NOTICES.md`, `ACKNOWLEDGEMENTS.md`, `SOURCES.md` and
`01 Dependency manifest.json` in `Contents/Resources`, the surround data file in `Contents/Resources/AudioData`, and one licence folder
per component in `Contents/Resources/Licenses`. The folder of the source-built FFmpeg has a `Build/` subfolder (build manifest,
configure arguments, feature set and the build script, with the build machine's folders replaced), and `AudioData-SADIE-II/` holds the
Apache-2.0 text, the attribution and the record of the data file. The manifest names the edition, the claimed minimum system and the minimum and architecture
of every Mach-O file (`machOInventory`), the version read from the libmpv binary, every component with its version, bottle
tag and checksum, minimum system, licence and source archive, every licence text that was added from upstream (address and
SHA-256), the SHA-256 of each bundled library and the instructions for replacing a library. Signing is ad hoc unless `--sign`
names an identity; nothing is notarized unless `--notary-profile` is given.

`scripts/make-dmg.sh` builds the image with `hdiutil`, verifies it, mounts it read-only inside its work folder, compares
every file of the application in the image with the input (hashes, modes, link targets), checks the signature of the
copy, detaches the image and prints its SHA-256. A link to `/Applications` is the only other item in the image.

The output is not bit-for-bit reproducible: the libmpv build embeds the absolute path of the runtime prefix, the FFmpeg build
depends on the compiler and SDK of the machine (recorded in its manifest), and ad-hoc signing differs between runs. Two builds from the same sources agree in versions, features, exported symbols, linked
libraries and minimum system versions, not in file hashes. The checksum of a release's disk image is the one printed when
that image was built, never one taken from an earlier trial build.

## Replacing the runtime

The runtime is the FFmpeg tools and libraries together with libmpv that the application bundles. Every replacement (a new FFmpeg, a
changed build option, a new libmpv, a rebuilt prefix) follows this order:

1. **Build the new runtime beside the old one, never in place.** A runtime is a folder with the layout
   `<runtime>/prefix/opt/ffmpeg/bin/{ffmpeg,ffprobe}` (the libraries of the prefix below `<runtime>/prefix`) and
   `<runtime>/mpv/build/libmpv.2.dylib` with the mpv source beside it. The old runtime stays untouched: it is the oracle.
2. **Run the differential test** (it needs only Python 3.12 or newer and the two runtimes; no network, no sound, no window):

   ```bash
   python3 -I scripts/compare-runtimes.py --old <old-runtime> --new <new-runtime> --work <new-empty-folder> \
       [--allow scripts/runtime-diff-allow.json] [--seed N] [--samples <folder>] [--surround-data <file.sofa>]
   ```

   It makes the same synthetic samples once, with the old runtime's `ffmpeg`, and plays them on both runtimes. The surround data file
   of the sofalizer graphs is `third_party/audio-data/SADIE-II-D1-KU100-48k-subset.sofa` of this repository, found relative to the
   script; `--surround-data` names another file (its path may not contain a space or any of `: , ; [ ] ' =`, which a filter graph cannot carry).

   **What a full run is.** The verdict `clean` and exit status 0 mean the full gate: all six default layers (`lists`, `probe`,
   `decode`, `filters`, `subtitles`, `mpv`) ran on every row of the table, the surround data file was available, there is no
   unexplained difference and no stale allow-list entry. The optional `suite` layer (`--test-bundle`) is not part of the full gate; a
   report that did not run it says "test-bundle layer not run" in its first lines.

   Exit statuses:

   | status | verdict | meaning |
   |---|---|---|
   | 0 | `clean` | the full gate ran and found nothing unexplained |
   | 1 | `different` | at least one unexplained difference or stale allow-list entry, whether the run was full or narrowed |
   | 2 | `partial` | nothing differs in what was compared, but the run was narrowed on purpose (`--layers` with a subset of the six, `--only`, no surround data file, `--allow-missing-rows` with rows that could not be made, `--filters` with a table other than the committed `scripts/runtime-diff-filters.json`, compared by resolved path): it could not give the full answer |
   | 2 | `incomplete` | a broken environment (a runtime that lacks a file, a sample the old runtime cannot read, a tool that loads libraries from outside its runtime), a layer that compared no case, required table rows that could not be made, a row that is not what it declares, a test helper that printed no summary |

   A narrowed run says what it left out in the first line of `<work>/report.md` and in the first line it prints (before the final
   JSON line), and names the allow-list entries of the layers that did not run as "not evaluated" (they are not stale). A run that
   fails halfway still writes its report. `<work>/report.md` is what a person reads first; `<work>/report.json` holds everything
   that was observed. The first lines of the report also say what else weakens the run: `--allow-any-pair`, `--allow-missing-rows`,
   a subset run (`--only`); the layer table says how many cases each layer compared.
3. **Run the Swift test suites against both runtimes** through the SwiftPM helper, or give the test bundle to the script
   (`--test-bundle <FlayerPackageTests bundle>`), which compares the sets of failing tests. A test that fails only with the new
   runtime is a difference.
4. **Package** (`scripts/package-flayer.py`, see "Packaging a release") and **verify the bundle**
   (`scripts/verify-portable-bundle.py`).

### Where the runtime folder comes from

The script expects a folder with this layout (`<runtime>` is the folder you give with `--old` or `--new`):

```
<runtime>/
  prefix/                                 the runtime library prefix (made by the two fetch-runtime-libraries steps below)
    opt/ffmpeg/bin/ffmpeg, ffprobe        FFmpeg 9.0.2, installed by stage 2 as Cellar/ffmpeg/<version>, linked as opt/ffmpeg
    Cellar/..., opt/...                   every other library of the runtime; every file the programs load lies in here
  mpv/                                    the output folder of scripts/build-patched-mpv.py
    build/libmpv.2.dylib                  the library that the probe loads
    mpv-0.41.0/include/mpv/client.h       the unpacked mpv source, beside the library (the probe is compiled against these headers)
```

The same scripts as for a release make it ("Packaging a release", steps 1a to 2); the differential test only reads the result:

- `scripts/fetch-runtime-libraries.py --output <runtime>/prefix --without-source-built` (stage 1) extracts the pinned Homebrew
  bottles into `<runtime>/prefix/Cellar/<formula>/<version>` and links `<runtime>/prefix/opt/<formula>` to each.
- `scripts/build-ffmpeg.py --output <ffmpeg-build> --runtime-prefix <runtime>/prefix --deployment-target 15.0` builds FFmpeg
  with libmysofa against that prefix. The build folder can lie beside the runtime (`<runtime>/ffmpeg-build`); the test does not read it.
- `scripts/fetch-runtime-libraries.py --complete <runtime>/prefix --source-built ffmpeg=<ffmpeg-build> --self-check` (stage 2)
  installs that FFmpeg as `Cellar/ffmpeg/<version>` and links `opt/ffmpeg`, so that `opt/ffmpeg/bin/ffmpeg` and `ffprobe` exist.
- `scripts/build-patched-mpv.py --output <runtime>/mpv --runtime-prefix <runtime>/prefix --deployment-target 15.0` unpacks mpv
  into `<runtime>/mpv/mpv-0.41.0`, applies the three patches and writes `<runtime>/mpv/build/libmpv.2.dylib`.

A runtime made some other way (for example the Homebrew bottles alone, as the runtime of the first 0.3.0 package) works as long as the
layout above exists. The script refuses a runtime that lacks one of the four files, and one whose programs load a library from
outside the runtime's prefix and the system (exit status 2). Nothing below the old runtime is written, signed, moved or rebuilt.

### The procedure for the next replacement

1. **Build the new runtime beside the old one**, into a new folder, with the scripts above. The old folder stays as it is.
2. **Run the full gate for the pair**, with no allow-list the first time (a list written for another pair is refused):
   `python3 -I scripts/compare-runtimes.py --old <old-runtime> --new <new-runtime> --work <new-empty-folder> --no-allow`.
   The surround data file needs no option: it is part of the repository (`third_party/audio-data/`) and is the default. A run that
   ends with the verdict `partial` or `incomplete` has not given the answer; find out what it left out and run again.
3. **Read `<work>/report.md`**: the verdict, the layer table, every unexplained difference with its old and new value, the tolerated
   rounding cases, the information section and the list of what is not covered.
4. **Decide each unexplained difference: a defect or an intended change.** A defect is repaired in the new runtime (its build options,
   its sources or its libraries), the runtime is built again beside the old one, and the run is repeated. Nobody adds a difference to the
   allow-list to make the run pass.
5. **Write the intended differences into the allow-list, by the owner's decision only**: one entry per difference, with the reason
   and the date and name of the decision in `decided` (see "The allow-list" for the fields), and `from` and `to` copied from the
   report header. The list is not edited in the commit that replaces the runtime unless the decision is recorded in that entry.
6. **Run again with the list** (`--allow scripts/runtime-diff-allow.json`). The expected result is exit status 0, verdict `clean`.
   An entry that matches nothing makes the run fail ("stale allow-list entry"): the list may not claim a change that did not happen,
   so a stale entry is removed, again by the owner's decision, or the cause of its disappearance is looked at first.
7. **Whenever the audio recipes or the filter table change** (done once after the audio branch was merged): verify the filter table
   (`scripts/runtime-diff-filters.json`) against the graph strings that the application writes (see "What the script compares", filters). The
   test `FilterTable` does it and pins the result; a recipe that changes makes it fail until the table follows.
8. **Run the Swift suites** against both runtimes, **package** and **verify the bundle**: steps 3 and 4 of the list at the start of this section.

### What the script compares

The samples are made from `lavfi` sources with `-bitexact` and a fixed creation time: H.264 (8 bit, 10 bit, interlaced), HEVC
(Main, Main 10), VP9, AV1, VP8, MPEG-2, MPEG-4 Part 2, ProRes and MJPEG (the first rows of each codec use the fastest preset, which
switches most coding tools off); six further rows use the tools of a normal preset, as typical real files do: H.264 High (CABAC, 8x8
transform, B-frames, weighted prediction, deblocking), H.264 High 10 with B-frames, HEVC Main and Main 10 with B-frames, SAO and
deblocking (the weighted-prediction flag is switched on in their parameter sets, but the encoder uses no weights: every
`luma_weight_l0_flag` of the two files is 0; only `h264-high` really carries weighted prediction), AV1 at SVT-AV1 preset 4 (CDEF, filter intra, warped motion, reference selection) and VP9 at `-cpu-used 1`.
Their encoders run single threaded, so two generations give the same bytes. Each of these rows declares what it must be (profile, pixel
format, reorder depth, and the syntax elements of the stream's own headers, read with FFmpeg's `trace_headers` filter) and the script
checks the declaration against the generated file before it compares anything: a row that is not what its name says makes the run
incomplete. The six rows together are about 0.5 MB and take a few seconds to make; AAC (stereo, mono, 5.1), AC-3, E-AC-3 and DTS 5.1, TrueHD
7.1, FLAC 7.1, Opus 5.1 and 7.1, 24-bit PCM 7.1, MP3 (44.1 kHz), Vorbis, ALAC and FLAC at 96 kHz; Matroska, MP4, MOV, MPEG-TS, WebM,
AVI, FLV and a local HLS playlist; external SRT, ASS (two styles, overlapping lines, override tags) and WebVTT files, a Matroska file
with an embedded SRT and an embedded ASS track, and an MP4 file with a `mov_text` track. The text contains Chinese and Russian, one
cue has zero length and the cues of the SRT file are not in order (the file is; the demuxers sort the cues, so the layers see them
sorted: the table does not test a demuxer that would fail to sort). A row that the old runtime cannot make (a missing encoder) is
reported as "not generated" with its reason and counted in the first lines of the report. The required coverage is a list of tags:
every codec, audio layout, sample rate, subtitle feature and container of the specification, and the six rows of a normal preset
(`h264-high`, `h264-high10-bframes`, `hevc-main-full`, `hevc-main10-full`, `av1-preset4`, `vp9-cpu1`, each a tag of its own: the
fast-preset row of the same codec does not stand in for it). When a row that is not generated leaves any of these tags uncovered, the run
is incomplete (exit status 2) and the report names the tags and the rows not generated, unless `--allow-missing-rows` is given (then the
run is `partial`, with the rows named). A row that no tag requires (a seeded variation) that is not generated is information only. A run
restricted with `--only` is incomplete when some, but not all, of the rows it asked for are not generated (the report names them); when none of the rows it asked for is generated, the run stops with exit status 2, prints "no sample was generated" and writes no report. `--seed N` adds seeded variations (frame size, frame rate, GOP length,
channel layout, sample rate, cue times) and writes every derived parameter into the report, so that a failure can be replayed;
`--samples <folder>` adds your own files, which are read in place and named by relative path and SHA-256.

| layer | what is compared | what is normalised |
|---|---|---|
| `lists` | the names and flag columns of `ffmpeg -filters/-decoders/-encoders/-demuxers/-muxers/-protocols/-bsfs/-hwaccels/-pix_fmts/-layouts/-sample_fmts` | nothing; an added, removed or re-flagged name is a difference |
| `probe` | `ffprobe -show_format -show_streams -show_chapters` of every sample | the file path, and nothing else |
| `decode` | software decode (`-hwaccel none`, `-bitexact`, once with `-threads 1`, once with the default): pts, size and hash of every video frame; hash and length of the samples of every audio stream, at full precision (32-bit integers for a lossless source, 32-bit float for the rest; see the audio rule below) | the stream index and the dts of a frame line are not compared; see the audio rounding rule below |
| `filters` | the graphs of `scripts/runtime-diff-filters.json` (the ones Flayer writes into mpv's `af` and `vf`, each with the source files that produce it, see below), compared like `decode`; `ebur128` by its printed summary | a filter that only one runtime lists is run only there and its output hash recorded as information; the missing filter is a difference of `lists`, not of `filters`. When both runtimes list a filter (`sofalizer`, with the surround data file) its output is compared like any other, in this layer and, for the filters marked for it, in the `mpv` layer |
| `subtitles` | every subtitle stream converted to SRT and to ASS, and its packet timeline (pts, duration, size) | line endings |
| `mpv` | what libmpv of each runtime delivers: tracks, decoded and filtered frames and audio (plain, after an exact seek, through the audio graphs), subtitle timelines | file paths; the runtime's own paths are checked, not compared |
| `suite` | with `--test-bundle`: the set of failing Swift tests per runtime | the names in `suiteArtefacts` of the allow-list are removed from both sets |

**The filter table and the application.** The audio graphs of `scripts/runtime-diff-filters.json` are the ones that
`Sources/Flayer/Media/MPV/AudioEffectRecipes.swift` renders: the loudness modes (the two `dynaudnorm` sets and `loudnorm`, at 48 kHz,
at the 44.1 kHz of a 44.1 kHz source and with the Bluetooth ceiling), night in three strengths, voice in three strengths (an equaliser and a
compressor; the application no longer uses `dialoguenhance`), the dialogue-first and the voice downmix of 5.1 and 7.1, the final limiter
(`level=0`, `latency=1`) at both ceilings, the loudness meter (`ebur128=metadata=1`; the entry `ebur128-true-peak`, `ebur128=peak=true`, is not sent by the
application and has no source file: it is kept so that the printed true-peak values of the two runtimes are still compared), the four taste equaliser presets with their
Bluetooth variants, the three per-device curves, and the headphone surround graphs: `sofalizer` for 6 and 8 channels, and the `headphone`
fallback in its multichannel and per-speaker forms for 5.1 and 7.1, each ending in the stereo `aformat` at the content's sample rate. The
sample-rate and channel-layout graphs come from `PlaybackAdvancedMedia.swift`. Each entry lists the Swift files that write its graph in
`sourceFiles`. The test `FilterTable` in `scripts/tests/test_compare_runtimes.py` checks, for every entry, that the filter names of the graph
occur in them (the whole graph text where the application does not build it from parts). For the audio recipes it checks two things more:
every number of a graph occurs in the recipe file (the sample rate the application takes from the content is declared in the entry as
`runtimeValues`), and the graph is the exact text that a Swift test of the application pins as rendered output (a path and a sample rate
count as free). `sofalizer-7.1` and the multichannel (5.1 and 7.1) and 7.1 per-speaker `headphone` graphs are pinned by
`Tests/FlayerTests/AudioSurroundTableGraphTests.swift`, which renders them through the recipe functions; no entry is checked by name and
numbers only any more. The counts of all these classes are pinned, so that a change of the
sources fails the test and asks for an update. The `headphone` fallback reads impulse-response files that this tree does not ship, so the
filters layer makes its own once per run with the old runtime's ffmpeg (`{hrirDir}` in the table: one stereo file per speaker and one
12- or 16-channel file per layout, 48 kHz, short deterministic impulses); their combined sha256 is printed in the report's information
section. Those graphs contain pad labels and are therefore not run through the libmpv probe, which wraps a graph in `lavfi=[...]`. The earlier
mismatch (the application wrote `acrystalizer`, a name neither runtime has) was corrected in the application and the `crystalizer`
entry matches it verbatim; a future mismatch is recorded with `applicationGraph` and `note` in the entry instead of being substituted
silently.

Audio is compared at full precision. Nothing is cut to 16 bits before it is hashed. An audio stream is decoded (`-c:a`) to raw
samples in one of two formats, chosen by its codec:

- A lossless source (FLAC, ALAC, TrueHD, MLP and every integer PCM codec, 24-bit PCM included) is decoded to `pcm_s32le`, which
  holds every sample of a 24-bit source exactly. The two decodes must be equal byte for byte. There is no tolerance: a difference
  in the low bits, far below one 16-bit step, is a difference. A `dts` stream whose ffprobe profile says DTS-HD MA (core plus lossless
  extension; ffprobe names it `dts` like the lossy core) is treated as lossless in the same way. No sample of the table exercises
  this: it is checked by a unit test of the policy function only.
- Every other codec (the lossy float decoders AAC, AC-3, E-AC-3, DTS, Opus, Vorbis, MP3, MP2, and a codec the table does not know) is
  decoded to `pcm_f32le`. Equal bytes pass. For a lossy float decoder only, when the bytes differ, both decodes are compared sample
  by sample and the case is "tolerated (rounding)" and does not fail the run only when all of this holds, where one step is
  2<sup>-15</sup> (one 16-bit step at full scale 1.0): the same number of samples, a largest absolute difference of at most 1 step,
  an absolute signed mean difference of at most 0.0005 step (no bias: a constant offset is not rounding), and an RMS of the
  difference of at most 0.1 step (the float form of "at most one percent of the samples one step off"). A codec the table does
  not know gets no tolerance. Each tolerated case is listed with its decoder, the largest difference, the number of samples that
  differ, the mean and the RMS (all in steps). A case that is not tolerated is reported with the same sizes in the information
  section.
- A graph of the `filters` layer computes in floating point whatever its input is, so its output is always `pcm_f32le`. The
  tolerance depends on the source of the graph (the first audio stream of the sample), not on the graph: the rounding rule applies
  only when the source codec is a lossy float decoder. The output of a graph whose source is lossless (FLAC, TrueHD, PCM, ...), or whose
  codec the table does not know, must be equal as `pcm_f32le` byte for byte, with no tolerance (project decision): a one-step
  difference of `pan-7.1-to-stereo` on `flac-7.1` is a difference, the same on an AAC source is tolerated and listed. This holds in the
  `mpv` layer for the runs through a graph as well. (A bit-pattern comparison: 0.0 against -0.0 counts as equal only in the tolerant
  path, where it is listed with all sizes 0; in the strict path the bytes differ and so it is a difference.)
- Video is never tolerated.

The `mpv` layer applies the same rule, in two steps, because the hash of a frame cannot say how large a difference is. Where the
audio frames of one run (plain, after the seek, or through one graph) differ only in their MD5 (same frames, time stamps, sizes,
side data and header lines), the probe is started again on both runtimes and writes the audio of that run as raw samples (the audio of the first audio stream
is what libmpv plays: `s32le` for a plain or seek run of a lossless codec, `f32le` otherwise and for every run through an audio
graph); those are compared as above (a run, plain, seek or through a graph, whose first audio stream is lossless is not tolerated). The hashes of the first step are over
the same precision: the probe encodes every frames run with the encoder of its format (`oac=pcm_s32le` or `pcm_f32le`, `of=framemd5`
or the bare format), so a difference in the low bits of a 24-bit stream changes the hash too. 5.1 and 7.1 layouts are kept (the probe
sets `audio-channels=auto`). Any other difference of the layer is reported as it is. The seek run starts at half the container
duration, or at one second for a stream that has no container duration (a raw TrueHD file): libmpv's own `duration` property of such
a stream is what it has read so far and differs from run to run, so it is not compared for those samples (the report says so).
A libmpv of the new runtime that crashes, times out or refuses to play a sample is a difference of that sample (the observation is the
error); a failure of the old libmpv, or a libmpv that is not the runtime's own, stops the layer (exit status 2) and the report of the
layers that did run is still written.

An error is not "equal" because both runtimes have it: every case in which the old runtime gave an error instead of an observation is a
difference of its own ("old runtime failed"), which only an allow-list entry can explain. A tool that runs for longer than
`--timeout` (default 300 seconds) is a difference of that case, and the other runs of that sample on that runtime are not started.

Normalisations, all of them: the path of the sample and of the work folder inside values and error texts (replaced by `<sample>`,
`<dir>`, `<media>`, `<work>`; a runtime's own folder by `<runtime>`); line endings of subtitle text; in a frame line of `-f framemd5`
the stream index and the dts; in the libmpv layer the numbering of the streams of an encode-mode run (video is stream 0, audio stream 1;
libmpv creates them from two threads, so the number changes from run to run) and with it the interleaving of the audio and video
frames in the file, which is racy (each stream keeps its own order, so a difference between audio and video interleaving is not
seen); the libmpv `duration` of a stream without a container duration. Subtitles in the libmpv layer are read on a 20 ms grid of exact
seeks, not by playing to the end, so a cue shorter than the step that falls between two grid points is not seen. Nothing else is
normalised.

The version and configuration banner of `ffmpeg -version` is not a compared item; its first line, the SHA-256 of libmpv and one digest
over every Mach-O file that `ffmpeg`, `ffprobe` and `libmpv.2.dylib` load from the runtime only identify it. The digest covers the
three programs and the whole dependency closure that the `otool -L` check below walks (the FFmpeg libraries, and also libopus,
dav1d, libvpx, libass, libplacebo, rubberband and every other library inside the runtime, however deep); system libraries under
`/usr/lib` and `/System` and files that nobody loads are not part of it. Each file enters by its content (SHA-256) and its path
relative to the runtime folder (a link counts under the file it names), sorted, so the id does not depend on where the runtime lies
for a runtime whose install names are relative; the real runtimes embed absolute install names of their own prefix, so a real runtime
that is copied to another place is refused by the prefix check below (a copy with rewritten install names has other file digests and
another id). The id is the same in every run. A runtime that differs in any of them has another id, so an allow-list is never taken for a mixed
runtime. Libraries that a program loads by `dlopen` at run time are not covered. Tools are called by absolute path from the two runtimes (and `otool` from
`/usr/bin`) with `PATH=/usr/bin:/bin`, and `ffmpeg` and `ffprobe` get a protocol whitelist of local files (`file,crypto,data`),
libmpv the same for its demuxers, so a playlist cannot make them open a network address. Before anything runs, `otool -L` is applied to
`ffmpeg`, `ffprobe` and `libmpv.2.dylib` and to every library they load from the prefix, down to the end of the chain: a dependency
outside the runtime's prefix and the system refuses the runtime (exit status 2), so a developer's own FFmpeg cannot leak in through a
direct or an indirect dependency. This is a static check of what the files declare; at run time only the libmpv probe verifies which
images were really loaded (libmpv and the six FFmpeg libraries, by their real paths). `--work` must be a new or empty folder outside
both runtimes and every `--samples` folder; nothing is written anywhere else.

### What the script does beyond its first specification

Options and checks that were added while the script was reviewed, so that the owner knows where it goes past the specification:
`--no-allow`, `--only NAME`, `--filters FILE`, `--timeout`, `--allow-missing-rows`, 40 filter graphs instead of about 20 (picture
graphs, reverb, noise reduction, a frame-rate change among them), the raw-audio sizing of the libmpv layer (`--raw-dir` of the probe),
the fixed seek point, the renumbering of the encode-mode streams, the check that the six FFmpeg libraries of the libmpv probe lie in
the prefix, the dependency closure check, the protocol whitelist and the verdict "incomplete", the verdict "partial" for a narrowed run, the six rows of a normal preset with the check of what they declare, and the default surround data file.

### What the script does not prove

A clean run shows that the two runtimes behave alike on this set of samples and graphs; it does not show that either is correct,
and it says nothing about what it did not cover. What it did not cover is the next section; the limits of the checks themselves
follow it.

### What the script does not cover

Every report prints this list in its section "Not covered" (the list is one constant of `scripts/flayer_runtime_diff.py`, and a test
compares this section with it item by item); a run adds items of its own after it (a sample that was not generated, a layer that did
not run).

- rendering (vo=gpu, shaders, colour management), hardware decoding and real audio output are not exercised by the probe
- subtitles are walked on a 20 ms grid of exact seeks: a cue shorter than the grid step that falls between two grid points is not seen
- video filters (vf) are not run by the probe; the ffmpeg layers cover them
- hardware decoding: every decode of the command-line layers is software (-hwaccel none) and libmpv runs with hwdec off
- real audio output and audio device changes: nothing opens an audio device
- network streams: https and TLS, live HLS playlists that reload, DASH; the only HLS sample is a local playlist, and every tool is limited to local files
- speed and pitch processing (scaletempo2, rubberband)
- A/V sync and real-time timing: libmpv runs untimed in encode mode, so nothing about the timing of playback is compared
- libass styling and fonts: the text, start and end of every subtitle cue are compared, how libass draws them is not
- libplacebo processing (deband, tone mapping): nothing is rendered
- libmpv layer, audio filter graphs run only on samples with more than two channels, and no video filter graph runs at all
- libmpv layer, one audio track per file: libmpv plays the first audio stream, so other tracks of a file are not compared
- libmpv layer, no sample has chapters, so the chapter list is compared on empty lists
- libmpv layer, no bitmap subtitles (PGS, DVD, DVB): such a track would be noted and not walked
- libmpv layer, no HDR or colour-tagged sample: colour primaries, transfer and tone mapping are not exercised
- libmpv layer, a single seek point (half the container duration, or one second where there is none): other seek positions and keyframe handling are not compared
- libmpv layer, the first cue of an ASS track is never delivered by libmpv, on either runtime, so that cue is invisible to the subtitle timeline
- libmpv layer, a cue shorter than the 20 ms grid of the subtitle walk can fall between two grid points and is not seen
- the command-line layers decode with -bitexact, which can select other code paths than normal playback; only the libmpv layer runs the libraries without it (with decoder threads fixed to 1 and hwdec off)
- damaged files, and real-world files: only the synthetic samples of the table and the files of --samples are played, and none of them is damaged on purpose
- CPU-dependent dispatch: FFmpeg and its libraries choose code paths by CPU features, and the whole run happens on one machine
- the lut3d filter is not in the filter table because no Flayer source writes it; the bundled ffmpeg has no libass, so burned-in subtitle filters are not in it either
- the test-bundle layer (--test-bundle) has never been run against a real test bundle: the parser of the helper's output was written from the two known summary line formats, and the Swift tests start whatever they start (outside the no-window, no-sound promise, with DYLD_LIBRARY_PATH reaching the programs they spawn)
- the Swift test suites: run them against each runtime through the SwiftPM helper, or give --test-bundle
- Python 3.12, the oldest version the script claims to support, has never been run (every run and test so far used a newer one: the report header names the version of its run)

### Limits of the checks

These limits are of the checks themselves, so that nobody reads more into a clean run than it says:

- The no-window, no-sound promise holds for the layers on `ffmpeg`, `ffprobe` and the libmpv probe (`vo=null`, `ao=null`, encode
  mode, files only). It does not hold for `--test-bundle`: the Swift tests start whatever they start, `DYLD_LIBRARY_PATH` reaches the
  programs they spawn, and the parser of the helper's output was written from the two known summary line formats and has not been
  compared with a real run. A helper that crashes or prints no summary makes the run incomplete.
- The proof that the test can fail (the sabotaged runtimes of `scripts/tests/test_compare_runtimes.py`, class `SabotagedRuntimes`,
  built from shell scripts around the real `ffmpeg` and `ffprobe` of the old runtime: volume, a changed or dropped frame, a changed or
  shifted subtitle cue, a missing decoder, a changed language tag, a crash, a hang, an off-by-one decode of lossless and lossy audio, a
  failure shared by both runtimes, missing rows, an empty layer) covers the command-line layers. The libmpv layer is shown to fail only
  with stubs of the probe (a failing or foreign libmpv, a changed frame list), not with a modified libmpv.
- Audio that is off by at most one step on a few samples of a lossy float decoder (mean and RMS within the limits) is tolerated by
  design (see the audio rule); a defect of that size in a lossy decoder is invisible.
- Which of two runs is the old one decides the oracle: a defect that the old runtime shares is not found.
- The report names a `--samples` file by its relative path and SHA-256; media of your own is as good as the files you give.

### The allow-list

`scripts/runtime-diff-allow.json` lists the intended differences of one pair of runtimes, written for that pair (the runtime id of each:
the first line of `ffmpeg -version`, the libmpv digest and the digest over the runtime's files described above; another pair is refused
unless `--allow-any-pair` is given, and the report says so in its first line). An entry names `layer`, `case`, `change`, `value`, a `reason` and who decided it and when (`decided`). It
matches a difference only when all four fields are equal: there are no patterns and no prefixes. An entry that matches nothing is
a failure ("stale allow-list entry"), so the list never grows past what is true. `suiteArtefacts` names tests that fail with every
runtime because of the way the suite is started; they are removed from both sets.

**Writing the list for a new pair.** Run the pair once with `--no-allow`. The runtime ids are in the header of `<work>/report.md`
(lines "old runtime" and "new runtime") and in `<work>/report.json` as `runtimes.old.id` and `runtimes.new.id`; each is three parts
separated by ` | `: the first line of `ffmpeg -version`, `libmpv sha256:<64 hex digits>` and `files sha256:<64 hex digits>`. Copy them
character by character into `from` (the old runtime) and `to` (the new one). Each entry of `allowed` has these fields, all of them
text, all but `value` non-empty:

- `layer`: `lists`, `probe`, `decode`, `filters`, `subtitles`, `mpv` or `suite`;
- `case`: what was compared; for `lists` the list name (`filters`, `decoders`, ...), for every other layer the path
  `<sample>/<key>/...` exactly as the report prints it;
- `change`: `added`, `removed` or `changed`;
- `value`: the member that was added or removed (for a flag change of a list member, the member); for `changed` the canonical JSON of
  the new value. The report cuts long values in `report.md`; take the full text from `unexplained[].value` of `report.json`;
- `reason`: why the change is intended, in a sentence;
- `decided`: the date and who decided it, for example `2026-11-17, owner`.

The first four must equal the difference's `layer`, `case`, `change` and `value` exactly; there is no pattern. A second entry with the
same four fields is refused.

The allow-list is part of the gate, not of the change: a runtime replacement may not edit it in the same commit that replaces the
runtime unless the owner's decision is recorded in `decided`. A difference that nobody has decided on is reported with both values
and is not added to the list by whoever sees it first.

## Static check for older systems

No system older than the build machine's can be started here, so "runs on macOS 15" cannot be shown. Two checks run on the
finished bundle instead (`scripts/verify-portable-bundle.py --app <pkg>/Flayer.app --output <report-folder>`, implemented in
`scripts/macho_audit.py`):

1. **Minimum system and architecture of every Mach-O file** (`04 minimum-os.json`): the minimum version in each file's load
   commands must not exceed the claim in `Info.plist`, which must equal `minimumMacOS` in the dependency manifest, and every
   slice must be arm64. This proves what the files *declare*: dyld refuses to load a file whose declared minimum is newer
   than the system.
2. **Strong imports of newer system APIs** (`05 system-imports.json`), for the two binaries we build ourselves, the Flayer
   executable and libmpv: the imported symbols are read with `dyld_info -imports`; each C or Objective-C symbol of a
   system library is looked up in the SDK headers of the build machine, and its `API_AVAILABLE(macos(...))`,
   `NS_AVAILABLE_MAC`, `__OSX_AVAILABLE_STARTING` or `API_AVAILABLE_BEGIN` annotation gives the macOS version that introduced
   it. An import of an API introduced after the claim must be a weak import (it then binds to null on an older system);
   a strong one fails the check, because dyld would refuse to load the file. The report also lists the linked system
   libraries (strong and weak).

These are static checks of what the files declare and import. They are not a compatibility test and do not show that the
application runs on macOS 15 or 26.

What the second check does **not** prove:

- Swift symbols. About four fifths of the Flayer executable's imports are Swift mangled names, which have no header and
  are skipped. Swift API availability rests entirely on the compiler enforcing it at the deployment target (15.0 for the
  executable; the target given to the Swift files of libmpv) against the 27.2 SDK of the build machine. It was not checked
  independently, because no older SDK is available.
- Objective-C methods and selectors (resolved at run time), and C++ symbols.
- Symbols that no header declares, or that a header declares without an availability annotation (the report counts them as
  `notInHeaders` and `unannotated`). A name seen in several headers is reported as `ambiguousDeclarations` when the
  declarations disagree; the later introduction is then the one checked.
- The other components. The import check runs only on the Flayer executable and libmpv. It was not run on the bottle
  libraries (built by Homebrew on macOS 15 against that system's SDK), on the FFmpeg libraries and the `ffmpeg` and `ffprobe` programs
  (built by the project; their load commands declare a minimum of 15.0), or on the two helper
  applications (the PyInstaller Python runtime, its extension modules and wheels: most of the Mach-O files in the bundle).
  The helpers' files are arm64 and declare a minimum of 11.0 (the PyPI wheels and the PyInstaller bootloader) or 15.0 (the CPython
  and the OpenSSL that `scripts/build-helper-python.py` builds: libpython, its extension modules, libssl, libcrypto; the script checks
  that every file of its result declares at most the target); nothing shows that they, or the other components, load or run
  below macOS 27.2.
- Behaviour and appearance on an older system, or the presence of a framework on an older system. The check uses the SDK of
  the build machine (27.2), not a macOS 15 SDK, which is not available here.

One system dependency of the bottles is recorded rather than checked: `libfreetype` links `/usr/lib/libhvf.dylib`. That
library is present on the systems the bottles were built on (macOS 15); this was not checked on a real system.

## Licence notices

`THIRD_PARTY_NOTICES.md` and `ACKNOWLEDGEMENTS.md` at the repository root are published with the source and copied into
`Sources/Flayer/Resources/Notices`, where the Help menu opens them. Three regions of `THIRD_PARTY_NOTICES.md` are generated: the
shader tables (from the two shader catalogs), the four libmysofa licence notices (verbatim, from the files in `third_party/licenses/`)
and the attribution of the surround data file (from `third_party/audio-data/index.json`). After changing a catalog, a source of
a region or either document run

```bash
python3 scripts/generate-third-party-notices.py          # rewrites the tables and the resource copies
python3 scripts/generate-third-party-notices.py --check  # exits 1 when something is out of date (a test runs it)
```

Licence texts that the installed packages do not carry (patent grants, the licences of libraries embedded in other
libraries) are kept in `third_party/licenses/` with an index of their source address and SHA-256; the packaging script
copies them next to their component. The four libmysofa notices are in that index too: the keg of the FFmpeg build already carries them
(`scripts/build-ffmpeg.py` writes them from the pinned source archive), and the packager requires the keg's copies to equal the pinned
files byte for byte.

The surround data file (`third_party/audio-data/`: the file, its Apache-2.0 text, and `index.json` with the source, the digests, the rule
by which positions were kept and the statement of change) is committed because it is small and under an open licence. The release never
makes it: `scripts/make-surround-data.py` documents how it was made from the SADIE II file and, with `--check`, compares the committed
file with that source (dimensions, variables, attributes and arrays; HDF5 files carry timestamps, so bytes are not compared). It
needs the Python modules numpy and netCDF4, which nothing installs: use a throwaway virtual environment.

After a release's libraries change, update `third_party/homebrew-formulae.json` (version, `homebrew-core` revision, bottle tag
and SHA-256 of each formula; for a source-built component the source archive and its digests, the configure arguments and the
differences from the bottle) and run `python3 scripts/generate-sources-table.py` (`--check` exits 1 when the two generated tables in
`docs/SOURCES.md` are out of date). The revision recorded for a formula is the one whose formula is the one the bottle was
built from: every bottle carries a copy of it in `.brew/<formula>.rb`, and Homebrew sometimes does not rebuild a bottle when
only the formula changes.

`docs/SOURCES.md` says where the source code of a binary release is (libmpv, the libraries and helper programs, the
patches in `scripts/mpv-patches/`) and holds the written offer for it.
