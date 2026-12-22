# Flayer

[English](README.md) | 简体中文

Flayer 是 Apple Silicon Mac 上的视频播放器，用 Swift、SwiftUI 和 AppKit 编写。它可以播放本地文件、网页地址、直播间和网盘里的文件，播放内核可用 libmpv，也可用系统自带的 AVFoundation。本文对应 0.7.2 版。Flayer 是独立、非商业的自由软件项目，依据 GNU 通用公共许可证第 3 版或（由您选择的）任何更高版本授权。

<img src="docs/images/zh-Hans/player.png" width="820" alt="Flayer 的深色播放窗口">

## 功能

- 两个播放内核：libmpv（支持 VideoToolbox 硬件解码）和系统内核（AVFoundation）。Flayer 按文件自动选择，你也可以为当前文件改用另一个。
- 画面：HDR 输出；「画面效果」模式按文件选择放大、去色带和动画着色器；20 个内置效果和一组开源 mpv 着色器。
- 声音：音效模式（智能、原声、夜间、人声、自定义）、10 段均衡器、音量标准化、耳机环绕，以及按输出设备记住的校正曲线和延迟。
- 字幕：多种格式、样式设置、次字幕、调整字幕时间、在线搜索、三类翻译服务，以及在本机运行的语音转字幕。
- 首页有「继续观看」和海报墙，标题详情页有简介、演职员、剧集和文件信息。
- 网盘：SMB 共享、Jellyfin 与 Emby 服务器、WebDAV 服务器（含 PikPak）、使用你自己的 OAuth Client ID 接入的 OneDrive 与 Google Drive，以及通过 [QuarkFS](https://github.com/007xf/QuarkFS) 接入的夸克网盘。
- 在线影视（默认关闭）：搜索和播放你自己添加的源（苹果 CMS v10 JSON 接口或 TVBox 配置），浏览电影、剧集、综艺与动漫榜单（可选开启追番模式），追更，跳过片头、片尾和插播广告。Flayer 不附带任何源。
- 本地片库工具（默认关闭）：私人影院、整理文件、智能列表、检测片头片尾、WebDAV 离线剧集和语音对齐字幕。
- 34 个平台的直播间，其中 5 个平台支持弹幕；另外支持 yt-dlp 能解析的网页视频。
- 统一影视搜索（输入 `>` 可内联切换命令面板）、可自定义的快捷键（[docs/KEYBOARD_SHORTCUTS.md](docs/KEYBOARD_SHORTCUTS.md)）、命令行和 `flayer://` 链接。
- 界面有 10 种语言：简体中文、繁體中文、English、日本語、한국어、Español、Français、Deutsch、Português (Brasil) 和 Русский。

每项功能的详细说明见[用户指南](docs/USER_GUIDE.zh-CN.md#功能详述)。

## 界面

下面的图片由虚构的示例数据渲染而成，不显示任何人的文件、账号或历史。

<img src="docs/images/zh-Hans/home.png" width="820" alt="首页：「继续观看」和「最近播放」海报墙">

<img src="docs/images/zh-Hans/detail.png" width="820" alt="标题详情页：海报、简介、演职员和文件信息">

<img src="docs/images/zh-Hans/drives.png" width="820" alt="NAS 与媒体库浏览器，显示一个 WebDAV 网盘">

<img src="docs/images/zh-Hans/picture-effects.png" width="400" alt="检查器的「画面」页">

<img src="docs/images/zh-Hans/audio-effects.png" width="820" alt="播放画面旁边的检查器「音频」页">

<img src="docs/images/zh-Hans/ai-subtitles.png" width="400" alt="完成一次识别后的「AI 字幕识别」窗口">

<img src="docs/images/zh-Hans/subtitles.png" width="820" alt="画面底部的两行字幕">

<img src="docs/images/zh-Hans/live.png" width="820" alt="直播浏览器的起始页">

<img src="docs/images/zh-Hans/command-palette.png" width="820" alt="播放画面上方的命令面板">

<img src="docs/images/zh-Hans/settings.png" width="820" alt="设置窗口的「画面」页">

## 安装

在 [Releases](../../releases/latest) 页面下载磁盘映像，打开后把 Flayer 拖入「应用程序」。

发布的应用需要 macOS 15.0 及以上，仅支持 Apple Silicon，不支持 Intel Mac。应用只在 macOS 27.3 上运行和测试过；对 macOS 15 与 26 的支持依据构建设置和静态检查，而非实机运行（见[已知限制](docs/USER_GUIDE.zh-CN.md#已知限制)和[安装与构建详述](docs/USER_GUIDE.zh-CN.md#安装与构建详述)）。

应用是临时（ad-hoc）签名，未经 Apple 开发者 ID 公证，首次打开会被 Gatekeeper 拦截，请按以下步骤操作：

1. 先打开一次 Flayer，在弹出的对话框中点击「完成」，不要点「移到废纸篓」。
2. 在大约一小时内，进入「系统设置 → 隐私与安全性」，在「安全性」下找到关于 Flayer 的提示，点击「仍要打开」并输入登录密码。
3. 在随后出现的对话框中点击「打开」。

如果 macOS 提示应用「已损坏」，请重新下载，并将磁盘映像的 SHA-256 与发布说明中的值对照。已核对过的下载的最后手段见[安装与构建详述](docs/USER_GUIDE.zh-CN.md#安装与构建详述)。

## 从源码构建

需要 macOS 15 或更高版本（Apple Silicon）和 Swift 5.9 或更高版本。mpv 内核在运行时需要 libmpv。

```bash
make build
make test
```

运行库和发布包的打包方式见 [docs/BUILD.md](docs/BUILD.md)，源码模块见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

## 隐私

Flayer 不含统计分析或崩溃报告代码，不发送使用统计或崩溃报告。概括如下：

- 自动检查更新会联系 `api.github.com`，最多每 7 天一次；可在「设置 › 通用 › Flayer 更新」中关闭。
- 辅助组件（yt-dlp、deno、Streamlink）的每周检查默认关闭。
- 在线海报与详情：“在线匹配海报”开关默认开启，但在你回答当前版本的首次提示（“知道了”或“关闭联网匹配”）之前不会发出任何请求（包括出现新版提示或设置文件缺失/损坏时），关闭播放历史时也不会匹配。生效后，视频清理后的标题（不含路径和原始文件名）会发给 Bangumi、TVmaze 和 TMDB。可在「设置 › 通用 › 隐私 › 在线匹配海报」中关闭。
- 字幕搜索、弹弹play 弹幕和模型下载只在你使用时才联系对应服务。使用 DeepLX 或 OpenAI 兼容接口翻译时，字幕文本会发往你填写的地址；打开字幕翻译设置或点击「测试连接」也会联系该地址。
- 语音识别在本机运行；Whisper 模型只有在你于对话框中同意后才会下载。
- 打开直播间、网页视频或地址时，会联系对应的平台、网站或主机。「使用浏览器中的登录状态」默认关闭，且需要先同意风险说明。
- 0.7.0 新增的在线影视、网盘资源搜索、订阅链接等联网功能默认关闭；开启后只联系[「隐私与网络行为」](docs/USER_GUIDE.zh-CN.md#隐私与网络行为)一节列出的源、服务器和服务。
- 密码和密钥保存在 macOS 钥匙串中。Flayer 会把打开过的文件名写入你这台 Mac 的系统日志，不会发送到任何地方。

每种情形发送什么、何时发送、如何关闭，完整列表见用户指南中的[「隐私与网络行为」](docs/USER_GUIDE.zh-CN.md#隐私与网络行为)一节。

## 免责声明

Flayer 是一个独立的、非商业的开源项目，与任何流媒体服务、直播平台、网盘服务商、媒体服务器、字幕网站、模型发布方或其他播放器项目均无关联，也未获其认可、赞助或授权。产品和服务名称均属于各自的所有者。完整内容见[用户指南](docs/USER_GUIDE.zh-CN.md#完整免责声明)。

- **不提供内容。**Flayer 不托管、存储、上传、分发或索引任何视频、音频、字幕、弹幕或图片。它播放的是你本来就有权访问的内容，不绕过 DRM，也不绕过登录、付费或会员检查。
- **你的责任。**你应对自己打开的内容负责，应遵守所连接的每个服务、网站或服务器的条款，以及你所在地的法律。直播间和网页视频使用第三方辅助程序，平台会不经通知地变化；有些平台在条款中禁止第三方客户端，可能让你的账号面临风险。
- **不提供担保。**依照 GNU 通用公共许可证第 3 版第 15 条和第 16 条（用大白话说）：Flayer 按「原样」提供，不附带任何担保；在法律允许的范围内，作者和贡献者不对因使用本软件而产生的任何损害承担责任，包括数据丢失或第三方服务账号被限制。
- **在线元数据。**This product uses the TMDB API but is not endorsed or certified by TMDB. 电视节目的元数据和图片也来自 TVmaze.com（CC BY-SA），动画数据来自 Bangumi（bgm.tv）。
- **安全问题、侵权与权利人联系。**请在本仓库的 Issues 页提交 Issue。对于安全问题，请只说明你发现了问题并请求私下发送细节的方式，不要把细节公开发布。如果你是权利人或其代理人，并认为本仓库或其发布内容中的某项内容侵犯了你的权利，请说明：对应的文件路径、发布版本或网址；你享有的权利，以及你认为该内容如何影响了该权利；以及如果你不希望公开讨论，我们如何联系你。我们会认真对待每一份反馈；权利主张成立的，相关内容会被删除或更正。涉及第三方服务上内容的问题，请直接向该服务反映。

## 许可证、声明与来源

Flayer 是自由软件，依据 GNU 通用公共许可证第 3 版或（由您选择的）任何更高版本授权，见 [LICENSE](LICENSE)。发布时希望它有用，但不附带任何担保。

他人编写的文件保留各自的许可证，连同作者和来源列在 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) 中；应用还包含 mpv、FFmpeg、whisper.cpp、yt-dlp、Streamlink 等软件，适用各自的许可证。各发布版本的源代码位置与书面承诺见 [docs/SOURCES.md](docs/SOURCES.md)。Flayer 所依托和借鉴的项目见 [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md)。更多见[许可证详述](docs/USER_GUIDE.zh-CN.md#许可证详述)。

## 更多文档

- [用户指南](docs/USER_GUIDE.zh-CN.md)：[功能详述](docs/USER_GUIDE.zh-CN.md#功能详述)、[隐私与网络行为](docs/USER_GUIDE.zh-CN.md#隐私与网络行为)、[已知限制](docs/USER_GUIDE.zh-CN.md#已知限制)、[安装与构建详述](docs/USER_GUIDE.zh-CN.md#安装与构建详述)、[完整免责声明](docs/USER_GUIDE.zh-CN.md#完整免责声明)、[许可证详述](docs/USER_GUIDE.zh-CN.md#许可证详述)
- [键盘快捷键](docs/KEYBOARD_SHORTCUTS.md)
- [画面效果](docs/PICTURE_EFFECTS.md)
