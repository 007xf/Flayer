# Flayer

[简体中文](README.zh-CN.md) | English

Flayer is a video player for macOS on Apple Silicon, written in Swift with SwiftUI and AppKit. It plays local files, web addresses, live rooms and files on network drives, using libmpv or the system's AVFoundation engine. This is version 0.7.2. Flayer is an independent, non-commercial, free software project under the GNU General Public License, version 3 or (at your option) any later version.

<img src="docs/images/en/player.png" width="820" alt="The Flayer playback window in the dark appearance">

## Features

- Two playback engines: libmpv (with VideoToolbox hardware decoding) and the system engine (AVFoundation). Flayer picks one per file, and you can change it for the file you are watching.
- Picture: HDR output, picture-effect modes for upscaling, deband and anime shaders, 20 built-in effects and a set of open-source mpv shaders.
- Sound: audio effect modes (Smart, Original, Night, Voice, Custom), a 10-band equalizer, volume normalization, headphone surround, and a correction curve and delay remembered for each output device.
- Subtitles: many formats, styling, a second subtitle, retiming, online search, translation with three kinds of services, and speech-to-subtitle recognition that runs on your Mac.
- A home screen with Continue Watching and a poster wall, and a title page with overview, cast, episodes and file details.
- Network drives: SMB shares, Jellyfin and Emby servers, WebDAV servers (including PikPak), OneDrive and Google Drive with your own OAuth client ID, and Quark Drive through [QuarkFS](https://github.com/007xf/QuarkFS).
- Online video, off by default: search and play sources that you add yourself (MacCMS v10 JSON endpoints or a TVBox configuration), browse all-media discovery charts (or switch to anime-only mode), follow series, and skip intros, outros and ad segments. Flayer comes with no sources.
- Local library tools, off by default: Private Cinema, a file organizer, smart playlists, intro and outro detection, offline episodes from a WebDAV server, and aligning subtitles to speech.
- Live rooms on 34 platforms and danmaku for five of them, plus web videos from pages that yt-dlp understands.
- Unified media search (`>` switches inline to the command palette), configurable keyboard shortcuts ([docs/KEYBOARD_SHORTCUTS.md](docs/KEYBOARD_SHORTCUTS.md)), a command line and `flayer://` links.
- The interface comes in 10 languages: 简体中文, 繁體中文, English, 日本語, 한국어, Español, Français, Deutsch, Português (Brasil) and Русский.

Details of every feature are in the [user guide](docs/USER_GUIDE.md#features-in-detail).

## Screens

The pictures below are rendered from invented sample data. They do not show anyone's files, accounts or history.

<img src="docs/images/en/home.png" width="820" alt="The home screen with Continue Watching and the Recently Played poster wall">

<img src="docs/images/en/detail.png" width="820" alt="A title page with poster, overview, cast and file facts">

<img src="docs/images/en/drives.png" width="820" alt="The NAS and Media Library browser on a WebDAV drive">

<img src="docs/images/en/picture-effects.png" width="400" alt="The Video tab of the Inspector">

<img src="docs/images/en/audio-effects.png" width="820" alt="The Audio tab of the Inspector beside the playing picture">

<img src="docs/images/en/ai-subtitles.png" width="400" alt="The AI Transcription window after a finished run">

<img src="docs/images/en/subtitles.png" width="820" alt="Two subtitle lines at the bottom of the picture">

<img src="docs/images/en/live.png" width="820" alt="The Live Browser start page">

<img src="docs/images/en/command-palette.png" width="820" alt="The command palette over the playing video">

<img src="docs/images/en/settings.png" width="820" alt="The Settings window on the Video pane">

## Install

Get the disk image from the [Releases](../../releases/latest) page, open it and drag Flayer into Applications.

The released app needs macOS 15.0 or later on Apple Silicon. Intel Macs are not supported. The application was run and tested on macOS 27.3 only; support for macOS 15 and 26 rests on build settings and static checks, not on having run it there (see the [known limits](docs/USER_GUIDE.md#known-limits) and [Install and build in detail](docs/USER_GUIDE.md#install-and-build-in-detail)).

The app is ad-hoc signed and not notarized with an Apple Developer ID, so Gatekeeper blocks the first launch. To open it:

1. Open Flayer once and click **Done** in the dialog, not **Move to Trash**.
2. Within about an hour, go to System Settings → Privacy & Security, find the Flayer message under Security, click **Open Anyway** and enter your login password.
3. Confirm **Open** in the dialog that follows.

If macOS says the app is damaged, download it again and compare the SHA-256 of the disk image with the one in the release notes. The last resort for a verified download is in [Install and build in detail](docs/USER_GUIDE.md#install-and-build-in-detail).

## Build from source

You need macOS 15 or later on Apple Silicon and Swift 5.9 or later. A libmpv build is needed at run time for the mpv engine.

```bash
make build
make test
```

See [docs/BUILD.md](docs/BUILD.md) for the runtime libraries and packaging, and [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the modules.

## Privacy

Flayer contains no analytics or crash-reporting code and sends no usage statistics or crash reports. In short:

- Automatic update checks go to `api.github.com` at most once per 7 days; they can be switched off in Settings › General › Flayer Updates.
- The weekly check for helper components (yt-dlp, deno, Streamlink) is off by default.
- Online posters and details: the Find Posters Online switch is on by default, but no request is sent until you answer the current first-time notice ("Got it" or "Turn off online matching") — including after a new notice version or when the settings file is missing or damaged — and nothing is matched while play history is off. Once active, the cleaned title of a video (not the path or the unprocessed file name) goes to Bangumi, TVmaze and TMDB. Switch it off in Settings › General › Privacy › Find Posters Online.
- Subtitle search, dandanplay danmaku and model downloads contact their services only when you use them. Subtitle translation with DeepLX or an OpenAI-compatible API sends subtitle text to the address you enter, and opening its settings or pressing Test Connection also contacts that address.
- Speech recognition runs on your Mac. Whisper models are downloaded only after you agree in a dialog.
- Opening a live room, web video or address contacts that platform, site or host. Sign-in from the browser is off by default and sits behind a risk notice.
- Online video, cloud drive search, creator feeds and the other network features new in 0.7.0 are off by default. Once you switch them on, they contact only the sources, servers and services listed in [privacy and network use](docs/USER_GUIDE.md#privacy-and-network-use).
- Passwords and keys are kept in the macOS Keychain. Flayer writes the names of opened files to the macOS system log on your Mac and sends them nowhere.

## Disclaimer

Flayer is an independent, non-commercial, open-source project. It is not affiliated with, endorsed by or sponsored by any streaming service, live platform, network-drive provider, media server, subtitle site, model publisher or other player project. Names of products and services belong to their owners. The full text is in the [user guide](docs/USER_GUIDE.md#disclaimer-in-full).

- **No content.** Flayer does not host, store, upload, distribute or index any video, audio, subtitle, danmaku or image. It plays what you already have the right to access, and does not circumvent DRM or bypass sign-in, payment or membership checks.
- **Your responsibility.** You are responsible for the content you open, for the terms of each service, site or server you connect to, and for the law where you live. Live rooms and web videos use third-party helpers, and platforms change without notice; some platforms forbid third-party clients, which may put your account at risk.
- **No warranty.** As sections 15 and 16 of the GNU General Public License, version 3, say in plain words: Flayer is provided "as is", without warranty of any kind, and to the extent the law allows, the authors and contributors are not liable for any damage from using it, including loss of data or restrictions on an account with a third-party service.
- **Online metadata.** This product uses the TMDB API but is not endorsed or certified by TMDB. TV metadata and images also come from TVmaze.com (CC BY-SA), and anime data from Bangumi (bgm.tv).
- **Security reports, takedown and rights concerns.** Open an issue in this repository's Issues tab. For a security problem, say that you have one and ask for a private way to send the details. If you are a rights holder or act for one and believe that something in this repository or its releases infringes your rights, give the file path, release or URL; the right you hold and why you think it is affected; and how we can reach you if you do not want to discuss it in public. Reports are read in good faith, and where a claim is valid, the material is removed or corrected. Concerns about content on a third-party service must go to that service.

## Licence, notices and sources

Flayer is free software, licensed under the GNU General Public License, version 3 or (at your option) any later version; see [LICENSE](LICENSE). It is distributed in the hope that it will be useful, but without any warranty.

Files written by others keep their own licences and are listed with their authors and sources in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md); the application also contains mpv, FFmpeg, whisper.cpp, yt-dlp, Streamlink and other software under their own licences. Where the source code of each release is, with a written offer for it, is in [docs/SOURCES.md](docs/SOURCES.md). The projects Flayer builds on are named in [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md). More in [Licences in detail](docs/USER_GUIDE.md#licences-in-detail).

## More documentation

- [User guide](docs/USER_GUIDE.md): [features in detail](docs/USER_GUIDE.md#features-in-detail), [privacy and network use](docs/USER_GUIDE.md#privacy-and-network-use), [known limits](docs/USER_GUIDE.md#known-limits), [install and build in detail](docs/USER_GUIDE.md#install-and-build-in-detail), [disclaimer in full](docs/USER_GUIDE.md#disclaimer-in-full), [licences in detail](docs/USER_GUIDE.md#licences-in-detail)
- [Keyboard shortcuts](docs/KEYBOARD_SHORTCUTS.md)
- [Picture effects](docs/PICTURE_EFFECTS.md)
