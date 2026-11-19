# Flayer

[简体中文](#简体中文) | English

Flayer is a native macOS video player built on libmpv and AVFoundation (Apple
Silicon only; the released app needs macOS 15.0 or later). It plays local files, network streams, live rooms
and files on network drives, with an interface written in SwiftUI and AppKit.

Flayer has a full command menu, configurable keyboard shortcuts, an optional
classic shortcut layout and a command line with slash switches. It is an
independent project.

## Features

- **Two playback engines**: libmpv for broad format support, and the system
  engine (AVFoundation); Flayer picks one per file and you can switch.
- **Video**: HDR10 / HLG, hardware decoding, deinterlacing, rotation and aspect
  controls, frame capture, and a chain of open-source mpv shaders
  (Anime4K, ArtCNN, FSRCNNX, RAVU, SSimDownscaler, SSimSuperRes,
  CfL chroma prediction and non-local-means denoising).
- **Audio**: equalizer, normalisation, delay, channel layouts, external audio
  tracks.
- **Subtitles**: SRT, ASS/SSA, WebVTT, PGS and more; styled rendering with
  fonts from the file's folder; a secondary subtitle; timing adjustment; online
  search and translation with services you configure.
- **Live streams and danmaku**: Bilibili, Douyu, Huya, Douyin, CHZZK, SOOP,
  SHOWROOM, Twitch, Kick and YouTube; quality and line selection; danmaku
  overlay where the platform provides it.
- **Web videos**: paste a page address; pick the quality (resolution and frame
  rate) while playing.
- **Network drives**: SMB shares, Jellyfin and Emby servers, WebDAV servers
  (AList / OpenList, `rclone serve webdav`, pCloud, Yandex.Disk and similar),
  PikPak through its WebDAV endpoint, and Quark Drive through
  [QuarkFS](https://github.com/007xf/QuarkFS). Passwords are stored only in the
  macOS Keychain.
- **Playlists, history and resume**, AirPlay, a quick command search, and a
  command line (`Flayer "movie.mkv" /seek=00:30:00 /sub=...`) and `flayer://`
  links for scripts.

## Download

Get the disk image from the [Releases](../../releases/latest) page, open it and
drag Flayer into Applications.

The app is ad-hoc signed and not notarized with an Apple Developer ID, so
Gatekeeper blocks the first launch. To open it:

1. Open Flayer once and click **Done** in the dialog, not **Move to Trash**.
2. Within about an hour, go to System Settings → Privacy & Security, find the
   Flayer message under Security, click **Open Anyway** and enter your login password.
3. Confirm **Open** in the dialog that follows.

If macOS says the app is damaged, download it again and compare the SHA-256 of the
disk image with the one in the release notes. As a last resort, and only for a download
you have verified, `xattr -dr com.apple.quarantine /Applications/Flayer.app` removes the
quarantine flag (it switches Gatekeeper's check off for this app).

## Build from source

Requirements: macOS 15 or later to build and run from source, Xcode Command Line Tools
(Swift 6 toolchain). The disk image on the Releases page is for Apple Silicon only and
needs macOS 15.0 or later; Intel Macs are not supported in this release. The application
was run and tested on macOS 27.2 only. Support for macOS 15 and 26 rests on build
settings and static checks (the minimum system version and the architecture of every
file in the bundle, and a check of the C and Objective-C system symbols the executable and
libmpv import), not on having run it there. Swift API availability is enforced by the
compiler against the macOS 27.2 SDK only; it was not checked independently, and the
bottle libraries, `ffmpeg`, `whisper-cli` and the two helper applications were not import-checked. A source build targets macOS 15 (the compiler enforces the availability of the APIs it uses); it was built with that target, not run on macOS 15.
Before macOS 26 the interface uses standard material backgrounds instead of the newer
glass material, and Apple's on-device translation needs macOS 15.
A libmpv build is needed at run time for the mpv engine; see
[docs/BUILD.md](docs/BUILD.md).

```bash
make build
```

```bash
make test
```

## What this repository does not contain

Some optional resources are not part of the public edition: 14 video effects and
two legacy language tables. The app runs without them; the corresponding video
effects are shown as unavailable.

## Privacy and network behaviour

- No telemetry. The only update check is the optional weekly check for helper
  components (yt-dlp and similar), which is off unless you turn it on in Settings;
  it only notifies and never installs by itself.
- Requests to streaming sites use a desktop-browser User-Agent, as most
  open-source clients do. Other requests identify themselves as Flayer.
- Features that send data to a service you choose: subtitle search (file hash,
  name, size, duration), danmaku matching (file name, a hash of the first 16 MiB,
  size, duration) and, with DeepLX or an OpenAI-compatible service, subtitle
  translation (the subtitle text goes to the address you entered). Apple's
  translation runs on this Mac.
- Online poster matching (on by default, with a notice the first time; Settings,
  General, Privacy turns it off) sends the cleaned title of a played video, and a
  second title when the name has two, to Bangumi, TVmaze and TMDB, together with your
  IP address as any web request does. The services are asked in turn, in an order that
  depends on the kind of video, and the search stops at the first poster found, so not
  every service receives every title; TVmaze is not asked for films or anime, and TMDB
  only when a key exists. The kind of video only decides which search endpoint or type
  filter is used; the year and provider ids are not sent. The title is derived from
  the file or folder name or from an NFO file next to the video (resolution, codec and
  release tags removed), so a personal name in it is sent too; the path, the
  unprocessed file name and any file hash are not. Names that look like camera files,
  screen recordings or counters are not sent. Pictures are kept in your cache folder;
  TMDB's for at most six months.
- TMDB key: the released application (the disk image) carries a built-in TMDB key
  that every copy shares, so that posters work without each user applying for a key.
  It is a plain file inside the application and is sent to TMDB with each request.
  A key you enter in Settings takes priority. TMDB can revoke the shared key; TMDB
  posters then stop until a new build. A build from source has no key, and TMDB is
  not asked until you enter your own.
- Speech recognition: Apple's runs on this Mac and no audio is uploaded. On macOS 15,
  and when Flayer falls back to the older Apple engine on macOS 26 or later, it works
  only on the device: if the language you chose has no on-device model on this Mac,
  the engine is reported as unavailable and nothing is sent to Apple; use Whisper
  instead. With the newer engine on macOS 26 and later, the system downloads its
  speech model for the language from Apple when it is missing (only the model is
  fetched). Speech models for whisper.cpp are not included; they are downloaded from
  Hugging Face only after you press the download button in the consent dialog, and
  their size and SHA-256 are checked.
- The optional Google option (Settings, Accounts; off by default) makes the helper
  tool (yt-dlp) read the cookie store of the browser you choose when a YouTube address
  is resolved. Flayer itself does not read or store those cookies. macOS may ask for
  Keychain access (Chrome-family browsers) or Full Disk Access (Safari); these prompts
  are yours to answer. The service may treat such access as unusual and limit the
  account, so a spare Google account is advised.
- The optional update of helper components (yt-dlp, deno) installs what the upstream
  GitHub release publishes; the checksum it is checked against comes from the same
  release, so you trust that release. Without it the bundled copies are used.
- Script extensions run in an interpreter (JavaScriptCore) inside the Flayer process,
  not in a separate process or an operating-system sandbox, and they can control
  playback. By default a script has no network access, cannot start programs, can
  write files only inside Flayer's configuration folder, and can read only its own
  folders and media, subtitle, image and text or data files. Network and wider file
  access are off unless they are enabled in the extension settings. Install only
  scripts you trust.
- Clearing the play history (Settings) removes the recent list, playback positions,
  history addresses, frame preview thumbnails, cached AI subtitles, automatic posters
  and the automatically saved current playlist. Rows of played files stay in the local
  library database; they drop out of search unless they have another reason to appear
  (an indexed folder, a rating, a favourite, a bookmark, a subtitle you loaded or a
  playlist entry). Downloaded online subtitles and the subtitle-translation cache stay
  in the cache folder. The system log is not touched; Flayer writes the names of opened
  files to it.
- AI subtitles are saved in the system caches folder (Flayer/Transcripts, in a subfolder
  with a random name) as files named after the video, also while play-history
  recording is off. They stay there until the play history is cleared.
- The Quark Drive source reads the connection password that QuarkFS stores for
  local players, and uses it only for the QuarkFS address on this Mac.

## Licence

Flayer is free software, licensed under the GNU General Public License, version 3 or (at your option) any later
version; see [LICENSE](LICENSE). Flayer is distributed in the hope that it will be useful, but without any warranty.

Some files in this repository were written by others and keep their own licences (GPL-3.0-or-later, LGPL-3.0-or-later,
LGPL-2.1-or-later, MIT, ISC, Unlicense); each says so in its header, and all of them are listed with their authors and
sources in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). The application you download from Releases also contains
mpv, FFmpeg, whisper.cpp (the `whisper-cli` program) and other libraries and helper programs; their licences are listed in the same file and are in the app under
`Contents/Resources/Licenses`, and where the source code of each release is, with a written offer for it, is in
[docs/SOURCES.md](docs/SOURCES.md).

## Acknowledgements

Flayer builds on the work of many projects and people. They are named, with what Flayer uses or learned from each, in
[ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md); the licences of what ships are in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Both are also in the app's Help menu.

## Disclaimer

- Flayer is an independent open-source project. It is not affiliated with, endorsed by or sponsored by any
  media-player project, streaming service, platform, network-drive or media-server product, or any company whose name
  appears in this repository.
- Flayer is a player. This project does not host, store, upload, distribute or index any video, audio, subtitle,
  danmaku, image or other content. The releases contain the application and its libraries only. What you play, and
  where it comes from, is your choice.
- You are responsible for the content you open with Flayer and for having the right to use it, for the terms of
  service of every site, platform, service or server you connect to (including account, region, rate-limit and
  membership rules), and for the laws that apply to you. Flayer does not bypass logins, paywalls, membership limits or
  DRM, and must not be used to do so.
- The software is provided "as is", without warranty of any kind, express or implied, and the authors are not liable
  for any claim, damage or loss arising from its use, to the extent permitted by law. See the licence for the full text.
- Third-party services that Flayer can talk to (subtitle search, translation, danmaku matching, live platforms, cloud
  drives) are run by their owners; Flayer sends them only what a feature needs (see "Privacy and network behaviour"),
  and those services' own terms and privacy policies apply to that data.
- All product, service and company names, including names of streaming and video platforms, cloud-drive and
  media-server products, Apple, macOS, AirPlay, and names of media formats and codecs, are trademarks or registered
  trademarks of their respective owners. They are used only to say what Flayer works with; no endorsement is implied.
  The Flayer name and icon identify this project; please do not use them for a modified version in a way that suggests
  it comes from this project.
- Flayer includes open-source implementations of media codecs. A licence under this project's copyright is not a
  licence under any third party's patents; where a format requires a patent licence in your country, obtaining it is
  your responsibility.

## Takedown and rights concerns

If you are a rights holder, or you act for one, and you believe that something in this repository or in its releases
infringes your rights (for example a file, a name, an image or a description), please open an issue in this
repository's Issues tab. Give:

1. what you are concerned about, with the file path, release or URL;
2. which right you hold and why you think it is affected (a link to the original or to your registration helps);
3. how we can reach you, if you do not want to discuss it in public (you may say so in the issue and we will arrange a
   private channel).

We read every report in good faith. Where a claim is valid, the material is removed or corrected promptly, and the
issue is updated to say what was done. This project does not host the content of any video or streaming service;
concerns about content on a third-party service must be sent to that service.

---

## 简体中文

Flayer 是一款基于 libmpv 与 AVFoundation 的 macOS 原生视频播放器（仅支持 Apple Silicon；发布的应用需要 macOS 15.0 及以上，从源码构建需要 macOS 15 及以上；不支持 Intel Mac；应用只在 macOS 27.2 上运行和测试过，对 macOS 15 与 26 的支持依据构建设置和静态检查，而非实机运行；macOS 26 之前界面使用标准材质背景，不使用新的玻璃材质；Apple 本机翻译需要 macOS 15），
可以播放本地文件、网络流、直播间以及网盘和局域网共享里的文件。

Flayer 提供完整的命令菜单、可自定义的快捷键、可选的经典快捷键布局，以及使用斜杠开关的命令行。
它是一个独立项目。

**主要功能**：mpv 与系统双播放内核；HDR、硬件解码与开源 mpv 着色器；多种字幕格式、
次字幕、在线字幕与翻译；哔哩哔哩、斗鱼、虎牙、抖音、CHZZK 等平台的直播与弹幕；
网页视频清晰度选择；SMB、Jellyfin / Emby、WebDAV、PikPak 以及通过
[QuarkFS](https://github.com/007xf/QuarkFS) 接入的夸克网盘；播放列表、历史与续播、AirPlay。

**下载**：在 [Releases](../../releases/latest) 页面下载磁盘映像，打开后把 Flayer 拖入「应用程序」。
应用未经 Apple 公证，首次打开会被 Gatekeeper 拦截，请按以下步骤操作：

1. 先打开一次 Flayer，在弹出的对话框中点击「完成」，不要点「移到废纸篓」。
2. 在大约一小时内，进入「系统设置 → 隐私与安全性」，在「安全性」下找到关于 Flayer 的提示，点击「仍要打开」并输入登录密码。
3. 在随后出现的对话框中点击「打开」。

如果 macOS 提示应用「已损坏」，请重新下载，并将磁盘映像的 SHA-256 与发布说明中的值对照。最后手段（仅限已核对过的下载）：`xattr -dr com.apple.quarantine /Applications/Flayer.app` 可移除隔离标记，相当于对该应用关闭 Gatekeeper 检查。

**公开版不包含的内容**：一部分可选资源（14 个画面效果和两份旧语言表）不属于公开版，
相应的画面效果会显示为不可用，其余功能不受影响。

**隐私与网络行为**：

- 无遥测；唯一的更新检查是可选的每周辅助组件检查，默认关闭，只提示，不会自动安装。
- 访问流媒体站点的请求使用桌面浏览器的 User-Agent，其他请求以 Flayer 自称。
- 会把数据发给你所选服务的功能：字幕搜索（文件哈希、名称、大小、时长）、弹幕匹配（文件名、前 16 MiB 的哈希、大小、时长）；使用 DeepLX 或 OpenAI 兼容接口翻译字幕时，字幕文本发往你填写的地址。Apple 翻译在本机完成。
- 在线海报匹配（默认开启，首次有提示；可在「设置 › 通用 › 隐私」关闭）会向 Bangumi、TVmaze 和 TMDB 发送所播放视频清理后的标题（名称含两个标题时还有第二个标题），并与任何网络请求一样带上你的 IP 地址。各服务按视频类型决定的顺序依次询问，找到第一张海报就停止，因此并非每个服务都会收到每个标题；电影和动画不会询问 TVmaze，TMDB 只在有密钥时询问。视频类型只用来决定使用哪个搜索接口或类型筛选；不发送年份和各站点编号。标题来自文件名、文件夹名或视频旁的 NFO 文件（已去掉分辨率、编码和发布组标记），其中的人名也会被发送；不发送路径、未处理的文件名和文件哈希。看起来像相机文件、屏幕录制或计数编号的名称不会被发送。图片保存在你的缓存文件夹中，TMDB 的最多保存六个月。
- TMDB 密钥：发布的应用（磁盘映像）内置一个所有副本共用的 TMDB 密钥，让海报无需每位用户自己申请密钥即可使用。它是应用内的一个明文文件，每次请求都会发给 TMDB。你在设置中填写的密钥优先使用。TMDB 可以撤销这个共用密钥，撤销后 TMDB 海报会停止，直到发布新版本。从源码构建的版本不含密钥，填写自己的密钥之前不会请求 TMDB。
- 语音识别：Apple 的在本机运行，不会上传音频。在 macOS 15 上，以及在 macOS 26 及以上回退到较旧的 Apple 引擎时，它只在本机工作：如果所选语言在这台 Mac 上没有本机模型，该引擎会显示为不可用，也不会向 Apple 发送任何内容，请改用 Whisper。在 macOS 26 及以上使用较新的引擎时，若缺少该语言的语音模型，系统会从 Apple 下载（只下载模型）。whisper.cpp 的语音模型不随应用提供，只有在授权对话框中点击下载按钮后才会从 Hugging Face 下载，并校验大小和 SHA-256。
- 可选的 Google 选项（「设置 › 账号」，默认关闭）会让辅助程序（yt-dlp）在解析 YouTube 地址时读取你所选浏览器的 Cookie 库。Flayer 本身不读取也不保存这些 Cookie。macOS 可能会询问钥匙串访问（Chrome 系浏览器）或完全磁盘访问（Safari），这些提示由你自己回答。服务方可能把这种访问视为异常访问并限制账号，建议使用备用 Google 账号。
- 可选的辅助组件更新（yt-dlp、deno）会安装上游 GitHub 发布页提供的文件；用于校验的校验值来自同一个发布页，因此你信任的是该发布页。不更新时使用应用自带的版本。
- 脚本扩展在 Flayer 进程内的解释器（JavaScriptCore）中运行，不是独立进程，也没有操作系统级沙盒，并且可以控制播放。默认情况下脚本不能访问网络、不能启动程序，只能在 Flayer 的配置文件夹内写入文件，只能读取自己的文件夹以及媒体、字幕、图片和文本或数据文件。网络和更宽的文件访问默认关闭，需要在扩展设置中开启。请只安装你信任的脚本。
- 清除播放历史（设置中）会删除最近播放列表、播放位置、历史网址、预览缩略图、缓存的 AI 字幕、自动获取的海报，以及自动保存的当前播放列表。已播放文件的记录仍保留在本地媒体库数据库中；如果没有其他出现的理由（已索引的文件夹、评分、收藏、书签、手动加载的字幕或播放列表条目），它们不再出现在搜索里。已下载的在线字幕和字幕翻译缓存仍留在缓存文件夹。系统日志不受影响；Flayer 会把打开过的文件名写入系统日志。
- AI 字幕保存在系统缓存文件夹（Flayer/Transcripts 下随机命名的子文件夹）中，文件以视频名命名；关闭播放历史记录时也会保存，直到清除播放历史才会删除。
- 夸克网盘来源会读取 QuarkFS 为本地播放器保存的连接密码，并只用于这台 Mac 上的 QuarkFS 地址。

**许可证**：Flayer 是自由软件，依据 GNU 通用公共许可证第 3 版或（由您选择的）任何更高版本授权（见 [LICENSE](LICENSE)），
发布时不附带任何担保。仓库中有些文件由他人编写，保留各自文件头中的许可证，列于 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
从 Releases 下载的应用还包含 mpv、FFmpeg 等库和辅助程序，其许可证见同一文件和应用内的 `Contents/Resources/Licenses`；
各发布版本的源代码位置与书面承诺见 [docs/SOURCES.md](docs/SOURCES.md)。

**致谢**：Flayer 建立在许多项目与作者的工作之上，详见 [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md)；随应用发布内容的许可证见
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。两份文件也可从应用的「帮助」菜单打开。

**免责声明**：

- Flayer 是一个独立的开源项目，与任何播放器项目、视频或直播平台、网盘或媒体服务器产品，以及本仓库中出现名称的任何公司均无关联，也未获其认可、赞助或授权。
- Flayer 只是一个播放器。本项目不托管、存储、上传、分发或索引任何视频、音频、字幕、弹幕、图片或其他内容；发布包中只有应用及其所需的库。播放什么、内容从哪里来，由您自己决定。
- 您应对使用 Flayer 打开的内容及自己是否有权使用该内容负责，应遵守所连接的每个网站、平台、服务或服务器的服务条款（包括账号、地区、频率与会员规则）以及您所在地适用的法律法规。Flayer 不绕过登录、付费、会员限制或 DRM，也不得被用于此类目的。
- 软件按「原样」提供，不附带任何明示或默示的担保；在法律允许的范围内，作者不对因使用本软件产生的任何索赔、损害或损失承担责任。完整条款见许可证。
- Flayer 可以连接的第三方服务（字幕搜索、翻译、弹幕匹配、直播平台、网盘）由其所有者运营；Flayer 只发送功能所需的数据（见「Privacy and network behaviour」一节），这些数据适用该服务自己的条款与隐私政策。
- 文中出现的所有产品、服务与公司名称，包括视频与直播平台、网盘与媒体服务器产品、Apple、macOS、AirPlay 以及媒体格式和编解码器的名称，均为其各自所有者的商标或注册商标，仅用于说明 Flayer 可与之配合使用，不表示任何认可。Flayer 的名称与图标用于标识本项目；修改版请勿以暗示其来自本项目的方式使用。
- Flayer 包含媒体编解码器的开源实现。本项目版权下的许可不等于任何第三方专利的许可；如果某种格式在您所在国家或地区需要专利许可，应由您自行取得。

**侵权处理（侵删）**：如果您是权利人或其代理人，并认为本仓库或其发布内容中的某项内容（例如某个文件、名称、图片或描述）侵犯了您的合法权益，
请在本仓库的 Issues 页提交 Issue，并说明：(1) 您所指的内容，以及对应的文件路径、发布版本或网址；(2) 您享有的权利，以及您认为该内容如何影响了该权利（附上原作品或权利证明链接更有助于核实）；
(3) 我们如何联系您；如果您不希望公开讨论，请在 Issue 中说明，我们会安排私下沟通渠道。我们会认真对待每一份反馈，权利主张成立的，会及时删除或更正相关内容，并在 Issue 中说明处理结果。
本项目不托管任何视频或直播服务的内容；涉及第三方服务上内容的问题，请直接向该服务反映。
