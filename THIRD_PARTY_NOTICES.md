# Third-party notices and licence information

This file says how Flayer is licensed, where the source code is, which parts of this repository were written by
others, and which libraries and programs a packaged Flayer application contains. It applies to this repository and to
every release built from it. The exact versions of the components inside a given release are recorded in that release's
dependency manifest (`Contents/Resources/01 Dependency manifest.json` inside the application) and in its release notes;
the lists below name components and licences, not versions. The released application needs macOS 15.0 or later on Apple
Silicon (it was run and tested on macOS 27.3 only; see [docs/BUILD.md](docs/BUILD.md)).

Acknowledgements of the people and projects Flayer owes its existence to are in [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md).
Where the source code of a binary release can be obtained is in [docs/SOURCES.md](docs/SOURCES.md).

## 1. How Flayer is licensed

Flayer is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as
published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

Flayer is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for more details.

Copyright (C) 2026 Flayer contributors. The licence text is in [LICENSE](LICENSE).

The whole repository is GPL-3.0-or-later. Files that were written by others keep the licence stated in their own header
and are listed in section 3, with their authors and sources. A copy of a third-party file inside this repository is
still covered by its own licence; where this file and a component's own licence text differ, the component's own text
applies to that component.

The application you download from Releases (a disk image containing `Flayer.app`) is a combined work. It contains the
Flayer program, the mpv player library (libmpv), the FFmpeg libraries and programs, video and audio codec libraries,
text-rendering libraries and helper programs for web and live-stream addresses (section 4). Several of these are licensed
under the GNU General Public License, so the application as a whole is distributed under the GNU General Public License,
version 3 or (at your option) any later version. Each component keeps its own licence and copyright notice.

## 2. Source code

The source code of Flayer is this repository at the tag of the release (`v<version>`). The source code of every
library and program inside a packaged application, in the versions that are in it, and the scripts and patches used to
build them, are listed in [docs/SOURCES.md](docs/SOURCES.md).

If you cannot reach a source archive, or want the source of any component of a release you received, open an issue at
<https://github.com/007xf/Flayer/issues> titled "Source request <version>". This offer is valid for three years from the date of each release and
for as long as that release is offered for download; it is open to anyone who has received the application, and the
charge for providing the source is at most the cost of the medium.

The texts of the licences that require a copy to travel with the software are in `Contents/Resources/Licenses` inside
the application, and in the repository as listed in section 3.6.

## 3. Third-party material in the source tree

### 3.1 Picture effects ported from MPC-HC

Twenty pixel-shader effects are ported from the MPC-HC project (<https://github.com/mpc-hc/mpc-hc>): nineteen
ports with a Metal layer and a GLSL layer, and `sharpenComplexOutput`, a GLSL variant of `sharpenComplex` that runs
after scaling. They are ported from MPC-HC, whose repository is licensed under the GNU GPL version 3 (checked at both commits below:
`COPYING.txt` is the GNU GPL version 3 text, and the headers of the repository's other source files read "either version 3
of the License, or (at your option) any later version"). The individual shader files carry no licence header of their own,
so they are taken under the licence of the repository at the commit named in each port: GPL-3.0. Flayer distributes its
ports under GPL-3.0-or-later as part of Flayer, and they carry `SPDX-License-Identifier: GPL-3.0-or-later`.

- Copyright: the MPC-HC project authors. The author lists are `src/apps/mplayerc/Authors.txt` at commit
  `da6407dd4522973ce5e6b152b4264d88acac7595` (release_v1_5_2_3456) and `docs/Authors.txt` at commit
  `f7c5f5ef244a771d2c796f1db29c6f2826a63084` (1.6.8). The individual shaders do not name their authors upstream.
- Files: the GLSL layer is `Sources/Flayer/Resources/MPVShaders/<effect>.glsl`, the Metal layer is
  `Sources/Flayer/Resources/Shaders/<effect>.metal.txt`, and the Metal text is embedded in
  `Sources/Flayer/Media/Video/MetalEffectCatalog+Generated.swift`; all three carry the upstream path, commit and licence
  line in their headers.
- Changes: every port is a translation of a Direct3D 9 pixel shader into Metal and GLSL. The "Algorithm changed" column
  says whether the algorithm itself differs from the original: `sharpen`, `sharpenComplex`, `sharpenComplex2` and `edgeSharpenJimRo` gained compile-time switches
  (`STRENGTH`, `LIMIT_MARGIN`, `LIMIT_SOFT`) whose defaults reproduce the MPC-HC result, and `sharpenComplexOutput`
  derives from `sharpenComplex`; their headers say "Modified by Flayer, 2026-11-11". Every port also keeps the alpha channel of
  the source, whereas the original Direct3D 9 path ignored alpha; each header says so. The table below is generated from
  the catalogs.
- Licence text: `Sources/Flayer/Resources/MPVShaders/07 MPC-HC GPL许可证.txt` and [LICENSE](LICENSE).

`bt601To709` is Flayer's own effect, written from the ITU-R BT.601 and BT.709 definitions, and is covered by Flayer's
licence like the rest of the Flayer source.

### 3.2 Shaders from other projects

The mpv shaders below are bundled unchanged unless the last column says otherwise. Each keeps the licence in its own
header; the licence texts that accompany them are listed in section 3.6. The tables in this section are generated from the
two shader catalogs by `scripts/generate-third-party-notices.py` (a test fails when a catalog entry is missing from this
file), so they cannot drift from what ships. Anime4K's file headers read "Copyright (c) 2019-2021 bloc97".

<!-- BEGIN GENERATED SHADER TABLES (scripts/generate-third-party-notices.py) -->

#### Ports of MPC-HC pixel shaders

| Effect | Upstream file | MPC-HC release | Commit | Algorithm changed |
| --- | --- | --- | --- | --- |
| `contour` | `src/apps/mplayerc/res/shaders/contour.psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | no |
| `deinterlaceBlend` | `src/apps/mplayerc/res/shaders/deinterlace (blend).psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | no |
| `denoise` | `src/apps/mplayerc/res/shaders/denoise.psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | no |
| `edgeSharpenJimRo` | `src/apps/mplayerc/res/shaders/EdgeSharpen.psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | yes |
| `emboss` | `src/apps/mplayerc/res/shaders/emboss.psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | no |
| `grayscale` | `src/mpc-hc/res/shaders/grayscale.psh` | 1.6.8 | `f7c5f5ef244a771d2c796f1db29c6f2826a63084` | no |
| `invert` | `src/apps/mplayerc/res/shaders/invert.psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | no |
| `letterbox` | `src/apps/mplayerc/res/shaders/letterbox.psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | no |
| `levels` | `src/apps/mplayerc/res/shaders/levels.psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | no |
| `levels2` | `src/apps/mplayerc/res/shaders/levels2.psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | no |
| `nightVision` | `src/mpc-hc/res/shaders/nightvision.psh` | 1.6.8 | `f7c5f5ef244a771d2c796f1db29c6f2826a63084` | no |
| `procamp` | `src/mpc-hc/res/shaders/procamp.psh` | 1.6.8 | `f7c5f5ef244a771d2c796f1db29c6f2826a63084` | no |
| `sharpen` | `src/apps/mplayerc/res/shaders/sharpen.psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | yes |
| `sharpenComplex` | `src/apps/mplayerc/res/shaders/SharpenComplex.psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | yes |
| `sharpenComplex2` | `src/mpc-hc/res/shaders/SharpenComplex2.psh` | 1.6.8 | `f7c5f5ef244a771d2c796f1db29c6f2826a63084` | yes |
| `sphere` | `src/apps/mplayerc/res/shaders/sphere.psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | no |
| `spotlight` | `src/apps/mplayerc/res/shaders/spotlight.psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | no |
| `wave` | `src/apps/mplayerc/res/shaders/wave.psh` | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | no |
| `yv12ChromaUpsampling` | `src/mpc-hc/res/shaders/YV12ChromaUpsampling.psh` | 1.6.8 | `f7c5f5ef244a771d2c796f1db29c6f2826a63084` | no |
| `sharpenComplexOutput` | `src/apps/mplayerc/res/shaders/SharpenComplex.psh` (derived, runs after scaling) | release_v1_5_2_3456 | `da6407dd4522973ce5e6b152b4264d88acac7595` | yes |

Flayer's own effect in the same catalog: `bt601To709` (GPL-3.0-or-later). It is written from the ITU-R BT.601 and BT.709 definitions and contains no third-party code.

#### Shaders from other projects

| Shader | Upstream file | Author | Licence | Source and pinned revision | Changed by Flayer |
| --- | --- | --- | --- | --- | --- |
| `anime4kClamp` | `glsl/Restore/Anime4K_Clamp_Highlights.glsl` | bloc97 | MIT | https://github.com/bloc97/Anime4K at `7684e9586f8dcc738af08a1cdceb024cc184f426` | no |
| `anime4kRestoreM` | `glsl/Restore/Anime4K_Restore_CNN_M.glsl` | bloc97 | MIT | https://github.com/bloc97/Anime4K at `7684e9586f8dcc738af08a1cdceb024cc184f426` | no |
| `anime4kUpscaleM` | `glsl/Upscale/Anime4K_Upscale_CNN_x2_M.glsl` | bloc97 | MIT | https://github.com/bloc97/Anime4K at `7684e9586f8dcc738af08a1cdceb024cc184f426` | no |
| `anime4kUpscaleDenoiseM` | `glsl/Upscale+Denoise/Anime4K_Upscale_Denoise_CNN_x2_M.glsl` | bloc97 | MIT | https://github.com/bloc97/Anime4K at `7684e9586f8dcc738af08a1cdceb024cc184f426` | no |
| `anime4kUpscaleS` | `glsl/Upscale/Anime4K_Upscale_CNN_x2_S.glsl` | bloc97 | MIT | https://github.com/bloc97/Anime4K at `7684e9586f8dcc738af08a1cdceb024cc184f426` | no |
| `anime4kRestoreSoftM` | `glsl/Restore/Anime4K_Restore_CNN_Soft_M.glsl` | bloc97 | MIT | https://github.com/bloc97/Anime4K at `7684e9586f8dcc738af08a1cdceb024cc184f426` | no |
| `anime4kAutoDownscalePreX2` | `glsl/Upscale/Anime4K_AutoDownscalePre_x2.glsl` | bloc97 | Unlicense | https://github.com/bloc97/Anime4K at `7684e9586f8dcc738af08a1cdceb024cc184f426` | no |
| `anime4kAutoDownscalePreX4` | `glsl/Upscale/Anime4K_AutoDownscalePre_x4.glsl` | bloc97 | Unlicense | https://github.com/bloc97/Anime4K at `7684e9586f8dcc738af08a1cdceb024cc184f426` | no |
| `artcnnC4F16` | `GLSL/ArtCNN_C4F16.glsl` | Joao Chrisostomo (Artoriuz) | MIT | https://github.com/Artoriuz/ArtCNN at `d842d656518df4c78062c4411b116264aeff243c` | yes |
| `ravuLiteR3` | `ravu-lite-r3.hook` | bjin (mpv-prescalers) | LGPL-3.0-or-later | https://github.com/bjin/mpv-prescalers at `b3f0a59d68f33b7162051ea5970a5169558f0ea2` | no |
| `fsrcnnx8` | `FSRCNNX_x2_8-0-4-1.glsl` | igv (Copyright (C) 2017-2021 igv, per the file header); network design by the FSRCNN authors (CUHK MMLab) | LGPL-3.0-or-later | https://github.com/igv/FSRCNN-TensorFlow/releases/tag/1.1 at `1.1` | no |
| `ssimSuperRes` | `SSimSuperRes.glsl` | Shiandow (file header: SSimSuperRes by Shiandow); published as a gist by igv | LGPL-3.0-or-later | https://gist.github.com/igv/2364ffa6e81540f29cb7ab4c9bc05b6b at `15d93440d0a24fc4b8770070be6a9fa2af6f200b` | no |
| `ssimDownscaler` | `SSimDownscaler.glsl` | published as a gist by igv; the file names no author | LGPL-3.0-or-later | https://gist.github.com/igv/36508af3ffc84410fe39761d6969be10 at `38992bce7f9ff844f800820df0908692b65bb74a` | no |
| `cflLite` | `CfL_Prediction_Lite.glsl` | Joao Chrisostomo (Artoriuz) | MIT | https://github.com/Artoriuz/glsl-chroma-from-luma-prediction at `066dff964b83aa34e893de25d590874bf8c8e94f` | yes |
| `nlmeansLightLQ` | `.config/mpv/shaders/LQ/nlmeans_light.glsl` | an3223 (Copyright (c) 2022), based on FFmpeg vf_nlmeans.c (Copyright (c) 2016 Clement Boesch) | LGPL-2.1-or-later | https://github.com/AN3223/dotfiles at `4413db6c1b47aa70ffce40c5a91158e518881718` | yes |
| `nlmeansLQ` | `.config/mpv/shaders/LQ/nlmeans.glsl` | an3223 (Copyright (c) 2022), based on FFmpeg vf_nlmeans.c (Copyright (c) 2016 Clement Boesch) | LGPL-2.1-or-later | https://github.com/AN3223/dotfiles at `4413db6c1b47aa70ffce40c5a91158e518881718` | yes |

Notes on individual files:

- `anime4kAutoDownscalePreX2`: The file header places it in the public domain (Unlicense); the repository's licence file (MIT) applies to the other Anime4K files.
- `anime4kAutoDownscalePreX4`: The file header places it in the public domain (Unlicense); the repository's licence file (MIT) applies to the other Anime4K files.
- `fsrcnnx8`: The file header states LGPL version 3 or later. The repository's own licence file is MIT (Copyright (c) 2016 Drake Levy) at tag 1.1 and GPL version 3 on the master branch since 2021-04-12.
- `nlmeansLQ`: The file header states LGPL version 2.1 or later; the repository's licence file is an MIT-style text, which does not lower the terms of this file.
- `nlmeansLightLQ`: The file header states LGPL version 2.1 or later; the repository's licence file is an MIT-style text, which does not lower the terms of this file.
- `ravuLiteR3`: The file header names no copyright holder; the repository's licence file is the GNU LGPL version 3.

<!-- END GENERATED SHADER TABLES -->

### 3.3 mpv client API headers

`Sources/CFlayerMPV/include/mpv/client.h`, `render.h` and `render_gl.h` are copied unchanged from mpv v0.41.0
(<https://github.com/mpv-player/mpv/tree/v0.41.0/include/mpv>), Copyright (C) 2017 and 2018 the mpv developers, under
the ISC licence, whose text is at the top of each file. The mpv player itself is licensed under the GNU GPL version 2 or
later by default (see section 4).

### 3.4 Live-stream protocols and danmaku

Flayer's live-stream adapters, request signing and danmaku (live chat overlay) connectors are Flayer's own Swift code,
written against the public web interfaces and protocols of each platform. The Huya and Douyin connectors include no
signing script or signature asset of any other project; the Douyin connector leaves authentication and signing to the
platform's own page.

| Platform | What the implementation follows | Projects read as references |
| --- | --- | --- |
| Bilibili | The public web interface; the public web request signature; the 16-byte packet framing of the danmaku WebSocket. | blivedm (xfgryujk, MIT); Simple Live (xiaoyaocz, GPL-3.0) |
| Douyu | The text-framed (STT) danmaku protocol. | Simple Live (xiaoyaocz, GPL-3.0) |
| Huya | The Tars wire format; the message field identities; the CDN request signature. | Tars Foundation documentation (BSD-3-Clause); BacooTang/huya-danmu (package.json: MIT); Streamlink (BSD-2-Clause) |
| Douyin | The first-party page's own WebSocket, read inside an isolated, non-persistent web view; protobuf field numbers. | ymstar/dyhub (MIT) |
| Twitch | Anonymous, read-only chat over Twitch's IRC WebSocket. | none recorded |

The notice texts for the Tars Foundation, huya-danmu and dyhub material, with the commits that were read, are in
`Sources/Flayer/Resources/Notices/LiveDanmakuSources.txt`.

The Huya CDN signing routine (`HuyaSigner` in `Sources/Flayer/Media/Live/NativeLiveAdapters.swift`) is based on
Streamlink's public protocol implementation. Streamlink is licensed under the BSD 2-clause licence, whose notice is
reproduced here as it requires:

```
Copyright (c) 2011-2016, Christopher Rosell
Copyright (c) 2016-2026, Streamlink Team
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE LIABLE FOR
ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
(INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

### 3.5 Other material

- The Flayer icon (`Sources/Flayer/Resources/Branding`) was created for Flayer with an image-generation tool and resized
  with Apple's `sips`.
- The two cuts of Flayer's brand mark (`Sources/Flayer/Resources/Branding/FlayerMark-Full.png` and `FlayerMark-Simple.png`)
  are the project's own artwork, drawn with an image model from the application icon and prepared by the project (haze removed,
  transparent background, centred), like the icon.
- The wordmark, the word "Flayer" in the sidebar, the launch moment and About, is drawn from vector outlines of Fraunces Italic
  (weight 700), Copyright 2018 The Fraunces Project Authors (<https://github.com/undercasetype/Fraunces>), licensed under the SIL
  Open Font License 1.1 (<https://openfontlicense.org>; the text is `third_party/licenses/fraunces-OFL-1.1.txt`). The outlines are
  written by `scripts/generate-wordmark.swift` into `Sources/Flayer/Flayer/DesignSystem/FlayerWordmarkOutline.swift`, whose header
  names the font file, its repository, commit and SHA-256. The font file is not part of this repository or of the application.
- Test images used to evaluate the picture effects are not part of this repository or of the application; they are
  acknowledged in [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md).
- Apple's frameworks and SF Symbols are used through the system's APIs; no Apple artwork is embedded.
- No third-party artwork is embedded in the source tree, the application or the documentation: no poster, still, cover or
  thumbnail of any film or series. Posters that Flayer shows from Bangumi, TVmaze or TMDB are fetched by the user's own Mac at
  run time, kept in the user's cache folder (TMDB's for at most six months) and removed by "Clear Downloaded Posters"; the
  tests and the interface pictures draw their own images. A service logo is a mark that names the service, not artwork.
- `Sources/Flayer/Resources/Attribution/TMDB-logo-blue-short.svg` is the "blue short" logo of TMDB, published by TMDB at
  <https://www.themoviedb.org/about/logos-attribution>, unmodified. It is a trademark of TMDB, used only to say that Flayer
  uses the TMDB API, as TMDB's API Terms of Use ask, and shown smaller than Flayer's own mark. It is not covered by the
  licence of this project (see the notice beside it, `TMDB-logo-NOTICE.txt`) and no licence to it is granted.
- Online poster services (all optional; the cleaned title, and the year and kind when known, are the only data sent):
  Bangumi (<https://bgm.tv>; attribution "Anime data from Bangumi (bgm.tv)"), TVmaze (<https://www.tvmaze.com>; data and
  images CC BY-SA 4.0, attribution "TV metadata and images from TVmaze.com (CC BY-SA)") and TMDB (<https://www.themoviedb.org>;
  non-commercial use under TMDB's API Terms of Use; "This application uses TMDB and the TMDB APIs but is not endorsed,
  certified, or otherwise approved by TMDB."). Their terms apply to the data and pictures; none of it is part of Flayer.

### 3.6 Licence texts in the repository

| Text | File under `Sources/Flayer/Resources/MPVShaders` | Used by |
| --- | --- | --- |
| GNU GPL version 3 | `07 MPC-HC GPL许可证.txt` and `06 FSRCNNX GPL许可证.txt` (and [LICENSE](LICENSE)) | MPC-HC ports; referenced by the LGPL-3.0 text |
| GNU LGPL version 3 | `05 mpv-prescalers LGPL许可证.txt` | RAVU Lite, FSRCNNX, SSimSuperRes, SSimDownscaler |
| GNU LGPL version 2.1 | `10 LGPL-2.1许可证.txt` | non-local-means shaders |
| MIT (Anime4K) | `03 Anime4K MIT许可证.txt` | Anime4K shaders other than AutoDownscalePre |
| MIT (ArtCNN) | `04 ArtCNN MIT许可证.txt` | ArtCNN C4F16 |
| MIT (CfL) | `09 CfL MIT许可证.txt` | CfL_Prediction_Lite |
| Unlicense, ISC | in the headers of the files concerned | Anime4K AutoDownscalePre; mpv client API headers |
| BSD-3-Clause, MIT | `Sources/Flayer/Resources/Notices/LiveDanmakuSources.txt` | Tars Foundation, dyhub |
| BSD-2-Clause | section 3.4 | Streamlink |

## 4. Libraries and helper programs inside a packaged application

A packaged `Flayer.app` contains the Flayer executable, which links only Apple system frameworks and the system Swift
runtime, and the following, each of which keeps its own licence. The licence column is the one recorded in the Homebrew
inventory (SPDX) or in the licence files that ship with the component in the application's
`Contents/Resources/Licenses` folder. Where a component offers a choice of licences, the application uses it under the
licence named in brackets.

- `Contents/Frameworks`: libmpv and its dependency libraries (dynamic libraries). All except libmpv and the FFmpeg libraries
  are the prebuilt Homebrew packages ("bottles") of the named formula, relocated into the bundle. libmpv is built from mpv
  v0.41.0 with three upstream patches by `scripts/build-patched-mpv.py`. The seven FFmpeg libraries are built from the FFmpeg
  9.0.2 source by `scripts/build-ffmpeg.py` (see below and [docs/SOURCES.md](docs/SOURCES.md), section 3.1).
- `Contents/Resources/AudioData`: one data file for the headphone surround filter, a modified subset of the SADIE II database
  (University of York, Apache-2.0); see section 4.6. It is data, not a program, and not covered by the GNU General Public License.
- `Contents/Helpers`: the `ffmpeg` and `ffprobe` programs (built together with the FFmpeg libraries), the `whisper-cli` program (whisper.cpp 1.9.5
  with its vendored ggml, MIT, built by the project with `scripts/build-whisper-cli.py` as one static file; it carries no speech model;
  its licence text, authors file and build records are in `Contents/Resources/Licenses/WhisperCLI/`), and, when the release includes them, two helper applications
  built with PyInstaller: `FlayerYTDLP.app` (yt-dlp) and `FlayerStreamlink.app` (Streamlink). They run as separate
  programs started by Flayer.
- FFmpeg 9.0.2 is built by the project (`scripts/build-ffmpeg.py`) with `--enable-gpl --enable-version3 --enable-libmysofa` and
  without `--enable-nonfree`; with those options FFmpeg is licensed under the GNU GPL version 3 or later. The build uses the
  configure options of the Homebrew formula for the bottle that was used before, plus `--enable-libmysofa` (libmysofa, below,
  is linked statically into `libavfilter` for the `sofalizer` filter), and links the same Homebrew bottles of the external libraries.
  It differs from that bottle in the added `sofalizer` filter and in one missing filter: `yadif_videotoolbox`, a deinterlacer for
  VideoToolbox frames that runs a Metal compute shader, is not built because the build machine has no Metal compiler (Xcode); for
  that reason these files do not link `Metal.framework`. Nothing in Flayer or in mpv 0.41.0 uses that filter. libmpv is built with its GPL option, so it is licensed under the GNU GPL version 2 or later (mpv's `Copyright`
  file at v0.41.0). x264, x265 and Rubber Band are GPL-2.0-or-later. No component was found that is licensed under the
  GPL version 2 only, which could not be combined with the others.

### 4.1 Native libraries and programs

| Component | Licence, as recorded in the package | Project |
| --- | --- | --- |
| mpv / libmpv (with three upstream patches) | GPL-2.0-or-later as built; client API headers ISC | <https://github.com/mpv-player/mpv> |
| libass | ISC | <https://github.com/libass/libass> |
| libplacebo | LGPL-2.1-or-later | <https://code.videolan.org/videolan/libplacebo> |
| FFmpeg (libav* libraries and the ffmpeg / ffprobe programs; built by the project) | GPL-3.0-or-later | <https://ffmpeg.org> |
| whisper.cpp 1.9.5 with the vendored ggml (the `whisper-cli` program; built by the project) | MIT (Copyright (c) 2023-2026 The ggml authors) | <https://github.com/ggml-org/whisper.cpp> |
| libmysofa 1.3.5 (statically linked into libavfilter; includes a Speex resampler and a kd-tree with their own notices) | BSD-3-Clause (own text, the notices below) | <https://github.com/hoene/libmysofa> |
| dav1d | BSD-2-Clause | <https://code.videolan.org/videolan/dav1d> |
| libvpx | BSD-3-Clause | <https://github.com/webmproject/libvpx> |
| SVT-AV1 | BSD-3-Clause-Clear and BSD-2-Clause (bundled LICENSE.md and LICENSE-BSD2.md); patent grant: AOM Patent License 1.0 | <https://gitlab.com/AOMediaCodec/SVT-AV1> |
| x264 | GPL-2.0-or-later | <https://code.videolan.org/videolan/x264> |
| x265 | GPL-2.0-or-later | <https://github.com/Multicorewareinc/x265> |
| LAME | LGPL-2.0-or-later | <https://lame.sourceforge.io> |
| mpg123 | LGPL-2.1-only | <https://www.mpg123.de> |
| Opus | BSD-3-Clause | <https://opus-codec.org> |
| libsamplerate | BSD-2-Clause | <https://github.com/libsndfile/libsamplerate> |
| Rubber Band | GPL-2.0-or-later | <https://breakfastquay.com/rubberband/> |
| zimg | WTFPL | <https://github.com/sekrit-twc/zimg> |
| Little CMS | MIT | <https://www.littlecms.com> |
| libarchive | BSD-2-Clause | <https://www.libarchive.org> |
| libb2 (BLAKE2) | CC0-1.0 | <https://github.com/BLAKE2/libb2> |
| Brotli | MIT | <https://github.com/google/brotli> |
| FreeType | FreeType Licence (FTL) | <https://freetype.org> |
| HarfBuzz | MIT ("Old MIT") | <https://github.com/harfbuzz/harfbuzz> |
| Graphite2 | MIT OR MPL-2.0 OR LGPL-2.1-or-later OR GPL-2.0-or-later (used under MIT) | <https://github.com/silnrsi/graphite> |
| FriBidi | GPL-2.0-or-later AND LGPL-2.1-or-later | <https://github.com/fribidi/fribidi> |
| libunibreak | Zlib | <https://github.com/adah1972/libunibreak> |
| GLib | LGPL-2.1-or-later | <https://download.gnome.org/sources/glib/2.90/> |
| gettext (libintl) | GPL-3.0-or-later AND LGPL-2.1-or-later | <https://www.gnu.org/software/gettext/> |
| PCRE2 | BSD-3-Clause | <https://github.com/PCRE2Project/pcre2> |
| uchardet | MPL-1.1 OR GPL-2.0-or-later OR LGPL-2.1-or-later (used under LGPL-2.1-or-later) | <https://www.freedesktop.org/wiki/Software/uchardet/> |
| MuJS | ISC | <https://mujs.com> |
| LuaJIT | MIT | <https://github.com/LuaJIT/LuaJIT> |
| libjpeg-turbo | IJG AND Zlib AND BSD-3-Clause | <https://github.com/libjpeg-turbo/libjpeg-turbo> |
| libpng | libpng-2.0 | <https://www.libpng.org> |
| XZ Utils (liblzma) | 0BSD (liblzma) | <https://github.com/tukaani-project/xz> |
| LZ4 | BSD-2-Clause (lib directory) | <https://github.com/lz4/lz4> |
| Zstandard | (BSD-3-Clause OR GPL-2.0-only) AND BSD-2-Clause AND MIT | <https://github.com/facebook/zstd> |
| OpenSSL | Apache-2.0 | <https://github.com/openssl/openssl> |
| shaderc | Apache-2.0 | <https://github.com/google/shaderc> |
| Vulkan-Loader | Apache-2.0 | <https://github.com/KhronosGroup/Vulkan-Loader> |
| libvmaf (VMAF) | BSD-2-Clause-Patent | <https://github.com/Netflix/vmaf> |

libmysofa is compiled into `libavfilter` from its 1.3.5 release archive (SHA-256
`f29508c335c83d8703f943ffc9ca783ac39aca84e851357f13a55af0f8143137`). Four different holders' code is in it, so the licence texts of four
notices are reproduced here (the first as the file `LICENSE`, byte for byte; the other three as the notices at the top of the source files
named, with the comment delimiters removed, and with a few lines in front of them that name the source archive and the files and lines they were taken from) and are also in `Contents/Resources/Licenses/ffmpeg-<version>/` inside the
application and in `third_party/licenses/`. All four are the 3-clause BSD form; none is incompatible with the GPL. One further file,
`src/hrtf/portable_endian.h` by Mathias Panzenböck, is a public domain dedication and needs no notice; the sample data files in libmysofa's
`share/` folder are not used and not shipped.

<!-- BEGIN GENERATED LIBMYSOFA NOTICES (scripts/generate-third-party-notices.py) -->

**libmysofa itself: `LICENSE` (Symonics GmbH, Christian Hoene)**

```text
Copyright (c) 2016-2017, Symonics GmbH, Christian Hoene
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

    (1) Redistributions of source code must retain the above copyright
    notice, this list of conditions and the following disclaimer. 

    (2) Redistributions in binary form must reproduce the above copyright
    notice, this list of conditions and the following disclaimer in
    the documentation and/or other materials provided with the
    distribution.  
    
    (3)The name of the author may not be used to
    endorse or promote products derived from this software without
    specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY DIRECT,
INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
(INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING
IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.


```

**Speex resampler: `src/resampler/speex_resampler.c` and `.h` (Jean-Marc Valin, Thorvald Natvig)**

```text
libmysofa 1.3.5: Speex resampler (Jean-Marc Valin, Thorvald Natvig)
Source archive: https://github.com/hoene/libmysofa/archive/refs/tags/v1.3.5.tar.gz (SHA-256 f29508c335c83d8703f943ffc9ca783ac39aca84e851357f13a55af0f8143137)
The text below is copied from the file header named in each block; only the comment delimiters were removed.

=== src/resampler/speex_resampler.c, lines 1-32 ===
 Copyright (C) 2007-2008 Jean-Marc Valin
 Copyright (C) 2008      Thorvald Natvig

 File: resample.c
 Arbitrary resampling code

 Redistribution and use in source and binary forms, with or without
 modification, are permitted provided that the following conditions are
 met:

 1. Redistributions of source code must retain the above copyright notice,
 this list of conditions and the following disclaimer.

 2. Redistributions in binary form must reproduce the above copyright
 notice, this list of conditions and the following disclaimer in the
 documentation and/or other materials provided with the distribution.

 3. The name of the author may not be used to endorse or promote products
 derived from this software without specific prior written permission.

 THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
 IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES
 OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
 DISCLAIMED. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY DIRECT,
 INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
 (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
 SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
 HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
 STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN
 ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
 POSSIBILITY OF SUCH DAMAGE.
 

=== src/resampler/speex_resampler.h, lines 1-36 ===
 Copyright (C) 2007 Jean-Marc Valin

 File: speex_resampler.h
 Resampling code

 The design goals of this code are:
 - Very fast algorithm
 - Low memory requirement
 - Good *perceptual* quality (and not best SNR)

 Redistribution and use in source and binary forms, with or without
 modification, are permitted provided that the following conditions are
 met:

 1. Redistributions of source code must retain the above copyright notice,
 this list of conditions and the following disclaimer.

 2. Redistributions in binary form must reproduce the above copyright
 notice, this list of conditions and the following disclaimer in the
 documentation and/or other materials provided with the distribution.

 3. The name of the author may not be used to endorse or promote products
 derived from this software without specific prior written permission.

 THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
 IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES
 OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
 DISCLAIMED. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY DIRECT,
 INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
 (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
 SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
 HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
 STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN
 ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
 POSSIBILITY OF SUCH DAMAGE.
 
```

**Speex support headers: `src/resampler/arch.h` and `stack_alloc.h` (Jean-Marc Valin, Xiph.org Foundation form)**

```text
libmysofa 1.3.5: Speex support headers (Jean-Marc Valin, Xiph.org Foundation form)
Source archive: https://github.com/hoene/libmysofa/archive/refs/tags/v1.3.5.tar.gz (SHA-256 f29508c335c83d8703f943ffc9ca783ac39aca84e851357f13a55af0f8143137)
The text below is copied from the file header named in each block; only the comment delimiters were removed.

=== src/resampler/arch.h, lines 1-33 ===
 Copyright (C) 2003 Jean-Marc Valin 

 @file arch.h
 @brief Various architecture definitions Speex
 

 Redistribution and use in source and binary forms, with or without
 modification, are permitted provided that the following conditions
 are met:

 - Redistributions of source code must retain the above copyright
 notice, this list of conditions and the following disclaimer.

 - Redistributions in binary form must reproduce the above copyright
 notice, this list of conditions and the following disclaimer in the
 documentation and/or other materials provided with the distribution.

 - Neither the name of the Xiph.org Foundation nor the names of its
 contributors may be used to endorse or promote products derived from
 this software without specific prior written permission.

 THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
 ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
 LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
 A PARTICULAR PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE FOUNDATION OR
 CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
 EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
 PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
 PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
 LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
 NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
 SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 

=== src/resampler/stack_alloc.h, lines 1-33 ===
 Copyright (C) 2002 Jean-Marc Valin 

 @file stack_alloc.h
 @brief Temporary memory allocation on stack
 

 Redistribution and use in source and binary forms, with or without
 modification, are permitted provided that the following conditions
 are met:

 - Redistributions of source code must retain the above copyright
 notice, this list of conditions and the following disclaimer.

 - Redistributions in binary form must reproduce the above copyright
 notice, this list of conditions and the following disclaimer in the
 documentation and/or other materials provided with the distribution.

 - Neither the name of the Xiph.org Foundation nor the names of its
 contributors may be used to endorse or promote products derived from
 this software without specific prior written permission.

 THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
 ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
 LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
 A PARTICULAR PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE FOUNDATION OR
 CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
 EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
 PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
 PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
 LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
 NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
 SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 
```

**kd-tree: `src/hrtf/kdtree.c` and `.h` (John Tsiombikas, with credit to Tamas Nepusz)**

```text
libmysofa 1.3.5: kdtree (John Tsiombikas; nearest-neighbour search by Tamas Nepusz)
Source archive: https://github.com/hoene/libmysofa/archive/refs/tags/v1.3.5.tar.gz (SHA-256 f29508c335c83d8703f943ffc9ca783ac39aca84e851357f13a55af0f8143137)
The text below is copied from the file header named in each block; only the comment delimiters were removed.

=== src/hrtf/kdtree.c, lines 1-28 ===
 This file is part of ``kdtree'', a library for working with kd-trees.
 Copyright (C) 2007-2011 John Tsiombikas <nuclear@member.fsf.org>

 Redistribution and use in source and binary forms, with or without
 modification, are permitted provided that the following conditions are met:

 1. Redistributions of source code must retain the above copyright notice, this
 list of conditions and the following disclaimer.
 2. Redistributions in binary form must reproduce the above copyright notice,
 this list of conditions and the following disclaimer in the documentation
 and/or other materials provided with the distribution.
 3. The name of the author may not be used to endorse or promote products
 derived from this software without specific prior written permission.

 THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR IMPLIED
 WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF
 MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO
 EVENT SHALL THE AUTHOR BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
 EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT
 OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING
 IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY
 OF SUCH DAMAGE.
 
 single nearest neighbor search written by Tamas Nepusz <tamas@cs.rhul.ac.uk>
 

=== src/hrtf/kdtree.h, lines 1-26 ===
 This file is part of ``kdtree'', a library for working with kd-trees.
 Copyright (C) 2007-2011 John Tsiombikas <nuclear@member.fsf.org>

 Redistribution and use in source and binary forms, with or without
 modification, are permitted provided that the following conditions are met:

 1. Redistributions of source code must retain the above copyright notice, this
 list of conditions and the following disclaimer.
 2. Redistributions in binary form must reproduce the above copyright notice,
 this list of conditions and the following disclaimer in the documentation
 and/or other materials provided with the distribution.
 3. The name of the author may not be used to endorse or promote products
 derived from this software without specific prior written permission.

 THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR IMPLIED
 WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF
 MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO
 EVENT SHALL THE AUTHOR BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
 EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT
 OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING
 IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY
 OF SUCH DAMAGE.
 
```

<!-- END GENERATED LIBMYSOFA NOTICES -->

### 4.2 Helper programs and their Python modules

yt-dlp and Streamlink are shipped as frozen Python programs (PyInstaller) that contain the CPython runtime and the
modules below. They run as separate programs; their licences do not change the licence of the Flayer executable, but
they are part of the application and are covered by the source offer in section 2. yt-dlp's own documentation notes
that its PyInstaller executables contain GPL-licensed code and that the combined executable is GPL version 3 or later.

| Component | Licence, as recorded in the package | Project |
| --- | --- | --- |
| Streamlink | BSD-2-Clause | <https://github.com/streamlink/streamlink> |
| yt-dlp | Unlicense | <https://github.com/yt-dlp/yt-dlp> |
| yt-dlp-ejs | Unlicense; its prebuilt wheel also contains meriyah (ISC) and astring (MIT), whose texts are in `Contents/Resources/Licenses/LiveHelpers-native/` | <https://github.com/yt-dlp/ejs> |
| meriyah | ISC | <https://github.com/meriyah/meriyah> |
| astring | MIT | <https://github.com/davidbonnet/astring> |
| PyInstaller | GPL-2.0-or-later with the bootloader exception | <https://github.com/pyinstaller/pyinstaller> |
| Python (CPython) 3.13.18, built by the project | PSF-2.0. Statically linked into its library: expat (MIT), libmpdec (BSD-2-Clause), mimalloc (MIT) and HACL* (MIT); their notices are in `Python-bundled-components-NOTICES.txt` in `Contents/Resources/Licenses/LiveHelpers/` | <https://www.python.org> |
| OpenSSL 3.5.9, built by the project | Apache-2.0; `libssl` and `libcrypto` are inside each helper | <https://openssl-library.org> |
| certifi | MPL-2.0 | <https://pypi.org/project/certifi/> |
| requests | Apache-2.0 | <https://pypi.org/project/requests/> |
| urllib3 | MIT | <https://pypi.org/project/urllib3/> |
| idna | BSD-3-Clause | <https://pypi.org/project/idna/> |
| charset-normalizer | MIT | <https://pypi.org/project/charset-normalizer/> |
| lxml | BSD-3-Clause; the binary wheel also bundles zlib, iconv (LGPL-2.1) and libxml2, libxslt and libexslt (MIT), whose notices are in the wheel's `LICENSES.txt` | <https://pypi.org/project/lxml/> |
| websockets | BSD-style (text bundled) | <https://pypi.org/project/websockets/> |
| trio | MIT OR Apache-2.0 | <https://pypi.org/project/trio/> |
| trio-websocket | MIT | <https://pypi.org/project/trio-websocket/> |
| wsproto | MIT | <https://pypi.org/project/wsproto/> |
| websocket-client | Apache-2.0 | <https://pypi.org/project/websocket-client/> |
| h11 | MIT | <https://pypi.org/project/h11/> |
| outcome | MIT OR Apache-2.0 | <https://pypi.org/project/outcome/> |
| sniffio | MIT OR Apache-2.0 | <https://pypi.org/project/sniffio/> |
| sortedcontainers | Apache-2.0 | <https://pypi.org/project/sortedcontainers/> |
| attrs | MIT | <https://pypi.org/project/attrs/> |
| packaging | Apache-2.0 OR BSD-2-Clause | <https://pypi.org/project/packaging/> |
| PySocks | BSD-style (text bundled) | <https://pypi.org/project/PySocks/> |
| isodate | BSD-style (text bundled) | <https://pypi.org/project/isodate/> |
| pycountry | LGPL-2.1-only | <https://pypi.org/project/pycountry/> |
| pycryptodome / pycryptodomex | public domain and BSD-2-Clause | <https://pypi.org/project/pycryptodome/> |
| mutagen | GPL-2.0-or-later | <https://pypi.org/project/mutagen/> |
| brotli (Python) | MIT | <https://pypi.org/project/Brotli/> |
| setuptools | MIT (vendored parts keep their own licences, texts bundled) | <https://pypi.org/project/setuptools/> |
| altgraph | MIT | <https://pypi.org/project/altgraph/> |
| macholib | MIT | <https://pypi.org/project/macholib/> |

### 4.3 Credit lines and patent licences

- FreeType: "Portions of this software are copyright © The FreeType Project (www.freetype.org). All rights reserved."
  Flayer uses FreeType under the FreeType Licence (FTL).
- Independent JPEG Group: "This software is based in part on the work of the Independent JPEG Group." (libjpeg-turbo)
- Patent licences that accompany some of the codecs are separate files in the upstream projects: the AOM Patent
  License 1.0 for SVT-AV1 (`PATENTS.md`, <https://gitlab.com/AOMediaCodec/SVT-AV1/-/blob/v4.3.0/PATENTS.md>), the
  patent grant for libvpx (`PATENTS`, <https://github.com/webmproject/libvpx/blob/v1.17.0/PATENTS>) and for dav1d
  (`doc/PATENTS`, <https://code.videolan.org/videolan/dav1d/-/blob/1.5.4/doc/PATENTS>). A licence under the copyright of
  this project is not a licence under any third party's patents; see the disclaimer in [README.md](README.md).
- x265 and Rubber Band are also offered by their owners under commercial licences; Flayer uses their GPL versions.

### 4.4 Replacing a library

The libraries in `Contents/Frameworks` are separate dynamic libraries loaded from inside the application. A library
licensed under the LGPL (libplacebo, FriBidi, GLib, libintl, LAME, mpg123, uchardet, and pycountry in the Python
helpers) may be replaced by a modified version of the same library. The FFmpeg libraries (GPL) can be replaced in the same
way by libraries of the same major versions; `scripts/build-ffmpeg.py` is the recipe for the ones in the application. After a replacement the application bundle has to be
signed again with your own identity (for example `codesign --force --deep --sign - Flayer.app` for a local ad-hoc
signature). The Python modules inside the helper applications are frozen into the executables; to change one, rebuild
the helper with `scripts/build-live-helpers.py` from the pinned `scripts/live-helper-requirements.txt`.

### 4.5 Not in the package

- A newer yt-dlp or the Deno JavaScript runtime can be downloaded by your copy of Flayer from the projects' GitHub
  releases when you ask for it in Settings (the optional update check is off by default and only notifies). Flayer does
  not redistribute them.
- Speech models for whisper.cpp (they are downloaded or chosen by the user and are not redistributed by Flayer; the one model that is
  included is the speech-detection model of section 4.6), translation services and
  StreamGet (an optional, experimental resolver for four platforms) are not included in the application.

### 4.6 Data files

`Contents/Resources/AudioData/SADIE-II-D1-KU100-48k-subset.sofa` is the HRTF (head-related transfer function) data that FFmpeg's
`sofalizer` filter reads to make headphone surround sound from 5.1 and 7.1 audio. It is loaded at run time as a separate file; it is not part of
any program and the GNU General Public License of the program does not apply to it. Its licence is the Apache License 2.0; the licence
text is in `third_party/audio-data/LICENSE-SADIE-II.txt` and in `Contents/Resources/Licenses/AudioData-SADIE-II/`, which also holds the
attribution below (`NOTICE-SADIE-II.txt`) and the record of the file (`00 Record.json`). Attribution, as required by the licence and requested
by the University of York:

<!-- BEGIN GENERATED SURROUND DATA NOTICE (scripts/generate-third-party-notices.py) -->

> SADIE II Database, subject D1 (Neumann KU100), version V2-2. Data file: SADIE-II-D1-KU100-48k-subset.sofa.
>
> Copyright 2018, University of York. SADIE Database Copyright 2018 The University of York.
>
> This product includes data developed at The Audio Lab, University of York, UK.
>
> Licensed under the Apache License, Version 2.0 (the text is in LICENSE-SADIE-II.txt, and at https://www.apache.org/licenses/LICENSE-2.0). The data is not covered by the GNU General Public License of the program.
>
> Source: https://www.york.ac.uk/sadie-project/database.html and https://doi.org/10.5281/zenodo.12092466 (record 12092466, version V2-2).
>
> Reference: A Perceptual Evaluation of Individual and Non-Individual HRTFs: A Case Study of the SADIE II Database, Applied Sciences 8(11):2029, https://doi.org/10.3390/app8112029.
>
> Changes by the Flayer project: this file is a modified copy of D1_48K_24bit_256tap_FIR_SOFA.sofa. 193 of its 8802 measurement positions are kept (elevation 0 and 45 degrees at every 5 degrees of azimuth, elevation 30 and 60 degrees at every 15 degrees, and elevation 90 degrees); the impulse responses and all other data are unchanged; History, Comment and DateModified record the change.
>
> Provided "AS IS", without warranties or conditions of any kind; the University of York makes no representation about the contents.

<!-- END GENERATED SURROUND DATA NOTICE -->

Origin and the way the file was made are in [docs/SOURCES.md](docs/SOURCES.md), section 11.

`Contents/Resources/ModelData/ggml-silero-v5.1.2.bin` is the speech-detection (voice activity detection, VAD) model that `whisper-cli` uses
to skip the parts of a recording without speech: the Silero VAD v5.1.2 weights of the Silero Team, in the ggml conversion published by the
whisper.cpp project (<https://huggingface.co/ggml-org/whisper-vad>), unchanged. It is loaded at run time as a separate file; it is not part of any
program and the GNU General Public License of the program does not apply to it. Its licence is the MIT License; the text, taken from the
upstream repository at tag v5.1.2, is in `third_party/model-data/LICENSE-Silero-VAD.txt` and in
`Contents/Resources/Licenses/ModelData-Silero-VAD/`, which also holds the attribution below (`NOTICE-Silero-VAD.txt`) and the record of the file
(`00 Record.json`). Origin: [docs/SOURCES.md](docs/SOURCES.md), section 12.

<!-- BEGIN GENERATED MODEL DATA NOTICE (scripts/generate-third-party-notices.py) -->

> Silero VAD v5.1.2 (voice activity detector), in the ggml conversion published by the whisper.cpp project. Data file: ggml-silero-v5.1.2.bin.
>
> Copyright (c) 2020-present Silero Team.
>
> Licensed under the MIT License (the text is in LICENSE-Silero-VAD.txt). The model is not covered by the GNU General Public License of the program.
>
> Source: https://github.com/snakers4/silero-vad (tag v5.1.2) and https://huggingface.co/ggml-org/whisper-vad (the ggml file, licence field mit).
>
> Unchanged: the file is the published ggml conversion, byte for byte.
>
> Provided "AS IS", without warranty of any kind.

**LICENSE-Silero-VAD.txt**

```text
MIT License

Copyright (c) 2020-present Silero Team

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

<!-- END GENERATED MODEL DATA NOTICE -->

## 5. Trademarks

All product, service and company names mentioned in Flayer, in its documentation and in this file, including names of
streaming and video services, network-drive and media-server products, subtitle and translation services, Apple, macOS,
AirPlay, TMDB, TVmaze, Bangumi, and names of media formats and codecs, are trademarks or registered trademarks of their respective owners. They
are used only to say which services and formats Flayer can work with. Flayer is an independent project and is not
affiliated with, endorsed by or sponsored by any of them. The names of the components listed above are used only to
identify them. The name and icon of Flayer identify this project; a modified version should not use them in a way that
suggests it comes from, or is endorsed by, this project.

## 简体中文摘要

Flayer 是自由软件：您可以依据自由软件基金会发布的 GNU 通用公共许可证第 3 版，或（由您选择的）任何更高版本，重新发布和修改它。
发布本程序是希望它有用，但不提供任何担保，包括对适销性或特定用途适用性的默示担保。版权所有 (C) 2026 Flayer contributors。
整个仓库采用 GPL-3.0-or-later；他人编写的文件保留各自文件头中声明的许可证，并列于上文第 3 节。

您下载的应用是一个组合作品，包含 Flayer 程序、libmpv、FFmpeg、编解码库、文字渲染库和用于网页与直播地址的辅助程序，其中多个组件以
GNU 通用公共许可证授权，因此应用整体依据 GNU 通用公共许可证第 3 版或更高版本发布；每个组件保留各自的许可证与版权声明（第 4 节）。
其中 FFmpeg 由本项目自行编译（启用 libmysofa，以静态方式并入 libavfilter，用于耳机环绕声的 sofalizer 滤镜；其四份 BSD 许可声明见第 4.1 节）；
耳机环绕声所用的 HRTF 数据文件是 SADIE II 数据库（约克大学，Apache-2.0）的修改子集，是独立的数据文件，不受 GPL 约束（第 4.6 节）。
AI 字幕转写所用的语音检测模型 Silero VAD v5.1.2（Silero Team，MIT，whisper.cpp 项目发布的 ggml 转换版，未改动）同样是独立的数据文件，不受 GPL 约束（第 4.6 节）。

源代码：本版本的源代码是仓库中对应发布标签的内容；应用内各库与程序的对应源代码、补丁与构建脚本见
[docs/SOURCES.md](docs/SOURCES.md)。如无法获取，可在 <https://github.com/007xf/Flayer/issues> 提交标题为 "Source request <version>" 的 Issue。
本承诺自每个版本发布之日起三年内有效，并在该版本仍可下载期间持续有效。


### System networking (macOS)

The optional read-only VOD source-import metadata transport links the system libcurl.
Flayer does not bundle a curl executable or a separate copy of libcurl. See [curl's
license](https://curl.se/docs/copyright.html). No third-party media-source lists, scraper
plugins, crawlers, fixtures, or source code from reference applications are bundled.
