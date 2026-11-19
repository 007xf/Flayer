# Picture effects

Flayer can improve the picture with GLSL shaders and a few mpv options. Picture-effect
selection (the "着色器" section of the video inspector, and Settings › Decoding and engine ›
Picture effects) decides which ones to use, per file, so that nobody has to tune a chain by
hand. Everything here applies to the mpv engine with its OpenGL display; the system engine
(AVFoundation) and the software test surface do not run shaders.

## Modes

| Mode | What it does |
| --- | --- |
| Smart (default) | Chooses from the source, the output size, the power state and the machine's load (below). |
| Light | The smart choice, never above the lightweight level and without guessing the content type. |
| Anime | The Anime4K chain you pick (mode C by default; A and B are an explicit choice) plus chroma prediction (CfL Lite), and the standard deband set. |
| Sharp | The smart choice plus a limited sharpener (strength from Subtle / Standard / Strong / Original). |
| Off | No shaders, and no automatic deband (the manual deband toggle still works); the scalers of the quality tier. |
| Custom | Your own shader chain exactly as you set it up (pre- and post-resize stacks, tunables). Choosing a preset or editing a chain switches to this mode. Your stored chain is never overwritten by the other modes. |

On the first launch with this feature, a custom chain that was enabled and not empty keeps
running: the mode starts as Custom. A stack that was switched off (with a chain in it) or the
"no shaders" preset starts as Off, so nobody who turned shaders off gets them back. Shaders that
were removed from the bundle are dropped from the stored chain first. Everyone else starts in Smart.

## What smart mode decides from

- Ratio: the output size of the picture in pixels divided by the source's display size.
  - at 1.9x or more: neural upscaling (FSRCNNX 8) at the top level, RAVU Lite (r3) at the
    lightweight level, plain Lanczos below that;
  - from 1.3x up to 1.9x: FSRCNNX 8, or SSimSuperRes on Lanczos at the lightweight level;
  - below 1.3x: no shader, Lanczos.
- Cost class: the rungs above are limited to what fit the frame budget in the timing report (mean
  and 95th percentile within one frame, on the one machine measured). FSRCNNX 8 is only chosen for
  sources of at most 1.5 megapixels (up to about 1600x900) at 31 fps or less; a 1080p source on a
  4K display therefore gets RAVU Lite, and above 31 fps RAVU Lite is only chosen for sources of
  at most 1.5 megapixels (SSimSuperRes is not chosen above 31 fps). The Anime4K chain is not chosen
  automatically above 31 fps either (the Anime mode is the user's explicit choice).
- Frame rate: above 31 fps the budget is one level lower (never below plain Lanczos because of
  the frame rate alone). With deinterlacing that outputs one frame per field, the rendered rate
  (mpv's output rate) is used, not the container's.
- Source quality: bits per pixel from the video stream's bitrate (mpv's per-track estimate, then
  its running video rate; for a local file with neither, the file's average rate including audio),
  counted over the stored pixel size. HEVC, AV1 and VP9 count at half
  the bits of H.264. A compressed source does not get the heavy upscalers (they measured no
  gain there) and gets the standard deband set when it is 8-bit; a very low rate gets the strong
  set. An unknown rate counts as compressed for live and network sources, otherwise clean; the
  explanation then says the rate is unknown rather than presenting the assumption as measured.
- HDR: no shaders in any mode; built-in scaling only.
- Anime: a dandanplay match of an animation category, or a media-server item with an Animation /
  Anime genre, selects the Anime4K C chain when the picture is enlarged at least 1.2x. No
  file-name guessing. Chains A and B are never chosen automatically.
- Power and load: Low Power Mode or a serious thermal state cap the level at plain Lanczos;
  battery power caps it at the lightweight level (switch this off in Settings); a build for Intel
  processors caps it at the lightweight level (the check is the architecture of the app binary, so the
  arm64 app never takes this path); the quality tier is a ceiling (Performance 0, Balanced
  lightweight, Quality neural).
- Re-planning happens after open, when the output size settles (400 ms after the last change),
  when the mode or related settings change, when the power or thermal state changes (not for a
  mere battery-level tick), when the
  bitrate becomes known (once per file) and when an anime hint arrives.

The inspector's "Now" line says what is active and why.

## The run-time guard

While a plan above plain Lanczos is active and the picture plays normally (not paused, not
seeking, speed 1.01x or less, at least 2 s after the last change or seek), Flayer samples mpv's
frame-drop and delayed-frame counters once per second. If more than 5 % of the frames of a 5 s
window were late, the level steps down one rung, a short notice says so, and the file does not
step back up. Nothing is judged while the thermal state is fair or worse, while the decoder itself
drops frames (the shaders are not the cause), or while the video is not being drawn (minimised,
covered, another Space).

One slow window is not remembered. The ceiling for that kind of material (source class, frame-rate
class, output class; animation is kept apart from live action) is stored only when it is confirmed:
by a second slow window in the same file, or by the same step-down for the same kind of material in
a later file. A slower Mac therefore settles after the second slow file, and a one-off hitch does not
cap a whole class of material. Remembered ceilings do not expire by themselves yet; Settings › Picture
effects › Remembered step-downs clears them (and any step-down waiting for confirmation). Nothing runs
while playback is paused or after the file closes.

## Custom shaders

Put `.glsl` files (mpv user shaders, `//!HOOK` format, no compute shaders) in
`~/Library/Application Support/Flayer/Shaders`; they appear as "My shaders" in the chain editor
of Custom mode. Bundled shaders are checked against their pinned SHA-256 before use.

## Limits of the measurements behind the defaults

The thresholds and the ladder come from a measurement campaign on one Apple M4 machine, with
a headless harness: still images (Kodak photographs, 14 illustrations) scaled with full-reference
metrics (PSNR, VMAF) and per-frame GPU timings of a debug build. Nobody has watched video
with these defaults for a viewing test, no second machine (Intel, other Apple Silicon, other
displays) was measured, and temporal behaviour (flicker, ringing in motion) was not assessed.
The cost classes above come from the one machine's timing report (offscreen, with a GPU wait after every frame, debug build);
nobody has measured the real playback path or a base M1/M2/M3, so on those machines the guard may still have to step down. The bits-per-pixel limits, the 31 fps class, the 5 % late-frame limit and the window lengths are
heuristics of the design, not measured optima. The run-time guard exists because of this: it
corrects a plan that is too expensive for the machine.

---

# 画面效果

Flayer 可以用 GLSL 着色器和少量 mpv 选项改善画面。「画面效果」（视频检查器的着色器区域，
以及设置 › 解码与内核 › 画面效果）按文件自动选择用哪些，不必手工调链。仅 mpv 内核的 OpenGL
显示面支持；系统内核（AVFoundation）和软件测试显示面不运行着色器。

## 模式

| 模式 | 作用 |
| --- | --- |
| 智能（默认） | 根据片源、输出尺寸、电源状态和机器负载自动选择（见下）。 |
| 轻量 | 智能选择，但不超过轻量级别，也不判断内容类型。 |
| 动画 | 所选 Anime4K 方案（默认模式 C，A、B 为显式选择）加色度预测（CfL Lite），并使用标准去色带。 |
| 锐利 | 智能选择，再加一个限幅锐化（轻微 / 标准 / 强 / 原版）。 |
| 关闭 | 不使用着色器，也不自动去色带（手动的去色带开关仍然有效），缩放器按画质预设。 |
| 自定义 | 完全按你设置的着色器链（缩放前 / 缩放后）运行。选择预设或编辑着色器链会切换到此模式；其他模式不会改写已保存的链。 |

首次启动此功能时，若已有启用且非空的自定义链，则模式从「自定义」开始，不覆盖原有设置；若曾关闭着色器（链非空但已停用，或选了「关闭着色器」预设），则从「关闭」开始；已从内置目录移除的着色器先从已存的链中去掉；其他人从「智能」开始。

## 智能模式的判断依据

- 放大倍数：画面输出像素尺寸 ÷ 片源显示尺寸。1.9 倍及以上：最高级用 FSRCNNX 8，轻量级用
  RAVU Lite，更低为 Lanczos；1.3–1.9 倍：FSRCNNX 8，或轻量级的 SSimSuperRes；低于 1.3 倍：不用着色器。
- 开销分级：以上各级限制在计时报告中“放得进一帧预算”（平均和 95 分位都在一帧内，仅一台机器）的范围内。FSRCNNX 8 只用于不超过
  150 万像素（约 1600x900）且不高于 31 fps 的片源，所以 4K 屏上的 1080p 片源用 RAVU Lite；高于 31 fps 时，RAVU Lite 只用于
  不超过 150 万像素的片源，SSimSuperRes 不再选用；高于 31 fps 也不自动选 Anime4K 链（动画模式是用户的明确选择）。
- 帧率：高于 31 fps 时预算降一级（仅因帧率不会低于 Lanczos）。去隔行按场输出时，用 mpv 的输出帧率而不是容器帧率。
- 片源质量：由视频码率算出每像素比特数（依次取 mpv 的单轨码率估计、播放中的视频码率，二者都没有时本地文件用文件平均码率），HEVC、AV1、VP9
  按 H.264 的一半计。压缩较重的片源不用重型放大（测量中无收益），8 位时使用标准去色带，码率很低时使用强去色带。
  码率未知时，直播和网络片源按压缩较重处理（说明里会标明“码率未知”），本地文件按干净处理。
- HDR：所有模式都不使用着色器。
- 动画：弹弹play 匹配为动画类，或媒体服务器条目的类型含「动画 / Anime / Animation」，且放大不小于 1.2 倍时使用
  Anime4K 模式 C。不根据文件名猜测；模式 A、B 不会自动选择。
- 电源与负载：低电量模式或严重过热限制到 Lanczos；使用电池限制到轻量级（可在设置中关闭）；为 Intel 处理器构建的应用限制到轻量级（检查的是应用本身的架构，arm64 应用不会走到这里）；
  画质预设是上限（性能优先 0，均衡为轻量，画质优先为神经网络放大）。
- 重新规划发生在：打开之后、输出尺寸稳定后（最后一次变化后 400 毫秒）、模式或相关设置改变、电源或温度状态改变、
  码率变为已知（每个文件一次）、收到动画线索时。

检查器里的「当前」一行会说明正在使用什么以及原因。

## 运行时保护

当高于 Lanczos 的方案生效、且画面正常播放（未暂停、未跳转、速度不超过 1.01 倍、距上次变更或跳转至少 2 秒）时，
每秒读取一次 mpv 的丢帧与延迟帧计数。5 秒窗口内超过 5 % 的帧偏晚，就降一级，给出简短提示，该文件不再升回。机器温度为“一般”及以上、解码器自己在丢帧、
或画面没有在绘制（最小化、被遮挡、在其他空间）时不作判断。

一次偏慢的窗口不会被记住。该类片源（片源级别、帧率级别、输出级别，动画与真人分开）的上限只有在得到确认后才保存：同一文件里第二个偏慢窗口，
或之后的文件对同类片源出现同样的降档。所以较慢的 Mac 在第二个偏慢文件后适应，一次偶发卡顿不会限制整类片源。已记住的上限目前不会自动过期；
设置 › 画面效果 › 已记忆的降档可清除它们（以及等待确认的降档）。暂停时和文件关闭后不会有任何计时器运行。

## 自定义着色器

把 `.glsl` 文件（mpv 用户着色器，`//!HOOK` 格式，不含 compute 着色器）放进
`~/Library/Application Support/Flayer/Shaders`，它们会出现在自定义模式着色器链编辑器的「我的着色器」中。
内置着色器使用前会校验固定的 SHA-256。

## 默认值背后测量的局限

阈值和档位来自在一台 Apple M4 上用无界面测试工具做的测量：静态图片（Kodak 照片、14 张插画）的全参考指标
（PSNR、VMAF）和调试版本的逐帧 GPU 耗时。没有人用这些默认值看过视频做观感测试，没有在第二台机器（Intel、其他
Apple 芯片、其他显示器）上测量，开销分级只来自这一台机器的计时报告（离屏、每帧等待 GPU、调试版本），没有测过真实播放路径或基础款 M1/M2/M3，
所以在那些机器上运行时保护仍可能需要降档，也没有评估时间维度的表现（闪烁、运动中的振铃）。每像素比特数界限、31 fps 分级、
5 % 偏晚帧上限和窗口长度都是设计中的经验值，不是测得的最优值。运行时保护的作用就是纠正对这台机器过重的方案。
