import SwiftUI

/// Presents the palette and the attached glass sheets above the chrome.
struct OverlayHostView: View {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        let overlay = session.ui.overlay
        let pop = FlayerMotion.transition(.scale(0.96), reduceMotion: reduceMotion)
        ZStack {
            if overlay != .none {
                FlayerOverlayDim()
                    .onTapGesture { session.ui.overlay = .none }
                    .transition(.opacity)
            }
            switch overlay {
            case .none:
                EmptyView()
            case .palette:
                VStack {
                    CommandPaletteView(session: session).padding(.top, FlayerMetrics.paletteTopInset)
                    Spacer()
                }
                .transition(FlayerMotion.transition(.move(.top), reduceMotion: reduceMotion))
            case .mediaSearch:
                VStack {
                    MediaSearchView(session: session).padding(.top, FlayerMetrics.paletteTopInset)
                    Spacer()
                }
                .transition(FlayerMotion.transition(.move(.top), reduceMotion: reduceMotion))
            case .openURL:
                OpenURLSheet(session: session).transition(pop)
            case .live:
                LiveOpenSheet(session: session).transition(pop)
            case .translate:
                TranslateSheet(session: session).transition(pop)
            case .quickSearch(let scope):
                QuickSearchView(session: session, initialScope: scope)
                    .frame(maxWidth: FlayerMetrics.quickSearchMaxWidth)
                    .padding(.horizontal, FlayerMetrics.overlayEdgeInset)
                    .id(scope)
                    .transition(FlayerMotion.transition(.scale(0.97), reduceMotion: reduceMotion))
            case .subtitleBrowser:
                SubtitleBrowserView(session: session).transition(pop)
            case .sceneBrowser(let source):
                SceneBrowserView(session: session, source: source).id(source).transition(pop)
            case .favorites:
                FavoritesView(session: session, library: session.controller.library).transition(pop)
            case .properties(let url):
                FilePropertiesView(session: session, url: url).transition(pop)
            case .nasBrowser:
                DriveBrowserView(session: session, host: .overlay).transition(pop)
            case .vodDetail:
                if (session.attachedPreferences ?? FlayerPreferencesStore.shared).value.vodEnabled {
                    VodLinePanel(session: session).transition(pop)
                }
            }
        }
        .focusSection()
        .animation(FlayerMotion.adaptive(FlayerMotion.emphasized, reduceMotion: reduceMotion), value: overlay)
        .modifier(AppleTranslationHost(session: session))
    }
}

/// Shared glass sheet frame: a title row with a close button over the sheet's content.
struct FlayerSheet<Content: View>: View {
    let title: String
    let symbol: String
    var width: CGFloat = FlayerMetrics.sheetWidth
    let onClose: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            HStack(spacing: FlayerSpace.sm) {
                Image(systemName: symbol).flayerFont(size: FlayerMetrics.sheetTitleGlyph, weight: .semibold).foregroundStyle(FlayerPalette.accent)
                Text(title).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
                Spacer()
                FlayerIconButton(symbol: "xmark", label: FL("关闭", context: "close"), size: FlayerMetrics.inspectorHeaderButton, action: onClose)
            }
            content
        }
        .padding(FlayerSpace.xl)
        .frame(width: width)
        .flayerGlass(.chrome, cornerRadius: FlayerRadius.panel, reading: true)
        .flayerShadow(.panel)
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
        FlayerSheet(title: FL("打开网址"), symbol: "link", onClose: { ui.overlay = .none }) {
            FlayerTextField(placeholder: FL("媒体地址、播放列表或视频网页"), text: $ui.pendingURLText, onSubmit: submit)
            Text(FL("支持 HTTP(S)、HLS、DASH、RTSP、RTMP、SRT 以及常见视频与直播网页。"))
                .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
            HStack(spacing: FlayerSpace.sm) {
                Spacer()
                FlayerPillButton(title: FL("取消"), style: .secondary) { ui.overlay = .none }
                FlayerPillButton(title: FL("打开"), style: .prominent, isEnabled: !ui.pendingURLText.isEmpty, isDefault: true, action: submit)
            }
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
        let match = LinkExtractor.url(in: ui.pendingURLText).flatMap(session.liveDetector.detect)
        FlayerSheet(title: FL("打开直播网页"), symbol: "dot.radiowaves.left.and.right", onClose: { ui.overlay = .none }) {
            FlayerTextField(placeholder: FL("粘贴直播间网址，例如 https://live.bilibili.com/…"), text: $ui.pendingURLText,
                            symbol: "globe", onSubmit: submit)
            HStack(spacing: FlayerSpace.sm) {
                if let match {
                    FlayerBrandDot(hex: match.platform.brandColorHex)
                    Text(FL("已识别：\(match.platform.displayName)") + (match.roomID.map { FL(" · 房间 \($0)") } ?? ""))
                        .flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textPrimary)
                } else if !ui.pendingURLText.isEmpty {
                    Image(systemName: "questionmark.circle").foregroundStyle(FlayerPalette.textTertiary)
                    Text(FL("未识别为已适配平台，将尝试通用网页解析"))
                        .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                } else {
                    Text(FL("Flayer 会自动识别平台和直播间，选择最佳画质与线路后用原生播放器播放。"))
                        .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                }
            }
            .frame(minHeight: FlayerMetrics.chipHeight)

            VStack(alignment: .leading, spacing: FlayerSpace.gap) {
                FlayerSectionHeader(title: FL("已适配平台"))
                FlowChips(items: session.liveDetector.supportedPlatforms.map { ($0.displayName, $0.brandColorHex) })
            }

            Text(FL("只有在“设置 › 账号”中开启“使用浏览器中的登录状态”并按“读取”时，Flayer 才读取浏览器。不绕过登录、付费或 DRM。"))
                .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)

            HStack(spacing: FlayerSpace.sm) {
                FlayerPillButton(title: FL("在网页中浏览"), symbol: "safari", style: .secondary) {
                    let text = ui.pendingURLText
                    ui.overlay = .none
                    if session.takeHandoffText(text) { return }
                    let url = LinkExtractor.url(in: text)
                    LiveBrowserWindowController.show(session: session, url: url)
                }
                Spacer()
                FlayerPillButton(title: FL("取消"), style: .secondary) { ui.overlay = .none }
                FlayerPillButton(title: FL("开始播放"), symbol: "play.fill", style: .prominent,
                                 isEnabled: !ui.pendingURLText.isEmpty, isDefault: true, action: submit)
            }
        }
    }

    private func submit() {
        guard session.ui.overlay == .live else { return }
        let text = session.ui.pendingURLText
        if session.takeHandoffText(text) {
            session.ui.overlay = .none
            return
        }
        switch LinkExtractor.extract(from: session.ui.pendingURLText) {
        case .address(let url):
            session.ui.overlay = .none
            session.open(.init(source: .url(url)))
        case .rejected(let error): session.ui.showOSD(error.localizedDescription, symbol: "exclamationmark.triangle")
        case .noAddress: session.ui.showOSD(FL("请输入完整的网址"), symbol: "exclamationmark.triangle")
        }
    }
}

/// Platform chips that wrap onto as many lines as the width needs; a chip never breaks its own text.
struct FlowChips: View {
    let items: [(String, UInt32)]

    var body: some View {
        FlayerFlowLayout(spacing: FlayerSpace.gap) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(spacing: FlayerSpace.xs) {
                    FlayerBrandDot(hex: item.1, size: FlayerMetrics.chipDot)
                    Text(item.0).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, FlayerMetrics.chipPadding)
                .padding(.vertical, FlayerMetrics.chipVerticalPadding)
                .frame(minHeight: FlayerMetrics.chipHeight)
                .background(Capsule().fill(FlayerPalette.selectedFill))
            }
        }
    }
}
