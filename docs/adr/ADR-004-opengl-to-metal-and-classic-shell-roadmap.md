# ADR-004：渲染与 Classic 是两项独立的有条件替换

**状态：路线图，不是已交付功能或弃用公告。** 在 0.7.0 发布后、0.7.1 之前的开发源码树（当时版本号仍为 0.7.0，相关重构于 0.7.1 发布）中，`CFlayerMPV` 链接 OpenGL；`FlayerMPV.c` 建立 mpv 的 OpenGL render context，`Media/MPV/MPVRenderSurface.swift` 以 `CAOpenGLLayer` / CGL 呈现。仓库里的 Metal 特效目录、运行时依赖或着色器文件，均不能证明默认最终输出已用 Metal/libplacebo。

### 渲染路径

1. 保留旧路径和可切回的入口。先明确桥的上下文/表面所有者、回调线程、显示更新和关闭时机，记录同一合成片段在旧路径下的正确结果。
2. 单独验证候选：确认随包 libmpv 的实际 render API 能否接受所选后端，以及设备、交换链、色彩空间和解码表面的交接方式。Metal/libplacebo 是候选，不能靠把一个 GL 名称改成 Metal 当作移植。若需改上游 ABI、额外拷贝或单独拥有渲染链，要另立原型、审计分发成本；不具备入口则停止。
3. 同机同片对照 SDR、HDR/EDR、字幕、着色器、画面旋转/缩放、全屏/遮挡/恢复、多显示器与暂停/关闭；比较画面、丢帧、帧间隔、资源释放及硬/软解回退，不预填任何性能改善。无窗口帧哈希不能验收显示链、设备行为和能耗。
4. 独立审查实机证据，与授权的原生验收、包内启动和运行库审核一起通过才考虑切默认；仍须可切回旧后端。最后才讨论移除 GL 链接与旧表面。在此之前，不删除旧路径也不宣称已迁移。

### Classic 退出

`App/AppDelegate.swift` 的 `--classic-ui` 目前选独立前端；`OpenMediaRouter`、`SettingsWindowRouter`、`HotkeyManager` 按启动模式分流。默认前端仍复用 `AppState` 提供的部分存储，不能删除整个 `AppState` 或把这个开关等同于已移除的 `UISwiftUI`。Classic 不支持现有隔离 GUI 启动入口；不能用直接启动真实偏好域填补证据。

先列出两种入口的打开/转发、设置、热键与输入法、菜单、外部音轨与字幕、播放历史和退出行为；为每项记录替代入口或明确不保留的决定。可先用 `OpenMediaRouterTests`、`SettingsWindowRouterTests`、`ClassicExternalAudioJobTests` 等做定向回归。再有隔离、经许可的用户路径实机对照；保留原开关作回退，确认现有用户设置兼容、没有依赖旧窗口的共享功能后，由维护者单独决定移除。不能把文档规划、路由测试或第一阶段的重构记作“Classic 已下线”。两个路线图分别推进和回滚。
