import AppKit
import CoreAudio
import SwiftUI

/// The Flayer settings window: sidebar + search like System Settings, native grouped forms,
/// follows the system appearance.
@MainActor
final class FlayerSettingsWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: FlayerSettingsWindowController?
    private let state: FlayerSettingsState

    static func show(pane: FlayerSettingsPane? = nil, session: FlayerSession) {
        show(page: pane.map(FlayerSettingsPage.pane), session: session)
    }

    /// `focus` names one control on the page that is scrolled into view and briefly marked.
    static func show(page: FlayerSettingsPage?, focus: FlayerSettingsFocus? = nil, session: FlayerSession) {
        let controller = shared ?? FlayerSettingsWindowController(session: session)
        shared = controller
        if let page { controller.state.selection = page }
        controller.state.focus = focus
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private init(session: FlayerSession) {
        state = FlayerSettingsState(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 620),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = FL("Flayer 设置")
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 720, height: 480)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("FlayerSettingsWindow")
        window.contentView = NSHostingView(rootView: FlayerSettingsRoot(state: state).flayerHostedRoot())
        if !window.setFrameUsingName("FlayerSettingsWindow") { window.center() }
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor
@Observable
final class FlayerSettingsState {
    let session: FlayerSession
    var selection: FlayerSettingsPage = .pane(.general) { didSet { FlayerUITestSupport.recordSettings(selection.rawValue) } }
    var search = ""
    /// A control the pane should bring into view and mark once (it is cleared by the pane that handled it).
    var focus: FlayerSettingsFocus?
    /// Snapshots only: stand-ins for the accounts pane's stores and for the system's browser registry.
    @ObservationIgnored var accountsFixture: AccountsPaneFixture?
    /// Snapshots only: stand-ins for the audio pane's surround state and remembered devices (no real output device is read).
    @ObservationIgnored var audioFixture: AudioSettingsEnvironment?
    /// Snapshots only: stand-in for the network cache section's usage provider (no real cache folder is read).
    @ObservationIgnored var networkCacheFixture: RemoteCacheSettingsEnvironment?
    init(session: FlayerSession) { self.session = session }
}

/// A single control inside a settings page that another window can point to.
enum FlayerSettingsFocus: Hashable {
    /// Scroll Settings › Accounts to its 从浏览器登录 section.
    case browserSignIn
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
        case .subtitles: return FL("字体 文字 颜色 描边 阴影 背景 边距 位置 样式 ass 自动选择 首选语言 3d 字幕 立体字幕 在线字幕 opensubtitles")
        case .translation: return FL("deeplx apple 翻译 双语 排版 词汇表 术语表 令牌 token")
        case .live: return FL("画质 清晰度 网页视频 youtube 线路 弹幕 字号 密度 屏蔽 屏蔽词 正则 弹幕文件 xml ass 不透明度 登录 浏览器 直播间 cookie 解析 组件 ffmpeg yt-dlp streamlink 版本 deno 检查更新 回退")
        case .library: return FL("历史 缓存 缩略图 播放列表 样式 简索 搜索") + " " + FL("手动归类 归类 剧场版 特别篇")
        case .capture: return FL("截图 录制 格式 文件夹 剪贴板")
        case .network: return FL("代理 http user-agent 连接") + " " + FL("缓存 网络视频 cache")
        case .input: return FL("快捷键 键位 经典 手势 触控板")
        case .appearance: return FL("osd 自动隐藏 进度条 缩略图 透明度 置顶 光标 窗口 信息 文字大小 字号 界面字体 键盘导航 焦点 tab 辅助功能")
        case .extensions: return FL("在线字幕 opensubtitles whisper ai 字幕识别 语音识别 弹弹play 弹幕 识别")
        case .advanced: return FL("设置文件 导出 导入 重置 诊断 日志 配置")
        }
    }

    /// The text a pane is found by: its title, keywords and moved note texts as the language in use shows them, and always also the
    /// Chinese source and the English, so a Chinese or English query finds the pane in every language.
    var searchText: String {
        func text() -> String { title + " " + keywords + " " + SettingsHelpText.texts(for: self).joined(separator: " ") }
        var languages: [FlayerL10n.Language] = []
        for language in [FlayerL10n.current, .zhHans, .en] where !languages.contains(language) { languages.append(language) }
        return languages.map { language in FlayerL10n.$override.withValue(language) { text() } }.joined(separator: " ")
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
}

/// A page of the settings sidebar: one of the contract's panes, or 账号 (a page of this window only, because the
/// contract's pane list is fixed). Pages other than the panes are not reachable through the command catalog's pane parameter.
enum FlayerSettingsPage: Hashable {
    case pane(FlayerSettingsPane)
    case accounts

    /// The sidebar order: the panes in their order, 账号 right after 直播.
    static let all: [FlayerSettingsPage] = FlayerSettingsPane.allCases.flatMap { pane -> [FlayerSettingsPage] in
        pane == .live ? [.pane(pane), .accounts] : [.pane(pane)]
    }

    var rawValue: String {
        switch self {
        case .pane(let pane): return pane.rawValue
        case .accounts: return "accounts"
        }
    }

    var title: String {
        switch self {
        case .pane(let pane): return pane.title
        case .accounts: return FL("账号")
        }
    }

    var symbol: String {
        switch self {
        case .pane(let pane): return pane.symbol
        case .accounts: return "person.crop.circle"
        }
    }

    var keywords: String {
        switch self {
        case .pane(let pane): return pane.keywords
        case .accounts: return FL("登录 退出登录 账号 帐号 哔哩哔哩 抖音 youtube google 谷歌 浏览器 cookie 登录状态 读取 从浏览器登录")
        }
    }

    /// The page's title, keywords and moved help texts in the language in use, the Chinese source and English (see `FlayerSettingsPane.searchText`).
    var searchText: String {
        switch self {
        case .pane(let pane): return pane.searchText
        case .accounts:
            var languages: [FlayerL10n.Language] = []
            for language in [FlayerL10n.current, .zhHans, .en] where !languages.contains(language) { languages.append(language) }
            return languages.map { language in FlayerL10n.$override.withValue(language) { title + " " + keywords } }.joined(separator: " ")
        }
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
}

struct FlayerSettingsRoot: View {
    @Bindable var state: FlayerSettingsState

    private var panes: [FlayerSettingsPage] { FlayerSettingsPage.matching(state.search) }
    /// The sidebar is as wide as its widest entry in the language in use (G6).
    private let sidebarWidths = FlayerSettingsSidebarMetrics.current

    // The sidebar is always shown: the visibility is a constant, so neither the toolbar nor a drag can collapse it.
    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            FlayerSettingsSidebar(state: state)
                .background(FlayerSidebarBackground())
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: sidebarWidths.min, ideal: sidebarWidths.ideal, max: sidebarWidths.max)
        } detail: {
            FlayerSettingsDetail(state: state)
                // The pane's title is drawn by the pane itself; the window keeps it as its (accessible) title.
                .navigationTitle(state.selection.title)
                .toolbar(removing: .title)
                .toolbar(removing: .sidebarToggle)
        }
        .tint(FlayerPalette.accent)
        .onChange(of: state.search) {
            if let first = panes.first, !panes.contains(state.selection) { state.selection = first }
        }
    }
}

private struct FlayerSettingsDetail: View {
    let state: FlayerSettingsState

    var body: some View {
        let session = state.session
        VStack(alignment: .leading, spacing: 0) {
            Text(state.selection.title)
                .flayerFont(.sectionTitle)
                .foregroundStyle(FlayerPalette.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, FlayerMetrics.settingsPaneInset)
                .padding(.top, FlayerMetrics.settingsPaneTitleTop)
                .padding(.bottom, FlayerMetrics.settingsPaneTitleBottom)
            pane(session)
                .formStyle(.grouped)
                .toggleStyle(SettingsSwitchToggleStyle())
        }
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
        case .pane(.input): InputSettingsPane(session: session)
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
    var body: some View {
        FlayerShortText(text: text, style: .cardCaption)
            .foregroundStyle(isEnabled ? FlayerPalette.textSecondary : FlayerPalette.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SettingsCaptionStyle: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content.flayerFont(.cardCaption).foregroundStyle(isEnabled ? FlayerPalette.textSecondary : FlayerPalette.textTertiary)
    }
}

extension View {
    /// The one caption style of the settings window and the utility windows: small, in the secondary text token (tertiary when disabled).
    func settingsCaption() -> some View {
        modifier(SettingsCaptionStyle())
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

    var body: some View {
        LabeledContent {
            HStack {
                if let step { Slider(value: $value, in: range, step: step) } else { Slider(value: $value, in: range) }
                Text(format(value)).monospacedDigit()
                    .foregroundStyle(isEnabled ? FlayerPalette.textSecondary : FlayerPalette.textTertiary)
                    .frame(width: FlayerMetrics.settingsValueWidth, alignment: .trailing)
            }
            .frame(maxWidth: FlayerMetrics.settingsSliderMaxWidth)
        } label: {
            Text(title).flayerDisabledLabel()
        }
    }
}

/// Colour well bound to a 0xRRGGBBAA value.
struct SettingsRGBAColor: View {
    let title: String
    @Binding var rgba: UInt32

    var body: some View {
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
