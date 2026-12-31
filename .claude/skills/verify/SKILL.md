---
name: verify
description: 启动、驱动并冒烟测试真实的 Flayer。每次提交前必须用；需要确认一处改动在真 App 里确实可用（而不只是测试通过）时也用。
---

# verify：把改动在真实的 Flayer 里跑一遍

规则在仓库根目录的 `CLAUDE.md`（2.4、2.7、3.1–3.5）。这份技能只讲「怎么做」：怎么启动、怎么驱动、怎么看结果。
所有命令都从仓库根目录执行。本文件从基础分支读：分支没改过它时，工作树里的就是；要运行基础分支的版本时，
`git worktree add` 取出基础分支、从那里运行，并给 `smoke.py` 写上 `--binary` 和 `--work`（四种情况见 `CLAUDE.md` 3.5）。

## 硬限制（先读）

- **不出声。** 冒烟用的片段没有音轨，音量预置为 0，隔离启动下 mpv 用 `ao=null`。不要用带音轨的真实文件做冒烟。
- **隔离。** 测试用的窗口一律通过 `smoke.py --gui` 启动。**不要**为了测试直接启动 `Flayer` 或双击 App：
  那样会读写使用者的真实设置、播放记录和实例锁。
- **不动系统。** 不改系统音量、输出设备、剪贴板、系统设置；不让机器睡眠或关机。
- **门控的验收集不开。** 仓库里有一批由 `FLAYER_` 开头的环境变量打开的验收测试（原生命令验收、音频、着色器、GPU 窗口、
  网络冒烟等），其中有的会出声（`CommandCatalogAreaNativeTests`）、有的会改真实设备音量（`SystemVolumeNativeAcceptanceTests`）、
  有的会开窗（`AdvancedVideoOutputTests`）。除了本文件写明的 `FLAYER_RENDER_UI_TEST`，不要自己设任何这类变量；
  它们只在仓库主人在场并同意时才开。被门控跳过不等于通过。
- **不并行。** `scripts/verify-portable-bundle.py` 运行期间会临时改名 `.build/*/Flayer_Flayer.bundle`，
  它跑的时候不要构建、不要跑测试。完整测试套件也不要和别的构建或测试同时跑。
- **开窗要先说。** `--gui` 打开的是一个真窗口，会抢几秒键盘焦点，坐在机器前的人看得见。有人在用机器时先说明
  要开窗、开的是哪个构建（当前源码的调试构建，还是某个旧的打包版本），免得测试窗口被当成现状。
- **凭据。** 冒烟不登录、不填任何密钥，也不需要。
- **不用 `--no-verify` 提交。**

## 0. 一览

提交前按这个顺序做，前一级没过就不做后一级（`CLAUDE.md` 3.4）。耗时是在一台 10 核的机器上量的；量的时候机器上还有别的渲染和测试在跑（负载 8–15），空闲的机器会更快。每一项的条件见文末的「耗时记录」。

| 顺序 | 做什么 | 什么时候 | 实测耗时 |
|---|---|---|---|
| 1 | 读可靠性清单，记下命中的条目（第 7 节） | 知道要改哪些文件时；改完再对一次 | — |
| 2 | 便宜检查（第 1 节）：构建、相关测试、脚本测试、生成文档核对、禁用词 | 每次改动之后 | 见「耗时记录」 |
| 3 | 播放冒烟（第 2 节） | 每次提交之前 | 约 4 秒 |
| 4 | 看界面（第 3 节）：渲染、前后比较、看图 | 改了界面 | 见「耗时记录」 |
| 5 | 开真窗口（第 4 节） | 改了窗口、播放线、启动流程 | 约 6 秒 |
| 6 | 驱动一条用户路径（第 5 节） | 冒烟覆盖不到你改的那条路径 | 视路径而定 |
| 7 | 完整测试套件、界面快照测试（第 7 节） | 每次提交之前 | 见「耗时记录」 |
| — | 差分测试（第 8 节） | 换 ffmpeg / libmpv | 见 `docs/BUILD.md` |
| — | 对真包再跑冒烟（第 9 节） | 只在发布前 | 见 `docs/BUILD.md` |

只改文档或注释、不影响任何构建产物的提交（定义见 `CLAUDE.md` 2.4）：做第 1、2 步，第 2 步里只跑脚本测试、生成文档核对和禁用词；戳里写明没启动 App。

## 1. 便宜检查

只装了 Command Line Tools（没有 Xcode）的机器上，Swift Testing 的框架不在默认搜索路径里，所以构建和测试都要带框架路径：

```sh
F=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
swift build --build-system native --build-tests -Xswiftc -F$F -Xlinker -F$F -Xlinker -rpath -Xlinker $F
swift test --build-system native --skip-build -Xswiftc -F$F -Xlinker -F$F -Xlinker -rpath -Xlinker $F --filter <套件名>
```

- 第一条同时构建 App（`.build/debug/Flayer`）和测试目标。`make build` 只构建 App；`make test` 构建并**逐条串行**跑全部测试（门禁用的跑法，见第 7 节）；
  `make test-parallel` 是同一套测试并行跑，只作参考。
- `--filter` 给套件名或测试名的一部分。找与改动相关的套件：`grep -rl <你改的类型名或文件名> Tests/`。
- zsh 里变量不会自动按空格拆开：把参数存进变量再展开要写 `${=变量}`；没有匹配的通配符会让整条命令中止。

本仓库没有 Swift lint 工具，下面几项就是 lint。不论改了什么，每次提交前都跑（脚本测试最慢，耗时见文末的记录）：

```sh
(cd scripts && python3 -I -m unittest discover -s tests -p 'test_*.py')    # 脚本测试
python3 scripts/generate-third-party-notices.py --check                     # 许可声明与记录一致
python3 scripts/generate-sources-table.py --check                           # 来源表与记录一致
```

另有几组 Swift 测试起 lint 的作用，改了对应内容就用 `--filter` 单跑：`FlayerLocalizationTests`（翻译表键集合）、
`FlayerShortcutsDocumentTests`（快捷键文档）、`LegalNoticesTests`、`CommandCatalogTests`、
`CatalogEvidenceReferenceTests`、`PackagingTests`。

## 2. 播放冒烟

```sh
python3 -I .claude/skills/verify/smoke.py
```

对 `.build/debug/Flayer` 跑一遍，不开窗口、不出声。退出码 0 = 要求的每一步都通过；1 = 有步骤失败，或脚本自己意外出错
（包括标准输出被关掉；`summary.json` 的 `crashed` 写明是什么，窗口清理照样做完）；
2 = 用法或环境问题（包括要求了 `--gui` 却没有图形会话），或被终止信号打断。每一步打印一行，全部产物和 `summary.json` 在
`.build/verify/<时间>-<进程号>/`。测别的构建用 `--binary`，例如打包后的 `--binary <包>/Flayer.app/Contents/MacOS/Flayer`。

每一步证明什么：

| 步骤 | 做了什么 | 通过说明 |
|---|---|---|
| `version` | `Flayer --version` | 可执行文件能启动，版本行格式正确 |
| `media` | 用 ffmpeg 生成一段 8 秒、不带音轨的 H.264 MKV 和一个三条字幕的 SRT | 有可重复的输入（它确实没有音轨是下一步 `inspect` 查的） |
| `capabilities` | `Flayer backend capabilities` | libmpv 能加载（打包的 App 必须从包内加载），命令目录非空 |
| `inspect` | `Flayer backend inspect --input … --subtitle … --at 2 --width 640 --height 360 --frame frame.png` | 真实 libmpv 打开了文件、定位到 2 秒、有视频轨、没有音轨、认出外挂字幕、渲染出一帧；这一帧是 640×360 且不是纯色 |
| `refusal` | 对不存在的文件跑 `inspect` | 失败时退出码为 1 并给出结构化错误，而不是崩溃或假装成功 |

它**不**证明：窗口能打开、界面正确、声音正确、硬件解码、真实输出设备、字幕确实画在了画面上。
调试构建加载的是开发机上 Homebrew 的 libmpv，所以对调试构建的冒烟说明不了打包运行时的情况（第 9 节）。

改了某条播放路径（定位、字幕、音轨、滤镜）而冒烟没覆盖到时，直接用同一个入口多验证几步，再考虑把它加进 `smoke.py`：

```sh
.build/debug/Flayer backend inspect --input <片段的绝对路径> --subtitle <字幕的绝对路径> --at <秒> --frame <新文件.png>
```

不给 `--width`、`--height` 时这一帧是 960×540；要和片段原尺寸逐像素对照就把两个都写上。

- 路径必须是绝对路径（或以 `~` 开头），否则会被当成网址。
- 输出是一份 JSON（时长、位置、轨道、是否渲染出帧）。**打开那张 PNG 看一眼**：JSON 说渲染了，不等于画面是对的。
- 带音轨的合成样本用 `scripts/make-regression-media.py`；`inspect` 默认不出声，不要加 `--audio yes`。
- 手动跑这个入口时没有 `smoke.py` 给的临时主目录：它会用真实的缩略图缓存目录。只用合成样本，不用真实文件。

## 3. 看界面

改了界面要做三件事：渲染、和改动前比较、看图。

**渲染**（通过 `smoke.py`；直接跑 `--render-ui` 也不再留下偏好）。渲染器把数据放进 `<输出目录>/.render-work`，界面选项
（`hud-playback-info` 等界面会触发保存）写进由这个目录算出的偏好域 `flayer.system.tests.ui.<哈希>`，它在真实的
`~/Library/Preferences`，临时主目录拦不住。现在渲染器自己在一次运行结束时（含出错退出）移除这个域，并删掉系统为它留下的那个空文件，
只动这一个域、这一个文件，别的偏好域一概不碰；旧版本留下的域不会被它清理。`smoke.py` 仍在渲染后再清理一次这个域，作为保险。

```sh
python3 -I .claude/skills/verify/smoke.py --surface 'inspector-*' --surface 'settings-audio*'
python3 -I .claude/skills/verify/smoke.py --surface 'inspector-*' --language de
```

- `--surface` 可以重复，接受通配符；图在工作目录的 `render/` 下。界面名单：`.build/debug/Flayer --render-ui --list`。
- 这一步会检查每一张图：是 PNG、有图像头、宽高不为零、读得出来；不合格的图按名字列出（最多五张，其余给数量）并判失败。
  它不看图的内容——内容要你自己看。
- 每个界面出几张：叠在视频上的界面（`player-*`、`inspector-*` 等）出 4 张——亮画面、暗画面各配深色、浅色外观；
  其余（`settings-*` 等）出 2 张。数一下张数，别只看了一半。
- `--language` 给语言代码（`de`、`ru`、`pt-BR`、`ja` 等），不给就是简体中文。
- `--size 宽x高` 只对跟随窗口大小的界面有效（主页、播放器主界面、多数检查器页）；设置页等固定尺寸的界面会忽略它。
- 渲染不开窗口，数据是固定的假数据，所以它说明的是布局和文案，不说明真实数据下的表现。

**和改动前比较**（清单 U2）。渲染结果是确定的：同一份源码渲染两次，文件逐字节相同。所以：

1. 改动之前（或在基础提交的另一个工作树里构建之后）渲染全部界面作为基线：
   `python3 -I .claude/skills/verify/smoke.py --surface '*' --work <目录>/before`
2. 改动之后同样渲染到 `<目录>/after`。
3. `diff -rq <目录>/before/render <目录>/after/render`：列出来的只能是你有意改的界面。别的界面变了就是这次改动的缺陷。

`FlayerRenderUITests` 不做这件事：它只检查图不是空白、尺寸对、深浅两套不同，不保存也不比较任何图。

**看图。** 打开图看：截断、词中间断行、溢出、对不齐、看不清。多语言至少看德语、俄语、巴西葡语（文字最长）和日语（换行规则不同）。
你自己看是必须的，但不算审查：界面改动要由没参与实现的审查者再看一遍图（`CLAUDE.md` 2.14）。
一个界面只有一种状态的快照时，先确认你改的那种状态在名单里；不在就先加一个界面再验证。

## 4. 开真窗口

```sh
python3 -I .claude/skills/verify/smoke.py --gui
```

在第 2 节的基础上多一步 `window`：以隔离、静音方式启动真窗口播放那段片段，等窗口出现、进入播放、播放位置前进
至少 1 秒，检查确实处在隔离数据目录、播放线是 mpv 且已渲染帧数大于 0、播放列表恰好一项，然后退出并清理。
mpv 日志里有 OpenGL 报错时这一步失败：画到空处的画面也会计入已渲染帧数，进度照走而屏幕全黑。

改了渲染层或播放线时，还要亲眼看一次画面：加 `--hold` 留住窗口，用 `screencapture -x -o -l<窗口号>` 截图（窗口号从
`CGWindowListCopyWindowInfo` 按 `hold.json` 的进程号取），看到测试片段的彩条和字幕才算通过，然后 `--release`。

没有图形会话时它以退出码 2 结束并说明原因：去掉 `--gui` 重跑，并在戳里写窗口这一步没做。

`smoke.py` 为这一步做的事（不要绕过它手动启动）：

- 环境变量 `FLAYER_UI_TEST_ROOT=<新的绝对路径>`：App 的数据落在 `<该目录>/01 UI隔离数据/`，mpv 不出声，不占实例锁，
  凭据、更新、NAS、语言写入全部关闭，关机/睡眠/退出只记录不执行。目录无效时程序以 78 退出。
- 临时的 `HOME`（缩略图缓存等按主目录找位置的东西因此也落在工作目录里），不继承任何 `FLAYER_*` 变量。
- 启动前在 `<该目录>/01 UI隔离数据/01 设置.json` 里写 `{"lastVolume":0,"rememberVolume":true}`。
  隔离启动只让 mpv 静音，AVFoundation 播放线不受它管，所以音量也要预置为 0。
- `FLAYER_UI_STATE_FILE`（界面状态，第 6 节）和 `FLAYER_MPV_LOG_FILE`（mpv 日志，写到工作目录的 `mpv.log`）。
- 收到终止信号（TERM、HUP、INT）也会先结束窗口进程、做完清理、写出 `summary.json` 再以退出码 2 结束。信号落在哪一步都一样：
  窗口这一步自己没来得及清理的，由收尾阶段在屏蔽信号的情况下补做。
- 打断后那句话和 `summary.json` 里的 `windowFacts` 写的是当时**观察到**的情况，不是按走到哪一步推断的：进程确实没了才说
  「the app is stopped」；还在跑就写「STILL RUNNING as pid N」并给出进程号；是 `--hold` 有意留着的就写明并给出 `--release` 命令；
  清理没做完、`hold.json` 还在也会照实写。看到「STILL RUNNING」就按它给的进程号处理，不要当作已经干净。
- 退出后删掉自己的偏好域 `flayer.system.tests.ui.<哈希>`。实测这个域会落在真实的 `~/Library/Preferences` 里，
  临时 `HOME` 拦不住；`defaults delete` 之后还会留下一个空 plist，要一并删掉。域名里的哈希取自工作目录路径的文件系统写法
  （带重音的拉丁字母、谚文、假名会被拆开），所以它最多删三个候选名字——文件系统写法、原样写法、NFD 写法——
  每一个都必须完全符合 `flayer.system.tests.ui.<24 位十六进制>`，别的域一个不碰。
- 测的是打包的 App 时：窗口位置这类 AppKit 标准偏好按 bundle id 存，隔离目录管不到。`smoke.py` 会在启动前记下
  该 bundle id 下所有 `NSWindow Frame …` 的值，退出后恢复原样。

### 示例窗口（走查界面用）

```sh
python3 -I .claude/skills/verify/smoke.py --gui --seed pages --page home --hold --work <新目录>
screencapture -x -o -l"$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["mainWindowNumber"])' <新目录>/state.json)" <截图>.png
python3 -I .claude/skills/verify/smoke.py --release <新目录>
```

`--seed pages` 不带片段参数启动：应用自己在测试根里放示例片子（同一段无声片段的副本）、用代码画的海报和剧照，打开影院和影视，
NAS 是一个本地文件夹。`--page` 取 `home`、`recents`、`cinema`、`vod`、`drives`、`settings`、`detail`（`settings` 截图取
`settingsWindowNumber`）。这一步通过只说明停在了那一页、库里有条目、没有在播放；样子要看截图。影视页是固定的示例数据，
只能看，点了不动。启动动画默认跳过，要看就在调用前设 `FLAYER_UI_TEST_LAUNCH=1` 走下面的走查包（`smoke.py` 不继承 `FLAYER_*`）。

computer-use 只认应用包：先构建，再跑 `room-walk-app.sh`（只在开发仓的本地脚本里，不随公开源码发布），得到
`work/room-walk.noindex/Flayer Walk.app`（`app.flayer.RoomWalk`，启动脚本自带隔离目录和示例数据，数据在旁边的 `data/`，
状态文件 `data/state.json`，`isolatedDataRoot` 必须为真）。用 `open` 打开，`--env FLAYER_UI_TEST_PAGE=…`、
`--env FLAYER_UI_TEST_LAUNCH=1` 可选；看完从菜单退出，`--remove` 删掉。

**推近和拉回的流畅度。** 调试构建的数字没有意义：先 `swift build -c release`，再 `room-walk-app.sh --release`，用
`open --env FLAYER_UI_TEST_PACE=<绝对路径.jsonl>` 打开走查包，然后：

```sh
open -g -a "work/room-walk.noindex/Flayer Walk.app" work/room-walk.noindex/data/media/示例影音库/电影/*/*.mkv   # 推近；只给一个文件
echo leave > work/room-walk.noindex/data/state.json.command                                                  # 拉回
```

每次推近（`in`）、拉回（`out`）写一行：帧时间、最差帧、迟到帧（间隔超过一帧半）、主线程超过 8 毫秒的每一段和里面有名字的工作。
第一行 `in` 是第一次播放，单独看。窗口要看得见（状态里 `mainWindowOccluded` 为假），被遮住时镜头直接切换，不会有记录。
推近途中状态文件不写。命令文件（状态文件名加 `.command`）只认三个词：`leave`（回到房间）、`cover`（最大化并盖住菜单栏）、`zoom`（缩放）；只在有隔离目录时读，读完就删。状态文件里 `filmFrame` 是画面视图在窗口里的位置，停稳时应与 `mainWindowFrame` 一样大；`keysHost` 是拿着键盘的宿主。

## 5. 驱动：让 App 走一条用户路径

能用的手段，按可靠程度排：

1. **启动参数。** 文件路径直接跟在后面。已核实：隔离窗口下给一个文件路径会打开并播放它。
   程序还接受斜杠开关（`/seek=`、`/sub=`、`/aud=`、`/volume=`、`/add`、`/new`、`/current`）；
   这些在隔离窗口下**没有核实过**，用之前先读状态文件确认生效。
2. **留住窗口再操作。**

   ```sh
   python3 -I .claude/skills/verify/smoke.py --gui --hold --clip-seconds 120 --binary <包>/Flayer.app/Contents/MacOS/Flayer --work <新目录>
   # ……驱动、观察……
   python3 -I .claude/skills/verify/smoke.py --release <同一个目录>
   ```

   `--hold` 让窗口留着，`hold.json` 里有进程号、进程启动时间、命令行和状态文件路径；`--release` 结束那个进程并清理。
   `--release` 只对当初启动的那个进程发信号，对不上时分两种情况，退出码都是 1：
   - 进程已经不在，或者同一个进程号换了启动时间（进程号被别的程序复用）：不发信号，照常清理（窗口位置、偏好域、`hold.json`）。
   - 进程号和启动时间都对、命令行却对不上：不发信号，也**不清理**，`hold.json`、窗口位置记录和偏好域原样留着，
     打印它看到的进程。弄清那个进程是什么之后可以再跑一次 `--release`；进程没了之后再跑就会清理。

   比较用的 `ps` 输出固定在同一种区域设置和时区下取，所以两次调用之间换了 `LANG`、`LC_*`、`TZ` 不影响判断；
   可执行文件路径先换成 `ps` 的写法再比，所以路径里有连续空格或制表符也放得掉。
   片段给长一点，否则 8 秒就播完了，状态读数会变得难以解释。
3. **后台的 computer-use 工具**（`app_screenshot`、`app_click`、`app_menu` 等）。它们按 bundle id 找 App，
   所以**只能驱动打包后的 App**（`app.flayer.Flayer`），驱动不了未打包的调试可执行文件。用之前要申请访问。
   已核实：`app_screenshot` 能截到隔离窗口；按可访问性元素名点击有效（点「暂停」后状态文件变为 `paused`）；
   `app_menu` 能列出菜单。**没有核实**：`app_key` 发按键的效果、`app_menu` 触发菜单项的效果——用了就必须从
   状态文件读回确认，读不到变化就当作没生效。窗口在别的桌面空间时截图是旧的（状态里 `mainWindowOccluded` 为真）。

做不到的事，不要花时间试：没有 IPC 套接字、AppleScript、调试端口，也不能从外部按命令编号执行命令。
「再启动一次把参数转给已运行的实例」在隔离启动下不可用。

每驱动一步就读回一次（第 6 节）。驱动之后没有读回的步骤不算验证过。

## 6. 眼睛：怎么知道发生了什么

- **状态文件**（`FLAYER_UI_STATE_FILE`，路径在 `summary.json` 和 `hold.json` 里）：内容变化时每 0.2 秒重写。常用字段：
  `playbackPhase`（idle / opening / loading / buffering / playing / paused / ended / failed）、`engine`、`hasMedia`、`position`、
  `duration`、`nativeRenderedFrames`、`playlistCount`、`overlay`、`inspectorTab`、`settingsVisible`、`dialogPurpose`、
  `lastCommandID`、`mainWindowVisible`、`mainWindowOccluded`、`mainWindowKey`、`applicationActive`、
  `isolatedDataRoot`、`revision`。它从不包含标题、路径、错误文字。`isolatedDataRoot` 不为真就立刻停下：
  说明窗口没在隔离目录里。
- **截图和渲染图**：第 3 节的渲染图、`inspect --frame` 的帧、`app_screenshot`。看图，不要只看文件存在。
- **`inspect` 的 JSON**：轨道、时长、位置、是否渲染出帧。
- **mpv 日志**：窗口那一步的日志在工作目录的 `mpv.log`。排查滤镜链、解码器、音频输出时看它。
- **系统日志**：子系统 `app.flayer`。对 mpv 播放线覆盖很少，别指望它。

## 7. 提交前

按顺序，前一项没过不做后一项：

1. 读 `docs/verification/reliability-checklist.md`（从基础分支读），对照 `git diff --stat <基础分支>...HEAD`，
   记下命中的条目。它们决定下面还要多做什么。
2. 第 1 节的便宜检查。
3. 第 2 节的冒烟；改了界面加第 3 节；改了窗口、播放线或启动流程加第 4 节。
4. 完整默认测试套件，**逐条串行**：第 1 节的 `swift test` 命令去掉 `--filter`、加上 `--no-parallel`（`make test` 就是这一条）。
   这时不要有别的构建或测试在跑。门禁只认这一遍。

   ```sh
   swift test --build-system native --skip-build --no-parallel -Xswiftc -F$F -Xlinker -F$F -Xlinker -rpath -Xlinker $F
   ```

   为什么串行：全部测试在一个进程里，约一半的测试文件绑在主线程上。并行时每条测试的耗时里都含着排主线程的时间，
   「多少秒内返回」的断言和 `.timeLimit` 量到的是排队，不是被测的代码（2026-11-17 的实测见文末「耗时记录」）。

   并行的那一遍（去掉 `--no-parallel`，或 `make test-parallel`）快一倍多，改动中途可以拿来当快速参考；
   它不是通过的依据，挂了也不拦提交。并行里挂、串行里过的测试，以串行为准，在汇报里点名即可；串行里也挂才按 3.2、3.3 办。
   串行跑不出的东西：测试之间抢同一份静态状态这类只在并行时出现的互相干扰。
5. 界面快照测试，单独一个进程跑：

   ```sh
   FLAYER_RENDER_UI_TEST=1 swift test --build-system native --skip-build -Xswiftc -F$F -Xlinker -F$F -Xlinker -rpath -Xlinker $F --filter FlayerRenderUITests
   ```
6. 做完清单里命中的条目。
7. 写提交戳（第 11 节）。界面改动提交之后送审（`CLAUDE.md` 2.14）；审查记在审查报告里，不 amend 已经审过的提交。

完整套件里有失败时，能不能提交按 `CLAUDE.md` 3.2、3.3 判断：

- 失败的测试**全部**在清单的「待处理的不稳定测试」表里，并且各自单独重跑一次通过：可以继续，戳里逐个写出名字。
  这次重跑是能否继续的条件，不是通过的证据。重跑时不要有本用户的其他构建、测试或渲染在跑；做不到就把 `uptime` 的负载写进戳里。
- 有失败不在表里：先在基础提交上跑同一项检查（`git worktree add <新目录> <基础提交>`）。那里也失败就是 Pre-existing，
  按 3.2 点名、戳里写 `pre-existing on <基础提交号>: <检查名>`；那里不失败就是这次改动造成的，按三轮规则修。

## 8. 换运行时

换 ffmpeg 或 libmpv 的构建时，冒烟不够，必须跑差分测试（`CLAUDE.md` 2.3，清单 R1）：

```sh
python3 -I scripts/compare-runtimes.py --old <旧运行时> --new <新运行时> --work <新的空目录>
```

有意的变化只认 `scripts/runtime-diff-allow.json`；它的选项（包括用 `--test-bundle` 让完整测试套件对两边各跑一遍）、
不证明的东西和实测耗时写在 `docs/BUILD.md`。`swift test` 加载的是 Homebrew 的 libmpv，**碰不到**打包运行时：
关于打包运行时的结论必须来自差分测试或真包。跑完整测试时不要设 `DYLD_PRINT_LIBRARIES`。

## 9. 发布前

打包链在 `docs/BUILD.md` 的「Packaging a release」。包打出来之后：

1. `python3 scripts/verify-portable-bundle.py --app <包>/Flayer.app --output <报告目录>`（期间不构建、不跑测试）。
2. `codesign --verify --deep --strict <包>/Flayer.app`。
3. 对包再跑一次冒烟：`python3 -I .claude/skills/verify/smoke.py --gui --binary <包>/Flayer.app/Contents/MacOS/Flayer`。
   这一次 `capabilities` 会检查 libmpv 是从包内加载的。打包脚本的单元测试通过不等于打过包。
4. 需要在真屏幕上走查时，用第 5 节的办法驱动这个包。
5. `git log --format='%h %s' --invert-grep --grep='^Verified:' <上一个发布>..HEAD`：没有戳的提交逐个说明。
   再看闸门记录（`$(git rev-parse --git-common-dir)/flayer-verify-gate.log`）里的 `passed-through` 和 `would-block`：
   有戳但不合格的提交只在那里。

## 10. 已知限制

- 冒烟只覆盖 mpv 播放线上的一个 H.264 片段；AVFoundation 播放线、硬件解码、HDR、真实音频输出不在其中。
- 隔离窗口关闭了凭据、更新、NAS 和语言写入，这些功能在隔离窗口里验证不了。
- 用打包的 App 开隔离窗口时，按 bundle id 存的系统级状态不在隔离范围内：窗口位置由 `smoke.py` 保存并恢复，
  LaunchServices 的记录和系统的「最近使用的项目」没有办法隔离。要彻底隔离只能另打一个不同 bundle id 的验收包。
- 渲染图用假数据；设备名、片名都是假的，不代表真实数据下的布局。
- 后台 computer-use 工具的按键和菜单触发没有核实过（第 5 节）。
- `backend inspect` 对不存在的文件报的错误类别是 `other` 而不是「文件不存在」；冒烟只检查它确实失败并给出结构化错误。
- 测试套件用随机命名的 UserDefaults 域，会在真实的 `~/Library/Preferences` 留下空的 `flayer.*` plist。
  它们不是 App 的真实偏好（那是 `app.flayer.Flayer`），但会越积越多；见清单 T6。

## 11. 戳怎么写

写实际跑了什么、结果如何，以及没跑什么（`CLAUDE.md` 3.1）。没跑的步骤写 `not run` 加原因，不写「ok」；
自己看过图写「looked at」。独立审查记在审查报告里，不记在被审提交自己的戳里；后续的修复提交可以带
`reviewed at <被审的提交号>`。

```
Verified: build; FlayerLocalizationTests passed; script tests passed; smoke (version, media, capabilities, inspect, refusal) ok
Verified: build; full suite passed except processTimeoutAndCancellation (pending table; passed alone, load 2.1); render-UI test ok; smoke --gui ok; before/after render differs only in inspector-*; looked at inspector-* in de/ru/pt-BR/ja
Verified: build; AudioEffectPolicyTests passed; smoke ok; pre-existing on baseline: everyChineseLiteralIsLocalized
Verified: script tests passed; notices and sources --check ok; app not launched (documents only)
Verified: smoke (version, media, capabilities, inspect, refusal) ok; window step not run (no graphical session)
Verified: none (comment only)
```

## 12. 维护这份技能

- 步骤照着做不通、结果时好时坏：先修技能（单独一个提交），再回到手头的任务。
- `smoke.py` 自己有测试（`scripts/tests/test_verify_smoke.py`）：用假的可执行文件证明每一项检查在对应的坏情况下会失败。
  给 `smoke.py` 加检查时，同时加一个证明「坏了它会报」的测试。
- 这份技能和 `smoke.py` 是检查（`CLAUDE.md` 3.5）：改它们单独提交；改松要先得到仓库主人同意。
- 每个版本发布后核对一遍每一步还能做通，并更新下面的耗时记录（`CLAUDE.md` 3.6）。

### 耗时记录

| 日期 | 项目 | 耗时 | 条件 |
|---|---|---|---|
| 2026-11-17 | `smoke.py`（无窗口） | 3–4 秒 | 调试构建；负载 8 和 12 各一次 |
| 2026-11-17 | `smoke.py --gui` | 6 秒（窗口 0.8 秒出现，窗口一步 3.2 秒） | 调试构建；负载 15 |
| 2026-11-17 | 构建（App 和测试目标，没有改动时） | 3 秒 | 负载 15；改了源码之后的构建没有量 |
| 2026-11-17 | 脚本测试全量（396 个，跳过 4 个） | 301 秒 | 负载 12–13；绝大部分时间花在下面两个文件上 |
| 2026-11-17 | `test_verify_smoke.py` 单跑（93 个时） | 240–248 秒 | 负载 12 |
| 2026-11-17 | `test_verify_gate.py` 单跑（37 个） | 61–71 秒 | 负载 9–12 |
| 2026-11-17 | 生成文档核对两项、禁用词 | 各不到 2 秒 | — |
| 2026-11-17 | 渲染两张界面图（`smoke.py --surface`） | 51 秒 | 负载 12；空闲机器没有量 |
| 2026-11-17 | Swift 完整测试套件，串行（门禁）：1723 个测试 | 235 秒（两轮：233.5、234.5），两轮全过；超过 5 秒的测试 5–6 个 | 负载约 7（另有一条界面流程在跑）；空闲机器没有量 |
| 2026-11-17 | 同一套，并行（参考） | 86–139 秒（四轮），其中两轮有失败；超过 5 秒的测试约 450 个 | 负载 6–11。失败的三条：`publishedFilesCarryNoEmailAddressesExceptTheListedThirdPartyOnes`（一分钟限时）、`quittingReportsStoppedWithinABoundedWait`（2 秒）、`processRunnerTimeoutDoesNotDependOnTimer`（4.5 秒）；串行时它们各用 1.1–1.6、0.34–0.36、0.18 秒 |
| 2026-11-17 | 界面快照测试（6 个） | 131 秒 | 负载 6–11 |
