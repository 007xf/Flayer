import SwiftUI

/// Presents what lies over the page or over the film: search and the other lists of words, the address dialogs, and the two panels of the
/// player that have pages of their own (the drive browser and the lines of a 影视 item). The shade is drawn here, so that it stays while
/// one screen follows another; the words of a screen come up out of it.
struct OverlayHostView: View {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.roomFrame) private var frame
    @StateObject private var surroundings: FlayerLocal<RoomSurroundings>

    init(session: FlayerSession) {
        self.session = session
        _surroundings = StateObject(wrappedValue: FlayerLocal(RoomSurroundings(stage: session.ui.stage, cover: session.ui.roomCover)))
    }

    /// The two that keep a panel, and with it the lighter dim.
    static func hasPanel(_ overlay: FlayerOverlay) -> Bool { overlay == .nasBrowser || overlay == .vodDetail }

    /// The film under an overlay or a dialog, with the still the app has of it; nil while the pages are shown.
    private var film: RoomFilm? {
        guard session.hasMedia, session.ui.roomMove == nil else { return nil }
        return RoomFilm(still: session.roomCue(for: session.model.media?.sourceURL).still)
    }

    var body: some View {
        let overlay = session.ui.overlay
        let film = film
        let pop = FlayerMotion.transition(.scale(0.96), reduceMotion: reduceMotion)
        ZStack {
            // One place for the settings, whether the command palette lies over them or not: they are not built again under it.
            if overlay == .settings || session.ui.settingsUnderPalette {
                FlayerOverlayDim().allowsHitTesting(false).transition(.opacity)
                FlayerSettingsOverlay(session: session)
                    .allowsHitTesting(overlay == .settings).disabled(overlay != .settings).accessibilityHidden(overlay != .settings)
                    .transition(.opacity)
            }
            if Self.hasPanel(overlay) {
                FlayerOverlayDim()
                    .onTapGesture { close() }
                    .transition(.opacity)
            } else if overlay != .none, overlay != .settings {
                RoomOverlayShade().transition(.opacity)
            }
            Group {
                switch overlay {
                case .none, .settings, .nasBrowser, .vodDetail: EmptyView()
                case .palette: CommandPaletteView(session: session)
                case .mediaSearch: MediaSearchView(session: session)
                case .openURL: RoomDialogStage(close: close) { OpenURLSheet(session: session) }
                case .live: RoomDialogStage(close: close) { LiveOpenSheet(session: session) }
                case .translate: RoomDialogStage(close: close, places: false) { TranslateSheet(session: session) }
                case .quickSearch(let scope): QuickSearchView(session: session, initialScope: scope).id(scope)
                case .subtitleBrowser: SubtitleBrowserView(session: session)
                case .sceneBrowser(let source): SceneBrowserView(session: session, source: source).id(source)
                case .favorites: FavoritesView(session: session, library: session.controller.library)
                case .properties(let url): RoomDialogStage(close: close) { FilePropertiesView(session: session, url: url) }
                }
            }
            // The field of the search is there with the first frame, where the top row has its own; what follows it comes up by itself.
            .transition(.identity)
            .environment(\.roomRises, true)
            switch overlay {
            case .nasBrowser:
                DriveBrowserView(session: session, host: .overlay).transition(pop)
            case .vodDetail:
                if (session.attachedPreferences ?? FlayerPreferencesStore.shared).value.vodEnabled {
                    VodLinePanel(session: session).transition(pop)
                }
            default: EmptyView()
            }
        }
        .environment(\.roomFilm, film)
        .tint(Color(nsColor: session.ui.stage.ink.tint))
        .background(RoomSurroundingsAnchor(surroundings: surroundings.value).frame(width: 0, height: 0))
        .onChange(of: frame, initial: true) { _, next in surroundings.value.frame = next }
        .onChange(of: film, initial: true) { _, next in surroundings.value.film = next }
        .focusSection()
        .animation(FlayerMotion.adaptive(FlayerMotion.toast, reduceMotion: reduceMotion), value: overlay)
        .modifier(AppleTranslationHost(session: session))
    }

    private func close() { session.ui.overlay = .none }
}

/// A title row with a close button over some content: a panel of glass over the film's controls, and in the room, where nothing has a
/// panel, only the title and the content.
struct FlayerSheet<Content: View>: View {
    let title: String
    let symbol: String
    var width: CGFloat = FlayerMetrics.sheetWidth
    var bottomInset: CGFloat = FlayerSpace.xl
    var showsCloseButton = true
    let onClose: () -> Void
    @ViewBuilder let content: Content
    @Environment(\.flayerFamily) private var family

    var body: some View {
        if family == .room { bare } else { panel }
    }

    private var bare: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xl) {
            RoomSheetTitle(title: title, close: showsCloseButton ? onClose : nil)
            content
        }
        .padding([.horizontal, .top], FlayerSpace.xl)
        .padding(.bottom, bottomInset)
        .frame(width: width)
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            HStack(spacing: FlayerSpace.sm) {
                Image(systemName: symbol).flayerFont(size: FlayerMetrics.sheetTitleGlyph, weight: .semibold).foregroundStyle(FlayerPalette.mark)
                Text(title).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
                Spacer()
                if showsCloseButton {
                    FlayerIconButton(symbol: "xmark", label: FL("关闭", context: "close"), size: FlayerMetrics.inspectorHeaderButton, action: onClose)
                        .flayerLayoutProbe("sheet.close")
                }
            }
            content
        }
        .padding([.horizontal, .top], FlayerSpace.xl)
        .padding(.bottom, bottomInset)
        .frame(width: width)
        .flayerGlass(.chrome, cornerRadius: FlayerRadius.panel, reading: true)
        .flayerShadow(.panel)
    }
}

/// The title of something without a panel, and the cross that closes it.
struct RoomSheetTitle: View {
    let title: String
    let close: (() -> Void)?

    var body: some View {
        HStack(spacing: FlayerSpace.md) {
            Text(title).flayerFont(.roomDialogTitle).foregroundStyle(FlayerPalette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let close {
                FlayerIconButton(symbol: "xmark", label: FL("关闭", context: "close"), size: FlayerMetrics.iconButton, action: close)
                    .flayerLayoutProbe("sheet.close")
            }
        }
    }
}

/// A list with a title in the shape of the search: the title and the cross where a page has its first line, the content under them down
/// to the window's lower edge.
struct RoomTitledScreen<Content: View>: View {
    let title: String
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        RoomListScreen(close: close) { _ in
            VStack(alignment: .leading, spacing: FlayerSpace.xl) {
                RoomSheetTitle(title: title, close: close)
                content()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.top, RoomMetrics.pageTop - RoomMetrics.topBarTop)
            .roomRise()
        }
    }
}

/// Text field for the overlays: the shared field, focused when the sheet opens.
struct FlayerTextField: View {
    let placeholder: String
    @Binding var text: String
    var symbol: String = "link"
    var secure = false
    var onSubmit: () -> Void = {}

    var body: some View {
        FlayerField(placeholder: placeholder, text: $text, style: .field, symbol: symbol, isSecure: secure,
                    autofocus: !secure, minHeight: FlayerMetrics.sheetFieldHeight, onSubmit: onSubmit)
    }
}

// MARK: - Open URL

struct OpenURLSheet: View {
    let session: FlayerSession

    var body: some View {
        @Bindable var ui = session.ui
        RoomDialogFrame(title: FL("打开网址"), message: FL("支持 HTTP(S)、HLS、DASH、RTSP、RTMP、SRT 以及常见视频与直播网页。"), confirmTitle: FL("打开"),
                        canConfirm: !ui.pendingURLText.isEmpty, onCancel: { ui.overlay = .none }, onConfirm: submit) {
            FlayerTextField(placeholder: FL("媒体地址、播放列表或视频网页"), text: $ui.pendingURLText, onSubmit: submit)
        }
    }

    private func submit() {
        // The field's submit and the default button can both see one Return.
        guard session.ui.overlay == .openURL else { return }
        let text = session.ui.pendingURLText
        session.ui.overlay = .none
        session.openText(text)
    }
}

// MARK: - Live

struct LiveOpenSheet: View {
    let session: FlayerSession

    var body: some View {
        @Bindable var ui = session.ui
        let note = LiveFieldNote.of(ui.pendingURLText, detect: session.liveDetector.detect, handoff: { session.handoffSplit(of: $0) })
        let match = note.isPage ? LinkExtractor.url(in: ui.pendingURLText).flatMap(session.liveDetector.detect) : nil
        RoomDialogColumn(title: FL("打开直播网页"), message: FL("Flayer 会自动识别平台和直播间，选择最佳画质与线路后用原生播放器播放。")) {
            VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    FlayerTextField(placeholder: FL("粘贴直播间网址，例如 https://live.bilibili.com/…"), text: $ui.pendingURLText,
                                    symbol: "globe", onSubmit: submit)
                    // The line keeps its height, so that nothing below moves when a platform is recognised.
                    recognised(match, note: note).frame(minHeight: FlayerMetrics.chipHeight)
                }
                VStack(alignment: .leading, spacing: FlayerSpace.gap) {
                    Text(FL("已适配平台")).flayerFont(.roomButton).foregroundStyle(FlayerPalette.textPrimary).accessibilityAddTraits(.isHeader)
                    FlowChips(items: session.liveDetector.supportedPlatforms.map { ($0.displayName, $0.brandColorHex) })
                }
                Text(FL("只有在“设置 › 账号”中开启“使用浏览器中的登录状态”并按“读取”时，Flayer 才读取浏览器。不绕过登录、付费或 DRM。"))
                    .flayerFont(.roomNote).foregroundStyle(FlayerPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } buttons: {
            FlayerPillButton(title: FL("取消"), style: .secondary, size: .hero, isCancel: true) { ui.overlay = .none }
            FlayerPillButton(title: FL("在网页中浏览"), symbol: "safari", style: .secondary, size: .hero) {
                let text = ui.pendingURLText
                ui.overlay = .none
                session.browseLiveText(text)
            }
            FlayerPillButton(title: FL("开始播放"), symbol: "play.fill", style: .prominent, size: .hero,
                             isEnabled: !ui.pendingURLText.isEmpty, isDefault: true, action: submit)
        }
    }

    @ViewBuilder private func recognised(_ match: FlayerLivePlatformMatch?, note: LiveFieldNote) -> some View {
        HStack(spacing: FlayerSpace.sm) {
            if let match {
                FlayerBrandDot(hex: match.platform.brandColorHex)
                Text(FL("已识别：\(match.platform.displayName)") + (match.roomID.map { FL(" · 房间 \($0)") } ?? ""))
                    .flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textPrimary)
            } else if let text = note == .unknown ? FL("未识别为已适配平台，将尝试通用网页解析") : note.texts.first {
                // What is refused or handed off is said in the words of the 直播 page's field.
                Image(systemName: note == .unknown ? "questionmark.circle" : "info.circle").foregroundStyle(FlayerPalette.textTertiary).accessibilityHidden(true)
                Text(text)
                    .flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
                    .flayerLayoutProbe("live.dialog.note." + text)
            }
        }
    }

    private func submit() {
        guard session.ui.overlay == .live else { return }
        session.openLiveText(session.ui.pendingURLText) { session.ui.overlay = .none }
    }
}

/// What the dialog and the 直播 page do with the text in their field.
extension FlayerSession {
    /// Plays the address in `text`. A share or a magnet link goes to the hand-off; a text that cannot be opened only says why, and then
    /// `accepted` does not run.
    func openLiveText(_ text: String, accepted: () -> Void = {}) {
        if takeHandoffText(text) { return accepted() }
        switch LinkExtractor.extract(from: text) {
        case .address(let url):
            accepted()
            open(.init(source: .url(url)))
        case .rejected(let error): ui.showOSD(error.localizedDescription, symbol: "exclamationmark.triangle")
        case .noAddress: ui.showOSD(FL("请输入完整的网址"), symbol: "exclamationmark.triangle")
        }
    }

    /// 在网页中浏览: the web window at the address in `text`, or at its start page without one.
    func browseLiveText(_ text: String) {
        if takeHandoffText(text) { return }
        LiveBrowserWindowController.show(session: self, url: LinkExtractor.url(in: text))
    }
}

/// The platforms by name, each with its colour; they wrap onto as many lines as the width needs and a name is never broken.
struct FlowChips: View {
    let items: [(String, UInt32)]

    var body: some View {
        FlayerFlowLayout(spacing: FlayerSpace.lg, lineSpacing: FlayerSpace.gap) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(spacing: FlayerSpace.gap) {
                    FlayerBrandDot(hex: item.1, size: FlayerMetrics.chipDot)
                    Text(item.0).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                }
                .fixedSize()
            }
        }
    }
}
