import SwiftUI

// Settings sections for the "…设置" catalog commands whose options live in the
// command services (3D, resolution, margins, aspect, image processing,
// visualization, seamless playback, quick search, online subtitles). Every
// control writes the service preference and applies it to the running engine.

/// FlayerVideoCommandService is not observable; a local revision redraws after writes.
@MainActor private final class VideoSettingsRevision: ObservableObject {
    @Published var value = 0
}

private extension FlayerVideoCommandService {
    func binding<T>(_ key: WritableKeyPath<Preferences, T>, revision: VideoSettingsRevision,
                    apply: @escaping @MainActor (FlayerVideoCommandService) async throws -> Void) -> Binding<T> {
        // `changes` also follows menu and shortcut changes made while Settings is open.
        Binding(get: { _ = revision.value; _ = self.changes.count; return self.preferences[keyPath: key] },
                set: { value in
                    self.update { $0[keyPath: key] = value }
                    revision.value &+= 1
                    Task { @MainActor in try? await apply(self) }
                })
    }
}

enum FlayerStereoNames {
    /// Labels for FlayerVideoCommandService.stereoOutputs, in the same order.
    static let outputs = [FL("左右并排（左眼在前）"), FL("上下排列（左眼在前）"), FL("仅左眼"), FL("仅右眼"), FL("隔行交错"), FL("隔列交错"),
                          FL("红青立体（灰度）"), FL("红青立体（半彩色）"), FL("红青立体（彩色）"), FL("红青立体（Dubois）"),
                          FL("绿品立体（灰度）"), FL("绿品立体（半彩色）"), FL("绿品立体（彩色）"), FL("绿品立体（Dubois）"),
                          FL("黄蓝立体（灰度）"), FL("黄蓝立体（半彩色）"), FL("黄蓝立体（彩色）"), FL("黄蓝立体（Dubois）"),
                          FL("红蓝立体（灰度）"), FL("红绿立体（灰度）"), FL("逐帧交替")]
    static let imageFilters: [String: String] = [
        "soften": FL("柔化"), "autoLevel": FL("自动色阶"), "levels": FL("色阶扩展"), "deblock": FL("去块效应"), "gradualDenoise": FL("渐进降噪"),
        "temporalDenoise": FL("时域降噪"), "offset": FL("画面偏移"), "warpSharp": FL("边缘锐化"), "frameDouble": FL("倍帧"),
    ]
}

/// 视频输出、3D、分辨率、屏幕边距、宽高比与图像处理 (视频 pane).
struct VideoCommandSettingsSections: View {
    let video: FlayerVideoCommandService
    @StateObject private var revision = VideoSettingsRevision()

    var body: some View {
        let _ = video.changes.count
        Section(FL("视频输出与宽高比")) {
            FlayerArrangementGroup {
                SettingsPickerRow(title: FL("输出设备"), selection: video.binding(\.outputDevice, revision: revision) { try await $0.applyAspect() }, items: [
                    (FlayerVideoCommandService.OutputDevice.auto, FL("自动")),
                    (FlayerVideoCommandService.OutputDevice.monitor, FL("电脑显示器")),
                    (FlayerVideoCommandService.OutputDevice.tv43, FL("4:3 电视")),
                    (FlayerVideoCommandService.OutputDevice.tv169, FL("16:9 电视")),
                ])
                Toggle(FL("保持画面宽高比"), isOn: video.binding(\.keepAspect, revision: revision) { try await $0.applyAspect() })
                Toggle(FL("调整窗口时保持宽高比"), isOn: video.binding(\.keepAspectWindow, revision: revision) { try await $0.applyAspect() })
                SettingsPickerRow(title: FL("按宽高比自动旋转"), selection: video.binding(\.autoRotate, revision: revision) { try $0.applyAutoRotate() }, items: [
                    (FlayerVideoCommandService.AutoRotate.none, FL("不旋转")),
                    (FlayerVideoCommandService.AutoRotate.quarter, FL("竖屏视频顺时针 90°")),
                    (FlayerVideoCommandService.AutoRotate.threeQuarter, FL("竖屏视频逆时针 90°")),
                ])
            }
        }
        Section(FL("分辨率与图像缩放")) {
            SettingsPickerRow(title: FL("调整分辨率"), selection: video.binding(\.resize, revision: revision) { try await $0.applyResize() }, items: [
                (FlayerVideoCommandService.Resize.none, FL("不调整")),
                (FlayerVideoCommandService.Resize.below, FL("低于目标时放大")),
                (FlayerVideoCommandService.Resize.above, FL("高于目标时缩小")),
                (FlayerVideoCommandService.Resize.always, FL("始终缩放到目标")),
            ])
            HStack {
                SettingsStepperRow(title: FL("目标宽度"),
                                   value: Binding(get: { _ = revision.value; return video.preferences.resizeTarget[0] },
                                                  set: { v in video.update { $0.resizeTarget[0] = v }; revision.value &+= 1; Task { try? await video.applyResize() } }),
                                   range: 160...7680, step: 16, displayValue: "\(video.preferences.resizeTarget[0])")
                SettingsStepperRow(title: FL("目标高度"),
                                   value: Binding(get: { _ = revision.value; return video.preferences.resizeTarget[1] },
                                                  set: { v in video.update { $0.resizeTarget[1] = v }; revision.value &+= 1; Task { try? await video.applyResize() } }),
                                   range: 90...4320, step: 16, displayValue: "\(video.preferences.resizeTarget[1])")
            }
            .disabled(video.preferences.resize == .none)
        }
        Section(FL("屏幕边距")) {
            // E3: four whole keys, each translated as a phrase ("Marge supérieure"), not "%@边距" composed with 上/左/下/右.
            // The bottom title uses the context form because the plain 下边距 is a catalog (command title) key.
            ForEach(Array([FL("上边距"), FL("左边距"), FL("下边距", context: "slider"), FL("右边距")].enumerated()), id: \.offset) { index, title in
                SettingsSlider(title: title, value: Binding(get: { _ = revision.value; return video.preferences.screenMargins[index] },
                                                                set: { v in video.update { $0.screenMargins[index] = v }; revision.value &+= 1; Task { try? await video.applyMargins() } }),
                               range: 0...0.3, step: 0.01) { FlayerL10n.percent($0) }
            }
            Toggle(FL("仅在全屏时使用边距"), isOn: video.binding(\.screenMarginsFullscreenOnly, revision: revision) { try await $0.applyMargins() })
            Toggle(FL("文字字幕保持在画面内"), isOn: video.binding(\.textSubtitlesInside, revision: revision) { try await $0.applyMargins() })
            Toggle(FL("图形字幕可显示到黑边"), isOn: video.binding(\.bitmapSubtitlesOutside, revision: revision) { try await $0.applyMargins() })
        }
        Section(FL("3D 视频输出")) {
            FlayerArrangementGroup {
                SettingsPickerRow(title: FL("3D 模式"), selection: video.binding(\.stereoMode, revision: revision) { try await $0.applyStereo() }, items: [
                    (FlayerVideoCommandService.StereoMode.off, FL("关闭")),
                    (FlayerVideoCommandService.StereoMode.always, FL("始终开启")),
                    (FlayerVideoCommandService.StereoMode.auto, FL("按文件名自动识别")),
                ])
                SettingsPickerRow(title: FL("片源格式"), selection: video.binding(\.stereoInput, revision: revision) { try await $0.applyStereo() }, items: [
                    (FlayerVideoCommandService.StereoInput.sbs, FL("左右并排")),
                    (FlayerVideoCommandService.StereoInput.tab, FL("上下排列")),
                    (FlayerVideoCommandService.StereoInput.flat, FL("2D（不转换）")),
                ])
                SettingsPickerRow(title: FL("输出方式"), selection: video.binding(\.stereoOutput, revision: revision) { try await $0.applyStereo() },
                                  items: FlayerStereoNames.outputs.enumerated().map { ($0.offset, $0.element) })
                Toggle(FL("左右眼互换"), isOn: video.binding(\.stereoSwap, revision: revision) { try await $0.applyStereo() })
                Toggle(FL("全分辨率片源"), isOn: video.binding(\.stereoFullResolution, revision: revision) { try await $0.applyStereo() })
            }
            Section(FL("图像处理")) {
                SettingsPickerRow(title: FL("启用条件"), selection: video.binding(\.imageGate, revision: revision) { try await $0.applyImageFilters() }, items: [
                    (FlayerVideoCommandService.ImageGate.always, FL("始终")),
                    (FlayerVideoCommandService.ImageGate.conditional, FL("仅低分辨率片源")),
                    (FlayerVideoCommandService.ImageGate.never, FL("从不")),
                ])
            }
            ForEach(FlayerVideoCommandService.imageFilterOrder, id: \.self) { name in
                Toggle(FlayerStereoNames.imageFilters[name] ?? name, isOn: Binding(
                    get: { _ = revision.value; return video.preferences.imageFilters.contains(name) },
                    set: { on in
                        video.update { p in
                            p.imageFilters.removeAll { $0 == name }
                            if on { p.imageFilters.append(name) }
                            p.imageFilters.sort { (FlayerVideoCommandService.imageFilterOrder.firstIndex(of: $0) ?? 0) < (FlayerVideoCommandService.imageFilterOrder.firstIndex(of: $1) ?? 0) }
                        }
                        revision.value &+= 1
                        Task { try? await video.applyImageFilters() }
                    }))
            }
        }
    }
}

/// 3D 字幕 (字幕 pane).
struct StereoSubtitleSettingsSection: View {
    let video: FlayerVideoCommandService
    @StateObject private var revision = VideoSettingsRevision()

    var body: some View {
        let _ = video.changes.count
        Section(FL("3D 字幕")) {
            SettingsPickerRow(title: FL("3D 字幕"), selection: video.binding(\.subtitleStereo, revision: revision) { try await $0.applyStereo() }, items: [
                (FlayerVideoCommandService.SubtitleStereo.off, FL("关闭")),
                (FlayerVideoCommandService.SubtitleStereo.sbs, FL("左右并排")),
                (FlayerVideoCommandService.SubtitleStereo.tab, FL("上下排列")),
            ])
            Toggle(FL("按文件名自动识别"), isOn: video.binding(\.subtitleStereoFromFileName, revision: revision) { try await $0.applyStereo() })
            SettingsStepperRow(title: FL("字幕深度"), value: video.binding(\.subtitleDepth, revision: revision) { try await $0.applyStereo() },
                               range: -40...40, step: 1, displayValue: "\(video.preferences.subtitleDepth) px")
        }
    }
}

/// 特效字幕 (字幕 pane): the ASS animation switch shared with the menu, and secondary subtitle styling.
struct SubtitleRenderingSettingsSection: View {
    let media: FlayerMediaCommandService
    @StateObject private var revision = VideoSettingsRevision()

    var body: some View {
        Section {
            Toggle(FL("开启 ASS/SSA 动态字幕"), isOn: binding(\.assAnimations, default: true))
            Toggle(FL("副字幕保留 ASS 样式"), isOn: binding(\.secondaryASSStyles, default: false))
        } header: {
            Text(FL("特效字幕"))
        } footer: {
            SettingsSectionFooter(id: "subtitles.ass") { SettingsNote(text: FL("关闭动态字幕时只显示 ASS/SSA 的文字。副字幕默认按纯文本显示，以免其定位与主字幕重叠。")) }
        }
    }

    private func binding(_ key: WritableKeyPath<FlayerMediaCommandService.Preferences, Bool?>, default fallback: Bool) -> Binding<Bool> {
        Binding(get: { _ = revision.value; return media.preferences[keyPath: key] ?? fallback },
                set: { on in
                    media.update { $0[keyPath: key] = on }
                    revision.value &+= 1
                    Task { @MainActor in try? await media.applyASSOverride() }
                })
    }
}

/// 可视化 (音频 pane).
struct VisualizationSettingsSection: View {
    let video: FlayerVideoCommandService
    @StateObject private var revision = VideoSettingsRevision()

    var body: some View {
        let _ = video.changes.count
        Section {
            Toggle(FL("显示音频频谱可视化"), isOn: video.binding(\.visualization, revision: revision) { try await $0.applyVisualization() })
            Toggle(FL("显示专辑封面"), isOn: video.binding(\.albumArt, revision: revision) { try await $0.applyVisualization() })
        } header: {
            Text(FL("纯音频画面"))
        } footer: {
            SettingsSectionFooter(id: "audio.visualization") { SettingsNote(text: FL("只在播放纯音频文件时生效；可视化优先于封面。")) }
        }
    }
}

/// 无缝播放 and playlist storage (播放 pane).
struct SeamlessPlaybackSettingsSection: View {
    let session: FlayerSession
    let system: FlayerSystemCommandService
    @ObservedObject var playlist: PlaylistStore

    var body: some View {
        Section(FL("无缝播放与播放列表")) {
            SettingsPickerRow(label: FL("无缝播放"), selection: Binding(get: { system.preferences.seamless }, set: { mode in
                Task { @MainActor in try? await system.setSeamless(mode) }
            }), items: [
                (FlayerSystemCommandService.Seamless.none, FL("不使用（推荐）")),
                (FlayerSystemCommandService.Seamless.preload, FL("预读下一个文件")),
                (FlayerSystemCommandService.Seamless.combine, FL("合并播放列表中的本地文件")),
            ]) {
                SettingsHelpLabel(FL("无缝播放"), help: SettingsHelpText.seamless)
            }
            Toggle(FL("自动保存播放列表"), isOn: Binding(get: { playlist.autosaveEnabled }, set: { playlist.autosaveEnabled = $0 }))
            Toggle(FL("A-B 区间列表保存在媒体文件旁"), isOn: Binding(get: { system.preferences.abListInFolder }, set: { v in system.update { $0.abListInFolder = v } }))
        }
    }
}

/// 简索 (媒体库 pane).
struct QuickSearchSettingsSection: View {
    @Bindable var ui: FlayerUIState

    var body: some View {
        Section(FL("简索")) {
            Toggle(FL("显示左侧分类栏"), isOn: $ui.options.quickSearchLeftPane)
            Toggle(FL("显示右侧详情栏"), isOn: $ui.options.quickSearchRightPane)
            Toggle(FL("显示预览"), isOn: $ui.options.quickSearchPreview)
            Toggle(FL("使用大图标"), isOn: $ui.options.quickSearchLargeItems)
        }
    }
}

/// The pure rules of the OpenSubtitles account rows in 设置 › 字幕.
enum OnlineSubtitleLoginRules {
    /// Keep severity with the message instead of inferring it from translated words or the current token.
    struct Note {
        let text: String
        var isWarning = false
        var warningColor: Color? { isWarning ? FlayerPalette.warning : nil }
    }

    /// Whether the key and account rows are drawn (and the keychain read). The GUI acceptance mode shows a note instead; a snapshot
    /// draws the rows from its own state.
    static func showsAccountRows(isolated: Bool, isSnapshot: Bool) -> Bool { !isolated || isSnapshot }

    /// 登录 is available when both fields have content (the name without its surrounding blanks) and nothing is in progress.
    static func canSignIn(username: String, password: String, busy: Bool) -> Bool {
        !busy && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
    }

    /// The note after a failed sign-in; nil for a sign-in that was superseded (`CancellationError`), which is not a wrong password.
    static func signInFailure(_ error: Error) -> String? {
        if error is CancellationError { return nil }
        return FL("登录失败：\(error.localizedDescription)")
    }

    /// The note after a sign-out. `error` is what `logout()` threw (nil when it returned) and `tokenStillSaved` is what the keychain
    /// says afterwards: a token that is gone was cleared here whatever the server did; one that is still there, or a keychain that
    /// cannot be read or written, is a failure and never reads as cleared. nil when there is nothing to say (superseded).
    static func signOutNote(error: Error?, tokenStillSaved: Bool) -> String? {
        guard let error else { return tokenStillSaved ? nil : FL("已清除本机的登录令牌") }
        if error is CancellationError { return nil }
        let keychainFailed = (error as? OpenSubtitlesRESTError) == .credentialUnavailable
        if tokenStillSaved || keychainFailed { return FL("退出登录失败：\(error.localizedDescription)") }
        return FL("已清除本机的登录令牌，但 OpenSubtitles 端的退出没有完成。")
    }
}

/// What the account rows call: sign in and out with the client, and ask the keychain whether a token is saved.
@MainActor struct OnlineSubtitleLoginServices {
    var signIn: (String, String) async throws -> Void
    var signOut: () async throws -> Void
    var hasToken: () -> Bool

    /// The real client and keychain slot; nothing of either is touched until a row is used.
    static let live = OnlineSubtitleLoginServices(
        signIn: { try await OpenSubtitlesRESTClient().login(username: $0, password: $1) },
        signOut: { try await OpenSubtitlesRESTClient().logout() },
        hasToken: {
            guard !ArtworkOnlineEnvironment.isIsolated else { return false }
            return (try? OpenSubtitlesRESTClient().hasLoginToken) ?? false
        })
}

/// The view needs presence and an explicit save/remove operation, never the resolved key.
@MainActor struct OnlineSubtitleSettingsKeyServices {
    var status: () -> OpenSubtitlesKeyStatus
    var save: (String?) throws -> Void

    static let live = Self(
        status: { (try? OpenSubtitlesRESTClient().keyStatus) ?? .init(source: nil, hasSavedKey: false) },
        save: { try OpenSubtitlesRESTClient().saveAPIKey($0) })

    /// Packaging writes this resource only after validating both application keys. Membership is a build marker:
    /// the UI does not open the resource or touch the keychain to classify the build. Live state uses `status`.
    static let isBundledBuild = Bundle.main.url(forResource: MetadataKeyLookup.bundleResourceName,
                                               withExtension: MetadataKeyLookup.bundleResourceExtension) != nil
}

/// What a render fixture shows in the account rows (nothing is read from the keychain).
struct OnlineSubtitleLoginSnapshot {
    enum Progress { case idle, signingIn, signingOut }
    var hasKey = true
    var hasToken = false
    var username = ""
    var progress = Progress.idle
    var status: String?
    var statusIsWarning = false
    var keySource: MetadataKeyOrigin?
    var hasSavedKey: Bool?

    var keyStatus: OpenSubtitlesKeyStatus {
        let source = keySource ?? (hasKey ? .saved : nil)
        return .init(source: source, hasSavedKey: hasSavedKey ?? (source == .saved))
    }
}

@MainActor final class OnlineSubtitleSettingsKeys: ObservableObject {
    @Published var draft = ""
    @Published private(set) var status: OpenSubtitlesKeyStatus
    @Published private(set) var note: OnlineSubtitleLoginRules.Note?
    var notice: String? { note?.text }
    let isolated: Bool
    let isSnapshot: Bool
    private let services: OnlineSubtitleSettingsKeyServices

    init(services: OnlineSubtitleSettingsKeyServices, snapshot: OnlineSubtitleLoginSnapshot?,
         isolated: Bool, bundledBuild: Bool) {
        self.services = services; self.isolated = isolated; isSnapshot = snapshot != nil
        status = snapshot?.keyStatus ?? .init(source: bundledBuild ? .builtIn : nil, hasSavedKey: false)
    }

    var isBundled: Bool { status.source == .builtIn }
    var readsCredentials: Bool { !isolated && !isSnapshot }

    func refresh() {
        guard readsCredentials else { return }
        let current = services.status()
        if status.hasSavedKey != current.hasSavedKey && note?.isWarning == false { note = nil }
        status = current
    }

    /// No editable key in a bundled build. Only an already-saved fallback gets a removal action.
    var removeOldKey: (() -> Void)? {
        guard isBundled, status.hasSavedKey else { return nil }
        return { [weak self] in
            guard let self, self.isBundled, self.status.hasSavedKey else { return }
            self.save(nil)
        }
    }

    func save(_ value: String?) {
        guard readsCredentials, !isBundled || value == nil else { return }
        do {
            try services.save(value)
            draft = ""
            refresh()
            note = .init(text: value == nil ? FL("已移除 API Key") : FL("API Key 已保存到钥匙串"))
        } catch { note = .init(text: FL("保存失败：\(error.localizedDescription)"), isWarning: true) }
    }
}

/// The state and the actions of the OpenSubtitles account rows. The password lives in `password` and in the one call that uses it; it is
/// emptied the moment 登录 is pressed and is never written, logged or shown.
@MainActor
final class OnlineSubtitleLoginController: ObservableObject {
    enum Progress: Equatable { case idle, signingIn, signingOut }

    @Published var username = ""
    @Published var password = ""
    @Published private(set) var hasToken = false
    @Published private(set) var progress = Progress.idle
    @Published private(set) var note: OnlineSubtitleLoginRules.Note?
    var status: String? { note?.text }
    private let services: OnlineSubtitleLoginServices
    /// The running sign-in or sign-out (read by the tests, which wait for it).
    private(set) var task: Task<Void, Never>?

    init(services: OnlineSubtitleLoginServices? = nil, snapshot: OnlineSubtitleLoginSnapshot? = nil) {
        self.services = services ?? .live
        guard let snapshot else { return }
        hasToken = snapshot.hasToken; username = snapshot.username
        note = snapshot.status.map { .init(text: $0, isWarning: snapshot.statusIsWarning) }
        progress = switch snapshot.progress { case .idle: .idle; case .signingIn: .signingIn; case .signingOut: .signingOut }
    }

    var busy: Bool { progress != .idle }
    var canSignIn: Bool { OnlineSubtitleLoginRules.canSignIn(username: username, password: password, busy: busy) }

    /// Reads whether a token is saved (when the row appears and after every action).
    func refresh() {
        let current = services.hasToken()
        if hasToken && !current && note?.isWarning == false { note = nil }
        hasToken = current
    }

    func signIn() {
        guard canSignIn else { return }
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines), secret = password
        password = ""
        progress = .signingIn; note = nil
        task = Task { @MainActor in
            do {
                try await services.signIn(name, secret)
                refresh()
                username = ""
                note = .init(text: FL("登录令牌已保存到钥匙串"))
            } catch {
                refresh()
                note = OnlineSubtitleLoginRules.signInFailure(error).map { .init(text: $0, isWarning: true) }
            }
            progress = .idle
            task = nil
        }
    }

    func signOut() {
        guard !busy, hasToken else { return }
        progress = .signingOut; note = nil
        task = Task { @MainActor in
            var failure: Error?
            do { try await services.signOut() } catch { failure = error }
            refresh()
            note = OnlineSubtitleLoginRules.signOutNote(error: failure, tokenStillSaved: hasToken)
                .map { .init(text: $0, isWarning: failure != nil) }
            progress = .idle
            task = nil
        }
    }

    /// The window closed: the task stops listening (a request already sent is not taken back).
    func cancel() { task?.cancel(); task = nil }
}

/// 在线字幕搜索 (字幕 pane): the OpenSubtitles key and login token live in the keychain, never in preferences.
struct OnlineSubtitleSettingsSection: View {
    @StateObject private var keys: OnlineSubtitleSettingsKeys
    @StateObject private var login: OnlineSubtitleLoginController
    private let windowNotifications: NotificationCenter
    @FocusState private var focus: Field?
    private enum Field { case username, password }

    /// A snapshot shows the saved-key state and the given account state; no keychain is read.
    init(snapshot: OnlineSubtitleLoginSnapshot? = nil, services: OnlineSubtitleLoginServices? = nil,
         keyServices: OnlineSubtitleSettingsKeyServices? = nil,
         isolated: Bool = ArtworkOnlineEnvironment.isIsolated,
         bundledSubtitleKey: Bool? = nil,
         windowNotifications: NotificationCenter = .default) {
        self.windowNotifications = windowNotifications
        _login = StateObject(wrappedValue: OnlineSubtitleLoginController(services: services, snapshot: snapshot))
        _keys = StateObject(wrappedValue: OnlineSubtitleSettingsKeys(
            services: keyServices ?? .live, snapshot: snapshot, isolated: isolated,
            bundledBuild: bundledSubtitleKey ?? (snapshot == nil && OnlineSubtitleSettingsKeyServices.isBundledBuild)))
    }

    var body: some View {
        Section {
            if !OnlineSubtitleLoginRules.showsAccountRows(isolated: keys.isolated, isSnapshot: keys.isSnapshot) {
                if !keys.isBundled {
                    SettingsUnsupportedRow(title: "API Key", note: FL("GUI 隔离验收不读取或写入真实服务凭据"))
                        .flayerLayoutProbe("osub.settings.keyPlaceholder")
                }
                SettingsUnsupportedRow(title: FL("OpenSubtitles 账号（可选）"), note: FL("GUI 隔离验收不读取或写入真实服务凭据"))
                    .flayerLayoutProbe("osub.settings.accountPlaceholder")
            } else {
                if keys.isBundled {
                    if let remove = keys.removeOldKey {
                        FlayerSettingsActionRow(title: FL("以前保存的 API Key"), subtitle: FL("这个版本自带密钥，不会使用它。")) {
                            SettingsButton(FL("移除"), action: remove)
                        }
                        .flayerLayoutProbe("osub.settings.oldKeyRemove")
                    }
                } else {
                    let keyState = keys.status.hasSavedKey ? FL("已保存在钥匙串") : FL("未设置")
                    LabeledContent("API Key", value: keyState)
                        .flayerLayoutProbe("osub.settings.keyState:\(keyState)")
                    LabeledContent("API Key") {
                        HStack {
                            SecureField("API Key", text: $keys.draft, prompt: Text(verbatim: FL("在 opensubtitles.com 免费申请后粘贴")))
                                .labelsHidden()
                                .accessibilityLabel("API Key")
                                .roomFormField()
                                .multilineTextAlignment(.leading)
                                .flayerLayoutProbe("osub.settings.keyInput")
                            SettingsButton(FL("保存")) { keys.save(keys.draft) }.disabled(keys.draft.isEmpty)
                                .flayerLayoutProbe("osub.settings.keySave")
                            if keys.status.hasSavedKey {
                                SettingsButton(FL("移除")) { keys.save(nil) }
                                    .flayerLayoutProbe("osub.settings.keyRemove")
                            }
                        }
                    }
                }
                if let note = keys.note { statusNote(note, scope: "key") }
                if login.hasToken {
                    accountWithSignOut.flayerLayoutProbe("osub.settings.signedIn")
                } else {
                    LabeledContent(FL("OpenSubtitles 账号（可选）"), value: FL("未设置"))
                        .flayerLayoutProbe("osub.settings.signedOut")
                    LabeledContent(FL("用户名")) {
                        TextField(FL("用户名"), text: $login.username, prompt: Text(verbatim: FL("用户名")))
                            .labelsHidden()
                            .roomFormField()
                            .multilineTextAlignment(.leading)
                            .autocorrectionDisabled()
                            .disabled(login.busy)
                            .focused($focus, equals: .username)
                            .onSubmit { focus = .password }
                            .accessibilityLabel(FL("用户名"))
                            .flayerLayoutProbe("osub.settings.usernameInput")
                    }
                    LabeledContent(FL("密码")) {
                        HStack(spacing: FlayerSpace.sm) {
                            SecureField(FL("密码"), text: $login.password, prompt: Text(verbatim: FL("密码")))
                                .labelsHidden()
                                .roomFormField()
                                .multilineTextAlignment(.leading)
                                .disabled(login.busy)
                                .focused($focus, equals: .password)
                                .onSubmit { login.signIn() }
                                .accessibilityLabel(FL("密码"))
                                .flayerLayoutProbe("osub.settings.passwordInput")
                            if login.progress == .signingIn {
                                ProgressView().controlSize(.small).accessibilityHidden(true)
                                Text(FL("正在登录…")).settingsCaption()
                            } else {
                                SettingsButton(FL("登录")) { login.signIn() }.disabled(!login.canSignIn)
                                    .flayerLayoutProbe("osub.settings.signIn")
                            }
                        }
                    }
                }
                if let note = login.note { statusNote(note, scope: "login") }
            }
            OpenSubtitlesAttribution().flayerLayoutProbe("osub.settings.attribution")
        } header: {
            Text(FL("在线字幕搜索（OpenSubtitles）"))
        } footer: {
            SettingsSectionFooter(id: "subtitles.online") {
                if OnlineSubtitleLoginRules.showsAccountRows(isolated: keys.isolated, isSnapshot: keys.isSnapshot) {
                    SettingsNote(text: FL("登录后，Flayer 只在钥匙串里保存 OpenSubtitles 签发的登录令牌，不保存密码。令牌用于按账号计算下载额度，可以不登录；令牌过期后会提示重新登录。"))
                }
                SettingsNote(text: FL("本地文件按文件指纹和文件名搜索，指纹匹配的结果排在前面；网盘和在线影视只按片名搜索。在播放器的“字幕 › 在线字幕”面板中选择语言并下载。"))
            }
        }
        .onAppear { refresh() }
        .onReceive(windowNotifications.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in refresh() }
        .onDisappear { login.cancel() }
    }

    @ViewBuilder private func statusNote(_ note: OnlineSubtitleLoginRules.Note, scope: String) -> some View {
        if let color = note.warningColor {
            FlayerShortText(text: note.text, style: .cardCaption)
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
                .flayerLayoutProbe("osub.settings.\(scope).warning:\(note.text)")
        } else {
            SettingsNote(text: note.text)
                .flayerLayoutProbe("osub.settings.\(scope).status:\(note.text)")
        }
    }

    private var accountWithSignOut: some View {
        FlayerSettingsActionRow(title: FL("OpenSubtitles 账号（可选）"), value: FL("已保存在钥匙串")) {
            SettingsButton(FL("退出登录")) { login.signOut() }.disabled(login.busy)
        }
    }

    private func refresh() {
        guard keys.readsCredentials else { return }
        keys.refresh()
        login.refresh()
    }
}

/// 解析与解码组件 (直播 pane): which helper is used, where it comes from and its version,
/// so a platform change can be traced to an outdated component. The parsing helpers can be
/// updated from their GitHub releases on request.
struct ComponentStatusSection: View {
    let session: FlayerSession
    @StateObject private var rows = FlayerLocal<[ComponentStatusRow]>([])
    @StateObject private var updates = ComponentUpdateModel()
    @Bindable private var store = FlayerPreferencesStore.shared

    var body: some View {
        Section(FL("解析与解码组件")) {
            if rows.value.isEmpty {
                ProgressView().controlSize(.small)
            }
            ForEach(rows.value) { row in
                LabeledContent(row.name) {
                    VStack(alignment: .trailing, spacing: FlayerSpace.xxs) {
                        // libmpv has no version of its own to show: its row says where the library comes from.
                        if row.reportsVersion {
                            Text(row.version ?? (row.path == nil ? FL("未找到") : FL("版本未知")))
                                .foregroundStyle(row.path == nil ? AnyShapeStyle(FlayerPalette.warning) : AnyShapeStyle(FlayerPalette.textSecondary))
                        }
                        if let origin = row.origin { Text(origin).settingsCaption() }
                    }
                }
                .help(row.path ?? "")
                // A component with nothing to report or offer gets no second row (it would be an empty band).
                if let descriptor = HelperComponentCatalog.descriptor(named: row.name), updates.hasControls(descriptor) {
                    ComponentUpdateControls(descriptor: descriptor, updates: updates) { await reload() }
                }
            }
            HStack(spacing: FlayerSpace.sm) {
                SettingsButton(FL("检查更新")) { Task { @MainActor in await updates.checkAll() } }
                    .disabled(updates.isBusy)
                if updates.checking { ProgressView().controlSize(.small) }
            }
            Toggle(FL("每周检查一次（只提示，不自动安装）"), isOn: $store.value.componentUpdateWeeklyCheck)
            SettingsNote(text: FL("仅在你点击时下载，按发布页校验文件 SHA-256，失败自动保留原版本"))
            SettingsNote(text: FL("deno 为可选组件：安装后 yt-dlp 才能取得 YouTube 的最高画质格式。Streamlink 上游没有 macOS 程序，只提示新版本，随 Flayer 更新。"))
        }
        .task { await reload() }
    }

    private func reload() async {
        rows.value = await ComponentStatusRow.load(libmpv: session.controller.mpv?.libraryPath)
        await updates.refresh()
    }
}

/// Update state for the parsing helpers. Every network action starts from a button.
@MainActor final class ComponentUpdateModel: ObservableObject {
    @Published private(set) var statuses: [String: HelperComponentStatus] = [:]
    @Published private(set) var releases: [String: HelperRelease] = [:]
    @Published private(set) var activity: [String: String] = [:]
    @Published private(set) var messages: [String: String] = [:]
    @Published private(set) var checking = false
    private var running: Set<String> = []
    private let updater = HelperComponentUpdater.shared

    var isBusy: Bool { checking || !running.isEmpty }

    func refresh() async {
        for descriptor in HelperComponentCatalog.all { statuses[descriptor.name] = await updater.status(descriptor) }
    }

    func checkAll() async {
        guard !isBusy else { return }
        checking = true
        defer { checking = false }
        for descriptor in HelperComponentCatalog.all {
            do {
                let release = try await updater.check(descriptor)
                releases[descriptor.name] = release
                messages[descriptor.name] = nil
            } catch {
                messages[descriptor.name] = error.localizedDescription
            }
        }
        await refresh()
        for descriptor in HelperComponentCatalog.all {
            guard let release = releases[descriptor.name], let status = statuses[descriptor.name] else { continue }
            let newer = HelperComponentUpdater.offersUpdate(release.version, state: status.state, bundledVersion: status.bundledVersion)
            if !newer { messages[descriptor.name] = FL("已是最新版本（\(release.tag)）") }
            else if !descriptor.installable { messages[descriptor.name] = FL("上游有新版本 \(release.tag)，将随 Flayer 更新提供") }
        }
    }

    /// Whether the controls row of this component has anything in it: an activity or a message, an offered version,
    /// or a downloaded version in use (which brings the roll-back and restore buttons).
    func hasControls(_ descriptor: HelperComponentDescriptor) -> Bool {
        let name = descriptor.name
        return activity[name] != nil || messages[name] != nil || offeredVersion(descriptor) != nil
            || statuses[name]?.activeExecutable != nil
    }

    /// The newest version this component could switch to, from this session's check or
    /// the last recorded one.
    func offeredVersion(_ descriptor: HelperComponentDescriptor) -> String? {
        guard descriptor.installable, let status = statuses[descriptor.name],
              let version = releases[descriptor.name]?.version ?? status.state.latestSeen,
              HelperComponentUpdater.offersUpdate(version, state: status.state, bundledVersion: status.bundledVersion) else { return nil }
        return releases[descriptor.name]?.tag ?? version
    }

    func install(_ descriptor: HelperComponentDescriptor, then reload: @escaping () async -> Void) async {
        let name = descriptor.name, release = releases[name]
        // A phase that arrives after the install finished must not resurrect the spinner.
        let progress: @Sendable (HelperInstallPhase) -> Void = { phase in
            Task { @MainActor in
                guard self.running.contains(name) else { return }
                self.activity[name] = phase.label
            }
        }
        await perform(name, reload) { [updater] in
            try await updater.install(descriptor, release: release, progress: progress)
            return FL("已更新")
        }
    }

    func rollback(_ name: String, then reload: @escaping () async -> Void) async {
        await perform(name, reload) { [updater] in try await updater.rollback(name); return FL("已回退到上一版本") }
    }

    func useBundled(_ name: String, then reload: @escaping () async -> Void) async {
        await perform(name, reload) { [updater] in try await updater.useBundled(name); return FL("已恢复随附版本") }
    }

    private func perform(_ name: String, _ reload: () async -> Void, _ action: () async throws -> String) async {
        guard !isBusy else { return }
        running.insert(name)
        activity[name] = FL("正在处理…")
        messages[name] = nil
        do { messages[name] = try await action() } catch { messages[name] = error.localizedDescription }
        running.remove(name)
        activity[name] = nil
        await reload()
    }
}

private struct ComponentUpdateControls: View {
    let descriptor: HelperComponentDescriptor
    @ObservedObject var updates: ComponentUpdateModel
    let reload: () async -> Void

    var body: some View {
        let name = descriptor.name
        let status = updates.statuses[name]
        let usingUpdate = status?.activeExecutable != nil
        HStack(spacing: FlayerSpace.sm) {
            if let activity = updates.activity[name] {
                ProgressView().controlSize(.small)
                Text(activity).settingsCaption()
            } else if let message = updates.messages[name] {
                Text(message).settingsCaption().fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let tag = updates.offeredVersion(descriptor) {
                let install: () -> Void = { Task { @MainActor in await updates.install(descriptor, then: reload) } }
                if status?.activeExecutable == nil && status?.bundledExecutable == nil {
                    SettingsButton(FL("安装 \(tag)")) { install() }
                } else {
                    SettingsButton(FL("更新到 \(tag)")) { install() }
                }
            }
            if usingUpdate, status?.state.previous != nil {
                SettingsButton(FL("回退到上一版本")) { Task { @MainActor in await updates.rollback(name, then: reload) } }
            }
            if usingUpdate {
                let restore: () -> Void = { Task { @MainActor in await updates.useBundled(name, then: reload) } }
                if status?.bundledExecutable == nil {
                    SettingsButton(FL("停用下载的版本")) { restore() }
                } else {
                    SettingsButton(FL("恢复随附版本")) { restore() }
                }
            }
        }
        .controlSize(.small)
        .disabled(updates.isBusy)
    }
}

struct ComponentStatusRow: Identifiable, Sendable {
    let name: String
    let path: String?
    let version: String?
    let origin: String?
    var id: String { name }
    /// False for libmpv, whose row only says where the library comes from.
    var reportsVersion: Bool { name != "libmpv" }

    static func load(libmpv: String?) async -> [ComponentStatusRow] {
        let bundle = Bundle.main.bundleURL.path
        let updates = HelperComponentPaths.standard.root.path + "/"
        func origin(_ path: String?) -> String? {
            guard let path else { return nil }
            if path.hasPrefix(updates) { return FL("已更新（应用支持目录）") }
            return path.hasPrefix(bundle) ? FL("随应用附带") : FL("系统路径：") + (path as NSString).deletingLastPathComponent
        }
        var rows: [ComponentStatusRow] = []
        for (name, arguments) in [("ffmpeg", ["-version"]), ("ffprobe", ["-version"]), ("streamlink", ["--version"]), ("yt-dlp", ["--version"]), ("deno", ["--version"])] {
            let tool = BackendToolLocator.executable(name)
            var version: String?
            if let tool, let result = try? await BackendProcess.run(executable: tool, arguments: arguments, timeout: 10, outputLimit: 64 * 1024),
               result.status == 0 {
                let line = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").first.map(String.init) ?? ""
                version = Self.version(from: line, tool: name)
            }
            rows.append(.init(name: name, path: tool?.path, version: version, origin: origin(tool?.path)))
        }
        rows.append(.init(name: "libmpv", path: libmpv, version: nil, origin: origin(libmpv) ?? FL("首次播放时加载")))
        return rows
    }

    /// "ffmpeg version 9.0.2 Copyright…" → "9.0.2"; "streamlink 8.6.2" → "8.6.2"; "2026.10.26" stays.
    static func version(from line: String, tool: String) -> String? {
        let words = line.split(separator: " ").map(String.init)
        if let index = words.firstIndex(of: "version"), index + 1 < words.count { return words[index + 1] }
        return words.last { $0.first?.isNumber == true }
    }
}
