import SwiftUI
import UniformTypeIdentifiers

/// Coordinate space of the player window's chrome stage, used to measure laid-out top and bottom chrome edges (T1).
enum FlayerChromeSpace {
    static let name = "flayer.player.chrome"
}

/// Measured vertical edges of the player chrome inside `FlayerChromeSpace`: bottom edge of the top bar pills and top edge of the
/// visible transport bar (however many rows it uses). `nil` when that chrome bar is not in the tree (home or mini mode).
struct FlayerChromeBounds: Equatable, Sendable {
    var topChromeMaxY: CGFloat? = nil
    var transportMinY: CGFloat? = nil
}

struct FlayerTopChromeMaxYKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        if let next = nextValue() { value = max(value ?? next, next) }
    }
}

struct FlayerTransportMinYKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        if let next = nextValue() { value = min(value ?? next, next) }
    }
}

private struct FlayerChromeBoundsKey: EnvironmentKey {
    static let defaultValue = FlayerChromeBounds()
}

extension EnvironmentValues {
    var flayerChromeBounds: FlayerChromeBounds {
        get { self[FlayerChromeBoundsKey.self] }
        set { self[FlayerChromeBoundsKey.self] = newValue }
    }
}

/// Root SwiftUI overlay above the video.
struct PlayerChromeView: View {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerTextScale) private var textScale
    @StateObject private var dropTargeted = FlayerLocal(false)
    @StateObject private var chromeBounds = FlayerLocal(FlayerChromeBounds())
    @StateObject private var osdHeight = FlayerLocal<CGFloat?>(nil)

    private var ui: FlayerUIState { session.ui }
    private var model: FlayerPlayerModel { session.model }

    var body: some View {
        let showChrome = ui.overlay != .nasBrowser && (ui.chromeVisible || !session.isPlaybackRunning || ui.overlay != .none)
        // An open overlay keeps keyboard focus and VoiceOver to itself.
        let covered = ui.overlay != .none
        ZStack {
            // The home screen and everything shown over it sit on their own opaque surface. The engine's video view
            // (opaque black) lies between the window canvas and this view, so the canvas colour never reaches here.
            // The surface fades with the home screen, so playback still starts on black and closing media never flashes it.
            FlayerPalette.Surface.background
                .opacity(session.hasMedia ? 0 : 1)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            // Hit area: click toggles playback, double click toggles full screen. Either gives the keys back to the player.
            FlayerPalette.OnVideo.canvas.opacity(0.001)
                .gesture(TapGesture(count: 2).onEnded { session.onWindowCommand?(.resignControlFocus); session.onToggleFullscreen?() }
                    .exclusively(before: TapGesture().onEnded { session.onWindowCommand?(.resignControlFocus); session.togglePlay() }))

            if !session.hasMedia {
                // The home screen carries the open-failure card itself, above its content.
                HomeView(session: session, isDropTargeted: dropTargeted.value)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                    .disabled(covered).accessibilityHidden(covered)
            } else if ui.isMiniMode {
                if model.media?.isAudioOnly == true && !ui.options.keepVideoInterfaceForAudio {
                    AudioOnlyBackdrop(session: session).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
                if session.controller.route.externalPlaybackActive { AirPlayActiveBackdrop(session: session).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion)) }
                SubtitleOverlayView(session: session)
                MiniChromeView(session: session)
                    .flayerTextScaleCap(1.15)
                    .opacity(showChrome ? 1 : 0)
                    .onHover { ui.pointerInsideChrome = $0 }
                    .disabled(covered).accessibilityHidden(covered)
            } else {
                if model.media?.isAudioOnly == true && !ui.options.keepVideoInterfaceForAudio {
                    AudioOnlyBackdrop(session: session).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
                if session.controller.route.externalPlaybackActive { AirPlayActiveBackdrop(session: session).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion)) }
                SubtitleOverlayView(session: session, liftsAboveTransport: showChrome && ui.overlay == .none)
                VStack(spacing: 0) {
                    FlayerPalette.topScrim.frame(height: FlayerMetrics.topScrimHeight)
                    Spacer()
                    FlayerPalette.bottomScrim.frame(height: FlayerMetrics.bottomScrimHeight)
                }
                .allowsHitTesting(false)
                .opacity(showChrome ? 1 : 0)

                HStack(spacing: 0) {
                    ZStack {
                        CenterIndicatorView(session: session)
                        VStack(spacing: 0) {
                            TopBarView(session: session)
                                .opacity(showChrome ? 1 : 0)
                            Spacer()
                            TransportBarView(session: session)
                                .focusSection()
                                .padding(.horizontal, FlayerSpace.chromeInset)
                                .padding(.bottom, FlayerSpace.chromeInset)
                                .opacity(showChrome ? 1 : 0)
                                .offset(y: showChrome || reduceMotion ? 0 : FlayerSpace.md)
                                .onHover { ui.pointerInsideChrome = $0 }
                        }
                    }
                    if ui.inspectorVisible {
                        InspectorView(session: session)
                            .focusSection()
                            .frame(width: FlayerMetrics.inspectorWidth(scale: textScale))
                            .padding(.trailing, FlayerSpace.chromeInset)
                            .padding(.vertical, FlayerSpace.chromeInset)
                            .padding(.top, FlayerSpace.xl + FlayerSpace.xs)
                            .transition(FlayerMotion.transition(.move(.trailing), reduceMotion: reduceMotion))
                            .onHover { ui.pointerInsideChrome = $0 }
                    }
                }
                .disabled(covered).accessibilityHidden(covered)
            }

            VStack {
                HStack {
                    if let osd = ui.osd {
                        OSDView(item: osd)
                            .background(GeometryReader { proxy in
                                Color.clear.preference(key: FlayerOSDHeightKey.self, value: proxy.size.height)
                            })
                            .transition(FlayerMotion.transition(.scale(0.96, anchor: .topLeading), reduceMotion: reduceMotion))
                            .id(osd.id)
                    }
                    Spacer()
                }
                Spacer()
            }
            .padding(.top, FlayerMetrics.osdTopInset)
            .padding(.leading, FlayerSpace.chromeInset + FlayerSpace.xs)
            .allowsHitTesting(false)

            // The actionable notice stands under the OSD (or in its place) and, unlike the OSD, takes the pointer.
            FlayerActionNoticeLive(session: session, osdHeight: osdHeight.value, showChrome: showChrome, transportMinY: chromeBounds.value.transportMinY)

            // The held-arrow pill stays while the key is down, top centre, unlike the OSD toasts that clear themselves.
            VStack {
                if let hold = ui.holdIndicator {
                    HoldRatePill(indicator: hold)
                        .transition(FlayerMotion.transition(.scale(0.96, anchor: .top), reduceMotion: reduceMotion))
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .padding(.top, FlayerMetrics.osdTopInset)
            .allowsHitTesting(false)

            if session.hasMedia && !ui.isMiniMode {
                VStack(alignment: .trailing, spacing: FlayerSpace.sm) {
                    if ui.options.briefInfo && !showChrome && ui.overlay != .nasBrowser { BriefInfoView(session: session) }
                    if ui.options.playbackInfoOverlay { PlaybackInfoHUD(session: session) }
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.top, showChrome ? FlayerMetrics.hudTopInsetWithChrome : FlayerMetrics.hudTopInsetWithoutChrome)
                .padding(.trailing, FlayerSpace.chromeInset + (ui.inspectorVisible ? FlayerMetrics.inspectorWidth(scale: textScale) + FlayerSpace.chromeInset : 0))
                .allowsHitTesting(false)
            }

            VodPlaybackObserver(session: session)

            OverlayHostView(session: session)
                .environment(\.flayerChromeBounds, session.hasMedia && !ui.isMiniMode ? chromeBounds.value : FlayerChromeBounds())

            if dropTargeted.value && session.hasMedia {
                // A drop onto the playing video: show where it lands (the home screen draws its own target).
                RoundedRectangle(cornerRadius: FlayerMetrics.homeDropRadius, style: .continuous)
                    .strokeBorder(FlayerPalette.accent, style: StrokeStyle(lineWidth: FlayerMetrics.dropHighlightWidth, dash: FlayerMetrics.dropDash))
                    .background(RoundedRectangle(cornerRadius: FlayerMetrics.homeDropRadius, style: .continuous).fill(FlayerPalette.dropHighlight))
                    .overlay(Label(FL("松开以打开"), systemImage: "arrow.down.doc")
                        .flayerFont(.headline).foregroundStyle(FlayerPalette.textPrimary)
                        .padding(.horizontal, FlayerSpace.lg).padding(.vertical, FlayerSpace.control)
                        .flayerGlass(.chrome, cornerRadius: FlayerRadius.md)
                        .flayerShadow(.hud))
                    .padding(FlayerSpace.md)
                    .allowsHitTesting(false)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .coordinateSpace(name: FlayerChromeSpace.name)
        .onPreferenceChange(FlayerTopChromeMaxYKey.self) { value in
            let current = chromeBounds.value.topChromeMaxY
            let changed: Bool
            switch (current, value) {
            case (nil, nil): changed = false
            case let (lhs?, rhs?): changed = abs(lhs - rhs) > 0.5
            default: changed = true
            }
            if changed { chromeBounds.value.topChromeMaxY = value }
        }
        .onPreferenceChange(FlayerOSDHeightKey.self) { value in
            if osdHeight.value != value { osdHeight.value = value }
        }
        .onPreferenceChange(FlayerTransportMinYKey.self) { value in
            let current = chromeBounds.value.transportMinY
            let changed: Bool
            switch (current, value) {
            case (nil, nil): changed = false
            case let (lhs?, rhs?): changed = abs(lhs - rhs) > 0.5
            default: changed = true
            }
            if changed { chromeBounds.value.transportMinY = value }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.chrome, reduceMotion: reduceMotion), value: showChrome)
        .animation(FlayerMotion.adaptive(FlayerMotion.emphasized, reduceMotion: reduceMotion), value: ui.inspectorVisible)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: ui.osd)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: ui.holdIndicator)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: session.hasMedia)
        .onContinuousHover { phase in
            if case .active = phase { ui.noteActivity() }
        }
        .onDrop(of: [.fileURL, .url, .plainText], isTargeted: $dropTargeted.value) { providers in
            handleDrop(providers)
        }
        // While media is loaded everything here is drawn over video: the on-video family, locked dark. The
        // home screen (no media) follows the system appearance.
        .flayerFamilyRoot(session.hasMedia ? .onVideo : .surface)
        .focusEffectDisabled()
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        let files = DroppedFileBatch()
        for (index, provider) in providers.enumerated() {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                files.expect()
                _ = provider.loadObject(ofClass: URL.self) { url, _ in files.add(url, at: index) }
            } else if provider.canLoadObject(ofClass: String.self) {
                handled = true
                _ = provider.loadObject(ofClass: String.self) { text, _ in
                    guard let text else { return }
                    Task { @MainActor in session.openText(text) }
                }
            }
        }
        // One request for the whole drop, so subtitles are attached rather than queued or opened alone.
        files.whenComplete { urls in if !urls.isEmpty { session.openFiles(urls) } }
        return handled
    }
}

/// Watches what plays: when the item, its readiness, its address or the backend's line promotion changes, the per-item facts of the 影视
/// playback are read again (spec-player 1.2). Draws nothing.
struct VodPlaybackObserver: View {
    let session: FlayerSession

    var body: some View {
        Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            .task(id: VodPlaybackObserverKey(identity: session.controller.item.identity, ready: session.controller.item.stage == .ready,
                                             url: session.controller.originalSource?.url, promotion: session.observedVodLinePromotion)) {
                session.vodPlaybackItemChanged()
            }
    }
}

// MARK: - Top bar

/// Whether the top-left glass has anything to hold. A loaded item always has at least an engine badge.
struct PlayerTitlePillState {
    let title: String?
    let chapter: String?
    let live: Bool
    let hasBadges: Bool
    var canHideBadges: Bool { live || title != nil || chapter != nil }
    var isPresent: Bool { canHideBadges || hasBadges }

    init(title: String?, chapter: String?, live: Bool, hasMedia: Bool, externalPlayback: Bool) {
        func visible(_ text: String?) -> String? {
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return text
        }
        self.title = visible(title)
        self.chapter = visible(chapter)
        self.live = live
        hasBadges = live || hasMedia || externalPlayback
    }
}

struct TopBarView: View {
    let session: FlayerSession
    private var model: FlayerPlayerModel { session.model }

    var body: some View {
        let chapter: String? = model.currentChapterIndex.flatMap { model.chapters.indices.contains($0) ? model.chapters[$0].title : nil }
        let state = PlayerTitlePillState(title: model.live?.roomTitle ?? model.media?.title, chapter: chapter,
                                         live: model.live != nil, hasMedia: model.media != nil,
                                         externalPlayback: session.controller.route.externalPlaybackActive)
        HStack(alignment: .top, spacing: FlayerSpace.md) {
            if state.isPresent { titlePill(state) }
            Spacer(minLength: FlayerSpace.md)
            TranslationPill(session: session)
            HStack(spacing: FlayerSpace.xxs) {
                if model.capabilities.canPictureInPicture {
                    FlayerIconButton(symbol: "pip.enter", label: FL("画中画")) { session.togglePictureInPicture() }
                }
                FlayerIconButton(symbol: "dot.radiowaves.left.and.right", label: FL("打开直播网页")) {
                    session.presentLive()
                }
                FlayerIconButton(symbol: "command", label: FL("命令面板")) {
                    session.ui.overlay = .palette
                }
                FlayerIconButton(symbol: "sidebar.right", label: FL("检查器"), isOn: session.ui.inspectorVisible) {
                    session.ui.toggleInspector()
                }
            }
            .padding(FlayerSpace.xs)
            .flayerGlass(.chrome, in: Capsule())
            .flayerShadow(.hud)
        }
        .padding(.leading, FlayerMetrics.trafficLightClearance)
        .background(GeometryReader { proxy in
            Color.clear.preference(key: FlayerTopChromeMaxYKey.self,
                                   value: proxy.frame(in: .named(FlayerChromeSpace.name)).maxY)
        })
        .padding(.horizontal, FlayerSpace.chromeInset)
        .padding(.top, FlayerMetrics.topBarTopInset)
        .frame(minHeight: FlayerMetrics.topBarHeight + FlayerMetrics.topBarTopInset)
        .focusSection()
    }

    /// The title (with the LIVE tag for live rooms and the current chapter), then the media badges while there is
    /// room for them; in a narrow window the badges give way to the title.
    private func titlePill(_ state: PlayerTitlePillState) -> some View {
        ViewThatFits(in: .horizontal) {
            pillContent(state, showsBadges: true)
            if state.canHideBadges { pillContent(state, showsBadges: false) }
        }
        .padding(.horizontal, FlayerSpace.pill)
        .frame(minHeight: FlayerMetrics.topBarPillHeight)
        .flayerGlass(.chrome, in: Capsule())
        .flayerShadow(.hud)
    }

    private func pillContent(_ state: PlayerTitlePillState, showsBadges: Bool) -> some View {
        HStack(spacing: FlayerSpace.sm) {
            if state.live {
                Text("LIVE").flayerFont(.micro).tracking(0.6)
                    .foregroundStyle(FlayerPalette.OnVideo.text)
                    .padding(.horizontal, FlayerSpace.gap)
                    .frame(minHeight: FlayerSpace.lg + FlayerSpace.xxs)
                    .background(Capsule().fill(FlayerPalette.live))
            }
            if let title = state.title {
                Text(title)
                    .flayerFont(.title)
                    .foregroundStyle(FlayerPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
            }
            if let chapter = state.chapter {
                Text(chapter)
                    .flayerFont(.callout)
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(1)
            }
            if showsBadges && state.hasBadges {
                MediaBadgesView(model: model, hdr: session.controller.hdrPresentation, route: session.controller.route)
                    .fixedSize()
            }
        }
    }
}

struct MediaBadgesView: View {
    let model: FlayerPlayerModel
    /// Output state (EDR or mapped to SDR) and its reason, shown with the HDR badge.
    var hdr: FlayerHDRPresentation? = nil
    var route: PlaybackRouteState?

    var body: some View {
        HStack(spacing: FlayerSpace.xs) {
            if let live = model.live {
                FlayerBadge(text: live.platform.displayName, tone: .accent)
                if let streamer = live.streamer { FlayerBadge(text: streamer) }
                if let viewers = live.viewerCount { FlayerBadge(text: viewersText(viewers), symbol: "person.2.fill") }
                // The picked quality sits in the transport, and the codec details in 播放信息, so a live room's
                // title pill stays short: platform, streamer, audience.
            }
            if let media = model.media, model.live == nil {
                if let h = media.height, h > 0 { FlayerBadge(text: resolutionLabel(h)) }
                if media.hdr != .sdr { hdrBadge(media.hdr) }
                if let codec = media.videoCodec {
                    FlayerBadge(text: shortCodec(codec) + (media.bitDepth.map { $0 > 8 ? " \($0)bit" : "" } ?? ""))
                }
                if let channels = media.audioChannels { FlayerBadge(text: channelLabel(channels)) }
                if media.hardwareDecoding { FlayerBadge(text: FL("硬解"), tone: .success) }
                FlayerBadge(text: media.engine == .mpv ? "mpv" : "AVFoundation")
            }
            if route?.externalPlaybackActive == true { FlayerBadge(text: "AirPlay", tone: .accent, symbol: "airplayvideo") }
        }
    }

    private func shortCodec(_ codec: String) -> String {
        let upper = codec.uppercased()
        for (needle, label) in [("AV1", "AV1"), ("HEVC", "HEVC"), ("265", "HEVC"), ("264", "H.264"), ("AVC", "H.264"),
                                ("VP9", "VP9"), ("VP8", "VP8"), ("PRORES", "ProRes"), ("MPEG-2", "MPEG-2")] where upper.contains(needle) {
            return label
        }
        return codec.components(separatedBy: " / ").first?.uppercased() ?? upper
    }

    private func resolutionLabel(_ h: Int) -> String {
        switch h {
        case 2000...: return "\(h >= 4000 ? "8K" : "4K") \(h)p"
        default: return "\(h)p"
        }
    }

    @ViewBuilder private func hdrBadge(_ kind: FlayerHDRKind) -> some View {
        let output = hdr?.output ?? .sdr
        if output.isEDR {
            FlayerBadge(text: hdrLabel(kind) + " · EDR", tone: .warning).help(hdr?.reason ?? "")
        } else if output.isToneMapped {
            FlayerBadge(text: hdrLabel(kind) + " → SDR", tone: .info).help(hdr?.reason ?? "")
        } else {
            FlayerBadge(text: hdrLabel(kind), tone: .warning)
        }
    }

    private func hdrLabel(_ hdr: FlayerHDRKind) -> String {
        switch hdr {
        case .sdr: return "SDR"
        case .hdr10: return "HDR10"
        case .hdr10Plus: return "HDR10+"
        case .hlg: return "HLG"
        case .dolbyVision: return FL("杜比视界")
        }
    }

    private func channelLabel(_ channels: Int) -> String {
        switch channels {
        case 1: return FL("单声道")
        case 2: return FL("立体声")
        case 6: return "5.1"
        case 8: return "7.1"
        default: return FL("\(channels) 声道")
        }
    }

    private func viewersText(_ count: Int) -> String {
        // Chinese, Japanese and Korean count in units of ten thousand; the other languages read K and M.
        let unit: String
        switch FlayerL10n.current {
        case .zhHans, .ja: unit = "万"  // l10n-ignore
        case .zhHant: unit = "萬"  // l10n-ignore
        case .ko: unit = "만"
        default:
            if count >= 1_000_000 { return FlayerL10n.decimal("%.1fM", Double(count) / 1_000_000) }
            return count >= 1_000 ? FlayerL10n.decimal("%.1fK", Double(count) / 1_000) : "\(count)"
        }
        return count >= 10_000 ? FlayerL10n.decimal("%.1f", Double(count) / 10_000) + unit : "\(count)"
    }
}

// MARK: - Center indicator

struct CenterIndicatorView: View {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion
    private var model: FlayerPlayerModel { session.model }

    var body: some View {
        Group {
            if let live = model.live, live.isReconnecting {
                // A dropped live stream: say what is happening and let the user stop it.
                LiveReconnectCard(attempt: live.reconnectAttempt) { session.controller.close() }
            } else {
                phaseIndicator
            }
        }
        .transition(FlayerMotion.transition(.scale(0.95), reduceMotion: reduceMotion))
    }

    /// The large play button of a paused video is not drawn while a floating panel, a sheet or the palette is open over the video
    /// (it would show through the glass as a dark smudge); it is back when the overlay closes.
    static func drawsPlayButton(overlay: FlayerOverlay) -> Bool { overlay == .none }

    @ViewBuilder private var phaseIndicator: some View {
        Group {
            switch model.phase {
            case .opening(let stage):
                // A retry pressed on an error card keeps that card (重试 reads 正在重试…) instead of the progress card.
                if let retrying = session.ui.retryingError {
                    ErrorCard(error: retrying, session: session)
                } else {
                    ProgressCard(title: Self.stageTitle(stage, addressKind: session.controller.openingAddressKind), cancel: session.cancelOpen)
                }
            case .loading:
                if let retrying = session.ui.retryingError {
                    ErrorCard(error: retrying, session: session)
                } else {
                    ProgressCard(title: FL("正在载入…"), cancel: session.cancelOpen)
                }
            case .buffering(let progress):
                VStack(spacing: FlayerSpace.control) {
                    // Without a known cache target the spinner is indeterminate, not an empty ring.
                    Group {
                        if let progress { ProgressView(value: progress).progressViewStyle(.circular) }
                        else { ProgressView().progressViewStyle(.circular) }
                    }
                    .controlSize(.large)
                    .environment(\.colorScheme, .dark)
                    .tint(FlayerPalette.OnVideo.text)
                    Text(FL("正在缓冲…")).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary)
                    if let speed = model.stats?.downloadBytesPerSecond, speed > 0 {
                        Text(FlayerFileFacts.speed(Double(speed)))
                            .flayerFont(.time).foregroundStyle(FlayerPalette.textSecondary)
                    }
                }
                .padding(FlayerMetrics.cardPadding)
                .flayerGlass(.chrome, cornerRadius: FlayerRadius.md)
                .flayerShadow(.hud)
            case .paused:
                // With an overlay open nothing is drawn (and no stale error card takes the place of the button).
                if Self.drawsPlayButton(overlay: session.ui.overlay) {
                    Button(action: session.togglePlay) {
                        Image(systemName: "play.fill")
                            .font(.flayerGlyph(FlayerGlyph.hero, weight: .semibold))
                            .foregroundStyle(FlayerPalette.OnVideo.text)
                            .frame(width: FlayerMetrics.pausedPlayButton, height: FlayerMetrics.pausedPlayButton)
                            .flayerGlass(.chrome, in: Circle(), interactive: true)
                            .flayerShadow(.hud)
                    }
                    .buttonStyle(FlayerPressStyle(focusShape: .circle)).focusEffectDisabled()
                    .accessibilityLabel(FL("播放"))
                }
            case .failed(let error):
                ErrorCard(error: error, session: session)
            case .ended:
                EndedCard(session: session)
            default:
                if let error = session.currentError {
                    ErrorCard(error: error, session: session)
                }
            }
        }
    }

    /// The resolving step is worded for what the address is: a live room, a video page or any other web page.
    static func stageTitle(_ stage: FlayerOpenStage, addressKind: LinkKind?) -> String {
        switch stage {
        case .detectingPlatform: return FL("正在识别平台…")
        case .resolvingRoom:
            switch addressKind {
            case .videoPage: return FL("正在解析视频…")
            case .webPage, .shortLink: return FL("正在解析网页…")
            default: return FL("正在解析直播间…")
            }
        case .fetchingStreams: return FL("正在获取直播流…")
        case .selectingVariant: return FL("正在选择画质与线路…")
        case .probingMedia: return FL("正在分析媒体…")
        case .startingPlayback: return FL("即将开始播放…")
        }
    }
}

private struct LiveReconnectCard: View {
    let attempt: Int
    let stop: () -> Void

    var body: some View {
        HStack(spacing: FlayerMetrics.progressCardGap) {
            FlayerSpinner()
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(FL("直播连接中断，正在重新连接")).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary)
                Text(attempt > 0 ? FL("第 \(attempt) 次尝试 · 网络恢复后会自动继续") : FL("网络恢复后会自动继续"))
                    .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
            }
            FlayerPillButton(title: FL("停止"), style: .secondary, action: stop)
        }
        .padding(.horizontal, FlayerSpace.lg)
        .padding(.vertical, FlayerSpace.md)
        .flayerGlass(.chrome, cornerRadius: FlayerRadius.md)
        .flayerShadow(.hud)
        .accessibilityElement(children: .combine)
    }
}

private struct ProgressCard: View {
    let title: String
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: FlayerMetrics.progressCardGap) {
            FlayerSpinner()
            Text(title).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary)
            FlayerPillButton(title: FL("取消"), style: .secondary, action: cancel)
        }
        .padding(.horizontal, FlayerSpace.lg)
        .padding(.vertical, FlayerSpace.md)
        .flayerGlass(.chrome, cornerRadius: FlayerRadius.md)
        .flayerShadow(.hud)
    }
}

/// A failed open. With nothing playing (the home surface) it is a notice at the top of the content: the content's width, radius 12,
/// the warning glyph, the message in `cardTitle`, the detail in the mono style at 12 (selectable) and compact capsules; it pushes
/// the content down. Over video it is a centred glass card, radius 14, padding 20, with regular capsules.
struct ErrorCard: View {
    let error: FlayerError
    let session: FlayerSession
    @Environment(\.flayerFamily) private var family
    @Environment(\.flayerSnapshot) private var snapshot

    private var isNotice: Bool { Self.usesNotice(family) }
    /// The 重试 of this error is running (FlayerSession.retryFromErrorCard).
    private var isRetrying: Bool { session.ui.retryingError == error }

    /// The detail line: an HTTP status from a drive carries the drive's name in front ("PikPak WebDAV · HTTP 404").
    static func detailLine(_ detail: String?, driveName: String?) -> String? {
        guard let detail, !detail.isEmpty else { return nil }
        guard let driveName, !driveName.isEmpty, detail.hasPrefix("HTTP ") else { return detail }
        return driveName + " · " + detail
    }

    /// Return retries only from the card over video, and only while no overlay is open: the home notice shares its window with
    /// the URL overlay's 打开 and the search field, which own Return then.
    static func retryIsDefault(overlay: FlayerOverlay, isNotice: Bool) -> Bool { overlay == .none && !isNotice }

    /// With nothing playing (the surface family) an error is a notice in the page; over video it is a card.
    static func usesNotice(_ family: FlayerFamily) -> Bool { family == .surface }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.control) {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(FlayerMetrics.errorGlyph)).foregroundStyle(FlayerPalette.warning)
                    .accessibilityHidden(true)
                Text(error.message).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            if let detail = Self.detailLine(error.detail, driveName: session.failedOpenDriveName) {
                Text(detail).flayerFont(size: FlayerMetrics.errorDetailSize, design: .monospaced).foregroundStyle(FlayerPalette.textSecondary).lineLimit(4)
                    .textSelection(.enabled)
            }
            FlayerFlowLayout(spacing: FlayerSpace.sm) {
                ForEach(Array(error.recoveries.enumerated()), id: \.offset) { _, recovery in
                    recoveryButton(recovery)
                }
                FlayerPillButton(title: FL("复制详情"), symbol: "doc.on.doc", style: .secondary, size: buttonSize) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(error.copyableReport, forType: .string)
                    session.ui.showOSD(FL("错误详情已复制"), symbol: "doc.on.doc")
                }
                FlayerPillButton(title: FL("关闭", context: "close"), style: .secondary, size: buttonSize) {
                    session.ui.lastError = nil
                    session.controller.close()
                }
            }
        }
        .padding(isNotice ? FlayerMetrics.noticePadding : FlayerMetrics.cardPadding)
        .frame(maxWidth: isNotice ? .infinity : FlayerMetrics.errorCardMaxWidth, alignment: .leading)
        .modifier(ErrorCardPlate(isNotice: isNotice))
        // VoiceOver hears the message when a card appears and when a new failure replaces it.
        .onAppear { announce() }
        .onChange(of: error) { announce() }
    }

    private func announce() {
        guard snapshot == nil else { return }
        AccessibilityNotification.Announcement(error.message).post()
    }

    private var buttonSize: FlayerPillButton.Size { isNotice ? .compact : .regular }

    @ViewBuilder
    private func recoveryButton(_ recovery: FlayerRecovery) -> some View {
        switch recovery {
        case .retry:
            // Return retries; while the retry runs the button says so and takes no second press.
            // The over-video card is as wide for the retrying label as for the idle one (a retry never changes its height), and the
            // retrying label stays readable. The notice never shows the retrying label: a retry from it moves to the player.
            FlayerPillButton(title: isRetrying ? FL("正在重试…") : FL("重试"), symbol: "arrow.clockwise", style: .prominent, size: buttonSize,
                             isEnabled: !isRetrying, isDefault: Self.retryIsDefault(overlay: session.ui.overlay, isNotice: isNotice),
                             disabledTextRole: .textSecondary, reservedTitles: isNotice ? [] : [FL("重试"), FL("正在重试…")]) { session.retryFromErrorCard(error) }
        case .switchEngine(let engine):
            FlayerPillButton(title: engine == .mpv ? FL("改用 mpv 内核") : FL("改用系统内核"), style: .secondary, size: buttonSize) {
                Task {
                    do { try await session.controller.switchEngine(engine) }
                    catch is CancellationError {}
                    catch let error as FlayerError where error.category == .cancelled {}
                    catch { session.report(error as? FlayerError ?? FlayerError(category: .engineUnavailable, message: FL("切换内核失败"), detail: error.localizedDescription)) }
                }
            }
        case .chooseLowerQuality:
            if session.hasMedia {
                FlayerPillButton(title: FL("降低画质"), style: .secondary, size: buttonSize) { session.ui.toggleInspector(.live) }
            } else {
                // Nothing is loaded, so there is no live inspector to pick from: reopen at the data-saver tier.
                FlayerPillButton(title: FL("用较低画质重试"), style: .secondary, size: buttonSize) { session.retryLastOpen(livePolicy: .dataSaver) }
            }
        case .switchLiveLine:
            if session.hasMedia {
                FlayerPillButton(title: FL("切换线路"), style: .secondary, size: buttonSize) { session.ui.toggleInspector(.live) }
            }
        case .openLiveBrowserLogin(let page):
            // The sign-in window for the page's platform; a site that has no login in Flayer offers no button.
            if let platform = LoginPlatforms.platform(forPage: page) {
                FlayerPillButton(title: FL("登录\(platform.displayName)"), symbol: "person.crop.circle", style: .secondary, size: buttonSize) {
                    // After the login the failed open is retried once.
                    FlayerLoginWindowController.show(platform: platform, session: session, retry: LoginRetryOnce { [weak session] in session?.retryLastOpen() })
                }
            }
        case .installDependency(let name):
            // Components ship inside Flayer.app; a missing one means a damaged install.
            FlayerPillButton(title: FL("查看\(name)状态"), symbol: "shippingbox", style: .secondary, size: buttonSize) {
                session.onShowSettings?(name.contains("mpv") || name.contains("ffprobe") ? .engine : .live)
            }
        case .openSettings(let pane):
            FlayerPillButton(title: FL("打开设置"), style: .secondary, size: buttonSize) { session.onShowSettings?(pane) }
        case .revealFile(let url):
            FlayerPillButton(title: FL("在访达中显示"), style: .secondary, size: buttonSize) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
    }
}

/// What an error is drawn on: the notice plate on the home surface, a glass card over video.
private struct ErrorCardPlate: ViewModifier {
    let isNotice: Bool

    func body(content: Content) -> some View {
        if isNotice {
            content.background(RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(FlayerPalette.quietFill))
        } else {
            content.flayerGlass(.chrome, cornerRadius: FlayerRadius.md).flayerShadowOverVideo(.hud)
        }
    }
}

/// An indeterminate spinner drawn as a ring with a turning arc in the on-video text colour, so it reads on the glass in both
/// appearances (the system spinner takes the system's colours). It holds still under Reduce Motion and in snapshots.
struct FlayerSpinner: View {
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    var body: some View {
        TimelineView(.animation(paused: reduceMotion || snapshot != nil)) { context in
            let turn = reduceMotion || snapshot != nil ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9
            ZStack {
                Circle().stroke(FlayerPalette.OnVideo.text.opacity(FlayerMetrics.spinnerTrackOpacity), lineWidth: FlayerMetrics.spinnerLine)
                Circle().trim(from: 0, to: FlayerMetrics.spinnerArc)
                    .stroke(FlayerPalette.OnVideo.text, style: StrokeStyle(lineWidth: FlayerMetrics.spinnerLine, lineCap: .round))
                    .rotationEffect(.degrees(turn * 360))
            }
            .frame(width: FlayerMetrics.spinnerSize, height: FlayerMetrics.spinnerSize)
        }
        .accessibilityHidden(true)
    }
}

/// The one-line title of the countdown card that plays the next item.
enum EndedCardRules {
    /// An episode of a 影视 series says which one comes next; anything else names the next item (or just says there is one).
    static func title(left: Int, nextTitle: String?, vodEpisode: Int?) -> String {
        if let vodEpisode { return FL("\(left) 秒后播放下一集：第 \(vodEpisode) 集") }
        return nextTitle.map { FL("\(left) 秒后播放：\($0)") } ?? FL("\(left) 秒后播放下一个")
    }
}

/// What is shown when playback has ended. The buttons of the plain ended state (replay, next) stand directly on the video:
/// the prominent pill carries the hud shadow and the secondary pill its own chrome glass capsule, so both read on a bright
/// and on a dark frame without a card behind them. The auto-advance countdown follows the same rule: a centred one-line
/// title on its own chrome glass capsule (the backing of the top-bar title) above the same two pills; there is no card.
private struct EndedCard: View {
    let session: FlayerSession
    @ObservedObject private var playlist: PlaylistStore
    init(session: FlayerSession) {
        self.session = session
        self.playlist = session.controller.playlist
    }
    @Environment(\.flayerCountdownNow) private var frozenNow

    var body: some View {
        let advance = session.controller.autoAdvance
        if let deadline = advance.deadline {
            VStack(spacing: FlayerSpace.control) {
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    let left = max(0, Int(ceil(deadline.timeIntervalSince(frozenNow ?? context.date))))
                    Text(EndedCardRules.title(left: left, nextTitle: advance.nextTitle, vodEpisode: session.vodEndedNextEpisodeNumber))
                        .flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary)
                        .monospacedDigit()
                        .lineLimit(1).truncationMode(.middle)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, FlayerMetrics.capsulePadding)
                        .padding(.vertical, FlayerMetrics.capsuleVerticalPadding)
                        .frame(minHeight: FlayerMetrics.capsuleHeight)
                        .flayerGlass(.chrome, in: Capsule())
                        .flayerShadow(.hud)
                        .frame(maxWidth: FlayerMetrics.errorCardMaxWidth)
                }
                HStack(spacing: FlayerSpace.control) {
                    FlayerPillButton(title: FL("立即播放"), symbol: "forward.end.fill", style: .prominent) { advance.advanceNow() }
                        .flayerShadow(.hud)
                    FlayerPillButton(title: FL("取消"), style: .secondary, onGlass: true) { advance.cancel() }
                        .flayerGlass(.chrome, in: Capsule(), interactive: true)
                        .flayerShadow(.hud)
                }
            }
            .padding(.horizontal, FlayerSpace.chromeInset)
        } else {
            endedActions
        }
    }

    private var endedActions: some View {
        HStack(spacing: FlayerSpace.control) {
            FlayerPillButton(title: FL("重新播放"), symbol: "arrow.counterclockwise", style: .prominent) {
                session.controller.seek(.absolute(0))
                session.controller.play()
            }
            .flayerShadow(.hud)
            if playlist.canGoNext {
                FlayerPillButton(title: FL("下一个"), symbol: "forward.end.fill", style: .secondary, onGlass: true) {
                    playlist.requestNext()
                }
                .flayerGlass(.chrome, in: Capsule(), interactive: true)
                .flayerShadow(.hud)
            }
        }
    }
}

// MARK: - OSD

struct OSDView: View {
    let item: FlayerOSDItem

    var body: some View {
        HStack(spacing: FlayerSpace.sm) {
            if let symbol = item.symbol {
                Group {
                    if let value = item.symbolValue {
                        Image(systemName: symbol, variableValue: min(max(value, 0), 1)).symbolRenderingMode(.monochrome)
                    } else {
                        Image(systemName: symbol)
                    }
                }
                .font(.flayerGlyph(FlayerGlyph.sm + 1, weight: .semibold)).foregroundStyle(FlayerPalette.accent)
            }
            Text(item.text).flayerFont(.headline).foregroundStyle(FlayerPalette.textPrimary).lineLimit(2)
            if let level = item.level {
                ZStack(alignment: .leading) {
                    Capsule().fill(FlayerPalette.trackBackground)
                    Capsule().fill(FlayerPalette.played).frame(width: FlayerMetrics.osdLevelWidth * level)
                }
                .frame(width: FlayerMetrics.osdLevelWidth, height: FlayerMetrics.osdLevelHeight)
            }
        }
        .padding(.horizontal, FlayerSpace.pill)
        .frame(minHeight: FlayerMetrics.osdMinHeight)
        .flayerGlass(.chrome, in: Capsule())
        .flayerShadow(.hud)
    }
}

/// The persistent pill of a held arrow: the direction glyph and the speed, in the glass of the OSD pills.
struct HoldRatePill: View {
    let indicator: FlayerHoldIndicator

    var body: some View {
        HStack(spacing: FlayerSpace.sm) {
            Image(systemName: indicator.symbol)
                .font(.flayerGlyph(FlayerGlyph.sm + 1, weight: .semibold)).foregroundStyle(FlayerPalette.accent)
            Text(indicator.text).flayerFont(.headline).foregroundStyle(FlayerPalette.textPrimary).monospacedDigit()
        }
        .padding(.horizontal, FlayerSpace.pill)
        .frame(minHeight: FlayerMetrics.osdMinHeight)
        .flayerGlass(.chrome, in: Capsule())
        .flayerShadow(.hud)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(indicator.accessibilityLabel)
    }
}
