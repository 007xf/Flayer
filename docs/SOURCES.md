# Corresponding source for binary releases

Flayer is licensed under the GNU General Public License, version 3 or later, and the packaged application contains
libraries and programs under the GPL, the LGPL and other licences ([THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)).
This document says where the source code of everything in a packaged release is, so that you can obtain, study, change
and rebuild it. It also holds the written offer for source code (section 7).

**Exact versions and checksums for a given release are in that release's dependency manifest
(`Contents/Resources/01 Dependency manifest.json` inside the application, with the version of every library and the SHA-256
of every bundled library file) and in the release notes.** The tables below are for the release named in them (section 3 says which); a different release has its own manifest,
and the table of the tag of that release applies to it.

## 1. Flayer

- Flayer's own source: <https://github.com/007xf/Flayer> at the tag of the release (`v<version>`).
- Build instructions: [docs/BUILD.md](BUILD.md). The scripts that assemble the application are in the same tag:
  - `scripts/fetch-runtime-libraries.py`: downloads the pinned Homebrew bottles (section 3), checks their SHA-256, relocates
    them into a self-contained prefix and records every Mach-O file with its minimum system version and architecture; its
    second stage (`--complete`) installs the FFmpeg that `scripts/build-ffmpeg.py` built (section 3.1) into the same prefix;
  - `scripts/package-flayer.py`: assembles `Flayer.app` from that prefix, relocates the dependency libraries into
    `Contents/Frameworks`, checks the minimum system version and architecture of every Mach-O file against the claimed
    minimum (macOS 15.0, Apple Silicon), copies the licence material and writes the dependency manifest;
  - `scripts/macho_audit.py` and `scripts/verify-portable-bundle.py`: the minimum-system and system-import checks;
  - `scripts/build-ffmpeg.py`: builds FFmpeg 9.0.2 with libmysofa from source against the bottles of section 3 (section 3.1);
  - `scripts/build-patched-mpv.py`: builds libmpv (section 2);
  - `scripts/build-whisper-cli.py`: builds the static `whisper-cli` helper from whisper.cpp 1.9.5 (section 4.1);
  - `scripts/make-surround-data.py`: makes, or checks against its source, the surround data file of section 11 (a maintainer tool; the release does not run it);
  - `scripts/build-live-helpers.py` and `scripts/live-helper-requirements.txt`: build the two helper applications (section 4);
  - `scripts/build-helper-python.py`: builds the CPython and the OpenSSL that the helper applications are frozen with (section 4.2);
  - `scripts/verify-portable-bundle.py`: checks that a bundle no longer depends on files outside itself;
  - `scripts/make-dmg.sh`: puts the finished application into `Flayer-<version>.dmg`, verifies the image and checks that
    the application inside is the one that was packaged;
  - `third_party/licenses/`: licence texts that the installed packages do not carry, with the address and SHA-256 of each.
  The packaging script refuses to run without the patched libmpv (section 2), without the `whisper-cli` build (section 4.1; a release
  carries it), without both helper applications (section 4) or with a missing licence text, and it records what it packaged in the dependency manifest (see
  [docs/BUILD.md](BUILD.md), "Packaging a release").

## 2. libmpv

| Field | Value |
| --- | --- |
| Upstream version | mpv 0.41.0 (tag `v0.41.0`) |
| Source archive | <https://github.com/mpv-player/mpv/archive/refs/tags/v0.41.0.tar.gz> |
| SHA-256 of the archive | `ee21092a5ee427353392360929dc64645c54479aefdb5babc5cfbb5fad626209` |
| Licence as built | GNU GPL version 2 or later (mpv's `Copyright` file at v0.41.0; the build does not disable the GPL parts) |
| Build script | `scripts/build-patched-mpv.py` (builds with Meson 1.12.1 and pkgconf 3.0.10 at pinned checksums; downloads are verified against fixed SHA-256 values; nothing is installed globally) |
| Build options | `-Dbuildtype=release -Dbuild-date=false -Dhtml-build=disabled -Dmanpage-build=disabled -Djavascript=enabled -Dlibmpv=true -Dcplayer=false -Dlua=luajit -Dlibarchive=enabled -Duchardet=enabled -Dlcms2=enabled -Dgl=enabled -Dplain-gl=enabled -Dcocoa=enabled -Dgl-cocoa=enabled -Dmacos-cocoa-cb=enabled -Dswift-build=enabled -Dvulkan=enabled` (plus a Swift target flag) |
| Records in the application | `Contents/Resources/Licenses/PatchedMPV/`: mpv's `Copyright`, `LICENSE.GPL`, `LICENSE.LGPL`, the patches, the build script and a build manifest |

Flayer applies three patches to the mpv source. All three are unchanged upstream mpv commits; they are in this repository
under `scripts/mpv-patches/` and `scripts/build-patched-mpv.py` checks each against its SHA-256 before applying it:

| Patch file | Upstream commit | SHA-256 |
| --- | --- | --- |
| `scripts/mpv-patches/01 Vapoursynth compatibility.patch` | [`75b2ccfeb1ce4ed5a40ac9860fa74f3d1265e13f`](https://github.com/mpv-player/mpv/commit/75b2ccfeb1ce4ed5a40ac9860fa74f3d1265e13f) | `3906b98b02071a0d5747a400406494ca69cef7afd8d3eee4a99fdbe40dc90c1f` |
| `scripts/mpv-patches/02 CoreAudio device UAF.patch` | [`c5d391adba7bd024954d0df1e0405f5749f4d4ca`](https://github.com/mpv-player/mpv/commit/c5d391adba7bd024954d0df1e0405f5749f4d4ca) | `769b218df220738cc1cf9f81cf696c16518c5dfe56a5ef028e33b22536e0e924` |
| `scripts/mpv-patches/03 ICC BT1886 NaN.patch` | [`47f81c8d7e5edbb20a5b23c76b33a098335e595a`](https://github.com/mpv-player/mpv/commit/47f81c8d7e5edbb20a5b23c76b33a098335e595a) | `7bf07aaffb52a50c2fa93cb17029b0aac39e9ddf4aa8460637963cb41801ba3e` |

The patch files are kept exactly as upstream published them, so that their SHA-256 values stay checkable. Their commit
headers therefore carry the name and the address that each contributor used for the commit (and the upstream subject
line, whose spelling is upstream's). The same applies to the copyright lines of third-party files in this repository,
which are kept as their authors wrote them.

libmpv is built with `--deployment-target 15.0` against the runtime prefix of section 3 (`--runtime-prefix`), with the
same options and features as the earlier build; its Swift files are compiled with `-target arm64-apple-macosx15.0`. The
build is not bit-for-bit reproducible. A release's manifest records the target, the bottle tag and the checksum of the
prefix manifest it was linked against, and `scripts/package-flayer.py` refuses a libmpv whose recorded prefix manifest is not
that of the prefix it packages.

## 3. Libraries from Homebrew

Every library in `Contents/Frameworks` other than libmpv and the FFmpeg libraries (section 3.1) comes from the prebuilt
Homebrew package ("bottle") of the formula named below, for the `arm64_sequoia` tag (built by Homebrew on macOS 15, Apple
Silicon) at the pinned version and SHA-256. `scripts/fetch-runtime-libraries.py` downloads each bottle from Homebrew's
bottle storage (or takes a file with the same SHA-256 from a cache folder), extracts it, rewrites the install names with
`install_name_tool` and signs it again ad hoc; `scripts/package-flayer.py` then copies the files the application needs.
To reproduce the prefix: first stage `python3 scripts/fetch-runtime-libraries.py --output <prefix> --download-dir <bottles> --without-source-built`,
then `scripts/build-ffmpeg.py` and the second stage `--complete <prefix> --source-built ffmpeg=<build folder>` (section 3.1).
Homebrew does not always rebuild a bottle when only its formula changes, so the revision linked for a formula is the one the
bottle was built from. The corresponding source of each is the upstream source archive of the version in the table below, plus the patches that
the Homebrew formula of that version applies (the last column). The formula (a Ruby file in `Homebrew/homebrew-core`,
itself under the BSD 2-clause licence) names the archive, its SHA-256 and the build recipe. **The table is for exactly
the release named above it and is generated from `third_party/homebrew-formulae.json` by
`scripts/generate-sources-table.py`; the packaging script refuses to build when the table and the libraries it bundles
disagree.** Each formula link points to the revision of `homebrew-core` whose formula carries that version, not to the
current formula; the patch files that a formula keeps in `homebrew-core` (`Patches/...`) are linked at the same revision.

**What is bundled.** The `arm64_sequoia` bottles of graphite2, libb2, libplacebo, libsamplerate, rubberband, uchardet and x264
were built by Homebrew from the formula revisions linked in the table, so their recipes and patch lists are the ones
recorded there (for example, the `libsamplerate` bottle builds the 0.2.2 tag archive with no patches). The table below
describes the bottles that are bundled.

<!-- BEGIN GENERATED FORMULA TABLE (scripts/generate-sources-table.py) -->

Versions of Flayer 0.8.0. Every library in this table is the Homebrew bottle for the `arm64_sequoia` tag (macOS 15 on Apple Silicon) at the version in the table, identified by the SHA-256 of the bottle file. The formula links point to the revision of `Homebrew/homebrew-core` whose formula is the one that bottle was built from (the bottle carries a copy of it in `.brew/<formula>.rb`).

| Component | Version | Licence class | Homebrew formula (pinned revision) | Bottle SHA-256 (`arm64_sequoia`) | Upstream source | Patches added by the formula |
| --- | --- | --- | --- | --- | --- | --- |
| rubberband | 4.0.0 | GPL | [`rubberband`](https://github.com/Homebrew/homebrew-core/blob/a84a6e19bc5910fd168e5d7d4eb7f64e3c8df186/Formula/r/rubberband.rb) (`a84a6e19bc`) | `5ac29718f68b181de61e81dd42bc85cc74cb1fc4ed5fdca541a94224bc43feaa` | <https://breakfastquay.com/files/releases/rubberband-4.0.0.tar.bz2> |  |
| x264 | r3222 | GPL | [`x264`](https://github.com/Homebrew/homebrew-core/blob/9ecddc07a2c404f80ded336430c69b3679136505/Formula/x/x264.rb) (`9ecddc07a2`) | `a613d44ead5d3999270970f41283eadfad8001061faf063945def6b8fb5145f4` | <https://code.videolan.org/videolan/x264.git> at revision `b35605ace3ddf7c1a5d67a2eb553f034aef41d55` |  |
| x265 | 4.3 | GPL | [`x265`](https://github.com/Homebrew/homebrew-core/blob/08bf4d0526dd2d20dce1f1e0eb513e484713a87a/Formula/x/x265.rb) (`08bf4d0526`) | `d7a29d4ca9769865867553e82966934fa9bc28c82e28a5b3c7a58aab1b198aed` | <https://github.com/Multicorewareinc/x265/releases/download/4.3/x265_4.3.tar.gz> |  |
| fribidi | 1.0.18 | LGPL | [`fribidi`](https://github.com/Homebrew/homebrew-core/blob/4bbb7d5319ece58ef5207ac1ee17cf4067dc1b13/Formula/f/fribidi.rb) (`4bbb7d5319`) | `a6b2601a1cfa7c14ecc0b98a2018a5ec1b11a8ca939918442b770964abf601ca` | <https://github.com/fribidi/fribidi/releases/download/v1.0.18/fribidi-1.0.18.tar.xz> |  |
| gettext | 1.0 | LGPL | [`gettext`](https://github.com/Homebrew/homebrew-core/blob/eac1e879d4867c10e7116ea4ce08fa82eeb9ed3a/Formula/g/gettext.rb) (`eac1e879d4`) | `982f3a3cc24df4f552efc1b6ed6303d2920b2d5b1c1975fe3d9bd7418b8fa532` | <https://ftpmirror.gnu.org/gnu/gettext/gettext-1.0.tar.gz> |  |
| glib | 2.90.1 | LGPL | [`glib`](https://github.com/Homebrew/homebrew-core/blob/f6b034ed7f503e13018ed834d7e64f6e4b03545b/Formula/g/glib.rb) (`f6b034ed7f`) | `2c6049f0cc0592ea0967143a0256914dfe11f240b7aee2a5cd8b801dd1f3173f` | <https://download.gnome.org/sources/glib/2.90/glib-2.90.1.tar.xz> | formula patch file [`Patches/glib/hardcoded-paths.diff`](https://github.com/Homebrew/homebrew-core/blob/f6b034ed7f503e13018ed834d7e64f6e4b03545b/Patches/glib/hardcoded-paths.diff) |
| graphite2 | 1.3.15 | LGPL | [`graphite2`](https://github.com/Homebrew/homebrew-core/blob/21ea270a44c701fca93cd909b07bfcf22b91e4fc/Formula/g/graphite2.rb) (`21ea270a44`) | `bcbf8282acc59c6ed6a0c9a7cf076935735c21de1495bb4e22c3d6bf32f31ee0` | <https://github.com/silnrsi/graphite/releases/download/1.3.15/graphite2-1.3.15.tgz> |  |
| lame | 4.0 | LGPL | [`lame`](https://github.com/Homebrew/homebrew-core/blob/1e54175aedbfd22d92812aeaf0bf386ff72b9124/Formula/l/lame.rb) (`1e54175aed`) | `552d24d56ff0d3255e9a3519a368d0ce45de86b5b2967b338209c1a22cd12969` | <https://downloads.sourceforge.net/project/lame/lame/4.0/lame-4.0.tar.gz> |  |
| libplacebo | 7.360.1 | LGPL | [`libplacebo`](https://github.com/Homebrew/homebrew-core/blob/1a7b3c970a982a51b2ef3d527b627156c76b1b5a/Formula/lib/libplacebo.rb) (`1a7b3c970a`) | `1fd6531a9de50d0121d1ff4ec67163dfb1dcb8c682d96c6587b960f04be0fe34` | <https://code.videolan.org/videolan/libplacebo/-/archive/v7.360.1/libplacebo-v7.360.1.tar.bz2> |  |
| mpg123 | 1.33.7 | LGPL | [`mpg123`](https://github.com/Homebrew/homebrew-core/blob/72abca8e23d21277ddd6212fba005a710a9cc14b/Formula/m/mpg123.rb) (`72abca8e23`) | `9c77394d85530cafc6a0a753e98fa2a7f00e8df87e3e3c57411a7b896ce2e0f4` | <https://www.mpg123.de/download/mpg123-1.33.7.tar.bz2> |  |
| uchardet | 0.0.8 | LGPL | [`uchardet`](https://github.com/Homebrew/homebrew-core/blob/578955ecb4fe3bd7333706cbc7a0dd00de33d878/Formula/u/uchardet.rb) (`578955ecb4`) | `171e31b14ade23db98fd45f32cebdd1c278ce5b5d629d4e3be7c81a56bee03a7` | <https://www.freedesktop.org/software/uchardet/releases/uchardet-0.0.8.tar.xz> |  |
| brotli | 1.2.1 | permissive | [`brotli`](https://github.com/Homebrew/homebrew-core/blob/62b56d1ba43fd195950eded4820ad56f94f1a515/Formula/b/brotli.rb) (`62b56d1ba4`) | `7b92f3978056e44ac3f4bb6f5fc1ec31278a6b5972706236e8988e7c255cb3d4` | <https://github.com/google/brotli/archive/refs/tags/v1.2.1.tar.gz> |  |
| dav1d | 1.5.4 | permissive | [`dav1d`](https://github.com/Homebrew/homebrew-core/blob/e82156599049e9669d722858ee759f0c3b73ebaf/Formula/d/dav1d.rb) (`e821565990`) | `5f573db161c0685ba7e8d27bd3b6a494e6952e47c7c99355a0d090b253b566af` | <https://code.videolan.org/videolan/dav1d/-/archive/1.5.4/dav1d-1.5.4.tar.bz2> |  |
| freetype | 2.15.0 | permissive | [`freetype`](https://github.com/Homebrew/homebrew-core/blob/9d1e43a4ba267202c13efccec89604dd1f8b0ecd/Formula/f/freetype.rb) (`9d1e43a4ba`) | `7e7a7bb07a484cf6fccb168587d697ed24b98cce52e6ac735debb22adb422237` | <https://downloads.sourceforge.net/project/freetype/freetype2/2.15.0/freetype-2.15.0.tar.xz> |  |
| harfbuzz | 15.1.0 | permissive | [`harfbuzz`](https://github.com/Homebrew/homebrew-core/blob/1c99ca0cbeb0327621bea46d4c46c15e01cecb1b/Formula/h/harfbuzz.rb) (`1c99ca0cbe`) | `91c3542c8e6b0e7b1b35af3d24118a0c3f2fd29cef8013e279861ae8f108547d` | <https://github.com/harfbuzz/harfbuzz/releases/download/15.1.0/harfbuzz-15.1.0.tar.xz> |  |
| jpeg-turbo | 3.2.1 | permissive | [`jpeg-turbo`](https://github.com/Homebrew/homebrew-core/blob/6779726fba9b58481fd2c205c83e13d0f14f4d9b/Formula/j/jpeg-turbo.rb) (`6779726fba`) | `802413c7772789ae8c9d0444042e9a766bcff1beae3919ea5716022aa9dafce7` | <https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/3.2.1/libjpeg-turbo-3.2.1.tar.gz> |  |
| libarchive | 3.8.11 | permissive | [`libarchive`](https://github.com/Homebrew/homebrew-core/blob/aad97f7eb946b68afbbd9fab131503cba9d1945e/Formula/lib/libarchive.rb) (`aad97f7eb9`) | `93fd0ff4cb92c465817383520120baae8d404fb1c97e7bd1c48ed2d23687ab4e` | <https://www.libarchive.org/downloads/libarchive-3.8.11.tar.xz> |  |
| libass | 0.17.5_1 | permissive | [`libass`](https://github.com/Homebrew/homebrew-core/blob/0af9aec4ecc2b5b04ff91aa444f5f74e61375019/Formula/lib/libass.rb) (`0af9aec4ec`) | `b893a0f114554c1b9ea3e046d8102d59c6cf98106936da144835310cab2878f3` | <https://github.com/libass/libass/releases/download/0.17.5/libass-0.17.5.tar.xz> |  |
| libb2 | 0.98.1 | permissive | [`libb2`](https://github.com/Homebrew/homebrew-core/blob/3316df50efc60bde1868fc9bf89262b455f14d6a/Formula/lib/libb2.rb) (`3316df50ef`) | `cc4304b760722128b914944f85788795f1f02de3072d1fd8e921b836b508776f` | <https://github.com/BLAKE2/libb2/releases/download/v0.98.1/libb2-0.98.1.tar.gz> | formula patch [`libtool/configure-big_sur.diff`](https://raw.githubusercontent.com/Homebrew/formula-patches/03cf8088210822aa2c1ab544ed58ea04c897d9c4/libtool/configure-big_sur.diff) |
| libpng | 1.6.59 | permissive | [`libpng`](https://github.com/Homebrew/homebrew-core/blob/a317d04ca484b78425ae0ec9d35ba0f13b6ec495/Formula/lib/libpng.rb) (`a317d04ca4`) | `6461c4dde6a693b559c531357b32126bd649ab67f53db5a5b70c25a5c12de4f1` | <https://downloads.sourceforge.net/project/libpng/libpng16/1.6.59/libpng-1.6.59.tar.xz> |  |
| libsamplerate | 0.2.2 | permissive | [`libsamplerate`](https://github.com/Homebrew/homebrew-core/blob/6081e1a64cb0635bcd4e6083e4bef1a9e71e296e/Formula/lib/libsamplerate.rb) (`6081e1a64c`) | `d51907988e3ab62f6e49ddd1253a723fd5964b78a0361453e8d9b75a2106b4e7` | <https://github.com/libsndfile/libsamplerate/archive/refs/tags/0.2.2.tar.gz> |  |
| libunibreak | 8.0 | permissive | [`libunibreak`](https://github.com/Homebrew/homebrew-core/blob/1e44cd75d12cf965374905388cb8d758ef2337c8/Formula/lib/libunibreak.rb) (`1e44cd75d1`) | `fdd04ab1291384622b07b5409786fd297ddb2ceec4715074f9f35c807649ff50` | <https://github.com/adah1972/libunibreak/releases/download/libunibreak_8_0/libunibreak-8.0.tar.gz> |  |
| libvmaf | 3.2.1 | permissive | [`libvmaf`](https://github.com/Homebrew/homebrew-core/blob/ee3a23be6f4b076e40497d7317db8c296ad96a16/Formula/lib/libvmaf.rb) (`ee3a23be6f`) | `d3cf35724639ceb6d9d92ee25a7fa4953f7ff952dc4be90aa83eb006910248b4` | <https://github.com/Netflix/vmaf/archive/refs/tags/v3.2.1.tar.gz> |  |
| libvpx | 1.17.0 | permissive | [`libvpx`](https://github.com/Homebrew/homebrew-core/blob/19dd3026586969205c326599841afec6553eadfc/Formula/lib/libvpx.rb) (`19dd302658`) | `dd7924c0a05fa5f840f17ab9f5fac72d8672d75b2a7d44dbbf811274f70d17d6` | <https://github.com/webmproject/libvpx/archive/refs/tags/v1.17.0.tar.gz> | patch inside the formula (`patch :DATA`): accepts darwin 26 and 27 build targets in `build/make/configure.sh` and `configure` |
| little-cms2 | 2.19.1 | permissive | [`little-cms2`](https://github.com/Homebrew/homebrew-core/blob/d862babb72a86f5d526428841c4960dc18e5321d/Formula/l/little-cms2.rb) (`d862babb72`) | `d70483a699a4b0aca8000d6affd41b2fda320c0c9388bf5bf46e7b3e3472229f` | <https://downloads.sourceforge.net/project/lcms/lcms/2.19.1/lcms2-2.19.1.tar.gz> |  |
| luajit | 2.1.1793383622 | permissive | [`luajit`](https://github.com/Homebrew/homebrew-core/blob/68514d2d918ddaf671a5558a1e5be60ab8227be6/Formula/l/luajit.rb) (`68514d2d91`) | `be7795d3cf7196053e93774dd559260ad02cdb9d6025e95ff0b2685494c6729a` | <https://github.com/LuaJIT/LuaJIT/archive/ea9eb7edb5eac4a9d175d74523db34fac0fa5180.tar.gz> |  |
| lz4 | 1.11.0 | permissive | [`lz4`](https://github.com/Homebrew/homebrew-core/blob/b20b4d40a2d50e5c607c198038f049bb8bd4b8de/Formula/l/lz4.rb) (`b20b4d40a2`) | `8c311d5e93bca17d53f8225dd8fabbb2626fa6ade09ff5713e3b85d428fec3bf` | <https://github.com/lz4/lz4/archive/refs/tags/v1.11.0.tar.gz> |  |
| mujs | 1.3.11 | permissive | [`mujs`](https://github.com/Homebrew/homebrew-core/blob/2241d5436cc833debc596929987171054e9a5edb/Formula/m/mujs.rb) (`2241d5436c`) | `aa9870c50c9719b443e085dc8391d133971b66702d69752f1ecb48e71355e640` | <https://mujs.com/downloads/mujs-1.3.11.tar.gz> | upstream commit [`e21c6bfdce`](https://github.com/ccxvii/mujs/commit/e21c6bfdce374e19800f2455f45828a90fce39da) |
| openssl@4 | 4.1.0 | permissive | [`openssl@4`](https://github.com/Homebrew/homebrew-core/blob/053fd40afd0c5c60d4b60341fc565acaa651c907/Formula/o/openssl@4.rb) (`053fd40afd`) | `6fcbad388ef13f6f9481e91676e2ec1b49f0a3dbd473e838297a3c8850283978` | <https://github.com/openssl/openssl/releases/download/openssl-4.1.0/openssl-4.1.0.tar.gz> |  |
| opus | 1.6.1 | permissive | [`opus`](https://github.com/Homebrew/homebrew-core/blob/bf4632e221b310995603957ae96e8c2c4a0909d9/Formula/o/opus.rb) (`bf4632e221`) | `85d6f1e885117016478e468f92033f648d9bab05210708fe195cacefe5be8266` | <https://ftp.osuosl.org/pub/xiph/releases/opus/opus-1.6.1.tar.gz> |  |
| pcre2 | 10.49 | permissive | [`pcre2`](https://github.com/Homebrew/homebrew-core/blob/151cba496ddaff3a48177a9ce01078efe8f3bd0b/Formula/p/pcre2.rb) (`151cba496d`) | `0ec47d18c50f5770db2b3f07b5b85644284cc6ee8e07e23b11d2727e95932b77` | <https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.49/pcre2-10.49.tar.bz2> |  |
| shaderc | 2026.4 | permissive | [`shaderc`](https://github.com/Homebrew/homebrew-core/blob/b24798157db4d8d43fde3cf7f65042329d172f15/Formula/s/shaderc.rb) (`b24798157d`) | `1313ffbae9ac1559f7160cc89657ecd5fc324895ff46e15a4bd198ec3bbebec0` | <https://github.com/google/shaderc/archive/refs/tags/v2026.4.tar.gz> |  |
| svt-av1 | 4.3.0 | permissive | [`svt-av1`](https://github.com/Homebrew/homebrew-core/blob/dfaa52661944c3a011cf55e094dd2b6c5d764186/Formula/s/svt-av1.rb) (`dfaa526619`) | `99c39895e407e8a344ceb3d4139b102cab2c35e1b380051b19b3896ad82975bc` | <https://gitlab.com/AOMediaCodec/SVT-AV1/-/archive/v4.3.0/SVT-AV1-v4.3.0.tar.bz2> |  |
| vulkan-loader | 1.4.363.0 | permissive | [`vulkan-loader`](https://github.com/Homebrew/homebrew-core/blob/75fb606a9ab3ad2faafd9d41354437221c7dbb72/Formula/v/vulkan-loader.rb) (`75fb606a9a`) | `4b99cecb4fe7115a6faf770cfa9e8f14426c24baa6e4566e2473fe5beedad5af` | <https://github.com/KhronosGroup/Vulkan-Loader/archive/refs/tags/vulkan-sdk-1.4.363.0.tar.gz> |  |
| xz | 5.8.4 | permissive | [`xz`](https://github.com/Homebrew/homebrew-core/blob/4ca805e1d96c7dfb40689ba0f975cc439d73ba30/Formula/x/xz.rb) (`4ca805e1d9`) | `c2724c0db0398134694b8366d30d14f4de376115fb54c559c331d5fd0474af76` | <https://github.com/tukaani-project/xz/releases/download/v5.8.4/xz-5.8.4.tar.gz> |  |
| zimg | 3.0.6 | permissive | [`zimg`](https://github.com/Homebrew/homebrew-core/blob/d84e00b5445a07a3b751b88415f7609fd18e0bf8/Formula/z/zimg.rb) (`d84e00b544`) | `ee8314ce01c48102e3f977540d6095a444ceb8bce71f1868199c47cad4ce12e4` | <https://github.com/sekrit-twc/zimg/archive/refs/tags/release-3.0.6.tar.gz> |  |
| zstd | 1.5.7_1 | permissive | [`zstd`](https://github.com/Homebrew/homebrew-core/blob/23f2c8d3be8ba7061d749d8827d5f26e838e8cbf/Formula/z/zstd.rb) (`23f2c8d3be`) | `d72adf48460a8384b256f88061cd7b9df4977df7fa2e0794051d427db754a565` | <https://github.com/facebook/zstd/archive/refs/tags/v1.5.7.tar.gz> |  |

Build-only formulae, used to configure libmpv and not part of the application (headers and pkg-config files only):

| Component | Version | Bottle tag | Bottle SHA-256 | Upstream source |
| --- | --- | --- | --- | --- |
| vapoursynth | 82 | arm64_sequoia | `498f5462de067440786390f281c8be2470adc1957cf89ae25cd6692ec5201a3a` | <https://files.pythonhosted.org/packages/25/2e/1a5cb192ce26077c5afe9056a11b3a2d936c4e413b4fec5eee74d45bdb01/vapoursynth-82.tar.gz> |
| vulkan-headers | 1.4.363.0 | all | `64cb4ed61848cac6cbe070562d383f6d50a402524dee42f2a19ec0546736fe10` | <https://github.com/KhronosGroup/Vulkan-Headers/archive/refs/tags/vulkan-sdk-1.4.363.0.tar.gz> |

<!-- END GENERATED FORMULA TABLE -->

Libraries that are licensed under the LGPL or the GPL are the ones listed as such in the table's "Licence class"
column; their licence texts are in `Contents/Resources/Licenses/<formula>-<version>/` inside the application. FFmpeg's
libraries are built with `--enable-gpl --enable-version3` (see [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)).

### 3.1 FFmpeg and libmysofa: built by the project

The seven FFmpeg libraries (`libavcodec`, `libavdevice`, `libavfilter`, `libavformat`, `libavutil`, `libswresample`, `libswscale`) and the
`ffmpeg` and `ffprobe` programs are **not** a Homebrew bottle. The headphone surround filter `sofalizer` needs libmysofa, which no
Homebrew or other ready-made macOS package of FFmpeg includes, so the project builds FFmpeg 9.0.2 itself with
`scripts/build-ffmpeg.py`: the configure options of the Homebrew formula for the bottle that was used before (see "Recipe basis"
below), plus `--enable-libmysofa`, linked against the Homebrew bottles of section 3 for the ten external libraries the bottle used.
libmysofa 1.3.5 is compiled into `libavfilter` as a static library; there is no libmysofa library file in the application.
`scripts/build-ffmpeg.py` checks its result against the bottle's FFmpeg (the lists of filters, encoders, decoders, muxers, demuxers,
protocols, bitstream filters, hardware accelerations, devices, pixel formats and sample formats, the exported symbols of the seven
libraries, and the libraries each file links), and the only differences it accepts are the two in the list below: **the added
`sofalizer` filter and the missing `yadif_videotoolbox` filter**.

**What the missing filter means.** `yadif_videotoolbox` is a deinterlacing filter for VideoToolbox frames that runs a Metal compute
shader; building it needs the Metal compiler that comes with Xcode, and the build machine has the Command Line Tools only, so FFmpeg's
configure leaves it out. As a result `libavfilter`, `libavdevice`, `ffmpeg` and `ffprobe` do not link `Metal.framework` (the bottle's
do), and `ffmpeg -hide_banner -filters` prints the same 489 lines as the bottle's with `sofalizer` in place of `yadif_videotoolbox`. Nothing in Flayer or in mpv 0.41.0
refers to that filter (Flayer deinterlaces through mpv's own path; the only VideoToolbox name Flayer uses in FFmpeg is the
`h264_videotoolbox` encoder, which is built). On a machine with Xcode's Metal compiler configure is expected to enable it (no such build has been run, so this is not verified); nothing is copied from the bottle to make up for it.

<!-- BEGIN GENERATED SOURCE-BUILT TABLE (scripts/generate-sources-table.py) -->

| Component | Version | Licence class | Source archive | SHA-256 of the archive | Signature | Recipe basis (Homebrew formula at the pinned revision) |
| --- | --- | --- | --- | --- | --- | --- |
| ffmpeg | 9.0.2_flayer1 | GPL | <https://ffmpeg.org/releases/ffmpeg-9.0.2.tar.xz> (12040788 bytes) | `8c3850283eb25fa026482078a04051e0be17347b09ef81a0849bec15a96e002e` | <https://ffmpeg.org/releases/ffmpeg-9.0.2.tar.xz.asc> (key `FCF986EA15E6E293A5644F10B4322F04D67658D8`) | [`ffmpeg`](https://github.com/Homebrew/homebrew-core/blob/e1b76dede00f5b34ee6488722499c7de7964daf1/Formula/f/ffmpeg.rb) (`e1b76dede0`, bottle 9.0.2_1) |

The signature column names the detached signature that the project publishes with the archive and the fingerprint of its signing key. `scripts/build-ffmpeg.py` verifies the SHA-256 of the archive and does not verify the signature. The signature was checked with GnuPG when the archive was pinned (a good signature by that key, using the key file from the FFmpeg website); the key's authenticity is not established any further than that.

The archive of an embedded library that GitHub generates from a tag (`archive/refs/tags/...`) is pinned by SHA-256; GitHub does not promise that a generated archive stays byte-identical, so a later download from the same address may differ. The exact archive that was pinned can be requested under the written offer in section 7.

**ffmpeg 9.0.2_flayer1**

- Configure options: `--prefix=/opt/flayer-ffmpeg-build --enable-shared --enable-pthreads --enable-version3 --cc=clang --host-cflags= --host-ldflags= --disable-ffplay --disable-doc --disable-debug --enable-gpl --enable-libsvtav1 --enable-libopus --enable-libx264 --enable-libmp3lame --enable-libdav1d --enable-libvmaf --enable-libvpx --enable-libx265 --enable-openssl --enable-videotoolbox --enable-audiotoolbox --enable-neon --enable-libmysofa`
- Differences from the Homebrew bottle of the recipe basis: --disable-ffplay (needs SDL2, which is not bundled); --disable-doc; --disable-debug; --enable-libmysofa; neutral --prefix; yadif_videotoolbox is not built (needs the Metal compiler of Xcode, which the build machine does not have).
- Libraries linked from the Homebrew bottles of section 3: `dav1d`, `lame`, `libvmaf`, `libvpx`, `openssl@4`, `opus`, `svt-av1`, `x264`, `x265`, `xz`.
- Patches: none.
- Filters the build must provide: `sofalizer`.
- Embedded: libmysofa 1.3.5, static, into libavfilter; licence: BSD-3-Clause (as written in its LICENSE; the Speex resampler, the Xiph.org-derived headers and a kd-tree carry their own BSD-3-Clause notices); source <https://github.com/hoene/libmysofa/archive/refs/tags/v1.3.5.tar.gz> (SHA-256 `f29508c335c83d8703f943ffc9ca783ac39aca84e851357f13a55af0f8143137`, 208427964 bytes, commit `6cc5b15a73e9bd97810d03767082edda7f315881`).

<!-- END GENERATED SOURCE-BUILT TABLE -->

How to reproduce: run the first stage of `scripts/fetch-runtime-libraries.py` with `--without-source-built`, then
`python3 scripts/build-ffmpeg.py --output <build folder> --runtime-prefix <prefix> --deployment-target 15.0` (it takes the two
source archives from the addresses above and checks their SHA-256 and size; `--ffmpeg-archive` and `--mysofa-archive` use files you
already have), then the second stage `python3 scripts/fetch-runtime-libraries.py --complete <prefix> --source-built ffmpeg=<build folder>`.
The build requires CMake and Ninja as build tools (they are not bundled) and builds a private `pkgconf` for itself. The build is not bit-for-bit
reproducible. The application carries the result's records in `Contents/Resources/Licenses/ffmpeg-<version>/` (`Build/` holds the
build manifest, the configure arguments, the feature set and the script) and the four licence notices of libmysofa, which
section 3 of [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md) reproduces. libmysofa's own `share/` sample data files are not
used and not shipped.

## 4. Helper programs

| Program | Source | Notes |
| --- | --- | --- |
| `ffmpeg`, `ffprobe` (`Contents/Helpers`) | FFmpeg 9.0.2: <https://ffmpeg.org/releases/ffmpeg-9.0.2.tar.xz> | Built by the project with the libraries of section 3.1; the programs are thin launchers over the shared libraries. |
| `whisper-cli` (`Contents/Helpers`) | whisper.cpp 1.9.5: <https://github.com/ggml-org/whisper.cpp/archive/refs/tags/v1.9.5.tar.gz> | Built by the project with `scripts/build-whisper-cli.py` (section 4.1). The speech models are not included. |
| yt-dlp (`FlayerYTDLP.app`) | <https://github.com/yt-dlp/yt-dlp/tree/2026.10.26> | Frozen with PyInstaller by `scripts/build-live-helpers.py` on the CPython of section 4.2. The version is pinned in `scripts/live-helper-requirements.txt`. |
| Streamlink (`FlayerStreamlink.app`) | <https://github.com/streamlink/streamlink/tree/8.6.3> | Same. Streamlink publishes no macOS binary; this one is built from the pinned release. |
| Python modules inside the helpers | The source distribution of each module on PyPI, at the version pinned in `scripts/live-helper-requirements.txt` (`https://pypi.org/project/<name>/<version>/`) | Includes mutagen (GPL-2.0-or-later: <https://github.com/quodlibet/mutagen/tree/release-1.48.1>) and PyInstaller (GPL-2.0-or-later with the bootloader exception: <https://github.com/pyinstaller/pyinstaller/tree/v6.22.3>). |
| CPython runtime inside the helpers | CPython 3.13.18: <https://www.python.org/ftp/python/3.13.18/Python-3.13.18.tgz> | Built by the project with `scripts/build-helper-python.py` (section 4.2); not the python.org installer build. |
| OpenSSL 3.5 inside the helpers | OpenSSL 3.5.9: <https://github.com/openssl/openssl/releases/download/openssl-3.5.9/openssl-3.5.9.tar.gz> | Built by the project with `scripts/build-helper-python.py` (section 4.2). The libraries report `OpenSSL 3.5.9 29 Sep 2026`. |
| ncurses | not bundled | The helpers carry no ncurses. The `curses` module of the CPython above links the system's `/usr/lib/libncurses.5.4.dylib` (macOS's own, not redistributed by Flayer); `curses` is not used by yt-dlp or Streamlink. |

### 4.1 whisper-cli (whisper.cpp)

| Field | Value |
| --- | --- |
| Upstream version | whisper.cpp 1.9.5 (tag `v1.9.5`); the program prints `whisper.cpp version: 1.9.5-dev`, which is upstream's own version string at this tag |
| Source archive | <https://github.com/ggml-org/whisper.cpp/archive/refs/tags/v1.9.5.tar.gz> (9626464 bytes) |
| SHA-256 of the archive | `ff1a9053feb509ff9d7729703355541ae9690073a6b1c40eb692c962e0dc1720` |
| Licence | MIT (`LICENSE` at the top of the source, Copyright (c) 2023-2026 The ggml authors); ggml is vendored in the `ggml/` folder of the same source under the same licence |
| Patches | none |
| Build script | `scripts/build-whisper-cli.py` (CMake and Ninja as build tools only; the download is verified against the fixed SHA-256; nothing is installed globally) |
| Build options | static (`BUILD_SHARED_LIBS=OFF`), Release, arm64, `-DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_ACCELERATE=ON`; no Core ML, no SDL, no curl, no server, no OpenMP, no LTO, no native CPU tuning; the compiler is `/usr/bin/clang`; `-ffile-prefix-map` keeps the build machine's folders out of the file; `scripts/build-whisper-cli.py` lists every option (`build_options`) |
| Links | only `/System/Library/Frameworks/{Accelerate,Foundation,Metal,MetalKit,CoreFoundation}` and `/usr/lib/{libSystem.B,libc++.1,libobjc.A}` (checked after every build) |
| Records in the application | `Contents/Resources/Licenses/WhisperCLI/`: `LICENSE`, `AUTHORS`, the build script and a build manifest |

The Metal shaders are embedded as source and compiled by the system the first time the program uses the GPU (a Command Line Tools
machine has no Metal compiler). The program is built with `--deployment-target 15.0`. The build is not bit-for-bit reproducible.
`scripts/package-flayer.py` refuses a `whisper-cli` whose build manifest does not match the file, names another source archive than the
one above, or was built for a later macOS than the release claims.

### 4.2 The Python runtime of the helpers (CPython and OpenSSL)

| Field | Value |
| --- | --- |
| CPython | 3.13.18, <https://www.python.org/ftp/python/3.13.18/Python-3.13.18.tgz>, SHA-256 `99dbc847fb6a3fb26358370fb4c591215864116ebb584f2b89ab0b74c51dfa2a` (the value the python.org release page lists); the newest 3.13.x on the day of the build, so that the frozen programs change as little as possible |
| OpenSSL | 3.5.9, <https://github.com/openssl/openssl/releases/download/openssl-3.5.9/openssl-3.5.9.tar.gz>, SHA-256 `603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a` (the value the project publishes beside the archive). 3.5 is the long-term-support line, supported to 8 April 2030; 3.0, which the earlier helpers carried, left support on 7 September 2026 |
| Licences | OpenSSL: Apache-2.0 (`LICENSE.txt` of the archive), in `Contents/Resources/Licenses/LiveHelpers/` and, as a pinned text, in `LiveHelpers-native/`. CPython: the PSF licence text of the archive (`Python-PSF-LICENSE.txt`, in `LiveHelpers/` only). The PSF text does not contain the notices of the components that CPython links statically (expat, libmpdec, mimalloc, HACL*); the build collects them from the source archive into `Python-bundled-components-NOTICES.txt` in `LiveHelpers/` (Doc/license.rst for expat, libmpdec and mimalloc, `Modules/expat/COPYING`, and the MIT notice in the header of the HACL* sources) |
| Patches | none |
| Build script | `scripts/build-helper-python.py`, called by `scripts/build-live-helpers.py` (every download is checked against the fixed SHA-256 before it is opened; arm64 only; deployment target 15.0; the Command Line Tools compiler; nothing read from Homebrew; every compile and link runs with `-isysroot` of the Command Line Tools SDK, which switches off clang's default search of `/usr/local/include` and `/usr/local/lib`, and the build logs are checked for it; the pip install of the modules uses `--only-binary=:all:`, so no module is compiled; nothing installed globally) |
| OpenSSL options | `darwin64-arm64-cc shared no-legacy no-engine no-tests no-docs`, `--openssldir=/private/etc/ssl` (so the frozen OpenSSL reads macOS's `/private/etc/ssl/openssl.cnf` and, for a program that does not use certifi, `/private/etc/ssl/cert.pem`: files of the running system, not of Flayer; yt-dlp and Streamlink use certifi); installed into a staging folder under the virtual prefix `/opt/flayer-helper-openssl`, so no folder of the build machine is recorded in the libraries |
| CPython options | `--enable-shared --with-openssl=<staging> --with-openssl-rpath=auto`, then the run path of `_ssl` and `_hashlib` is changed to `@loader_path/../..` and the build folder is removed from the sysconfig data |
| Modules left out | `_lzma` (the Command Line Tools SDK has no `lzma.h`; the `lzma` module and `.xz` support of `shutil` and `tarfile` are missing), `_gdbm` and `_tkinter` (no libraries). `ssl`, `hashlib`, `sqlite3`, `zlib`, `bz2`, `ctypes`, `curses` and `readline` import; yt-dlp, Streamlink and PyInstaller do not need the others |
| Records in the application | The build manifest of the helpers (`LiveHelpers-build.json`) names both source archives with address and SHA-256, the deployment target, the missing modules and the OpenSSL version that each frozen helper reports |

The helpers are separate programs. To change a Python module in one, rebuild the helper from the pinned requirements
with `scripts/build-live-helpers.py`. A newer yt-dlp or Deno that your copy of Flayer downloads from GitHub at your request
is not redistributed by Flayer; its source is in the upstream repositories.

## 5. Replacing a library

The libraries in `Contents/Frameworks` (libmpv included) are separate dynamic libraries that the application loads through
relative paths, so a modified library built from the source above can take the place of the one in the application:

1. Build your version from the source in this document, with the same file name and a compatible version (for the
   FFmpeg, libplacebo and similar libraries the file name carries the major version).
2. Copy it over the file of the same name in `Flayer.app/Contents/Frameworks`.
3. Sign the library, then the application again, because the original signature no longer matches. With an ad-hoc
   signature this is `codesign --force --sign - Flayer.app/Contents/Frameworks/<library>` followed by
   `codesign --force --deep --sign - Flayer.app`; use your own signing identity in place of `-` if you have one.

libmpv can be replaced by an ABI-compatible `libmpv.2.dylib` that you built (`scripts/build-patched-mpv.py` is the
recipe); Flayer checks the major version of the client API. The two helper applications are frozen Python programs:
rebuild them with `scripts/build-live-helpers.py` from the pinned requirements and put them in `Contents/Helpers`.
`Contents/Helpers/whisper-cli` is one static program: build it with `scripts/build-whisper-cli.py` (section 4.1), copy it over the file of the same name and sign again.
The FFmpeg libraries are replaced the same way, with libraries of the same major versions that you built; `scripts/build-ffmpeg.py`
(section 3.1) is the recipe for the ones in the application, and a library without libmysofa makes the headphone surround mode unavailable.
The same instructions are in the dependency manifest (`replacement`) and in the notes file under
`Contents/Resources/Licenses/`.

## 6. Verifying what you received

Compare the SHA-256 of the disk image and of every source archive with the values in the release notes. The manifest
inside the application lists the version of each library and the SHA-256 of each bundled library file.

## 7. Written offer for source code

For any component of a Flayer release (Flayer itself, libmpv, the libraries in section 3, FFmpeg and libmysofa, the helper programs and the
patches and scripts used to build them), you may ask for the complete corresponding source code. Open an issue at
<https://github.com/007xf/Flayer/issues> titled "Source request <version>" and say which release and component you mean. We
will provide the source, or the exact upstream archive with its checksum and our patches, at no more than the cost of
the medium. This offer is valid for three years from the date of each release and for as long as that release is offered
for download, and applies to anyone who received the application.

For the preview release v0.8.0-beta.1 you do not need to ask for the components that the project builds itself: the exact source archives the build
used are published on the separate release page Flayer 0.8.0 Preview source archives (https://github.com/007xf/Flayer/releases/tag/v0.8.0-beta.1-sources), not on the release that carries the disk image. They are FFmpeg 9.0.2, libmysofa
1.3.5, mpv 0.41.0, whisper.cpp 1.9.5 and, for the helper applications, CPython 3.13.18 and OpenSSL 3.5.9 (compare each with the
SHA-256 in sections 2, 3.1, 4.1 and 4.2). FFmpeg and mpv are the LGPL/GPL components among them; libmysofa (BSD-3-Clause),
whisper.cpp (MIT), CPython (PSF-2.0) and OpenSSL (Apache-2.0) are attached for convenience. The patches that
Flayer applies to mpv are in this repository under `scripts/mpv-patches/` at the `v0.8.0-beta.1` tag. The libraries taken from Homebrew
bottles (section 3) are not attached; their source remains available on request as described above.

## 8. System requirements and what was checked

The application needs macOS 15.0 or later on Apple Silicon. Intel Macs are not supported. It was run and tested on macOS 27.3
only; support for macOS 15 and 26 rests on build settings and static checks (see "Static check for older systems" in
[docs/BUILD.md](BUILD.md)). `libfreetype` links `/usr/lib/libhvf.dylib`, which is present on the systems the bottles were
built on (macOS 15); that was not checked on a real system.

## 9. Online poster services and the TMDB logo

Flayer can ask three services for a poster (Settings, General, Privacy; on by default, one switch turns it off). It sends
them the cleaned title of a played video, of a folder browsed in NAS & Media Library (cloud drives, SMB shares and mounted
volumes), and of a video whose detail page is opened there (and a second title when the name has two), together with the IP
address as any web request does, over HTTPS to the hosts below (media servers such as Jellyfin and Emby use their own server
metadata instead). The title is derived from the file or folder name or from an NFO file next to the video, so a personal
name in it is sent; the path, the unprocessed file name, file hashes and the year are not sent, and search requests do not send
provider ids. Opening a detail page also asks TMDB for the overview, cast and episode list (sending the TMDB id, season number and
interface language) and downloads pictures from `image.tmdb.org`; overview and cast are cached locally for up to 7 days
(cleared with downloaded posters). The kind only decides
which endpoint or type filter is used. The services are asked in an order that depends on the kind (anime: Bangumi, then TMDB;
film: TMDB, then Bangumi; series: TMDB, TVmaze, then Bangumi) and the search stops at the first poster found, so not every
service receives every title; TMDB is asked only when a key exists, and TVmaze has no films. Names that look like camera files,
screen recordings or counters are not sent. Pictures stay in the user's cache folder. None of their data or pictures is part of
Flayer or of this source.

| Service | Hosts | Terms in one line |
| --- | --- | --- |
| Bangumi | `api.bgm.tv`, `lain.bgm.tv` | No usage terms are published for the public read API; a descriptive User-Agent is required, and Flayer shows "Anime data from Bangumi (bgm.tv)". |
| TVmaze | `api.tvmaze.com`, `static.tvmaze.com` | Data and images are CC BY-SA; Flayer shows "TV metadata and images from TVmaze.com (CC BY-SA)" with a link. |
| TMDB | `api.themoviedb.org`, `image.tmdb.org` | Non-commercial use only, data and pictures kept at most six months, attribution notice and logo required; needs a key. |

The TMDB logo (`Sources/Flayer/Resources/Attribution/TMDB-logo-blue-short.svg`, with its notice) is TMDB's trademark,
published by TMDB and used unmodified for attribution; it is not covered by Flayer's licence.

Project releases package two application keys in `Contents/Resources/MetadataKeys.json`. Both come from the build Keychain
(account `flayer`): `app.flayer.release.tmdb` supplies 32 hexadecimal digits and `app.flayer.release.opensubtitles` supplies
20–64 ASCII letters or digits, with case preserved (see [Build](BUILD.md)). Neither key is in the source tree or tags.
A TMDB key saved by the user in Settings (Keychain service `org.flayer.metadata`) takes precedence. OpenSubtitles asks each
application to use one registered key; Flayer uses that application key and users sign in with their own OpenSubtitles accounts.
A default build from source embeds neither key and uses the corresponding user-saved key, if present.

## 10. Flayer's own artwork and the wordmark

- **The application icon** (`Sources/Flayer/Resources/Branding/01 Flayer图标.png` and what is made from it) and **the two cuts of the
  brand mark** (`FlayerMark-Full.png`, the glass ribbon with its folds, and `FlayerMark-Simple.png`, the simplified cut; both
  1024 x 1024 with real transparency) are the project's own artwork, made with an image model. They are in the repository and in
  the application as they are; no third-party artwork is embedded.
- **The wordmark** (the word "Flayer") is a vector outline of Fraunces Italic, weight 700, optical sizes 27 and 144, made by
  `scripts/generate-wordmark.swift` (Core Text and CryptoKit only) from the font file below and committed as
  `Sources/Flayer/Flayer/DesignSystem/FlayerWordmarkOutline.swift`. The generator refuses any file whose SHA-256 differs from the
  one pinned here, so the outline can be reproduced; the font file itself is not committed and not shipped.

| Field | Value |
| --- | --- |
| Font | Fraunces Italic (variable: SOFT, WONK, opsz, wght), `ofl/fraunces/Fraunces-Italic[SOFT,WONK,opsz,wght].ttf` |
| Repository and commit | <https://github.com/google/fonts> at `4024282d9b0cffcdb8e3024560862746178d741f` |
| Download address | <https://raw.githubusercontent.com/google/fonts/4024282d9b0cffcdb8e3024560862746178d741f/ofl/fraunces/Fraunces-Italic%5BSOFT%2CWONK%2Copsz%2Cwght%5D.ttf> |
| SHA-256 | `b24448c43702fac4ee856781d461a0dfba8d8e594b6e8e190234b75fed2c0e01` |
| Licence | SIL Open Font License 1.1, Copyright 2018 The Fraunces Project Authors; text in `third_party/licenses/fraunces-OFL-1.1.txt` |
| Regenerate | `swift scripts/generate-wordmark.swift --font <the font file> --out Sources/Flayer/Flayer/DesignSystem/FlayerWordmarkOutline.swift` |

## 11. Surround data file

The headphone surround mode loads one HRTF (head-related transfer function) data file at run time through FFmpeg's `sofalizer` filter. The
file is data, not a program: it is read from `Contents/Resources/AudioData/`, it is not linked into any library, and it is **not covered by the GNU
General Public License** of the program; it is under the Apache License 2.0 of its authors. It is in this repository, with its record and its
licence text, in `third_party/audio-data/`.

| Field | Value |
| --- | --- |
| File | `SADIE-II-D1-KU100-48k-subset.sofa` (815342 bytes, SHA-256 `d9fc9c950eac23e750de7591b37a437fd7e5081fcbc95017172f526d7075ba2e`) |
| Source database | SADIE II Database, subject D1 (Neumann KU100 dummy head), version V2-2, University of York; record <https://zenodo.org/records/12092466> (DOI [10.5281/zenodo.12092466](https://doi.org/10.5281/zenodo.12092466)), project page <https://www.york.ac.uk/sadie-project/database.html> |
| Source file | `D1_48K_24bit_256tap_FIR_SOFA.sofa` (36310650 bytes, SHA-256 `9af7cb19531e52fb7ae8ec92621e6ab62b1d5fe584b3742be36699a0ddb0ccd4`) in `D1_HRIR_SOFA.zip` (38151804 bytes, SHA-256 `366321fa78f211bacc0ec6bea96701625b196a5db54ec16748b0eab0b9705f75`, from <https://zenodo.org/api/records/12092466/files/D1_HRIR_SOFA.zip/content>) |
| Licence | Apache License 2.0, Copyright 2018, University of York; the licence text of the record is `third_party/audio-data/LICENSE-SADIE-II.txt` (byte for byte) |
| Modified | Yes: 193 of the 8802 measurement positions are kept (elevation 0 and 45 degrees at every 5 degrees of azimuth, elevation 30 and 60 degrees at every 15 degrees, and elevation 90 degrees); the impulse responses and all other data are unchanged; the file's `History` and `Comment` attributes state the change. The full file takes about 0.9 s to load, and the filter graph is rebuilt on every seek. |
| Make or check it | `python3 scripts/make-surround-data.py SOURCE.sofa OUTPUT.sofa --date 2026-11-16`, and `python3 scripts/make-surround-data.py --check SOURCE.sofa third_party/audio-data/SADIE-II-D1-KU100-48k-subset.sofa` (needs Python modules numpy and netCDF4; the release does not run it) |
| In the application | `Contents/Resources/AudioData/`; licence text, attribution (`NOTICE-SADIE-II.txt`) and record in `Contents/Resources/Licenses/AudioData-SADIE-II/` |

The packaging script copies the file only when its size and SHA-256 equal the record `third_party/audio-data/index.json`, and refuses to
package without it.

## 12. Speech-detection model

AI subtitles pass one voice activity detection (VAD) model to `whisper-cli` so that transcription skips the parts without speech. The file is
data, not a program: it is read from `Contents/Resources/ModelData/`, it is not linked into any program, and it is **not covered by the GNU
General Public License** of the program; it is under the MIT License of its authors. It is in this repository, with its record and its licence
text, in `third_party/model-data/`.

| Field | Value |
| --- | --- |
| File | `ggml-silero-v5.1.2.bin` (885098 bytes, SHA-256 `29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf`), the same file and digest as the download catalogue of the application (`WhisperModelCatalog.vad`) |
| Source | <https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin>, the ggml conversion of the Silero VAD v5.1.2 weights published by the whisper.cpp project; the model card of that repository gives the licence as `mit` |
| Upstream | Silero VAD, <https://github.com/snakers4/silero-vad>, tag `v5.1.2` |
| Licence | MIT License, Copyright (c) 2020-present Silero Team; `third_party/model-data/LICENSE-Silero-VAD.txt` is the `LICENSE` of the upstream repository at tag `v5.1.2` (<https://raw.githubusercontent.com/snakers4/silero-vad/v5.1.2/LICENSE>, 1075 bytes, SHA-256 `2e63e9a38b6e8fc0c7bc37ce174caca1862870856c6daf5697cfb785e925520b`), byte for byte |
| Modified | No |
| In the application | `Contents/Resources/ModelData/`; licence text, attribution (`NOTICE-Silero-VAD.txt`) and record in `Contents/Resources/Licenses/ModelData-Silero-VAD/` |

The packaging script copies the file only when its size and SHA-256 equal the record `third_party/model-data/index.json`, and refuses to
package without it. The application uses the bundled copy only when its size and SHA-256 equal the same values, and only when no VAD model is
found in the models folder or the known Whisper folders.
