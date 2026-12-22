# 0.8 架构选择：沿用播放栈，逐块建立边界

**决策：局部演进。** 保留 Swift、两种播放引擎与现有打包链。先把不需要引擎、窗口或文件系统的规则编译成独立目标，再把编排与资源寿命分开；不借整理目录之机改播放语义。

## 基线与候选方案

本次审计以 0.7.0 发布后、0.7.1 之前的开发源码树（当时版本号仍为 0.7.0，相关重构于 0.7.1 发布）为基线。`Package.swift` 声明 macOS 15、一个 Swift 可执行目标 `Flayer`、两个 C 目标和依赖可执行目标的 `FlayerTests`。`UISwiftUI` 被排除，资源从可执行目标的 `Resources` 复制。目录不是独立模块。下表中的 `FlayerDomainRules` 是相对该基线的提案；后续应以相应提交的清单、构建和测试为准。

| 选项 | 优点 | 代价与结论 |
|---|---|---|
| 原样保留，只加文档 | 改动最少，回滚直接 | 目录间继续共享同一模块的 internal 类型；无法阻止规则访问 UI。适合作短期回退，不解决依赖问题。 |
| 独立规则叶子 + 原位适配层 | 编译器能拒绝反向依赖；能用相同输入对照输出，逐项撤回 | 首次拆分需要厘清值类型和可见性；有后端、状态或资源依赖的文件先不搬。**采用。** |
| 全量拆包、换语言或整机重写 | 长远可重新选择 ABI、渲染和 UI 栈 | 同时引入生命周期、打包及兼容性变数，故障难归因。目前没有瓶颈剖析或等价性证据能抵偿这项风险。不采用。 |

## 谁拥有什么

| 区域与源码锚点（相对 `Sources/Flayer`，C 目标除外） | 决策与首道边界 |
|---|---|
| PlaybackCoordinator：`Media/PlaybackCoordinator.swift`、`Media/PlaybackCoordinator+RemoteCache.swift` | **Refactor**：保留播放命令入口与状态发布者，先抽无副作用判定；打开、切引擎、停止与租约移交仍由同一协调方裁决。 |
| FlayerSession：`Flayer/Model/FlayerSession.swift` | **Refactor**：接收界面意图、订阅状态并编排界面服务；不成为第二个播放器，不能更新后端拥有的模型或代管缓存租约。 |
| FlayerDomainRules（拟议目标） | **Refactor**：只收依赖系统基础值类型的确定性规则。原模块保留适配；以双方边界检查和编译作验收，不按文件夹名批量移动。 |
| DriveBrowser：`DriveBrowser/DriveBrowserSeam.swift`、`DriveBrowserLive.swift` | **Retain** seam，分开页面状态、目录读取、动作授权；行选择不等于授权获取、改写或删除文件。 |
| Cinema：`Cinema/CinemaService.swift`、`CinemaStore.swift` | **Retain** 扫描与目录服务；规则返回分类值，挂载变化、扫描调度和落库留给服务。 |
| Vod：`Flayer/Vod/VodPlaybackBackend.swift`、`VodHLSRendition.swift` | **Refactor** 节目时间映射与纯判定；发现、网络策略、本地路由、代次及播放副作用不能装进规则目标。 |
| Artwork：`Artwork/ArtworkProvider.swift`、`GeneratedPosterRenderer.swift` | **Retain** 查询接口；图像解码、绘制及缓存留在适配层，不把图像对象传进纯规则。 |
| Library：`Library/MediaLibrary.swift`、`SQLiteDatabase.swift` | **Retain** 库记录与事务所有权；需要播放事实时传入值，不从数据库反查窗口或发动播放。 |
| Subtitles：`Subtitles/SubtitleParser.swift`、`PlaybackSubtitleEditingController.swift` | **Refactor** 纯解析与变更引擎字幕的适配分开；后者有协调器和原生代次依赖，不能整目录下沉。 |
| CFlayerMPV：`Sources/CFlayerMPV/FlayerMPV.c` | **Retain** 动态加载及渲染 C 边界；不把句柄或回调上下文当作领域对象。 |
| CVodPublicHTTP：`Sources/CVodPublicHTTP` | **Retain** 窄传输实现；Swift 侧保持请求政策与调用点的限制，不把 C 接口扩大为全应用通用入口。 |

**Replace / Rewrite / Remove 不是本次交付。** Replace 仅作为 OpenGL/CGL 渲染实现的候选，须经 [ADR-004](../adr/ADR-004-opengl-to-metal-and-classic-shell-roadmap.md) 的同机比较。Rewrite 不用于整个播放器；只有可独立剖析、有等价输入和独立回退的小热点才值得再评估。Remove 仅在功能对照、替代入口和回退达标后用于 Classic 外壳；不连带删除共享存储、AVFoundation 或主动排除的代码。

## 迁移顺序与止损

1. 固定同一提交、输入和用户可观察输出，保留旧入口。筛选可在无 UI、无 I/O 环境执行的叶子。新模块应能单独构建；可执行目标、资源与包可搬移性也要另验。
2. 逐条改调用者，确认两侧依赖及差分。随后再分离开放意图、会话编排、双时钟与租约；见 [ADR-001](../adr/ADR-001-spm-module-boundaries.md)、[ADR-003](../adr/ADR-003-playback-dual-clock-and-lease-ownership.md)。保留一条权威写路径，不能靠双写过渡。
3. 加入针对旧记录、旧参数、取消与替换的回归用例。证据分层，见 [ADR-005](../adr/ADR-005-test-tiering-and-ai-agent-workflow.md)。对照异常则撤回该切片；不同时动渲染器、媒体运行时或 Classic。换栈条件见 [ADR-002](../adr/ADR-002-swift-and-libmpv-retention.md)。

本页记录选择及验收条件，不是速度、资源占用、GUI 验收或发布完成的证明。
