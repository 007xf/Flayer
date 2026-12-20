# ADR-003：分开节目时间、源时间、打开代次与资源所有权

**状态：保留现有可观察语义，抽取边界时以此验收。** 证据见 `Media/PlaybackCoordinator.swift` 的 `vodSourceSeconds(atPlayerTime:)`、`switchEngine` 与保存进度调用，`Flayer/Vod/VodHLSRendition.swift`、`VodPlaybackBackend.swift` 和 `Media/Offline/OfflinePlaybackSelection.swift`（均相对 `Sources/Flayer`）。

| 值 | 谁使用 | 边界 |
|---|---|---|
| 源时间（原片秒） | 稳定媒体身份对应的续播记录、重新打开/切引擎的起点 | 保存前用当前租约的 `sourceTime(for:)` 转换一次；保存原片时长。重新打开时，在最终选择的剪辑表上调用 `playerTime(for:)` 一次。若无编辑映射，两时钟相同。 |
| 节目/播放器时间（编辑后秒） | 进度条、seek、当前剪辑的跳点和撤销 | `sampleVodPlayback` 把 `model.position` 送给 `tick`；不先换算为原片秒再当作节目秒。不能因两个片段属于同一标题便假定不同剪辑的跳点通用。 |
| 协调器打开代次 / 原生加载代次 | 前者决定当前用户意图；后者标识 mpv 的具体加载，AV 路径还需匹配当前 item | 打开序号不是引擎事件编号，均不是时间、URL 或租约。跨 await 检查与操作有关的标识；同 URL 重新打开、取消或切引擎时，旧回调不能发布状态、跳转或停止新项。 |

**边界例子。** 按 `VodHLSAutomaticTests` 的夹具，原片第 80 到 86 秒被剪掉；节目 80 秒对应原片 86 秒。用户暂停后保存 86；重开同一剪辑请求节目 80；重开未剪版本请求 86。剪掉区间内的多个源位置可折叠在同一接缝，不能要求对这些源位置逐点可逆。完成项写零与清空进度、隐私禁止持久化是不同语义；不保存环回地址、签名地址或临时文件来代替稳定身份。

**谁释放资源。** `VodHLSPlaybackLease` 拥有它注册的路由和可选 EDL 目录；构建失败由创建者清理，成功发布后把资源交给租约。离线 `OfflinePlaybackBacking` 通过自己的 lease ID 归还，显式释放与析构兜底共用一次性门闩。字节缓存注册由 `PlaybackCoordinator+RemoteCache.swift` 另行管理，关停时可等待在途释放。不要用同一个“关闭当前资源”的全局槽混合这些机制。UI 只持有选择/意图，不持有临时路径供下次重开。

**回归门槛。** 比较无编辑、有剪口、开头/结尾与精确切点；分别验证保存→重开、改剪辑重开、切引擎、失败回退、隐私模式。模拟 A 申请租约后 B 抢先打开，再交付 A 的成功/失败/结束事件；B 不受影响，A 自己的资源恰好释放一次，无旧历史写入。可从 `VodHLSAutomaticTests`、`PlaybackOpenTransactionTests`、`OfflinePlaybackCoordinatorTests` 和 `RemoteCacheWiringTests` 定向验证，再为缺失分支补差分夹具。不把现有套件名称当成全部情景已经覆盖的证据。
