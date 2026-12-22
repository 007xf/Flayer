# Flayer 架构索引

**先看播放入口，再看包清单。** `Sources/Flayer/App/AppDelegate.swift` 按启动方式装配两条路径。默认入口创建 `PlaybackCoordinator`，由 `FlayerSession` 连接窗口与播放；`--classic-ui` 则经 `AppState` 建立传统窗口和播放线。共享部分存储并不表示两个引擎可以同时发声。`Sources/Flayer/Contract/FlayerContract.swift` 定义界面与后端的契约：播放器模型由后端在主 actor 上写，前端只读并发送意图。

| 需要知道什么 | 从这里读 |
|---|---|
| 当前依赖、目录与编译目标的区别、改造先后 | [阶段方案和组件决策](architecture/phase2-3-architecture-and-tech-stack.md)、[ADR-001](adr/ADR-001-spm-module-boundaries.md)、仓库根目录 `Package.swift` |
| 为什么保留 Swift、libmpv、FFmpeg、AVFoundation | [ADR-002](adr/ADR-002-swift-and-libmpv-retention.md)、[构建与运行时](BUILD.md) |
| 为何不能把进度、标记、回调代次与资源身份混用 | [ADR-003](adr/ADR-003-playback-dual-clock-and-lease-ownership.md) |
| 渲染与传统外壳替代前需要什么证据 | [ADR-004](adr/ADR-004-opengl-to-metal-and-classic-shell-roadmap.md) |
| 谁能写、怎样验证、怎样交接未测部分 | [贡献者入口](../AGENTS.md)、[ADR-005](adr/ADR-005-test-tiering-and-ai-agent-workflow.md)、[可靠性清单](verification/reliability-checklist.md) |

这些 ADR 以 0.7.0 发布后、0.7.1 之前的开发源码树（当时版本号仍为 0.7.0，相关重构于 0.7.1 发布）为基线，明确区分已有行为、采用的约束和带前置条件的路线图；不是给旧版界面分工的 API 草案。后续变更以其提交中的实际清单、代码及验证记录为准。
