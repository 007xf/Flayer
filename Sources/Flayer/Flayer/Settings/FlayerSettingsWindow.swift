import AppKit
import CoreAudio
import SwiftUI

@MainActor
@Observable
final class FlayerSettingsState {
    let session: FlayerSession
    var selection: FlayerSettingsPage = .pane(.general) { didSet { FlayerUITestSupport.recordSettings(selection.rawValue) } }
    var search = ""
    /// Bumped by ⌘F: the search field takes the cursor.
    var searchFocus = 0
    /// A control the pane should bring into view and mark once (it is cleared by the pane that handled it).
    var focus: FlayerSettingsFocus?
    /// What lay over the film when the settings were opened over it: it comes back when they are left.
    @ObservationIgnored var behind = FlayerOverlay.none
    /// Snapshots only: stand-ins for the accounts pane's stores and for the system's browser registry.
    @ObservationIgnored var accountsFixture: AccountsPaneFixture?
    /// Snapshots only: the sources the 影视 page lists, in place of the session's store.
    @ObservationIgnored var vodFixture: VodSourceManagerFixture?
    /// Snapshots only: the 影视 page's feature switches and rows, in place of the live preferences.
    @ObservationIgnored var vodSettingsFixture: VodSettingsFixture?
    /// Snapshots only: the boss-key rows of the keyboard pane, in place of the live state.
    @ObservationIgnored var bossKeyFixture: BossKeySettingsFixture?
    /// Snapshots only: stand-ins for the audio pane's surround state and remembered devices (no real output device is read).
    @ObservationIgnored var audioFixture: AudioSettingsEnvironment?
    /// Snapshots only: stand-in for the network cache section's usage provider (no real cache folder is read).
    @ObservationIgnored var networkCacheFixture: RemoteCacheSettingsEnvironment?
    /// Snapshots only: the applications of the hand-off group, in place of asking this Mac.
    @ObservationIgnored var handoffFixture: HandoffSettingsInputs?
    init(session: FlayerSession) { self.session = session }
}

/// A single control inside a settings page that another window can point to.
enum FlayerSettingsFocus: Hashable {
    /// Scroll Settings › Accounts to its 从浏览器登录 section.
    case browserSignIn
    /// Scroll Settings › 影视 to one of its sections.
    case vod(VodSettingsAnchor)
}

extension FlayerSettingsPane {
    var title: String {
        switch self {
        case .general: return FL("通用")
        case .playback: return FL("播放", context: "playback")
        case .engine: return FL("解码与内核")
        case .video: return FL("画面")
        case .audio: return FL("音频")
        case .subtitles: return FL("字幕")
        case .translation: return FL("字幕翻译")
        case .live: return FL("直播")
        case .library: return FL("播放列表与媒体库")
        case .capture: return FL("截图与录制")
        case .network: return FL("网络")
        case .input: return FL("键盘与鼠标")
        case .appearance: return FL("外观与 OSD")
        case .extensions: return FL("扩展")
        case .advanced: return FL("高级与诊断")
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .playback: return "play.circle"
        case .engine: return "cpu"
        case .video: return "sparkles.tv"
        case .audio: return "speaker.wave.2"
        case .subtitles: return "captions.bubble"
        case .translation: return "character.bubble"
        case .live: return "dot.radiowaves.left.and.right"
        case .library: return "list.bullet.rectangle"
        case .capture: return "camera"
        case .network: return "network"
        case .input: return "keyboard"
        case .appearance: return "paintbrush"
        case .extensions: return "puzzlepiece.extension"
        case .advanced: return "wrench.and.screwdriver"
        }
    }

    /// Words matched by the sidebar search besides the title: the pane's section titles and
    /// the terms people search for (keep in step when adding a section).
    var keywords: String {
        switch self {
        case .general: return FL("启动 退出 记忆 位置 上次 恢复 默认播放器 文件关联 历史 隐私 语言 界面语言 中文 英文 english language 更新 检查更新 新版本 发行页面 外部链接 链接来源 记住 flayer://") + " " + FL("菜单栏 状态栏 menu bar")
        case .playback: return FL("自动播放 打开媒体 跳转 步长 音量 快进 快退 播放结束 收尾 关机 睡眠 播放行为 屏保 相似文件 片头 片尾 关键帧 无缝 预读 下一个 倒计时 自动连播 播放列表 循环")
        case .engine: return FL("mpv avfoundation 内核 解码 硬件解码 videotoolbox 着色器 shader 着色器链 glsl 我的着色器 预设 锐化 放大 anime4k artcnn ravu fsrcnnx cfl nlmeans denoise ssim 画质 画质预设 画质优先 均衡 性能优先 ewa lanczos 画面效果 智能 轻量 动画 锐利 电池 降档")
        case .video: return FL("反交错 插帧 显示重采样 色调映射 色彩 hdr icc 显示器 视频输出 宽高比 比例 分辨率 图像缩放 屏幕边距 3d 立体 红蓝 左右 上下 图像处理 去色带 edr 原生显示 杜比视界")
        case .audio: return FL("输出设备 均衡器 eq 直通 标准化 声道 低音 高音 回放增益 音频处理 纯音频 可视化 频谱 封面 专辑") + " " + FL("音效 模式 音量标准化 夜间 人声 耳机环绕 环绕声 空间音频 airpods 已记住的设备 设备延迟 响度")
        case .subtitles: return FL("字体 文字 颜色 描边 阴影 背景 边距 位置 样式 ass 自动选择 首选语言 3d 字幕 立体字幕 在线字幕 opensubtitles") + " " + FL("登录令牌 简体 繁体 语音对齐") + " API Key"
        case .translation: return FL("deeplx apple 翻译 双语 排版 词汇表 术语表 令牌 token")
        case .live: return FL("画质 清晰度 网页视频 youtube 线路 弹幕 字号 密度 屏蔽 屏蔽词 正则 弹幕文件 xml ass 不透明度 登录 浏览器 直播间 cookie 解析 组件 ffmpeg yt-dlp streamlink 版本 deno 检查更新 回退")
        case .library: return FL("历史 缓存 缩略图 播放列表 样式 简索 搜索") + " " + FL("手动归类 归类 剧场版 特别篇") + " " + FL("磁力 种子 torrent magnet 转交 下载 下载文件夹 分享链接 云下载")
        case .capture: return FL("截图 录制 格式 文件夹 剪贴板")
        case .network: return FL("代理 http user-agent 连接") + " " + FL("缓存 网络视频 cache") + " " + FL("离线预取")
        case .input: return FL("快捷键 键位 经典 手势 触控板") + " " + FL("老板键 全局快捷键 隐藏窗口 boss")
        case .appearance: return FL("osd 自动隐藏 进度条 缩略图 透明度 置顶 光标 窗口 信息 文字大小 字号 界面字体 键盘导航 焦点 tab 辅助功能")
        case .extensions: return FL("在线字幕 opensubtitles whisper ai 字幕识别 语音识别 弹弹play 弹幕 识别") + " API Key"
        case .advanced: return FL("设置文件 导出 导入 重置 诊断 日志 配置")
        }
    }

    /// Keywords active under `scope`: matches every switch visible on the pane (on or off) and hides only sections that are absent.
    func keywords(for scope: FlayerSettingsSearchScope) -> String {
        switch self {
        case .subtitles:
            if scope.subtitleSync { return keywords }
            return FL("字体 文字 颜色 描边 阴影 背景 边距 位置 样式 ass 自动选择 首选语言 3d 字幕 立体字幕 在线字幕 opensubtitles")
                + " " + FL("登录令牌") + " " + FL("简体") + " " + FL("繁体") + " API Key"
        case .network:
            if scope.offlinePrefetch { return keywords }
            return FL("代理 http user-agent 连接") + " " + FL("缓存 网络视频 cache")
        case .input:
            if scope.vodEnabled { return keywords + " " + FL("全局老板键") }
            return FL("快捷键 键位 经典 手势 触控板")
        default:
            return keywords
        }
    }

    func keywords(for preferences: FlayerPreferences) -> String {
        keywords(for: FlayerSettingsSearchScope(preferences))
    }

    private func helpTexts(for scope: FlayerSettingsSearchScope) -> [String] {
        if self == .input && !(scope.vodEnabled && scope.bossKey) { return [] }
        return SettingsHelpText.texts(for: self)
    }

    /// The text a pane is found by: its title, keywords and moved note texts as the language in use shows them, and always also the
    /// Chinese source and the English, so a Chinese or English query finds the pane in every language.
    var searchText: String {
        func text() -> String { title + " " + keywords + " " + SettingsHelpText.texts(for: self).joined(separator: " ") }
        var languages: [FlayerL10n.Language] = []
        for language in [FlayerL10n.current, .zhHans, .en] where !languages.contains(language) { languages.append(language) }
        return languages.map { language in FlayerL10n.$override.withValue(language) { text() } }.joined(separator: " ")
    }

    func searchText(for scope: FlayerSettingsSearchScope) -> String {
        func text() -> String { title + " " + keywords(for: scope) + " " + helpTexts(for: scope).joined(separator: " ") }
        var languages: [FlayerL10n.Language] = []
        for language in [FlayerL10n.current, .zhHans, .en] where !languages.contains(language) { languages.append(language) }
        return languages.map { language in FlayerL10n.$override.withValue(language) { text() } }.joined(separator: " ")
    }

    func searchText(for preferences: FlayerPreferences) -> String {
        searchText(for: FlayerSettingsSearchScope(preferences))
    }

    /// Panes whose title, keywords or moved note texts contain every space-separated word of the query. Case, diacritics and
    /// character width do not matter ("reproduccion" finds "Reproducción").
    static func matching(_ query: String) -> [FlayerSettingsPane] {
        let words = FlayerL10n.searchKey(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return allCases }
        return allCases.filter { pane in
            let haystack = FlayerL10n.searchKey(pane.searchText)
            return words.allSatisfy(haystack.contains)
        }
    }

    /// Scope-aware sidebar matcher: excludes gated feature keywords and help texts whose sections are hidden.
    static func matching(_ query: String, scope: FlayerSettingsSearchScope) -> [FlayerSettingsPane] {
        let words = FlayerL10n.searchKey(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return allCases }
        return allCases.filter { pane in
            let haystack = FlayerL10n.searchKey(pane.searchText(for: scope))
            return words.allSatisfy(haystack.contains)
        }
    }

    /// Preference-aware sidebar matcher: excludes gated feature keywords and help texts whose switches are off.
    static func matching(_ query: String, preferences: FlayerPreferences) -> [FlayerSettingsPane] {
        matching(query, scope: FlayerSettingsSearchScope(preferences))
    }
}

/// The exact subset of preference switches that settings sidebar search depends on.
struct FlayerSettingsSearchScope: Equatable {
    var vodEnabled: Bool
    var sourceImport: Bool
    var seriesSubscriptions: Bool
    var hlsEdits: Bool
    var skipPoints: Bool
    var cinema: Bool
    var offlinePrefetch: Bool
    var subtitleSync: Bool
    var bossKey: Bool

    init(_ p: FlayerPreferences) {
        vodEnabled = p.vodEnabled
        sourceImport = p.allowsVod(.sourceImport)
        seriesSubscriptions = p.allowsVod(.seriesSubscriptions)
        hlsEdits = p.allowsVod(.hlsEdits)
        skipPoints = p.allowsVod(.skipPoints)
        cinema = p.allowsLocal(.cinema)
        offlinePrefetch = p.allowsLocal(.offlinePrefetch)
        subtitleSync = p.allowsLocal(.subtitleSync)
        bossKey = p.allowsVod(.bossKey)
    }

    /// Reconstructs the switch states needed by `VodFeatureSettingsRules.visibleRows`.
    var preferences: FlayerPreferences {
        var p = FlayerPreferences()
        p.vodEnabled = vodEnabled
        p.setVodOptIn(.sourceImport, to: sourceImport)
        p.setVodOptIn(.seriesSubscriptions, to: seriesSubscriptions)
        p.setVodOptIn(.hlsEdits, to: hlsEdits)
        p.setVodOptIn(.skipPoints, to: skipPoints)
        p.setVodOptIn(.bossKey, to: bossKey)
        p.setLocalFeature(.cinema, to: cinema)
        p.setLocalFeature(.offlinePrefetch, to: offlinePrefetch)
        p.setLocalFeature(.subtitleSync, to: subtitleSync)
        return p
    }
}

/// Observes a preferences store and publishes only when `FlayerSettingsSearchScope` changes,
/// preventing unrelated preference edits from invalidating the settings sidebar.
@MainActor
final class FlayerSettingsSearchScopeObserver: ObservableObject {
    @Published private(set) var scope: FlayerSettingsSearchScope
    private weak var store: FlayerPreferencesStore?
    private var active = false

    init(store: FlayerPreferencesStore, initialScope: FlayerSettingsSearchScope) {
        self.store = store
        self.scope = initialScope
    }

    convenience init(store: FlayerPreferencesStore) {
        self.init(store: store, initialScope: FlayerSettingsSearchScope(store.value))
        start()
    }

    func attach(to store: FlayerPreferencesStore) {
        let storeChanged = self.store !== store
        self.store = store
        let next = FlayerSettingsSearchScope(store.value)
        if next != scope { scope = next }
        if storeChanged || !active { start() }
    }

    func stop() {
        active = false
    }

    private func start() {
        active = true
        observe()
    }

    private func observe() {
        guard active, let store else { return }
        withObservationTracking {
            _ = store.value
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.active, let store = self.store else { return }
                    let next = FlayerSettingsSearchScope(store.value)
                    if next != self.scope { self.scope = next }
                    self.observe()
                }
            }
        }
    }
}

/// A page of the settings: one of the contract's panes, or 账号 and 影视 (pages of this list only, because the
/// contract's pane list is fixed). Pages other than the panes are not reachable through the command catalog's pane parameter.
enum FlayerSettingsPage: Hashable {
    case pane(FlayerSettingsPane)
    case accounts
    case vod

    /// The sidebar order: the panes in their order, 账号 right after 直播 and 影视 right after 账号.
    static let all: [FlayerSettingsPage] = FlayerSettingsPane.allCases.flatMap { pane -> [FlayerSettingsPage] in
        pane == .live ? [.pane(pane), .accounts, .vod] : [.pane(pane)]
    }

    var rawValue: String {
        switch self {
        case .pane(let pane): return pane.rawValue
        case .accounts: return "accounts"
        case .vod: return "vod"
        }
    }

    var title: String {
        switch self {
        case .pane(let pane): return pane.title
        case .accounts: return FL("账号")
        case .vod: return FL("影视")
        }
    }

    var symbol: String {
        switch self {
        case .pane(let pane): return pane.symbol
        case .accounts: return "person.crop.circle"
        case .vod: return "film.stack"
        }
    }

    var keywords: String {
        switch self {
        case .pane(let pane): return pane.keywords
        case .accounts: return FL("登录 退出登录 账号 帐号 哔哩哔哩 抖音 youtube google 谷歌 浏览器 cookie 登录状态 读取 从浏览器登录")
        case .vod: return FL("影视 片源 源 接口 苹果CMS maccms 资源站 搜索 线路 换源 换线路") + " " + FL("TVBox 导入 源列表 订阅 健康度 自动停用 选线 清晰度 码率 网络 代理 DoH User-Agent 流式 翻页 简繁 繁体 成人 分类 榜单 放送 Bangumi 热门 追更 追剧 追番 剧集更新 系统通知 检查间隔 广告 去广告 片头 片尾 片中段 跳过点 连播 下一集 倍速 Anime4K 音轨 网盘 PanSou PanSou鉴权 夸克 创作者 RSS 订阅链接 影院 货架 海报墙 整理 语音对齐 智能列表 离线 预取 推荐")
        }
    }

    func keywords(for scope: FlayerSettingsSearchScope) -> String {
        switch self {
        case .pane(let pane): return pane.keywords(for: scope)
        case .accounts: return keywords
        case .vod:
            // When 启用影视 is off, keep the page findable by 影视 / VOD / TVBox and its own master switch;
            // when on, index every row visible on the page (on or off) so exact switch titles match in every language.
            var parts: [String] = [
                FL("在侧栏显示“影视”"),
                FL("影视 片源 源 接口 苹果CMS maccms 资源站 搜索 线路 换源 换线路"),
                "TVBox",
            ]
            if scope.vodEnabled {
                parts.append(FL("推荐功能"))
                let rows = VodFeatureSettingsRules.visibleRows(scope.preferences)
                for row in rows {
                    if !row.title.isEmpty { parts.append(row.title) }
                    if let help = row.help, !help.isEmpty { parts.append(help) }
                }
                if scope.cinema {
                    parts.append(FL("货架"))
                    parts.append(FL("海报墙"))
                }
            }
            return parts.joined(separator: " ")
        }
    }

    func keywords(for preferences: FlayerPreferences) -> String {
        keywords(for: FlayerSettingsSearchScope(preferences))
    }

    /// The page's title, keywords and moved help texts in the language in use, the Chinese source and English (see `FlayerSettingsPane.searchText`).
    var searchText: String {
        switch self {
        case .pane(let pane): return pane.searchText
        case .accounts, .vod:
            var languages: [FlayerL10n.Language] = []
            for language in [FlayerL10n.current, .zhHans, .en] where !languages.contains(language) { languages.append(language) }
            return languages.map { language in
                FlayerL10n.$override.withValue(language) {
                    // The 影视 page is also found by the notes behind its info buttons (as the panes are).
                    title + " " + keywords + (self == .vod ? " " + VodSettingsHelpTexts.all.joined(separator: " ") : "")
                }
            }.joined(separator: " ")
        }
    }

    func searchText(for scope: FlayerSettingsSearchScope) -> String {
        switch self {
        case .pane(let pane): return pane.searchText(for: scope)
        case .accounts, .vod:
            var languages: [FlayerL10n.Language] = []
            for language in [FlayerL10n.current, .zhHans, .en] where !languages.contains(language) { languages.append(language) }
            return languages.map { language in
                FlayerL10n.$override.withValue(language) {
                    title + " " + keywords(for: scope)
                }
            }.joined(separator: " ")
        }
    }

    func searchText(for preferences: FlayerPreferences) -> String {
        searchText(for: FlayerSettingsSearchScope(preferences))
    }

    /// Pages whose title or keywords contain every space-separated word of the query, ignoring case, diacritics and character width.
    static func matching(_ query: String) -> [FlayerSettingsPage] {
        let words = FlayerL10n.searchKey(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return all }
        return all.filter { page in
            let haystack = FlayerL10n.searchKey(page.searchText)
            return words.allSatisfy(haystack.contains)
        }
    }

    /// Scope-aware page matcher: finds every page by the name of every visible switch (on or off) and hides absent sections.
    static func matching(_ query: String, scope: FlayerSettingsSearchScope) -> [FlayerSettingsPage] {
        let words = FlayerL10n.searchKey(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return all }
        return all.filter { page in
            let haystack = FlayerL10n.searchKey(page.searchText(for: scope))
            return words.allSatisfy(haystack.contains)
        }
    }

    /// Preference-aware page matcher: finds every page by the name of every visible switch (on or off) and hides absent sections.
    static func matching(_ query: String, preferences: FlayerPreferences) -> [FlayerSettingsPage] {
        matching(query, scope: FlayerSettingsSearchScope(preferences))
    }
}

/// The settings as they stand in the main window, over the ground of the room and over a film alike: the categories in a column of
/// words, the rows of the chosen one beside it. In a narrow window the categories are a pop-up above the rows. The search field is in
/// the window's top row (`FlayerSettingsSearchField`).
struct FlayerSettingsRoot: View {
    @Bindable var state: FlayerSettingsState
    /// Holds the categories' search-scope observer without observing it in `FlayerSettingsRoot.body`,
    /// and computes its initial scope in `init` (outside any SwiftUI `body` observation pass).
    @StateObject private var scopeBox: FlayerLocal<FlayerSettingsSearchScopeObserver>
    @Environment(\.flayerTextScale) private var textScale

    init(state: FlayerSettingsState) {
        self.state = state
        let store = state.session.attachedPreferences ?? FlayerPreferencesStore.shared
        let initial = FlayerSettingsSearchScope(store.value)
        _scopeBox = StateObject(wrappedValue: FlayerLocal(FlayerSettingsSearchScopeObserver(store: store, initialScope: initial)))
    }

    var body: some View {
        RoomPage(page: "settings", focus: .soft, scrolls: false) { frame in
            let columnWidth = FlayerSettingsSidebarMetrics.width(textScale: textScale)
            let showsColumn = FlayerSettingsLayout.showsColumn(contentWidth: frame.contentWidth, innerWidth: frame.innerWidth, columnWidth: columnWidth)
            ZStack(alignment: .topLeading) {
                // The one place of the rows. The column or the pop-up comes beside them; what was typed and scrolled to stays.
                FlayerSettingsDetail(state: state, width: frame.settingsWidth, isUnderPopup: !showsColumn)
                    .padding(.leading, showsColumn ? FlayerSettingsLayout.formLead(columnWidth: columnWidth) : 0)
                if showsColumn {
                    FlayerSettingsSidebar(state: state, scopeObserver: scopeBox.value)
                        .frame(width: columnWidth)
                        // The band of light begins left of the text's edge.
                        .padding(.leading, -RoomMetrics.beamLead)
                } else {
                    FlayerSettingsSidebar(state: state, scopeObserver: scopeBox.value, isPopup: true)
                        .padding(.top, FlayerMetrics.settingsPopupTop)
                }
            }
        }
        .onChange(of: state.search) {
            let store = state.session.attachedPreferences ?? FlayerPreferencesStore.shared
            let panes = FlayerSettingsPage.matching(state.search, scope: FlayerSettingsSearchScope(store.value))
            if let first = panes.first, !panes.contains(state.selection) { state.selection = first }
        }
    }
}

enum FlayerSettingsLayout {
    /// The categories fold into a pop-up below the width at which the window has no sidebar either, and also when a column of long names in
    /// large text would leave the rows less than `RoomFormMetrics.minimumWidth`.
    static func showsColumn(contentWidth: CGFloat, innerWidth: CGFloat, columnWidth: CGFloat) -> Bool {
        contentWidth >= FlayerMetrics.homeContentBreakpoint && innerWidth - formLead(columnWidth: columnWidth) >= RoomFormMetrics.minimumWidth
    }

    /// Where the rows begin beside the column, from the text's left edge.
    static func formLead(columnWidth: CGFloat) -> CGFloat { columnWidth - RoomMetrics.beamLead + FlayerMetrics.settingsColumnGap }

    /// Where a section goes when another window asks for it: its first row this far down the visible part, so that its heading is read too.
    static func revealAnchor(viewportHeight: CGFloat?) -> UnitPoint {
        let visible = (viewportHeight ?? 0) - RoomMetrics.pageTop - RoomFormMetrics.rowMinimum
        guard visible > 0 else { return .top }
        let heading = RoomFormMetrics.headingTop + RoomFormMetrics.headingSize + RoomFormMetrics.headingBottom + FlayerSpace.xs
        return UnitPoint(x: 0, y: min(heading / visible, 1))
    }
}

/// The search of the settings, in the place the window's search field has on the other pages.
struct FlayerSettingsSearchField: View {
    @Bindable var state: FlayerSettingsState

    var body: some View {
        FlayerField(placeholder: FL("搜索设置"), text: $state.search, style: .search, focusRequest: state.searchFocus)
            .flayerLayoutProbe("settings.search")
    }
}

private struct FlayerSettingsDetail: View {
    let state: FlayerSettingsState
    let width: CGFloat
    /// The pop-up of the categories stands above and says the title; the rows go away under it, not under the top row.
    var isUnderPopup = false

    var body: some View {
        pane(state.session)
            .formStyle(isUnderPopup
                ? RoomFormStyle(width: width, top: FlayerMetrics.settingsPopupBottom + FlayerMetrics.settingsPopupGap, fadeEnd: FlayerMetrics.settingsPopupBottom)
                : RoomFormStyle(title: state.selection.title, width: width))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .environment(\.handoffSettingsInputs, state.handoffFixture)
            .id(state.selection)
    }

    @ViewBuilder private func pane(_ session: FlayerSession) -> some View {
        switch state.selection {
        case .accounts:
            if let fixture = state.accountsFixture {
                AccountsSettingsPane(session: session, fixture: fixture.display, focus: Bindable(state).focus)
            } else {
                AccountsSettingsPane(session: session, focus: Bindable(state).focus)
            }
        case .vod:
            VodSettingsPane(session: session, fixture: state.vodFixture, settingsFixture: state.vodSettingsFixture, focus: Bindable(state).focus)
        case .pane(.general): GeneralSettingsPane(session: session)
        case .pane(.playback): PlaybackSettingsPane(session: session)
        case .pane(.engine): EngineSettingsPane(session: session)
        case .pane(.video): VideoSettingsPane(session: session)
        case .pane(.audio): AudioSettingsPane(session: session, environment: state.audioFixture)
        case .pane(.subtitles): SubtitleSettingsPane(session: session)
        case .pane(.translation): TranslationSettingsPane(session: session)
        case .pane(.live): LiveSettingsPane(session: session)
        case .pane(.library): LibrarySettingsPane(session: session)
        case .pane(.capture): CaptureSettingsPane(session: session)
        case .pane(.network): NetworkSettingsPane(session: session, cacheEnvironment: state.networkCacheFixture)
        case .pane(.input): InputSettingsPane(session: session, bossKeyFixture: state.bossKeyFixture)
        case .pane(.appearance): AppearanceSettingsPane(session: session)
        case .pane(.extensions): ExtensionsSettingsPane(session: session)
        case .pane(.advanced): AdvancedSettingsPane(session: session)
        }
    }
}

// MARK: - Shared rows

/// A row explaining that a capability is not wired in this build (never a fake toggle).
struct SettingsUnsupportedRow: View {
    let title: String
    let note: String

    var body: some View {
        LabeledContent {
            Text(FL("尚未支持")).foregroundStyle(FlayerPalette.textSecondary)
        } label: {
            Text(title)
            Text(note).settingsCaption()
        }
    }
}

struct SettingsNote: View {
    let text: String
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.roomForm) private var roomForm
    var body: some View {
        FlayerShortText(text: text, style: roomForm ? .roomNote : .cardCaption)
            .foregroundStyle(isEnabled ? FlayerPalette.textSecondary : FlayerPalette.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .roomFormRow(.note)
    }
}

private struct SettingsCaptionStyle: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.roomForm) private var roomForm

    func body(content: Content) -> some View {
        content.flayerFont(roomForm ? .roomNote : .cardCaption).foregroundStyle(isEnabled ? FlayerPalette.textSecondary : FlayerPalette.textTertiary)
    }
}

extension View {
    /// The one caption style of the settings and the utility windows: small, in the secondary text token (tertiary when disabled).
    /// A caption that is a row of its own belongs to the row above it.
    func settingsCaption() -> some View {
        modifier(SettingsCaptionStyle()).roomFormRow(.note)
    }
}

/// Slider with a numeric readout.
struct SettingsSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    var format: (Double) -> String = { FlayerL10n.decimal("%.2f", $0) }
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.roomForm) private var roomForm

    var body: some View {
        LabeledContent {
            HStack {
                slider.accessibilityLabel(title)
                // As wide as its longest reading in the text size in use, so that it neither wraps nor pushes the slider while it moves.
                ZStack(alignment: .trailing) {
                    ForEach(widestReadings, id: \.self) { Text($0).hidden() }
                    Text(format(value)).foregroundStyle(isEnabled ? FlayerPalette.textSecondary : FlayerPalette.textTertiary)
                        .flayerLayoutProbe("settings.slider.value")
                }
                .monospacedDigit()
                .lineLimit(1).fixedSize()
                .frame(minWidth: FlayerMetrics.settingsValueWidth, alignment: .trailing)
            }
            .frame(maxWidth: roomForm ? RoomFormMetrics.sliderWidth : FlayerMetrics.settingsSliderMaxWidth)
        } label: {
            Text(title).flayerDisabledLabel()
        }
    }

    private var widestReadings: [String] { Array(Set([format(range.lowerBound), format(range.upperBound)])).sorted() }

    /// The system marks every step under the track, which reads as dirt when there are fifty of them. The room has the plain track of a
    /// slider without steps, and the value is put on its step here; the arrow keys and VoiceOver move by one step as before.
    @ViewBuilder private var slider: some View {
        if let step, roomForm {
            Slider(value: Binding(get: { value }, set: { value = Self.snapped($0, range: range, step: step) }), in: range)
                .onKeyPress(keys: [.leftArrow, .downArrow, .rightArrow, .upArrow]) { press in
                    move(by: press.key == .leftArrow || press.key == .downArrow ? -step : step, step: step)
                    return .handled
                }
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: move(by: step, step: step)
                    case .decrement: move(by: -step, step: step)
                    @unknown default: break
                    }
                }
        } else if let step {
            Slider(value: $value, in: range, step: step)
        } else {
            Slider(value: $value, in: range)
        }
    }

    private func move(by change: Double, step: Double) { value = Self.snapped(value + change, range: range, step: step) }

    /// The nearest step, counted from the lower end of the range, and never outside it.
    static func snapped(_ value: Double, range: ClosedRange<Double>, step: Double) -> Double {
        guard step > 0 else { return min(max(value, range.lowerBound), range.upperBound) }
        let stepped = range.lowerBound + ((value - range.lowerBound) / step).rounded() * step
        return min(max(stepped, range.lowerBound), range.upperBound)
    }
}

/// Colour well bound to a 0xRRGGBBAA value.
struct SettingsRGBAColor: View {
    let title: String
    @Binding var rgba: UInt32
    @Environment(\.roomForm) private var roomForm

    var body: some View {
        if roomForm {
            LabeledContent(title) { well.labelsHidden() }
        } else {
            well
        }
    }

    private var well: some View {
        ColorPicker(title, selection: Binding(get: { Color(rgba: rgba) }, set: { color in
            let ns = NSColor(color).usingColorSpace(.sRGB) ?? .white
            func byte(_ v: CGFloat) -> UInt32 { UInt32(max(0, min(255, (v * 255).rounded()))) }
            rgba = byte(ns.redComponent) << 24 | byte(ns.greenComponent) << 16 | byte(ns.blueComponent) << 8 | byte(ns.alphaComponent)
        }), supportsOpacity: true)
    }
}

/// CoreAudio output devices for the device picker.
enum FlayerAudioDevices {
    struct Device: Identifiable, Hashable { let id: String; let name: String }

    static func outputs() -> [Device] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard outputChannels(id) > 0, let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName) else { return nil }
            return Device(id: uid, name: name)
        }
    }

    private static func outputChannels(_ id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
