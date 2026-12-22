# ADR-001：用编译目标保护规则，不按目录拆包

**状态：采用渐进拆分；基线和提案分开。** 在 0.7.0 发布后、0.7.1 之前的开发源码树（当时版本号仍为 0.7.0，相关重构于 0.7.1 发布）中，生产图是 `Flayer → CFlayerMPV, CVodPublicHTTP`，测试图是 `FlayerTests → Flayer`。箭头表示导入依赖，不是事件流。除了两个 C 边界，Swift 源码仍在同一目标：把文件移到另一个文件夹不能制造编译边界。

**第一片提案：** `Flayer → FlayerDomainRules`。叶子单独定义窄、不可变、可测的输入/输出；必要时上层适配原有的内部类型。放结构化原因和判断，不放 UI 文案。业务模块的边界不等于每模块都要成为一个 SwiftPM 产品。用协议倒置运行期调用，不能以定义同名类型、复制整套模型或暴露大量 public 类型解决循环。

| 允许的方向 | 反向与旁路都要防 |
|---|---|
| 应用组装/适配器把事实传给纯规则，接收结果；规则可用 Swift 标准库和必要的 Foundation 值类型。 | 规则不得依赖可执行目标、测试、C 目标、UI/AV 框架、网络、数据库、全局偏好或资源包；Foundation 可导入不等于允许 I/O。 |
| UI 读后端模型、提交意图；会话或适配器通过接口编排引擎和存储。 | 引擎、库及规则不得导入具体窗口；UI 不得为了绕过协调器而导入 C、修改后端模型、直接改库表或领取/归还播放租约。 |
| C 回调由 Swift 适配器接收；测试依赖受测模块或测试夹具。 | C 目标不依赖 Swift 界面、纯规则或测试；正式目标不导入测试。不以跨目标的 `@testable` 代替正式接口。 |

**已知例外，不是推荐模式。** `Contract/FlayerContract.swift` 导入 AppKit、CoreGraphics 与 Observation，不能整文件移进规则。`Media/MPV/MPVBackend.swift`、`MPVRenderSurface.swift` 导入 CFlayerMPV；Vod 的 `VodPolicyTransport.swift`、`VodSourceSupply.swift` 和 `CreatorPublicHTTP.swift` 是 CVodPublicHTTP 的既有调用点。`Subtitles/PlaybackSubtitleEditingController.swift` 指向播放协调器；Cinema 的 `CinemaArtworkService.swift`（`CinemaVolumeMonitor` 已改经 `FlayerPlatformActions` 解耦）和 Artwork 的绘图器用 AppKit。`Core/FlayerResources.swift` 在打包位置与 `Bundle.module` 间定位资源。这些留在现有适配边界，不是给整个目录放行；旧的 `UISwiftUI` 目录已从清单与仓库移除，无需为清理导入将其重新引入。

**如何判定这一片真的成立：** 在实际引入目标的提交，核对 `swift package describe` 或清单的生产/测试依赖，独立构建该目标，再构建包含测试的应用。守卫同时检查①叶子禁止导入、系统副作用与反向边；②上层调用点是否绕过适配层。验证两个方向的负例能被拒绝，已有例外用文件+原因逐条列出，不把新例外静默加入清单。用同一输入比较旧调用与新调用；若需要 UI 框架或应用类型才能编译，则将适配者留在外层，不能拉入整个应用。编译成功也不能替代资源随包加载的验证。

**放弃的方案：** 只靠目录约定抓不到越层；把全部目录一起拆包会把现有互相引用一并推成不必要的公开 API。若叶子划界失败，撤回该切片，不改变用户数据或引擎选择。
