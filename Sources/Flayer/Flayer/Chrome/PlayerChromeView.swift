import SwiftUI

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

/// What the layers measure for each other. Not published by itself, so that a measurement evaluates only the views that use it.
@MainActor
final class PlayerMeasures: ObservableObject {
    let bounds = FlayerLocal(FlayerChromeBounds())
    let osdHeight = FlayerLocal<CGFloat?>(nil)

    static func moved(_ now: CGFloat?, _ next: CGFloat?) -> Bool {
        switch (now, next) {
        case (nil, nil): return false
        case let (lhs?, rhs?): return abs(lhs - rhs) > 0.5
        default: return true
        }
    }
}

/// Root SwiftUI overlay above the video. It reads nothing of the film itself: every layer is a view of its own that reads what it draws,
/// so that a film that starts does not evaluate all of it at once.
struct PlayerChromeView: View {
    let session: FlayerSession
    /// The main window has the pages in a host of their own under this one (`RoomPagesView`); everywhere else they are part of this view.
    var embedsPages = true
    @StateObject private var measures = PlayerMeasures()

    var body: some View {
        ZStack {
            PlayerSnapshotGround(session: session)
            PlayerHitArea(session: session)
            PlayerLayer(session: session)
            if embedsPages { PlayerEmbeddedPages(session: session) }
            PlayerNotes(session: session, measures: measures, bounds: measures.bounds, osdHeight: measures.osdHeight)
            PlayerHUDs(session: session)
            VodPlaybackObserver(session: session)
            PlayerStreamObserver(session: session)
            PlayerOverlays(session: session, bounds: measures.bounds)
            PlayerDropMark(session: session)
        }
        .coordinateSpace(name: FlayerChromeSpace.name)
        .onPreferenceChange(FlayerTopChromeMaxYKey.self) { [measures] value in
            if PlayerMeasures.moved(measures.bounds.value.topChromeMaxY, value) { measures.bounds.value.topChromeMaxY = value }
        }
        .onPreferenceChange(FlayerOSDHeightKey.self) { [measures] value in
            if measures.osdHeight.value != value { measures.osdHeight.value = value }
        }
        .onPreferenceChange(FlayerTransportMinYKey.self) { [measures] value in
            if PlayerMeasures.moved(measures.bounds.value.transportMinY, value) { measures.bounds.value.transportMinY = value }
        }
        .onContinuousHover { phase in
            if case .active = phase { session.ui.noteActivity() }
        }
        .modifier(RoomDropTarget(session: session))
        .modifier(PlayerRootFamily(session: session))
        .focusEffectDisabled()
    }
}

/// While media is loaded everything here is drawn over video: the on-video family. Otherwise it stands on the film's ground.
/// Both are dark in either system appearance; the pages keep the room's family while they fade.
struct PlayerRootFamily: ViewModifier {
    let session: FlayerSession

    /// Not before the camera has arrived: what a file says of itself changes many times in the first moments.
    static func isOnVideo(_ session: FlayerSession) -> Bool { !session.ui.controlsWait() && session.hasMedia }

    func body(content: Content) -> some View {
        let isOnVideo = Self.isOnVideo(session)
        content
            .flayerFamilyRoot(isOnVideo ? .onVideo : .room)
            .tint(isOnVideo ? nil : Color(nsColor: session.ui.stage.ink.tint))
    }
}

/// The ground is a view of its own under this one (`RoomStageView`); an offscreen picture has only this view and draws it here.
private struct PlayerSnapshotGround: View {
    let session: FlayerSession
    @Environment(\.flayerSnapshot) private var snapshot

    var body: some View {
        if snapshot != nil, !session.hasMedia { RoomGroundView(stage: session.ui.stage) }
    }
}

private struct PlayerEmbeddedPages: View {
    let session: FlayerSession

    var body: some View {
        if !session.hasMedia || session.ui.roomMove != nil { RoomPagesView(session: session) }
    }
}

struct PlayerOverlays: View {
    let session: FlayerSession
    @ObservedObject var bounds: FlayerLocal<FlayerChromeBounds>

    var body: some View {
        // The controls fade under an overlay but keep their places, so what is measured by them does not move.
        RoomOverlaysView(session: session)
            .environment(\.flayerChromeBounds, PlayerRootFamily.isOnVideo(session) && !session.ui.isMiniMode ? bounds.value : FlayerChromeBounds())
    }
}

/// The OSD, the actionable notice under it and the pill of a held arrow.
private struct PlayerNotes: View {
    let session: FlayerSession
    let measures: PlayerMeasures
    @ObservedObject var bounds: FlayerLocal<FlayerChromeBounds>
    @ObservedObject var osdHeight: FlayerLocal<CGFloat?>
    @Environment(\.flayerReduceMotion) private var reduceMotion
    private var ui: FlayerUIState { session.ui }

    var body: some View {
        ZStack {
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
            FlayerActionNoticeLive(session: session, osdHeight: osdHeight.value, showChrome: !ui.controlsWait() && session.controlsShown,
                                   transportMinY: bounds.value.transportMinY)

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
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: ui.osd)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: ui.holdIndicator)
    }
}

struct PlayerHUDs: View {
    let session: FlayerSession
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceMotion) private var reduceMotion
    private var ui: FlayerUIState { session.ui }

    var body: some View {
        if !ui.controlsWait(), session.hasMedia, !ui.isMiniMode {
            let shown = session.controlsShown
            VStack(alignment: .trailing, spacing: FlayerSpace.sm) {
                if ui.options.briefInfo && !shown && !ui.overlayHidesControls { BriefInfoView(session: session) }
                if ui.options.playbackInfoOverlay { PlaybackInfoHUD(session: session) }
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.top, shown ? FlayerMetrics.hudTopInsetWithChrome : FlayerMetrics.hudTopInsetWithoutChrome)
            .padding(.trailing, FlayerSpace.chromeInset + (session.listShown ? PlayerListLayer.column(scale: textScale) : 0))
            .allowsHitTesting(false)
            .animation(FlayerMotion.adaptive(FlayerMotion.chrome, reduceMotion: reduceMotion), value: shown)
            .modifier(RoomLit(lights: ui.roomLights, side: .player))
        }
    }
}

/// A drop onto the playing video: shows where it lands (the home screen draws its own target).
private struct PlayerDropMark: View {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        if session.ui.dropTargeted && session.filmIsHere {
            RoundedRectangle(cornerRadius: FlayerMetrics.homeDropRadius, style: .continuous)
                .strokeBorder(FlayerPalette.mark, style: StrokeStyle(lineWidth: FlayerMetrics.dropHighlightWidth, dash: FlayerMetrics.dropDash))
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
}

/// Everything of the player: the backdrops of what has no picture, the subtitles and the controls. Its surroundings are its own, so that
/// a film that starts changes nothing for all of it at once. Put up before the first film, it is kept from clicks, focus and VoiceOver
/// by its host (`FlayerChromeHostingView.isAside`).
struct PlayerLayer: View {
    let session: FlayerSession

    var body: some View {
        if session.ui.playerMounted || session.hasMedia {
            Group {
                if session.ui.isMiniMode { PlayerMiniContent(session: session) } else { PlayerContent(session: session) }
            }
            .modifier(RoomLit(lights: session.ui.roomLights, side: .player))
            .id(session.ui.playerNumber)
            .flayerFamilyRoot(.onVideo)
            .tint(Color?.none)
        }
    }
}

private struct PlayerMiniContent: View {
    let session: FlayerSession

    var body: some View {
        ZStack {
            PlayerBackdrops(session: session)
            SubtitleOverlayView(session: session)
            PlayerFade(session: session, holdsPointer: true) {
                MiniChromeView(session: session).flayerTextScaleCap(1.15)
            }
        }
        .modifier(PlayerCovered(session: session))
    }
}

private struct PlayerContent: View {
    let session: FlayerSession

    var body: some View {
        ZStack {
            PlayerBackdrops(session: session)
            PlayerSubtitles(session: session)
            PlayerFade(session: session) { PlayerShades() }
            PlayerListDark(session: session)
            Group {
                PlayerCentre(session: session)
                PlayerFade(session: session) { PlayerControls(session: session) }
                PlayerListLayer(session: session)
                    .environment(\.roomInk, session.ui.stage.ink)
            }
            .modifier(PlayerCovered(session: session))
        }
    }
}

/// An open overlay keeps keyboard focus and VoiceOver to itself.
private struct PlayerCovered: ViewModifier {
    let session: FlayerSession

    func body(content: Content) -> some View {
        let covered = session.ui.overlay != .none
        content.disabled(covered).accessibilityHidden(covered)
    }
}

/// What stands in for the picture: the cover of music, and the picture that is on another screen.
struct PlayerBackdrops: View {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        if !session.ui.controlsWait() {
            ZStack {
                if AudioOnlyBackdrop.isShown(in: session) {
                    AudioOnlyBackdrop(session: session, inspectorInset: session.ui.isMiniMode ? nil : session.listShown ? PlayerListLayer.column(scale: textScale) : 0)
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
                if session.controller.route.externalPlaybackActive {
                    AirPlayActiveBackdrop(session: session).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
            }
            .animation(FlayerMotion.adaptive(FlayerMotion.emphasized, reduceMotion: reduceMotion), value: session.listShown)
        }
    }
}

struct PlayerSubtitles: View {
    let session: FlayerSession
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        if !session.ui.controlsWait() {
            let lifted = session.controlsShown
            SubtitleOverlayView(session: session, liftsAboveTransport: lifted)
                .animation(FlayerMotion.adaptive(FlayerMotion.chrome, reduceMotion: reduceMotion), value: lifted)
        }
    }
}

/// What is said in the middle of the picture, over the whole picture gone dark. Not before the camera has arrived: until then the still
/// of the film is on screen, and a ring that turns would cost a frame each.
struct PlayerCentre: View {
    let session: FlayerSession
    @Environment(\.flayerIncreaseContrast) private var increaseContrast
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerTextScale) private var textScale

    /// Whether there is room for it beside an open list: for a message, or for the play button of a paused film.
    static func fits(left: CGFloat, speaks: Bool) -> Bool { left >= (speaks ? RoomMetrics.playerMessageRoom : RoomMetrics.playerPlayRoom) }

    var body: some View {
        if !session.ui.controlsWait(), session.hasMedia {
            GeometryReader { proxy in content(width: proxy.size.width) }
        }
    }

    private func content(width: CGFloat) -> some View {
        let column = PlayerListLayer.column(scale: textScale, window: width), left = width - column
        let demand = CenterIndicatorView.demand(in: session), says = CenterIndicatorView.speaks(in: session)
        // Beside the list, in the middle of what it leaves. Without room there the list has the picture to itself: opened from the button
        // of an error it is what the user wants to see, and what was said comes back when it closes.
        let beside = session.listShown, shown = !beside || Self.fits(left: left, speaks: says), speaks = says && shown
        return ZStack {
                if speaks {
                    RoomPalette.playerDim(increasedContrast: increaseContrast).allowsHitTesting(false).accessibilityHidden(true)
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                        .flayerLayoutProbe("player.center.dim")
                }
                PlayerMiddle(trailing: beside && shown ? column : 0) { if shown { CenterIndicatorView(session: session).flayerLayoutProbe("player.center") } }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: speaks)
        // Something that waits for an answer comes up under a list that leaves no room for it: then the list goes. A load passes by
        // itself, and the film that is loading may have been chosen in that very list.
        .onChange(of: demand, initial: true) { _, demand in
            if let demand, demand != .opening, session.listIsOpen, !Self.fits(left: left, speaks: true) { session.ui.inspectorVisible = false }
        }
    }
}

/// At the top the back button with the film's name beside it, and at the lower edge the line and the row of signs and words.
private struct PlayerControls: View {
    let session: FlayerSession

    var body: some View {
        GeometryReader { proxy in
            controls(proxy.size)
        }
    }

    private func controls(_ size: CGSize) -> some View {
        let height = size.height, covered = session.listShown && PlayerListLayer.isLow(height)
        let back = TopBarView.place(in: session), lead = back.x + RoomMetrics.playerBackButton + RoomMetrics.playerTitleLead
        // Each on its own edge: in a very low window they come close to each other and neither pushes the other out.
        return ZStack(alignment: .bottom) {
            TopBarView(session: session).frame(maxHeight: .infinity, alignment: .top)
            ZStack(alignment: .bottom) {
                PlayerTitleBlock(session: session)
                    // The lowest windows have the line right under the button, and the narrowest have room for the name only at its own size.
                    .flayerTextScaleCap(min(height < RoomMetrics.playerFlat ? RoomMetrics.playerTitleFlatScale : .infinity,
                                            max((size.width - lead - RoomMetrics.playerMargin) / RoomMetrics.playerTitleRoom, 1)))
                    .frame(height: RoomMetrics.playerBackButton)
                    .padding(.leading, lead)
                    .padding(.trailing, RoomMetrics.playerMargin)
                    .padding(.top, back.y)
                    .focusSection()
                    .frame(maxHeight: .infinity, alignment: .top)
                TransportBarView(session: session, windowHeight: height)
                    .onPreferenceChange(PlayerWordsFoldedKey.self) { [ui = session.ui] folded in
                        if ui.wordsFolded != folded { ui.wordsFolded = folded }
                    }
                    .flayerLayoutProbe("player.transport")
                    .focusSection()
                    .onHover { session.ui.pointerInsideChrome = $0 }
            }
            // In a low window the open list has their place.
            .modifier(PlayerRowCover(session: session, covered: covered))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The name and the row under the open list of a low window are not there for the eye, the pointer, VoiceOver or the keyboard. A focus
/// that was in them goes back to the player.
struct PlayerRowCover: ViewModifier {
    let session: FlayerSession
    let covered: Bool
    @Environment(\.flayerKeyboardFocus) private var windowFocus

    func body(content: Content) -> some View {
        let row = session.ui.rowFocus
        // Read before the row is disabled, which takes the focus from it.
        let heldFocus = covered && row.isActive
        content
            .opacity(covered ? 0 : 1).allowsHitTesting(!covered).accessibilityHidden(covered).disabled(covered)
            .environment(\.flayerKeyboardFocus, windowFocus === session.ui.keyboardFocus ? row : windowFocus)
            .onChange(of: covered) { if heldFocus { session.onWindowCommand?(.resignControlFocus) } }
    }
}

/// The picture as something to click: once toggles playback, twice full screen; with a list open either only closes it. Either gives the
/// keys back to the player. Not while the camera moves; a view of its own, so that the controls are not evaluated when it starts and
/// when it arrives.
private struct PlayerHitArea: View {
    let session: FlayerSession

    var body: some View {
        FlayerPalette.OnVideo.canvas.opacity(0.001)
            .modifier(PlayerPicturePress(session: session))
            .allowsHitTesting(session.ui.roomMove == nil)
    }
}

/// What a press on the picture does; the words that lie on it and do nothing themselves answer in the same way.
struct PlayerPicturePress: ViewModifier {
    let session: FlayerSession

    func body(content: Content) -> some View {
        content.gesture(TapGesture(count: 2).onEnded { session.pictureClicked(twice: true) }
            .exclusively(before: TapGesture().onEnded { session.pictureClicked(twice: false) }))
    }
}

extension FlayerSession {
    func pictureClicked(twice: Bool) {
        guard ui.roomMove == nil else { return }
        onWindowCommand?(.resignControlFocus)
        if listShown { ui.inspectorVisible = false; return }
        if twice { onToggleFullscreen?() } else { togglePlay() }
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

/// What the title block has to say. A loaded item always has at least a fact.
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

/// The way back, beside the window's buttons; in full screen, where there are none, in the corner.
struct TopBarView: View {
    let session: FlayerSession

    static func place(in session: FlayerSession) -> CGPoint { session.ui.isFullscreen ? RoomMetrics.playerBackFullscreen : RoomMetrics.playerBack }

    var body: some View {
        let place = Self.place(in: session)
        FlayerIconButton(symbol: "chevron.left", label: FL("返回"), size: RoomMetrics.playerBackButton) { session.leavePlayback() }
            .environment(\.flayerFamily, .room)
            .flayerLayoutProbe("player.top.back")
            .background(GeometryReader { proxy in
                Color.clear.preference(key: FlayerTopChromeMaxYKey.self, value: proxy.frame(in: .named(FlayerChromeSpace.name)).maxY)
            })
            .padding(.leading, place.x)
            .padding(.top, place.y)
            .frame(maxWidth: .infinity, alignment: .leading)
            .flayerLayoutProbe("player.top.bar")
            .focusSection()
    }
}

/// The facts beside the title: of a live room where it is and how many watch, of a file how sharp it is and how its light is
/// shown. Everything else about a file is in 媒体信息.
enum MediaFacts {
    @MainActor static func now(model: FlayerPlayerModel, hdr: FlayerHDRPresentation?, route: PlaybackRouteState?) -> [PlayerFact] {
        var facts: [PlayerFact] = []
        if let live = model.live {
            facts.append(PlayerFact(text: live.platform.displayName))
            if let streamer = live.streamer { facts.append(PlayerFact(text: streamer, room: .shortens)) }
            if let viewers = live.viewerCount { facts.append(PlayerFact(text: FL("\(viewersText(viewers)) 人在看"), room: .goes)) }
        } else if let media = model.media {
            if let height = media.height, height > 0, !media.isAudioOnly { facts.append(PlayerFact(text: resolution(height))) }
            if media.hdr != .sdr { facts.append(light(media.hdr, shown: hdr)) }
        }
        if route?.externalPlaybackActive == true { facts.append(PlayerFact(text: "AirPlay")) }
        return facts
    }

    static func resolution(_ height: Int) -> String {
        height >= 2000 ? "\(height >= 4000 ? "8K" : "4K") \(height)p" : "\(height)p"
    }

    @MainActor static func light(_ kind: FlayerHDRKind, shown: FlayerHDRPresentation?) -> PlayerFact {
        let output = shown?.output ?? .sdr
        if output.isEDR { return PlayerFact(text: name(kind) + " EDR", help: shown?.reason) }
        if output.isToneMapped { return PlayerFact(text: name(kind) + " → SDR", help: shown?.reason) }
        return PlayerFact(text: name(kind))
    }

    private static func name(_ kind: FlayerHDRKind) -> String {
        switch kind {
        case .sdr: return "SDR"
        case .hdr10: return "HDR10"
        case .hdr10Plus: return "HDR10+"
        case .hlg: return "HLG"
        case .dolbyVision: return FL("杜比视界")
        }
    }

    static func viewersText(_ count: Int) -> String {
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
                LiveReconnectCard(attempt: live.reconnectAttempt) { session.leavePlayback() }
            } else {
                phaseIndicator
            }
        }
        .transition(FlayerMotion.transition(.scale(0.95), reduceMotion: reduceMotion))
    }

    /// The large play button of a paused video is not drawn while a floating panel, a sheet or the palette is open over the video
    /// (it would show through the glass as a dark smudge); it is back when the overlay closes.
    static func drawsPlayButton(overlay: FlayerOverlay, controlsStayOut: Bool = false) -> Bool { overlay == .none && !controlsStayOut }

    /// Something is said in the middle of the picture (not only the play button of a paused film): the picture goes dark behind it.
    static func speaks(in session: FlayerSession) -> Bool {
        if session.model.live?.isReconnecting == true || session.awaitsFirstPicture { return true }
        switch session.model.phase {
        case .opening, .loading, .buffering, .failed, .ended: return true
        case .paused: return false
        default: return session.currentError != nil
        }
    }

    /// What is said and has something to press: a cancel, a retry, the countdown. (Buffering passes by itself.)
    enum Demand { case opening, reconnecting, failed, ended }
    static func demand(in session: FlayerSession) -> Demand? {
        if session.model.live?.isReconnecting == true { return .reconnecting }
        // An error that came before the first picture is the thing to say.
        if session.awaitsFirstPicture, session.currentError == nil { return .opening }
        switch session.model.phase {
        case .opening, .loading: return .opening
        case .failed: return .failed
        case .ended: return .ended
        case .buffering, .paused: return nil
        default: return session.currentError != nil ? .failed : nil
        }
    }

    @ViewBuilder private var phaseIndicator: some View {
        Group {
            switch model.phase {
            case .opening(let stage):
                // A retry pressed on an error card keeps that card (重试 reads 正在重试…) instead of the progress card.
                if let retrying = session.ui.retryingError {
                    ErrorCard(error: retrying, session: session)
                } else {
                    ProgressCard(title: Self.stageTitle(stage, addressKind: session.controller.openingAddressKind, note: session.controller.openingNote),
                                 session: session, cancel: session.cancelOpen)
                }
            case .loading:
                if let retrying = session.ui.retryingError {
                    ErrorCard(error: retrying, session: session)
                } else {
                    ProgressCard(title: FL("正在载入…"), session: session, cancel: session.cancelOpen)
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
                    Text(FL("正在缓冲…")).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).flayerLayoutProbe("player.center.title")
                    PlayerBufferNote(session: session)
                }
                .modifier(PlayerSlowDriveNote(session: session))
            case .paused:
                // With an overlay open nothing is drawn (and no stale error card takes the place of the button). Over the audio
                // backdrop the button would cover the title; the transport and a click on the free area resume.
                if Self.drawsPlayButton(overlay: session.ui.overlay, controlsStayOut: session.ui.controlsStayOut) && !AudioOnlyBackdrop.isShown(in: session) {
                    Button(action: session.togglePlay) {
                        Image(systemName: "play.fill")
                            .font(.flayerGlyph(FlayerGlyph.hero, weight: .semibold))
                            .foregroundStyle(FlayerPalette.OnVideo.text)
                            .frame(width: FlayerMetrics.pausedPlayButton, height: FlayerMetrics.pausedPlayButton)
                            .roomGlass(in: Circle(), tint: RoomGlassTint.overVideo, neutral: true)
                    }
                    .buttonStyle(FlayerPressStyle(focusShape: .circle)).focusEffectDisabled()
                    .accessibilityLabel(FL("播放"))
                    .flayerLayoutProbe("player.center.play")
                }
            case .failed(let error):
                ErrorCard(error: error, session: session)
            case .ended:
                EndedCard(session: session)
            default:
                if let error = session.currentError {
                    ErrorCard(error: error, session: session)
                } else if session.awaitsFirstPicture {
                    ProgressCard(title: FL("正在载入…"), session: session, cancel: session.leavePlayback).flayerLayoutProbe("player.center.waiting")
                }
            }
        }
    }

    /// The resolving step is worded for what the address is: a live room, a video page or any other web page.
    /// `note` is what the open waits for before it can go on (正在启动 QuarkFS…); it says more than the stage.
    static func stageTitle(_ stage: FlayerOpenStage, addressKind: LinkKind?, note: String? = nil) -> String {
        if let note { return note }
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

/// A dropped live stream, said in the middle of the picture.
private struct LiveReconnectCard: View {
    let attempt: Int
    let stop: () -> Void

    var body: some View {
        VStack(spacing: FlayerSpace.md) {
            FlayerSpinner()
            Text(FL("直播连接中断，正在重新连接")).flayerFont(.roomDialogTitle).foregroundStyle(FlayerPalette.textPrimary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Text(attempt > 0 ? FL("第 \(attempt) 次尝试 · 网络恢复后会自动继续") : FL("网络恢复后会自动继续"))
                .flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            FlayerPillButton(title: FL("停止"), style: .secondary, action: stop)
        }
        .frame(maxWidth: RoomMetrics.playerMessageWidth)
        .accessibilityElement(children: .contain)
    }
}

private struct ProgressCard: View {
    let title: String
    let session: FlayerSession
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: FlayerSpace.md) {
            FlayerSpinner()
            VStack(spacing: FlayerSpace.gap) {
                Text(title).flayerFont(.roomLine).foregroundStyle(FlayerPalette.textPrimary).multilineTextAlignment(.center)
                    .flayerLayoutProbe("player.center.title")
                PlayerBufferNote(session: session)
            }
            FlayerPillButton(title: FL("取消"), style: .secondary, action: cancel)
        }
        .frame(maxWidth: RoomMetrics.playerMessageWidth)
        .modifier(PlayerSlowDriveNote(session: session))
    }
}

/// A failed open. With nothing playing (the home surface) it is a notice at the top of the content: the content's width, radius 12,
/// the warning glyph, the message in `cardTitle`, the detail in the mono style at 12 (selectable) and compact capsules; it pushes
/// the content down. Over video it stands in the middle of the darkened picture, without a card, with regular capsules.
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

    /// With nothing playing (the room and the surface family) an error is a notice in the page; over video it is a card.
    static func usesNotice(_ family: FlayerFamily) -> Bool { family != .onVideo }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.control) {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(FlayerMetrics.errorGlyph)).foregroundStyle(FlayerPalette.warning)
                    .accessibilityHidden(true)
                Text(error.message).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if isNotice { Spacer(minLength: 0) }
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
                    session.leavePlayback()
                }
            }
        }
        .padding(isNotice ? FlayerMetrics.noticePadding : 0)
        .frame(maxWidth: isNotice ? .infinity : RoomMetrics.playerMessageWidth, alignment: isNotice ? .leading : .center)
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

/// What an error is drawn on: the notice plate on the home surface, a line at its left in the room, nothing over the darkened video.
private struct ErrorCardPlate: ViewModifier {
    let isNotice: Bool
    @Environment(\.flayerFamily) private var family

    func body(content: Content) -> some View {
        if family == .room {
            content.overlay(alignment: .leading) { Rectangle().fill(FlayerPalette.warning).frame(width: RoomMetrics.noticeRule).accessibilityHidden(true) }
        } else if isNotice {
            content.background(RoundedRectangle(cornerRadius: FlayerRadius.notice, style: .continuous).fill(FlayerPalette.quietFill))
        } else {
            content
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

/// What is shown when playback has ended, directly on the darkened picture: what comes next with its countdown, or play it again.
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
            VStack(spacing: FlayerSpace.lg) {
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    let left = max(0, Int(ceil(deadline.timeIntervalSince(frozenNow ?? context.date))))
                    Text(EndedCardRules.title(left: left, nextTitle: advance.nextTitle, vodEpisode: session.vodEndedNextEpisodeNumber))
                        .flayerFont(.roomDialogTitle).foregroundStyle(FlayerPalette.textPrimary)
                        .monospacedDigit()
                        .lineLimit(1).truncationMode(.middle)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: RoomMetrics.playerMessageWidth)
                }
                HStack(spacing: FlayerSpace.control) {
                    FlayerPillButton(title: FL("立即播放"), symbol: "forward.end.fill", style: .prominent) { advance.advanceNow() }
                    FlayerPillButton(title: FL("取消"), style: .secondary) { advance.cancel() }
                }
            }
        } else {
            HStack(spacing: FlayerSpace.control) {
                FlayerPillButton(title: FL("重新播放"), symbol: "arrow.counterclockwise", style: .prominent) {
                    session.controller.seek(.absolute(0))
                    session.controller.play()
                }
                if playlist.canGoNext {
                    FlayerPillButton(title: FL("下一个"), symbol: "forward.end.fill", style: .secondary) { playlist.requestNext() }
                }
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
                .font(.flayerGlyph(FlayerGlyph.sm + 1, weight: .semibold)).foregroundStyle(FlayerPalette.mark)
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
        .roomGlass(in: Capsule(), tint: RoomGlassTint.toast, interactive: false, neutral: true)
    }
}

/// The persistent pill of a held arrow: the direction glyph and the speed, in the glass of the OSD pills.
struct HoldRatePill: View {
    let indicator: FlayerHoldIndicator

    var body: some View {
        HStack(spacing: FlayerSpace.sm) {
            Image(systemName: indicator.symbol)
                .font(.flayerGlyph(FlayerGlyph.sm + 1, weight: .semibold)).foregroundStyle(FlayerPalette.mark)
            Text(indicator.text).flayerFont(.headline).foregroundStyle(FlayerPalette.textPrimary).monospacedDigit()
        }
        .padding(.horizontal, FlayerSpace.pill)
        .frame(minHeight: FlayerMetrics.osdMinHeight)
        .roomGlass(in: Capsule(), tint: RoomGlassTint.toast, interactive: false, neutral: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(indicator.accessibilityLabel)
    }
}
