# ADR-002：保留 Swift、libmpv、FFmpeg 和系统播放路径

**状态：保留现有栈。** 目标是隔离变化，不是为了统一技术而丢掉可用播放路径。判断依据是 0.7.0 发布后、0.7.1 之前的开发源码树（当时版本号仍为 0.7.0，相关重构于 0.7.1 发布）中的包清单、引擎策略、渲染桥和打包记录，不是跨语言跑分。

| 保留项 | 现有职责与替换成本 |
|---|---|
| Swift / AppKit | 窗口、生命周期、Observable 模型、主 actor 和任务取消已连通。UI、会话、适配层及纯规则可以有不同所有者，不必跨语言分隔它们。 |
| libmpv + CFlayerMPV | `Media/MPV/MPVBackend.swift` 是 actor；`FlayerMPV.c` 加载运行时符号，渲染表面另见 `MPVRenderSurface.swift`。保留广格式播放、轨道、字幕、原生事件与渲染 ABI。全改系统引擎并不等价。 |
| AVFoundation / 系统集成 | `Media/PlaybackEngine.swift`、`HDROutputPolicy.swift`、`PlaybackRouteState.swift` 覆盖系统播放、HDR 输出选择和符合条件的 AirPlay。需要请求头、直播或虚拟源等条件会限制交接；不承诺任意输入可换到任意引擎。 |
| FFmpeg/ffprobe 与打包工具 | `Media/FFmpegTranscoder.swift` 和 `Media/MediaProbe.swift` 服务于媒体处理与探测；有工具不等于每次打开都转码。项目在 [BUILD](../BUILD.md) 记录固定输入、运行库、可搬移包和许可检查。 |
| CVodPublicHTTP / libcurl | 单独的 C 目标与 mpv 无依赖边。保留其有限的 HTTP 边界和策略适配，不把传输调用扩散到界面或纯规则。 |

**为什么现在不加 Rust。** 现有解码/渲染重活已在原生库；与窗口、系统媒体能力及 actor 生命周期交互处改 Rust，首先新增 FFI 所有权、异步取消、构建产物及分发审计，而不是消除已测瓶颈。也不能因 C 接口存在便推断有性能问题。保留窄 C ABI，与“所有模块都用 Swift”不是同一主张。

**重新考虑的门槛：** 先在同一设备、构建与固定输入上剖析具体热点，区分 I/O 等待、队列等待、CPU 和 GPU；确定一个不持有 UI/播放器生命周期的可逆函数边界。候选实现须在同一夹具下与旧实现对照输出、失败和取消语义，另测端到端延迟、内存及包内运行。只有收益、维护/发布成本及回退路径一起成立才另立 ADR；目前没有据此宣称的提升。换 FFmpeg/libmpv 构建还需运行 `scripts/compare-runtimes.py` 并复验包可搬移性，无窗口解码结果不证明屏幕、硬解或外设。
