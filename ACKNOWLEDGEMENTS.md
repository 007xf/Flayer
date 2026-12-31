# Acknowledgements

Flayer is an independent project. It stands on the work of the projects and people below: the libraries it ships, the shaders it bundles, the projects it learned from, the services it can talk to, the standards it follows and the tools it was built with. Names and logos belong to their owners, and no project listed here endorses Flayer. The licences of what ships, and where its source code is, are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and [docs/SOURCES.md](docs/SOURCES.md). A licence is named here only where it was confirmed from the project's own files or repository. Exact versions of the components in a release are in that release's dependency manifest.

**简介**：Flayer 是一个独立项目，建立在下列项目与作者的工作之上：随应用发布的库、内置的画面效果、查阅过但未随应用发布的项目、可连接的服务与协议、遵循的标准与文档，以及开发工具。名称与标志归各自所有者所有，所列项目均未为 Flayer 背书。许可证与源代码位置见 THIRD_PARTY_NOTICES.md 和 docs/SOURCES.md。只有在能从项目自身文件或仓库确认时才写明许可证。

## Built with (ships in the app)

- **mpv / libmpv (with three upstream patches)** - the mpv developers - <https://github.com/mpv-player/mpv> - GPL-2.0-or-later as built; client API headers ISC - Playback core and rendering.
- **libass** - libass contributors - <https://github.com/libass/libass> - ISC - Subtitle (ASS/SSA) rendering used by libmpv.
- **libplacebo** - VideoLAN / libplacebo authors - <https://code.videolan.org/videolan/libplacebo> - LGPL-2.1-or-later - GPU rendering and user-shader (//!HOOK) host used by libmpv.
- **FFmpeg (libav* libraries and the ffmpeg / ffprobe programs; built by the project)** - FFmpeg developers - <https://ffmpeg.org> - GPL-3.0-or-later - Decoding for libmpv; ffmpeg/ffprobe for probing, thumbnails, transcode fallback; the `sofalizer` filter for headphone surround.
- **libmysofa (statically linked into libavfilter)** - Christian Hoene, Symonics GmbH; the Speex resampler by Jean-Marc Valin and Thorvald Natvig (Xiph.org Foundation); the kd-tree by John Tsiombikas and Tamas Nepusz - <https://github.com/hoene/libmysofa> - BSD-3-Clause (four notices in THIRD_PARTY_NOTICES.md, section 4.1) - Reads the SOFA data file for the `sofalizer` filter.
- **SADIE II Database, subject D1 (a modified subset of one HRTF file)** - University of York, The Audio Lab (Department of Electronic Engineering) - <https://www.york.ac.uk/sadie-project/database.html>, DOI 10.5281/zenodo.12092466 - Apache-2.0 (a data file, not covered by the GPL; text in `third_party/audio-data/LICENSE-SADIE-II.txt`; THIRD_PARTY_NOTICES.md, section 4.6) - HRTF data for headphone surround sound.
- **whisper.cpp (whisper-cli, with the vendored ggml)** - The ggml authors - <https://github.com/ggml-org/whisper.cpp> - MIT - Offline speech-to-text for AI subtitles; built by the project as one static program, without any model.
- **Silero VAD v5.1.2 (the speech-detection model, in the ggml conversion of the whisper.cpp project)** - Silero Team - <https://github.com/snakers4/silero-vad>, <https://huggingface.co/ggml-org/whisper-vad> - MIT (a data file, not covered by the GPL; text in `third_party/model-data/LICENSE-Silero-VAD.txt`; THIRD_PARTY_NOTICES.md, section 4.6) - Lets transcription skip the parts without speech.
- **dav1d** - VideoLAN and dav1d authors - <https://code.videolan.org/videolan/dav1d> - BSD-2-Clause - AV1 decoding.
- **libvpx** - The WebM Project authors - <https://github.com/webmproject/libvpx> - BSD-3-Clause - VP8/VP9 codec (FFmpeg).
- **SVT-AV1** - Alliance for Open Media - <https://gitlab.com/AOMediaCodec/SVT-AV1> - BSD-3-Clause-Clear and BSD-2-Clause (bundled LICENSE.md and LICENSE-BSD2.md); patent grant: AOM Patent License 1.0 - AV1 encoder (FFmpeg helper).
- **x264** - VideoLAN / x264 project - <https://code.videolan.org/videolan/x264> - GPL-2.0-or-later - H.264 encoder (FFmpeg helper); makes the FFmpeg build GPL.
- **x265** - MulticoreWare, Inc. / x265 project - <https://github.com/Multicorewareinc/x265> - GPL-2.0-or-later - HEVC encoder (FFmpeg helper); makes the FFmpeg build GPL.
- **LAME** - The LAME project - <https://lame.sourceforge.io> - LGPL-2.0-or-later - MP3 encoder (FFmpeg helper).
- **mpg123** - The mpg123 project - <https://www.mpg123.de> - LGPL-2.1-only - MP3 decoding (linked via FFmpeg dependency closure).
- **Opus** - Xiph.Org, Skype Limited, Octasic, Jean-Marc Valin, CSIRO and others - <https://opus-codec.org> - BSD-3-Clause - Opus codec.
- **libsamplerate** - Erik de Castro Lopo and contributors - <https://github.com/libsndfile/libsamplerate> - BSD-2-Clause - Sample-rate conversion.
- **Rubber Band** - Breakfast Quay / Chris Cannam - <https://breakfastquay.com/rubberband/> - GPL-2.0-or-later - Audio time-stretch (mpv scaletempo2 alternative).
- **zimg** - sekrit-twc (Sam Hocevar WTFPL text in COPYING) - <https://github.com/sekrit-twc/zimg> - WTFPL - Colour-space and scaling library used by libmpv.
- **Little CMS** - Marti Maria Saguer - <https://www.littlecms.com> - MIT - ICC colour management.
- **libarchive** - Tim Kientzle and contributors - <https://www.libarchive.org> - BSD-2-Clause - Archive access in libmpv.
- **libb2 (BLAKE2)** - BLAKE2 authors - <https://github.com/BLAKE2/libb2> - CC0-1.0 - Hashing (libarchive dependency).
- **Brotli** - The Brotli Authors - <https://github.com/google/brotli> - MIT - Decompression (FreeType dependency).
- **FreeType** - The FreeType Project - <https://freetype.org> - FreeType Licence (FTL) - Font rasterisation (libass).
- **HarfBuzz** - Google, Inc. and HarfBuzz contributors - <https://github.com/harfbuzz/harfbuzz> - MIT ("Old MIT") - Text shaping (libass).
- **Graphite2** - SIL International - <https://github.com/silnrsi/graphite> - MIT OR MPL-2.0 OR LGPL-2.1-or-later OR GPL-2.0-or-later (used under MIT) - Smart-font shaping (HarfBuzz dependency).
- **FriBidi** - FriBidi authors - <https://github.com/fribidi/fribidi> - GPL-2.0-or-later AND LGPL-2.1-or-later - Bidirectional text (libass).
- **libunibreak** - Wu Yongwei and contributors - <https://github.com/adah1972/libunibreak> - Zlib - Line breaking (libass).
- **GLib** - The GLib / GNOME contributors - <https://download.gnome.org/sources/glib/2.90/> - LGPL-2.1-or-later - Support library (dependency of the FFmpeg closure).
- **gettext (libintl)** - Free Software Foundation - <https://www.gnu.org/software/gettext/> - GPL-3.0-or-later AND LGPL-2.1-or-later - Libintl, dependency of GLib.
- **PCRE2** - Philip Hazel and PCRE2 contributors - <https://github.com/PCRE2Project/pcre2> - BSD-3-Clause - Regular expressions (GLib dependency).
- **uchardet** - uchardet authors - <https://www.freedesktop.org/wiki/Software/uchardet/> - MPL-1.1 OR GPL-2.0-or-later OR LGPL-2.1-or-later (used under LGPL-2.1-or-later) - Text-encoding detection for subtitles (libmpv).
- **MuJS** - Artifex Software, Inc. - <https://mujs.com> - ISC - JavaScript interpreter for mpv scripting.
- **LuaJIT** - Mike Pall and contributors - <https://github.com/LuaJIT/LuaJIT> - MIT - Lua scripting for mpv.
- **libjpeg-turbo** - libjpeg-turbo contributors - <https://github.com/libjpeg-turbo/libjpeg-turbo> - IJG AND Zlib AND BSD-3-Clause - JPEG decoding.
- **libpng** - libpng authors - <https://www.libpng.org> - libpng-2.0 - PNG decoding.
- **XZ Utils (liblzma)** - The Tukaani Project - <https://github.com/tukaani-project/xz> - 0BSD (liblzma) - LZMA decompression.
- **LZ4** - Yann Collet - <https://github.com/lz4/lz4> - BSD-2-Clause (lib directory) - Compression.
- **Zstandard** - Meta Platforms, Inc. and affiliates - <https://github.com/facebook/zstd> - (BSD-3-Clause OR GPL-2.0-only) AND BSD-2-Clause AND MIT - Compression.
- **OpenSSL** - The OpenSSL Project - <https://github.com/openssl/openssl> - Apache-2.0 - TLS for FFmpeg/libmpv network access.
- **shaderc** - Google - <https://github.com/google/shaderc> - Apache-2.0 - GLSL to SPIR-V compiler (libplacebo).
- **Vulkan-Loader** - The Khronos Group - <https://github.com/KhronosGroup/Vulkan-Loader> - Apache-2.0 - Vulkan loader (libplacebo/libmpv build with Vulkan enabled).
- **libvmaf (VMAF)** - Netflix, Inc. - <https://github.com/Netflix/vmaf> - BSD-2-Clause-Patent - Video-quality metric; linked by the ffmpeg helper, used in development measurements.

Helper programs (separate programs inside the application, run by Flayer):

- **Streamlink** - Christopher Rosell and the Streamlink Team - <https://github.com/streamlink/streamlink> - BSD-2-Clause - Resolves live pages (helper program).
- **yt-dlp and yt-dlp-ejs** - the yt-dlp contributors - <https://github.com/yt-dlp/yt-dlp> - Unlicense - Resolves web-video pages (helper program).
- **meriyah** - KFlash and others - <https://github.com/meriyah/meriyah> - ISC - JavaScript parser inside the prebuilt yt-dlp-ejs wheel.
- **astring** - David Bonnet - <https://github.com/davidbonnet/astring> - MIT - JavaScript code generator inside the prebuilt yt-dlp-ejs wheel.
- **PyInstaller** - the PyInstaller Development Team - <https://github.com/pyinstaller/pyinstaller> - GPL-2.0-or-later with the bootloader exception - Packages the helper programs.
- **Python (CPython)** - Python Software Foundation - <https://www.python.org> - PSF-2.0 - Runtime of the helper programs.
- **certifi** - certifi contributors - <https://pypi.org/project/certifi/> - MPL-2.0 - Python dependency of the helper programs.
- **requests** - Requests contributors - <https://pypi.org/project/requests/> - Apache-2.0 - Python dependency of the helper programs.
- **urllib3** - Andrey Petrov and contributors - <https://pypi.org/project/urllib3/> - MIT - Python dependency of the helper programs.
- **idna** - Kim Davies and contributors - <https://pypi.org/project/idna/> - BSD-3-Clause - Python dependency of the helper programs.
- **charset-normalizer** - TAHRI Ahmed R. - <https://pypi.org/project/charset-normalizer/> - MIT - Python dependency of the helper programs.
- **lxml** - Infrae and lxml contributors - <https://pypi.org/project/lxml/> - BSD-3-Clause - Python dependency of the helper programs.
- **websockets** - Aymeric Augustin and contributors - <https://pypi.org/project/websockets/> - BSD-style (text bundled) - Python dependency of the helper programs.
- **trio** - Contributors to the Trio project - <https://pypi.org/project/trio/> - MIT OR Apache-2.0 - Python dependency of the helper programs.
- **trio-websocket** - Hyperion Gray - <https://pypi.org/project/trio-websocket/> - MIT - Python dependency of the helper programs.
- **wsproto** - Benno Rice and contributors - <https://pypi.org/project/wsproto/> - MIT - Python dependency of the helper programs.
- **websocket-client** - websocket-client contributors - <https://pypi.org/project/websocket-client/> - Apache-2.0 - Python dependency of the helper programs.
- **h11** - Nathaniel J. Smith and contributors - <https://pypi.org/project/h11/> - MIT - Python dependency of the helper programs.
- **outcome** - Trio contributors - <https://pypi.org/project/outcome/> - MIT OR Apache-2.0 - Python dependency of the helper programs.
- **sniffio** - Trio contributors - <https://pypi.org/project/sniffio/> - MIT OR Apache-2.0 - Python dependency of the helper programs.
- **sortedcontainers** - Grant Jenks - <https://pypi.org/project/sortedcontainers/> - Apache-2.0 - Python dependency of the helper programs.
- **attrs** - Hynek Schlawack and attrs contributors - <https://pypi.org/project/attrs/> - MIT - Python dependency of the helper programs.
- **packaging** - Donald Stufft and individual contributors - <https://pypi.org/project/packaging/> - Apache-2.0 OR BSD-2-Clause - Python dependency of the helper programs.
- **PySocks** - Dan Haim, Anorov - <https://pypi.org/project/PySocks/> - BSD-style (text bundled) - Python dependency of the helper programs.
- **isodate** - Hugo van Kemenade, Gerhard Weis and contributors - <https://pypi.org/project/isodate/> - BSD-style (text bundled) - Python dependency of the helper programs.
- **pycountry** - pycountry contributors - <https://pypi.org/project/pycountry/> - LGPL-2.1-only - Python dependency of the helper programs.
- **pycryptodome / pycryptodomex** - PyCryptodome contributors - <https://pypi.org/project/pycryptodome/> - public domain and BSD-2-Clause - Python dependency of the helper programs.
- **mutagen** - mutagen contributors - <https://pypi.org/project/mutagen/> - GPL-2.0-or-later - Python dependency of the helper programs.
- **brotli (Python)** - The Brotli Authors - <https://pypi.org/project/Brotli/> - MIT - Python dependency of the helper programs.
- **setuptools** - Python Packaging Authority - <https://pypi.org/project/setuptools/> - MIT (vendored parts keep their own licences, texts bundled) - Python dependency of the helper programs.
- **altgraph** - Istvan Albert, Bob Ippolito, Ronald Oussoren - <https://pypi.org/project/altgraph/> - MIT - Python dependency of the helper programs.
- **macholib** - Bob Ippolito, Ronald Oussoren - <https://pypi.org/project/macholib/> - MIT - Python dependency of the helper programs.

- **Apple platform frameworks and SF Symbols (AppKit, SwiftUI, AVFoundation, VideoToolbox, Metal, Network, WebKit, Speech, Translation, ScreenCaptureKit, CryptoKit)** - Apple Inc. - <https://developer.apple.com/documentation/> - Apple developer terms - app shell, system playback engine and system services, used through the system's APIs.
- **Fraunces (outline of the word "Flayer" in the wordmark)** - The Fraunces Project Authors (Undercase Type) - <https://github.com/undercasetype/Fraunces> - SIL Open Font License 1.1 (text in `third_party/licenses/fraunces-OFL-1.1.txt` and, in the application, `Contents/Resources/Licenses/Fonts/`) - Only the vector outline of the word, made from Fraunces Italic at weight 700 by `scripts/generate-wordmark.swift`, is in the application; the font file is neither committed nor shipped.

## Picture effects (shipped shaders, with authors and licences)

The per-file table (upstream file, pinned commit, whether Flayer changed it) is in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), section 3.

- **MPC-HC pixel shaders (19 ports: contour, deinterlaceBlend, denoise, edgeSharpenJimRo, emboss, grayscale, invert, letterbox, levels, levels2, nightVision, procamp, sharpen, sharpenComplex, sharpenComplex2, sphere, spotlight, wave, yv12ChromaUpsampling)** - the MPC-HC project authors - <https://github.com/mpc-hc/mpc-hc> - GPL-3.0-or-later (the repository is licensed under the GNU GPL version 3 and its source headers say version 3 or any later version; the shader files carry no header of their own) - built-in picture effects; four of them were modified by Flayer.
- **sharpenComplexOutput** - derived from the MPC-HC SharpenComplex shader, modified by Flayer - <https://github.com/mpc-hc/mpc-hc> - GPL-3.0-or-later, as above - sharpening after scaling.
- **bt601To709** - Flayer, written from ITU-R Recommendations BT.601 and BT.709 - GPL-3.0-or-later - colour-matrix correction.
- **Anime4K (Clamp_Highlights, Restore_CNN_M, Restore_CNN_Soft_M, Upscale_CNN_x2_M, Upscale_CNN_x2_S, Upscale_Denoise_CNN_x2_M)** - bloc97 - <https://github.com/bloc97/Anime4K> - MIT - anime upscaling and restoration chains (Anime mode).
- **Anime4K AutoDownscalePre_x2 and AutoDownscalePre_x4** - bloc97 - <https://github.com/bloc97/Anime4K> - Unlicense (file header) - pre-downscale step of the Anime4K chains.
- **ArtCNN C4F16 (modified: final Depth-To-Space pass COMPONENTS 4 to 1)** - Joao Chrisostomo (Artoriuz) - <https://github.com/Artoriuz/ArtCNN> - MIT - optional heavy anime upscaler for 480p and below.
- **RAVU Lite R3 (mpv-prescalers)** - bjin - <https://github.com/bjin/mpv-prescalers> - LGPL-3.0-or-later - lightweight luma upscaler (smart mode).
- **FSRCNNX x2 8-0-4-1 (FSRCNN-TensorFlow release 1.1)** - igv; network design by the FSRCNN authors (Dong et al., CUHK MMLab); the repository's TensorFlow code is by Drake Levy and contributors - <https://github.com/igv/FSRCNN-TensorFlow/releases/tag/1.1> - LGPL-3.0-or-later per the file header (the repository's licence file is MIT at tag 1.1 and GPL-3.0 on master) - neural luma upscaler (smart mode, top tier).
- **SSimSuperRes (igv's gist revision)** - Shiandow (file header: SSimSuperRes by Shiandow); published as a gist by igv - <https://gist.github.com/igv/2364ffa6e81540f29cb7ab4c9bc05b6b> - LGPL-3.0-or-later - post-upscale sharpening on EWA/Lanczos.
- **SSimDownscaler (igv's gist revision)** - published as a gist by igv; the file names no author - <https://gist.github.com/igv/36508af3ffc84410fe39761d6969be10> - LGPL-3.0-or-later - perceptual downscaling.
- **CfL_Prediction_Lite (modified: GLSL 4.10 constructors)** - Joao Chrisostomo (Artoriuz) - <https://github.com/Artoriuz/glsl-chroma-from-luma-prediction> - MIT - chroma reconstruction for the Anime mode.
- **nlmeans and nlmeans_light, LQ variants (modified: GLSL 4.10 constructors)** - an3223; based on FFmpeg vf_nlmeans.c by Clement Boesch - <https://github.com/AN3223/dotfiles> - LGPL-2.1-or-later (per-file header; the repository's own licence file is an MIT-style text) - manual non-local-means denoise presets.

## Evaluated or consulted (not shipped)

Shaders and test data evaluated while choosing the picture effects (nothing here is distributed):

- **Anime4K variants not shipped (Restore_CNN_S, Restore_CNN_Soft_S, the L and VL sizes, Darken_Fast, Darken_HQ, Thin_HQ, Deblur_DoG, Denoise_Bilateral_Mean, Denoise_Bilateral_Mode)** - bloc97 - <https://github.com/bloc97/Anime4K> - MIT - evaluated, not shipped.
- **ArtCNN variants (C4F16_DS, C4F32 and its DS and Chroma builds, and the DS and DN builds at a newer commit)** - Joao Chrisostomo (Artoriuz) - <https://github.com/Artoriuz/ArtCNN> - MIT - evaluated; the 32-filter builds cannot run on macOS OpenGL.
- **CuNNy (fast-DS, 2x12-DS, fast-SOFT)** - funnyplanter - <https://github.com/funnyplanter/CuNNy> - LGPL-3.0-or-later - evaluated and rejected (needs compute shaders).
- **NNEDI3 and the RAVU anti-ringing, zoom and r4 variants** - bjin - <https://github.com/bjin/mpv-prescalers> - LGPL-3.0 - evaluated; NNEDI3 N16 was bundled earlier and removed.
- **KrigBilateral** - Shiandow, published by igv - <https://gist.github.com/igv> - LGPL-3.0-or-later (in-file header) - evaluated; bundled earlier and removed (too slow for real time).
- **adaptive-sharpen (igv gist revision of bacondither's algorithm)** - bacondither; published by igv - <https://gist.github.com/igv/8a77e4eb8276753b54bb94c1c50c317e> - BSD-2-Clause (in-file header) - evaluated, not added.
- **FSR (EASU/RCAS), CAS and CAS-scaled GLSL ports of AMD FidelityFX** - agyild; AMD - <https://gist.github.com/agyild> - MIT (in-file AMD header) - evaluated, not added.
- **FSRCNNX x2 16-0-4-1, and the 'distort' build (release 1.2_distort)** - igv; HelpSeeker - <https://github.com/igv/FSRCNN-TensorFlow> - LGPL-3.0-or-later (igv's file header); the HelpSeeker repository is MIT with no header in the file - evaluated, not added.
- **glsl-joint-bilateral and CfL_Prediction (full)** - Joao Chrisostomo (Artoriuz) - <https://github.com/Artoriuz/glsl-joint-bilateral> - MIT - evaluated and rejected (need gpu-next parameters).
- **hdeband, guided and temporal nlmeans shaders** - an3223 - <https://github.com/AN3223/dotfiles> - LGPL-2.1-or-later (per file) - evaluated, not added.
- **filmgrain and noise shaders** - Niklas Haas - <https://github.com/haasn/gentoo-conf> - MIT (directory licence file; the shader files carry none) - evaluated, not added.
- **hdr-toys** - natural-harmonia-gropius - <https://github.com/natural-harmonia-gropius/hdr-toys> - MIT - evaluated and rejected (needs gpu-next).
- **FSRCNN research (Dong et al.)** - CUHK MMLab - <http://mmlab.ie.cuhk.edu.hk/projects/FSRCNN.html> - the research behind FSRCNNX.
- **Kodak Lossless True Color Image Suite (kodim01 to kodim24)** - Eastman Kodak Company - test images for the picture-effect measurements; not part of the repository or the application.

Fourteen illustrations from Wikimedia Commons were used as test images (not distributed). Authors and licences, from the file pages:

- **Arch-tan** - Ravimo - <https://commons.wikimedia.org/wiki/File:Arch-tan.jpg> - CC BY 4.0 - test image for anime-oriented effects.
- **Blue1234** - HoshinoAomi03 - <https://commons.wikimedia.org/wiki/File:Blue1234.jpg> - CC BY-SA 4.0 - test image for anime-oriented effects.
- **Dojikko** - User:Niabot - <https://commons.wikimedia.org/wiki/File:Dojikko.png> - CC BY-SA 3.0 - test image for anime-oriented effects.
- **Godette_expressions** - Andrea Calabró - <https://commons.wikimedia.org/wiki/File:Godette_expressions.png> - CC BY 4.0 - test image for anime-oriented effects.
- **Huijun-chan** - Thyj, Character design by 今天你高兴吗 (许稼惟). - <https://commons.wikimedia.org/wiki/File:Huijun-chan.png> - CC BY-SA 3.0 - test image for anime-oriented effects.
- **Metawiki-tan** - Dronebogus + User:Niklitov - <https://commons.wikimedia.org/wiki/File:Metawiki-tan.png> - CC BY-SA 4.0 - test image for anime-oriented effects.
- **Moe_anime_girl_in_sailor_fuku** - Akane-K - <https://commons.wikimedia.org/wiki/File:Moe_anime_girl_in_sailor_fuku.png> - CC0 - test image for anime-oriented effects.
- **Seasons_gijinka** - MinieSakuo - <https://commons.wikimedia.org/wiki/File:Seasons_gijinka.png> - CC BY-SA 4.0 - test image for anime-oriented effects.
- **Sorceress_Wikipe-Tan** - conduit - <https://commons.wikimedia.org/wiki/File:Sorceress_Wikipe-Tan.png> - CC BY-SA 4.0 - test image for anime-oriented effects.
- **Tanjobi_niku_icon** - 誕生日は良い肉どこの肉 - <https://commons.wikimedia.org/wiki/File:%E8%AA%95%E7%94%9F%E6%97%A5%E3%81%AF%E8%89%AF%E3%81%84%E8%82%89%E3%81%A9%E3%81%93%E3%81%AE%E8%82%89.png> - CC BY-SA 4.0 - test image for anime-oriented effects.
- **Wikipe-tan_and_Wikipe-kun** - Urchincrawler - <https://commons.wikimedia.org/wiki/File:Wikipe-tan_and_Wikipe-kun.png> - CC BY-SA 4.0 - test image for anime-oriented effects.
- **Wikipetan_in_Malaysian_highschool_clothes** - SNN95 - <https://commons.wikimedia.org/wiki/File:Wikipetan_in_Malaysian_highschool_clothes.png> - CC BY-SA 4.0 - test image for anime-oriented effects.
- **Wikiwand-tan** - Leslie973 - <https://commons.wikimedia.org/wiki/File:Wikiwand-tan.png> - CC BY-SA 4.0 - test image for anime-oriented effects.
- **Young_Wikipe-tan_A** - Okisyaki (Wikipe-tan PNG), Wiz Qyurei - <https://commons.wikimedia.org/wiki/File:Young_Wikipe-tan_A.png> - Public domain - test image for anime-oriented effects.

Projects consulted as references for behaviour, interface or protocols. Flayer's code is its own; a licence is named only where the project's repository states one:

- **mpv / libmpv** - the mpv developers - <https://github.com/mpv-player/mpv> - GPL-2.0-or-later as built; client API ISC - playback core, render API, options, scripting model, EDL, stream recording, user-shader format.
- **IINA** - the IINA developers - <https://github.com/iina/iina> - GPL-3.0 - macOS player built on mpv: native interaction patterns, the AppKit shell, picture-in-picture, thumbnails, plugins.
- **mpv.net** - the mpv.net developers - <https://github.com/mpvnet-player/mpv.net> - GPL-2.0 - Windows mpv front end: settings and menu model.
- **VLC / libVLC** - VideoLAN - <https://www.videolan.org/vlc/> - disc navigation, LAN discovery, M3U extension handling.
- **MPC-HC (and the clsid2 fork)** - the MPC-HC project authors - <https://github.com/mpc-hc/mpc-hc> - GPL-3.0 - pixel-shader set, render-statistics panel idea, subtitle sync; the shipped ports are listed above.
- **MPC-BE** - the MPC-BE developers - <https://github.com/Aleksoid1978/MPC-BE> - GPL-3.0 - consulted for the same ideas as MPC-HC.
- **SMPlayer** - the SMPlayer developers - <https://www.smplayer.info/> - front-end ideas.
- **Haruna** - the Haruna developers - <https://haruna.kde.org/> - playlist and on-screen display ideas.
- **Celluloid** - the Celluloid developers - <https://github.com/celluloid-player/celluloid> - GPL-3.0 - GTK mpv front end.
- **QMPlay2** - the QMPlay2 developers - <https://github.com/zaps166/QMPlay2> - LGPL-3.0 - real-time subtitling and settings ideas.
- **Kodi** - the Kodi project - <https://kodi.tv/> - media-library ideas.
- **Infuse** - Firecore - <https://firecore.com/infuse> - Apple TV and library comparison.
- **Plex** - Plex - <https://www.plex.tv/> - media-server client behaviour studied; only Jellyfin and Emby are implemented.
- **MPVKit** - the MPVKit developers - <https://github.com/mpvkit/MPVKit> - LGPL-3.0 - packaging of libmpv for Apple platforms; patches for a Metal surface.
- **uosc** - tomasklaen - <https://github.com/tomasklaen/uosc> - LGPL-2.1 - proximity-based on-screen controller, searchable menus, thumbnails.
- **thumbfast** - po5 - <https://github.com/po5/thumbfast> - MPL-2.0 - on-demand thumbnail design.
- **ModernX / ModernZ** - Samillion and contributors - <https://github.com/Samillion/ModernZ> - LGPL-2.1 - on-screen controller layouts and icon themes.
- **mpv_sponsorblock and evafast** - po5 - <https://github.com/po5/mpv_sponsorblock> - GPL-3.0 (mpv_sponsorblock) - skip-segment and smart fast-forward ideas (not implemented).
- **uosc_danmaku** - Tony15246 - <https://github.com/Tony15246/uosc_danmaku> - MIT - danmaku through the Dandanplay API in mpv.
- **ffsubsync** - the ffsubsync developers - <https://github.com/smacke/ffsubsync> - subtitle auto-sync idea (not implemented).
- **Trakt and AniList** - their operators - <https://trakt.tv/> - watch-progress sync ideas (not implemented).
- **Simple Live (dart_simple_live, simple_live_core)** - xiaoyaocz - <https://github.com/xiaoyaocz/dart_simple_live> - GPL-3.0 - per-platform stream selection, CDN ordering and danmaku packet formats for Bilibili, Douyu, Huya and Douyin.
- **Pure Live** - liuchuancong - <https://github.com/liuchuancong/pure_live> - AGPL-3.0 - platform compatibility table, probes, Huya transport policy, quality ordering.
- **DouyinLiveRecorder** - ihmily - <https://github.com/ihmily/DouyinLiveRecorder> - MIT - platform coverage and signing approach cross-check.
- **biliup** - the biliup developers - <https://github.com/biliup/biliup> - MIT - platform coverage cross-check.
- **bililive-go** - the bililive-go developers - <https://github.com/bililive-go/bililive-go> - GPL-3.0 - platform coverage cross-check.
- **real-url** - wbt5 - <https://github.com/wbt5/real-url> - GPL-2.0 - an earlier platform-URL extraction reference.
- **blivedm** - xfgryujk - <https://github.com/xfgryujk/blivedm> - MIT - Bilibili danmaku protocol cross-check.
- **Streamlink and yt-dlp plugin sources and documentation** - the Streamlink and yt-dlp contributors - <https://streamlink.github.io/plugins.html> - BSD-2-Clause / Unlicense - platform schemas and supported-site lists.
- **StreamGet** - Hmily (ihmily) - <https://github.com/ihmily/streamget> - MIT (package metadata) - an optional, experimental resolver for Kuaishou, AcFun, YY and Weibo; read and run in an isolated environment; not bundled.
- **Tars Foundation documentation (TarsCloud/Tars)** - the Tars Foundation - <https://github.com/TarsCloud/Tars> - BSD-3-Clause - the Huya wire format.
- **huya-danmu** - BacooTang - <https://github.com/BacooTang/huya-danmu> - MIT (declared in package.json; no licence file in the repository at the commit read) - Huya registration and message field identities.
- **dyhub** - ymstar - <https://github.com/ymstar/dyhub> - MIT - Douyin protobuf field numbers.
- **DLX / DeepLX** - OwO Network - <https://github.com/OwO-Network/DLX> - MIT - the JSON API shape of the user-supplied translation endpoint.
- **Dandanplay Open API documentation** - the dandanplay service - <https://doc.dandanplay.com/open/> - match, search and comment requests, the signature scheme.
- **OpenSubtitles API documentation** - OpenSubtitles - <https://opensubtitles.tawk.help/article/getting-started> - REST search and download.
- **LibreTV** - LibreSpark - <https://github.com/LibreSpark/LibreTV> - AGPL-3.0-or-later - behaviour of multi-source MacCMS search and title aggregation, source health and cooldown, TVBox/source-list subscription format, HLS playback/ad-filtering/skip-point behaviour, and discovery charts (consulted as a reference only; no code, artwork or wording taken).
- **LunaTV (MoonTV)** - MoonTechLab (MoonTV & Contributors) - <https://github.com/MoonTechLab/LunaTV> - CC BY-NC-SA 4.0 - multi-source VOD search aggregation, title-detail presentation, and HLS ad-skipping ideas (consulted as a reference only; no code, artwork or wording taken).
- **zyfun** - Hiram-Wong - <https://github.com/Hiram-Wong/zyfun> - AGPL-3.0 - desktop VOD source management, MacCMS and TVBox configuration compatibility, multi-source search, and boss-key interaction ideas (consulted as a reference only; no code, artwork or wording taken).
- **Peach** - The Peach contributors (peach-mitao) - <https://github.com/peach-mitao/peach> - AGPL-3.0-or-later - local-first media library and Private Cinema curation, creator follows and update feeds, and NFO/metadata handling ideas (consulted as a reference only; no code, artwork or wording taken).

## Services and protocols

Flayer can connect to the services below. It is not affiliated with, endorsed by or sponsored by any of them, their names and colours are their owners' trademarks, and use of a service is subject to its own terms. Flayer does not bypass logins, paywalls, membership limits or DRM.

- **Bilibili Live** - Bilibili - <https://live.bilibili.com> - live-stream and danmaku access through Bilibili's public web interfaces.
- **Douyu** - Douyu - <https://www.douyu.com> - live-stream and danmaku access through Douyu's public web interfaces.
- **Huya** - Huya - <https://www.huya.com> - live-stream and danmaku access through Huya's public web interfaces; the Tars wire format follows the Tars Foundation documentation and the CDN signature follows Streamlink's public protocol implementation (BSD-2-Clause).
- **Douyin Live** - Douyin - <https://live.douyin.com> - live-stream access and danmaku read from the first-party page; protobuf field numbers from dyhub (MIT).
- **Twitch** - Twitch - <https://www.twitch.tv> - stream URLs through Streamlink and read-only anonymous chat over Twitch's IRC WebSocket.
- **Other live and web-video sites resolved with Streamlink and yt-dlp** - the Streamlink and yt-dlp projects - <https://streamlink.github.io/plugins.html> - page and stream resolution for YouTube Live, Kick, CHZZK, SOOP, SHOWROOM, TwitCasting, TikTok Live, Niconico Live, X, OPENREC, ABEMA, BIGO LIVE, 17LIVE, Facebook Live, Vimeo, Dailymotion, DLive, VK, GoodGame, Nimo TV, Picarto, Mixcloud, Steam Broadcast and Livestream, delegated to Streamlink and yt-dlp.
- **Kuaishou, AcFun, YY and Weibo via the optional StreamGet helper** - Hmily (StreamGet) - <https://github.com/ihmily/streamget> - MIT (StreamGet) - optional, experimental resolver; not bundled.
- **Dandanplay Open Danmaku Network (弹弹play开放弹幕网络)** - the dandanplay service - <https://doc.dandanplay.com/open/> - automatic danmaku matching and download with your own AppID and AppSecret; its terms (no commercial use without authorisation) apply.
- **OpenSubtitles REST API v1** - OpenSubtitles - <https://api.opensubtitles.com/api/v1> - subtitle search and download. Subtitles provided by OpenSubtitles.com.
- **Bangumi (bgm.tv)** - Bangumi - <https://bgm.tv> - poster search by title for anime and live-action series (api.bgm.tv, pictures from lain.bgm.tv); Bangumi publishes no usage terms for its public read API beyond asking for a descriptive User-Agent, which Flayer sends; "Anime data from Bangumi (bgm.tv)".
- **TVmaze** - TVmaze - <https://www.tvmaze.com> - poster search by title for TV series (api.tvmaze.com, pictures from static.tvmaze.com); data and images are CC BY-SA, so Flayer shows "TV metadata and images from TVmaze.com (CC BY-SA)" and keeps the pictures only in your cache folder.
- **TMDB (The Movie Database)** - TMDB - <https://www.themoviedb.org> - poster search by title for films and series with a key (api.themoviedb.org, pictures from image.tmdb.org); free for non-commercial use under TMDB's API Terms of Use, data and pictures are kept at most six months and then fetched again or dropped. This application uses TMDB and the TMDB APIs but is not endorsed, certified, or otherwise approved by TMDB. The TMDB logo shown in Settings while TMDB is in use is TMDB's trademark, unmodified, smaller than Flayer's own mark and linked to TMDB; it is not covered by Flayer's licence.

Posters from these three services are fetched by your own Mac when "online poster matching" is on (Settings, General, Privacy), kept in the cache folder and never copied into Flayer, its source or its documentation. Only the cleaned title and, when known, the year and the kind are sent.
- **DeepLX / DLX (self-hosted translation server)** - OwO Network - <https://github.com/OwO-Network/DLX> - MIT (DLX) - subtitle translation through a server you choose; DLX is unofficial and not DeepL's own API.
- **LibreTranslate and LM Studio (user-configured endpoints)** - their projects - <https://libretranslate.com> - subtitle translation through an endpoint you configure.
- **Apple system services: Translation, Speech, AirPlay, ScreenCaptureKit, Keychain, AVFoundation** - Apple Inc. - <https://developer.apple.com/documentation/> - on-device translation, speech recognition, AirPlay, screen capture, credential storage and the system playback engine.
- **Jellyfin and Emby media servers (HTTP API)** - the Jellyfin project; Emby LLC - <https://api.jellyfin.org/> - Jellyfin server: GPL-2.0 - browsing and playing from Jellyfin and Emby servers through their HTTP APIs; Emby is a trademark of Emby LLC.
- **WebDAV servers and drives (RFC 4918)** - IETF - <https://datatracker.ietf.org/doc/html/rfc4918> - WebDAV client; compatible with AList / OpenList, rclone, pCloud, Yandex.Disk, Jianguoyun and PikPak's WebDAV endpoint (none of their code is used).
- **QuarkFS (Quark Drive bridge)** - 007xf - <https://github.com/007xf/QuarkFS> - MIT - Quark Drive access through the user's installed QuarkFS app; nothing of QuarkFS is bundled.
- **SMB network shares (macOS NetFS)** - Apple Inc. - <https://developer.apple.com/documentation/netfs> - SMB shares through macOS.
- **GitHub Releases API** - GitHub - <https://docs.github.com/en/rest/releases> - the optional update check of yt-dlp, Streamlink and Deno releases.
- **Deno** - the Deno authors - <https://github.com/denoland/deno> - MIT - optional JavaScript runtime for yt-dlp, downloaded on request; not bundled.

## Standards and documentation

- **ITU-R Recommendation BT.601** - ITU - <https://www.itu.int/rec/R-REC-BT.601> - luma coefficients used to write the bt601To709 effect.
- **ITU-R Recommendation BT.709** - ITU - <https://www.itu.int/rec/R-REC-BT.709> - luma coefficients and the target primaries option.
- **ITU-R BT.2020 and BT.1886** - ITU - <https://www.itu.int/rec/R-REC-BT.2020> - target primaries and transfer choices in Settings.
- **SMPTE ST 2084 (PQ), ARIB STD-B67 (HLG), SMPTE ST 2094-40 (HDR10+)** - SMPTE; ARIB - <https://www.smpte.org> - HDR handling modes.
- **WCAG 2 contrast ratio** - W3C - <https://www.w3.org/TR/WCAG22/> - the contrast test of the interface colours.
- **Apple platform documentation: SwiftUI, AppKit and the Human Interface Guidelines** - Apple Inc. - <https://developer.apple.com/design/human-interface-guidelines/> - the interface is built with these frameworks, including the material fallbacks and accessibility settings.
- **Apple Translation framework documentation** - Apple Inc. - <https://developer.apple.com/documentation/translation/translationsession> - on-device subtitle translation.
- **IETF RFC 4918 (WebDAV)** - IETF - <https://datatracker.ietf.org/doc/html/rfc4918> - the WebDAV client.
- **ISO 639 language codes** - ISO - <https://www.iso.org/iso-639-language-code> - audio and subtitle language preference lists.
- **M3U / M3U8, PLS, ASX, WPL and XSPF playlist formats** - their authors - <http://xspf.org/> - playlist import and export.
- **mpv EDL format (edl-mpv.rst)** - the mpv developers - <https://raw.githubusercontent.com/mpv-player/mpv/master/DOCS/edl-mpv.rst> - the virtual merged timeline.
- **mpv manual: stream-record and options** - the mpv developers - <https://mpv.io/manual/stable/> - capture options.
- **libplacebo renderer documentation** - the libplacebo authors - <https://libplacebo.org/renderer/> - user-shader host behaviour.
- **ASS/SSA, SubRip and WebVTT subtitle formats** - their authors - <https://www.w3.org/TR/webvtt1/> - subtitle parsers.

## Tools

- **Swift toolchain (Swift 6) and the macOS SDK** - Apple Inc. - <https://www.swift.org> - compiler, Swift Package Manager (native build system) and Swift Testing.
- **Apple developer tools: sips, iconutil, codesign, otool, install_name_tool, plutil** - Apple Inc. - <https://developer.apple.com/> - icon resizing and .icns, signing, dependency relocation, plist checks.
- **Python** - the Python Software Foundation - <https://www.python.org> - PSF-2.0 - packaging, build helpers and the measurement harness.
- **mpv built from source with Meson, Ninja and pkgconf** - the mpv developers; the Meson, Ninja and pkgconf authors - <https://github.com/mpv-player/mpv/tree/v0.41.0> - the isolated libmpv build with three upstream patches, and the `backend shade` measurement harness.
- **FFmpeg command-line tools (ffmpeg, ffprobe)** - the FFmpeg developers - <https://ffmpeg.org> - GPL-3.0-or-later - synthetic test media (lavfi), measurement and probing.
- **VMAF (libvmaf)** - Netflix, Inc. - <https://github.com/Netflix/vmaf> - BSD-2-Clause-Patent - the full-reference quality metric of the picture-effect measurements.
- **Homebrew** - the Homebrew maintainers - <https://brew.sh> - source of the prebuilt libraries in the package; build receipts and SPDX inventories are copied into the app.
- **PyInstaller and pip, with pyinstaller-hooks-contrib** - the PyInstaller Development Team and the pip developers - <https://github.com/pyinstaller/pyinstaller> - build the helper applications from pinned requirements.
- **Image-generation tool** - OpenAI image generation (the source image carries a C2PA manifest) - the Flayer app icon was created for Flayer with an image-generation tool, from a description written for Flayer, and resized with Apple's sips.
