import SwiftUI

/// The controls at the lower edge: the line and one row of signs, time and words, all directly on the picture.
struct TransportBarView: View {
    let session: FlayerSession
    var windowHeight: CGFloat = .infinity

    /// How wide the translate sheet expects the row to be while it is not measured yet.
    enum Tier: Equatable {
        case full, medium, compact

        init(width: CGFloat) {
            if width < RoomMetrics.playerTight { self = .compact }
            else if width < RoomMetrics.playerNarrow { self = .medium }
            else { self = .full }
        }
    }

    /// One control of the row.
    enum Control: Hashable, CaseIterable {
        case previous, seekBack, play, seekForward, next, time, liveState, backToLive, speed, airPlay, volume, words, options, pictureInPicture, fullscreen
    }

    /// What plays, as far as the row depends on it.
    struct Source: Equatable {
        var queueCount = 0
        var canSeek = true
        var isLive = false
        /// The length of the film; a broadcast without one has its state where a film has its time.
        var duration: Double? = 0
        /// The speed when it is not 1 and can be changed.
        var speed: Double?
        var airPlayShown = false
        var canPictureInPicture = false
        /// What the live state says besides its badge.
        var badge = ""
        var latency: String?
        var elapsed: String?
        var hasLength: Bool { !isLive || duration != nil }
    }

    /// What of the row stands in a window of a width, and how.
    struct Fit: Equatable {
        var controls: [Control]
        /// The signs and words stand closer together.
        var isTight = false
        /// Only where the film is, without its length.
        var isTimeShort = false
        /// 2: the live state with its delay and how long it has been on, 1: without the latter, 0: only the badge, -1: only the badge's sign.
        var liveDetail = 2
        /// Beside the speaker there is room for its bar. Without it a press still mutes, and the wheel sets the volume.
        var hasVolumeBar = true
        /// 选项 is a sign and no word.
        var isOptionsSign = false
        var textScale: CGFloat = 1

        func contains(_ control: Control) -> Bool { controls.contains(control) }
    }

    /// Everything the row has for what plays, in order.
    static func controls(source: Source) -> [Control] {
        // A live stream that cannot seek has no use for the two seek buttons, so they are left out rather than dimmed. The two of the queue
        // come together as well: at one of its ends the one that leads nowhere is dimmed and keeps its place.
        let seeks = !source.isLive || source.canSeek, queue = source.queueCount > 1
        var list: [Control] = []
        if queue { list.append(.previous) }
        if seeks { list.append(.seekBack) }
        list.append(.play)
        if seeks { list.append(.seekForward) }
        if queue { list.append(.next) }
        list.append(source.hasLength ? .time : .liveState)
        if source.isLive && source.hasLength { list.append(.backToLive) }
        if source.speed != nil { list.append(.speed) }
        if source.airPlayShown { list.append(.airPlay) }
        // The last on this side: its bar comes out into the empty middle of the row and moves nothing.
        list.append(.volume)
        list.append(.words)
        if source.canPictureInPicture { list.append(.pictureInPicture) }
        list.append(.fullscreen)
        return list
    }

    /// The one place that decides what a narrower window leaves out: by what the texts really measure, one step after the other, until the
    /// row fits. Everything that goes is in the lists of the words as well, or on a key; play, 选项 and full screen never go.
    static func fit(width: CGFloat, source: Source, scale: CGFloat) -> Fit {
        var fit = Fit(controls: controls(source: source), textScale: scale)
        let room = width - RoomMetrics.playerRowLead - RoomMetrics.playerRowTrail
        func drop(_ gone: Control...) -> (inout Fit) -> Void { { $0.controls.removeAll { gone.contains($0) } } }
        let steps: [(inout Fit) -> Void] = [
            { $0.isTight = true }, { $0.hasVolumeBar = false },
            { fit in if let at = fit.controls.firstIndex(of: .words) { fit.controls[at] = .options } },
            drop(.previous, .next), { $0.liveDetail = 1 }, drop(.seekBack, .seekForward), drop(.pictureInPicture), drop(.airPlay), drop(.speed), drop(.backToLive),
            { $0.isTimeShort = true; $0.liveDetail = 0 },
            { $0.liveDetail = -1 },
            { $0.textScale = min($0.textScale, 1) },
            { $0.isOptionsSign = true }, drop(.volume), drop(.time)]
        for step in steps where self.width(of: fit, source: source) > room { step(&fit) }
        // Nothing gives way to the bar of the volume; where another step left the room for it, it is there.
        var wider = fit
        wider.hasVolumeBar = fit.controls.contains(.volume)
        return self.width(of: wider, source: source) <= room ? wider : fit
    }

    /// How wide the row is with this.
    static func width(of fit: Fit, source: Source) -> CGFloat {
        let scale = fit.textScale
        func word(_ title: String) -> CGFloat {
            FlayerFit.textWidth(title, font: FlayerFit.nsFont(.roomButton, scale: scale)) + RoomMetrics.playerWordPadding * 2
        }
        func small(_ text: String, _ style: FlayerTextStyle = .roomCaption) -> CGFloat {
            // Digits are drawn at one width, that of the widest.
            FlayerFit.textWidth(String(text.map { $0.isNumber ? "0" : $0 }), font: FlayerFit.nsFont(style, scale: scale))
        }
        let gap = fit.isTight ? 0 : RoomMetrics.playerRowGap
        return fit.controls.reduce(CGFloat(fit.controls.count) * gap) { sum, control in
            sum + { () -> CGFloat in
                switch control {
                case .previous, .seekBack, .seekForward, .next, .pictureInPicture, .fullscreen: return RoomMetrics.playerSign
                case .volume: return RoomMetrics.playerSign + (fit.hasVolumeBar ? RoomMetrics.playerVolumeLeast + RoomMetrics.playerVolumeEnd * 2 : 0)
                case .play: return RoomMetrics.playerPlayButton + FlayerSpace.xs * 2 + lead(fit)
                case .time:
                    let length = source.duration.map(FlayerFormat.time) ?? "--:--"
                    return timeLead(fit) + small(length) + (fit.isTimeShort ? 0 : small("  /  -" + length)) + FlayerSpace.xs
                case .liveState where fit.liveDetail < 0: return timeLead(fit) + RoomMetrics.playerLiveShort + FlayerSpace.xs
                case .liveState:
                    var parts = [FlayerMetrics.liveDot + FlayerSpace.xs + small(source.badge, .caption) + RoomMetrics.playerLiveReturn]
                    if fit.liveDetail > 0, let latency = source.latency { parts.append(small(latency, .time)) }
                    if fit.liveDetail > 1, let elapsed = source.elapsed { parts.append(small(elapsed, .caption)) }
                    return timeLead(fit) + parts.reduce(0, +) + CGFloat(parts.count - 1) * FlayerSpace.md + FlayerSpace.xs
                case .backToLive: return max(word(FL("回到直播")), word(FL("正在回到直播…")))
                case .speed: return max(FlayerMetrics.speedMenuMinWidth, small(FlayerFormat.rate(source.speed ?? 1), .caption)) + FlayerSpace.xs
                case .airPlay: return FlayerMetrics.iconButton + FlayerSpace.xs
                case .words: return PlayerWord.allCases.reduce(gap * 3) { $0 + word($1.title(isLive: source.isLive)) }
                case .options: return fit.isOptionsSign ? RoomMetrics.playerSign : word(FL("选项"))
                }
            }()
        }
    }

    /// How long the bar of the volume is in this row: what is empty between the two sides, up to its full length.
    static func volumeBar(width: CGFloat, source: Source, fit: Fit) -> CGFloat {
        guard fit.hasVolumeBar else { return 0 }
        let room = width - RoomMetrics.playerRowLead - RoomMetrics.playerRowTrail - self.width(of: fit, source: source)
        return min(RoomMetrics.playerVolumeLeast + max(room, 0).rounded(.down), RoomMetrics.playerVolumeBar)
    }

    /// The first of the row stands on the margin with its edge: play with that of its glass, the other signs, which are smaller than their
    /// areas, with that of the sign.
    static func lead(_ fit: Fit) -> CGFloat {
        switch fit.controls.first {
        case .play: return RoomMetrics.playerMargin - RoomMetrics.playerRowLead - FlayerSpace.xs
        case .previous: return RoomMetrics.playerPreviousLead
        default: return 0
        }
    }
    static func timeLead(_ fit: Fit) -> CGFloat { fit.isTight ? RoomMetrics.playerTimeLeadNarrow : RoomMetrics.playerTimeLead }

    var body: some View {
        GeometryReader { proxy in
            rows(width: proxy.size.width)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottom)
        }
        .frame(height: min(RoomMetrics.playerLineTop, windowHeight))
    }

    /// The line over the row.
    func rows(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            PlayerLine(session: session)
                .frame(height: RoomMetrics.playerLineHeight)
                .background(GeometryReader { line in
                    Color.clear.preference(key: FlayerTransportMinYKey.self, value: line.frame(in: .named(FlayerChromeSpace.name)).minY)
                })
                .flayerLayoutProbe("player.transport.line")
                .padding(.horizontal, RoomMetrics.playerMargin)
            Spacer(minLength: 0)
            PlayerRow(session: session, playlist: session.controller.playlist, width: width)
                .frame(height: RoomMetrics.playerRowHeight)
                .padding(.leading, RoomMetrics.playerRowLead)
                .padding(.trailing, RoomMetrics.playerRowTrail)
                .flayerLayoutProbe("player.transport.bar")
        }
        .frame(height: RoomMetrics.playerLineTop - RoomMetrics.playerRowBottom)
        .padding(.bottom, windowHeight < RoomMetrics.playerFlat ? RoomMetrics.playerRowBottomFlat : RoomMetrics.playerRowBottom)
    }
}

/// The line of what plays: where the film is, or for a broadcast without a length simply a line.
struct PlayerLine: View {
    let session: FlayerSession

    var body: some View {
        if session.ui.controlsWait() {
            Color.clear
        } else if session.model.live != nil && session.model.duration == nil {
            Capsule().fill(session.liveIsBehindAsSeen() ? RoomPalette.playerTrack : FlayerPalette.OnVideo.played)
                .frame(height: FlayerMetrics.scrubberHeight)
                .accessibilityHidden(true)
                .flayerLayoutProbe("player.transport.liveLine")
        } else {
            ScrubberView(session: session)
                .flayerLayoutProbe("player.transport.scrubber")
        }
    }
}

/// The signs, the time and the words.
struct PlayerRow: View {
    let session: FlayerSession
    @ObservedObject var playlist: PlaylistStore
    let width: CGFloat
    @Environment(\.flayerTextScale) private var textScale
    private var model: FlayerPlayerModel { session.model }

    /// Speed is offered where it can be changed; on a broadcast without a window to rewind only while it is not 1.
    private var source: TransportBarView.Source {
        if session.ui.controlsWait() { return .init() }
        let live = model.live, badge = LiveBadgeRules.title(paused: model.phase == .paused, behind: live != nil && session.liveIsBehindAsSeen(),
                                                            returning: live != nil && session.liveIsReturning)
        return .init(queueCount: playlist.items.count, canSeek: model.capabilities.canSeek, isLive: live != nil, duration: model.duration,
                     speed: model.capabilities.canChangeRate && abs(model.rate - 1) > 0.001 ? model.rate : nil,
                     airPlayShown: AirPlayRouteButton.isShown(compact: true, session: session),
                     canPictureInPicture: model.capabilities.canPictureInPicture,
                     badge: live == nil ? "" : badge, latency: live.flatMap(LiveTimelineView.latencyText),
                     elapsed: live.flatMap(LiveTimelineView.roomFor))
    }

    var body: some View {
        let source = source, fit = TransportBarView.fit(width: width, source: source, scale: textScale)
        HStack(spacing: fit.isTight ? 0 : RoomMetrics.playerRowGap) {
            if fit.contains(.previous) {
                PlayerSign(symbol: "backward.end.fill", label: FL("上一个"), glyph: RoomMetrics.playerNextGlyph, isEnabled: playlist.canGoPrevious) { playlist.requestPrevious() }
                    .flayerLayoutProbe("player.transport.previous")
            }
            if fit.contains(.seekBack) {
                PlayerSign(symbol: "gobackward.10", label: FL("后退 10 秒"), isEnabled: source.canSeek) { session.seekRelative(-10) }
                    .flayerLayoutProbe("player.transport.seekBack")
            }
            TransportPlayButton(session: session)
                .padding(.horizontal, FlayerSpace.xs)
                .padding(.leading, fit.controls.first == .play ? TransportBarView.lead(fit) : 0)
                .flayerLayoutProbe("player.transport.play")
            if fit.contains(.seekForward) {
                PlayerSign(symbol: "goforward.10", label: FL("前进 10 秒"), isEnabled: source.canSeek) { session.seekRelative(10) }
                    .flayerLayoutProbe("player.transport.seekForward")
            }
            if fit.contains(.next) {
                PlayerSign(symbol: "forward.end.fill", label: FL("下一个"), glyph: RoomMetrics.playerNextGlyph, isEnabled: playlist.canGoNext) { playlist.requestNext() }
                    .flayerLayoutProbe("player.transport.next")
            }
            Group {
                if fit.contains(.liveState) { LiveTimelineView(session: session, detail: fit.liveDetail).flayerLayoutProbe("player.transport.live") }
                if fit.contains(.time) { PlayerClock(session: session, isShort: fit.isTimeShort) }
            }
            .padding(.leading, TransportBarView.timeLead(fit))
            if fit.contains(.backToLive) { PlayerBackToLive(session: session).flayerLayoutProbe("player.transport.backToLive") }
            if fit.contains(.speed) { SpeedMenu(session: session).flayerLayoutProbe("player.transport.speed") }
            if fit.contains(.airPlay) { AirPlayRouteButton(session: session).flayerLayoutProbe("player.transport.airPlay") }
            if fit.contains(.volume) { PlayerVolume(session: session, bar: TransportBarView.volumeBar(width: width, source: source, fit: fit)) }
            Spacer(minLength: 0)
            if fit.contains(.words) || fit.contains(.options) {
                PlayerWords(session: session, isNarrow: fit.contains(.options), isSign: fit.isOptionsSign, spacing: fit.isTight ? 0 : RoomMetrics.playerRowGap)
            }
            if fit.contains(.pictureInPicture) {
                PlayerSign(symbol: "pip.enter", label: FL("画中画"), glyph: RoomMetrics.playerPipGlyph) { session.togglePictureInPicture() }
                    .flayerLayoutProbe("player.transport.pip")
            }
            PlayerSign(symbol: session.ui.isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                       label: session.ui.isFullscreen ? FL("退出全屏") : FL("全屏"), glyph: RoomMetrics.playerScreenGlyph) { session.onToggleFullscreen?() }
                .flayerLayoutProbe("player.transport.fullscreen")
        }
        .padding(.leading, fit.controls.first == .previous ? TransportBarView.lead(fit) : 0)
        .environment(\.flayerTextScale, fit.textScale)
    }
}

/// The speaker of the row: a press mutes, and its waves follow the volume. Under the pointer, with the focus of the keyboard and as long as
/// it is held its bar comes out to the right, where the row is empty. (The wheel sets the volume everywhere over the film.)
struct PlayerVolume: View {
    let session: FlayerSession
    /// How long the bar is; 0 where the row has no room for one.
    let bar: CGFloat
    @StateObject private var hovering = FlayerLocal(false)
    @StateObject private var focused = FlayerLocal(false)
    @StateObject private var dragging = FlayerLocal(false)
    @StateObject private var focus = FlayerLocal(FlayerKeyboardFocus())
    @Environment(\.flayerKeyboardFocus) private var windowFocus
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    var body: some View {
        let model = session.model, volume = model.volume, isMuted = model.isMuted
        let open = bar > 0 && (hovering.value || focused.value || dragging.value || snapshot?.expandedControls == true)
        HStack(spacing: 0) {
            PlayerSign(symbol: FlayerVolumeGlyph.symbol(volume: volume, isMuted: isMuted), label: isMuted ? FL("取消静音") : FL("静音"),
                       variableValue: FlayerVolumeGlyph.variableValue(volume: volume, isMuted: isMuted), glyph: RoomMetrics.playerVolumeGlyph) { session.toggleMute() }
                .flayerLayoutProbe("player.transport.volume")
            if bar > 0 {
                // It stays while it is closed: Tab goes on from the speaker into it, and what is held is not taken away.
                FlayerSlider(value: Binding(get: { isMuted ? 0 : volume },
                                            set: { session.controller.setVolume($0); if model.isMuted { session.controller.setMuted(false) } }),
                             range: 0...2, tint: AnyShapeStyle(FlayerPalette.OnVideo.played), centerMark: 1, onDrag: { dragging.value = $0 },
                             reach: (RoomMetrics.playerSign - FlayerMetrics.sliderHitHeight) / 2,
                             accessibilityTitle: FL("音量"), accessibilityText: { FlayerL10n.percent($0) })
                    .flayerFocusRingInside()
                    .frame(width: bar, height: RoomMetrics.playerSign)
                    .flayerLayoutProbe("player.volume.bar")
                    .padding(.horizontal, RoomMetrics.playerVolumeEnd)
                    // A press that misses it by a little is not one on the film.
                    .background(FlayerPalette.OnVideo.canvas.opacity(0.001).onTapGesture {}.accessibilityHidden(true))
                    .frame(width: open ? bar + RoomMetrics.playerVolumeEnd * 2 : 0, alignment: .leading)
                    .clipped()
                    .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: open)
                    .opacity(open ? 1 : 0)
                    .allowsHitTesting(open)
                    .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: open)
                    .flayerLayoutProbe("player.transport.volumeRoom")
            }
        }
        .environment(\.flayerKeyboardFocus, focus.value)
        .onAppear { Self.listen(to: focus.value, in: windowFocus, telling: focused) }
        .onHover { hovering.value = $0 }
        // A bar that goes while it is held (a list opens, the window gets narrow) is not told that it was let go.
        .onChange(of: bar > 0) { _, isThere in if !isThere { dragging.value = false } }
    }

    /// The bar is out for a focus the keyboard brought to the speaker or to the bar; the window hears of it as of any other control's.
    static func listen(to focus: FlayerKeyboardFocus, in window: FlayerKeyboardFocus?, telling isOut: FlayerLocal<Bool>) {
        focus.parent = window
        focus.onChange = { [weak focus] in isOut.value = $0 && focus?.holdsKeys == true }
    }
}

/// Where the film is and how long it is, or how much is left; a press changes between the two.
struct PlayerClock: View {
    let session: FlayerSession
    /// Only where the film is; the press changes what that says.
    var isShort = false

    var body: some View {
        if session.ui.controlsWait() {
            Color.clear.frame(width: 0, height: 0)
        } else {
            let model = session.model, remaining = session.ui.showRemainingTime
            let position = session.playhead().position
            let end = Self.end(position: position, duration: model.duration, remaining: remaining)
            Button { session.ui.showRemainingTime.toggle() } label: {
                HStack(spacing: 0) {
                    if isShort {
                        Text(remaining ? end : FlayerFormat.time(position)).flayerLayoutProbe("player.transport.elapsed")
                    } else {
                        Text(FlayerFormat.time(position)).flayerLayoutProbe("player.transport.elapsed")
                        Text(verbatim: "  /  ").accessibilityHidden(true)
                        Text(end).flayerLayoutProbe("player.transport.duration")
                    }
                }
                .flayerFont(.roomCaption).monospacedDigit().lineLimit(1).fixedSize()
                .foregroundStyle(FlayerPalette.OnVideo.text.opacity(RoomPalette.playerTime))
                .frame(minHeight: RoomMetrics.playerWordHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled()
            .help(FL("切换总时长/剩余时间"))
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(remaining ? FL("剩余时间") : FL("总时长"))
            .accessibilityValue(end)
            .accessibilityHint(FL("切换总时长/剩余时间"))
            .accessibilityAction { session.ui.showRemainingTime.toggle() }
        }
    }

    static func end(position: Double, duration: Double?, remaining: Bool) -> String {
        guard let duration else { return "--:--" }
        return remaining ? "-" + FlayerFormat.time(max(duration - position, 0)) : FlayerFormat.time(duration)
    }
}

/// Live with a window to rewind: one click back to the newest picture.
struct PlayerBackToLive: View {
    let session: FlayerSession

    var body: some View {
        let returning = session.liveIsReturning
        PlayerTextButton(title: returning ? FL("正在回到直播…") : FL("回到直播"), isEnabled: session.canReturnToLive) { session.returnToLive() }
            .accessibilityLabel(FL("回到直播"))
            .accessibilityValue(LiveBadgeRules.title(paused: false, behind: session.liveIsBehindAsSeen(), returning: returning))
    }
}

extension FlayerMetrics {
    /// How far above the bottom edge of a window of this width the controls reach, plus a gap. Subtitles are lifted by this much while
    /// the controls show, so they never run behind the line.
    static func transportClearance(windowWidth: CGFloat) -> CGFloat { RoomMetrics.playerLineTop + FlayerSpace.sm }
}

// MARK: - Scrubber

private final class ScrubberState: ObservableObject {
    @Published var hoverFraction: Double?
    @Published var dragFraction: Double?
    @Published var preview = ScrubberPreviewState()
    var thumbnailTask: Task<Void, Never>?
}

/// Where a time span or a marker lands on the seek bar. Everything is clamped to the bar: while the duration is
/// still unknown (a stream that is loading) nothing is placed, so a buffered range can never be drawn wider than the bar.
enum ScrubberGeometry {
    /// The horizontal span of `lower...upper` seconds on a bar `width` points wide, or nil when there is nothing to draw.
    static func span(from lower: Double, to upper: Double, duration: Double?, width: CGFloat) -> (x: CGFloat, width: CGFloat)? {
        guard let duration, duration.isFinite, duration > 0, lower.isFinite, upper.isFinite, width > 0 else { return nil }
        let a = min(max(lower / duration, 0), 1), b = min(max(upper / duration, 0), 1)
        guard b > a else { return nil }
        return (CGFloat(a) * width, CGFloat(b - a) * width)
    }

    /// The horizontal position of a marker at `time` seconds, or nil when the duration is unknown or the time is outside the bar.
    static func position(of time: Double, duration: Double?, width: CGFloat) -> CGFloat? {
        guard let duration, duration.isFinite, duration > 0, time.isFinite, time >= 0, time <= duration, width > 0 else { return nil }
        return CGFloat(time / duration) * width
    }
}

struct ScrubberView: View {
    @MainActor
    static func commitSeek(fraction: Double, duration: Double, on session: FlayerSession) {
        session.controller.seek(.absolute(fraction * duration), precision: .keyframe)
    }
    let session: FlayerSession
    /// How far above the scrubber's own area the preview card's fixed gap begins.
    var barInset: CGFloat = 0
    /// The height of the area that takes the pointer.
    var height: CGFloat = RoomMetrics.playerLineHeight
    var trackColor: Color = RoomPalette.playerTrack
    var loadedColor: Color = RoomPalette.playerLoaded
    @StateObject private var state = ScrubberState()
    @StateObject private var transition = ScrubberPreviewTransition()
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerScrubberPreview) private var previewOverride
    private var model: FlayerPlayerModel { session.model }

    /// Keyed by `PlaybackItemState.identity` so a thumbnail from another item is never shown (spec section 7).
    private var previewItemIdentity: String {
        Self.previewItemIdentity(itemIdentity: session.controller.item.identity, model: model)
    }

    static func previewItemIdentity(itemIdentity: UInt64?, model: FlayerPlayerModel) -> String {
        if let itemIdentity { return "item:\(itemIdentity)" }
        return "\(model.media?.sourceURL?.absoluteString ?? "")|\(model.media?.title ?? "")"
    }

    /// Series marks already use the player clock, including on an ad-edited rendition.
    private var skipSpans: [ScrubberSkipSpan] {
        guard let markers = session.vodSkipBandMarkers else { return [] }
        return ScrubberSkipRanges.spans(markers: markers, sourceDuration: model.duration, playerTime: { $0 })
    }

    struct PreviewPresentation {
        let image: CGImage?
        let isTall: Bool
        let imageOpacity: Double
    }

    @MainActor
    static func previewPresentation(
        override previewOverride: FlayerScrubberPreviewOverride?,
        showsThumbnail: Bool,
        transition: ScrubberPreviewTransition,
        preview: ScrubberPreviewState,
        hoveredSecond: Int
    ) -> PreviewPresentation {
        let liveImage = transition.displayedImage
        let picture = previewOverride != nil ? previewOverride?.image : liveImage
        let shown = showsThumbnail ? picture : nil
        let isTall = showsThumbnail && (previewOverride != nil ? shown != nil : transition.isTall)
        let imageOpacity: Double = {
            guard previewOverride == nil, shown != nil else { return 1 }
            if transition.isPendingShrink { return ScrubberPreviewTransition.dimmedOpacity }
            return preview.isPictureStale(forHoveredSecond: hoveredSecond) ? 0.6 : 1
        }()
        return PreviewPresentation(image: shown, isTall: isTall, imageOpacity: imageOpacity)
    }

    @MainActor
    static func applyThumbnailResult(
        preview: inout ScrubberPreviewState,
        transition: ScrubberPreviewTransition,
        currentItem: String,
        requestedItem: String,
        second: Int,
        image: CGImage?,
        reduceMotion: Bool
    ) {
        if preview.switchItem(to: currentItem) {
            transition.switchItem(to: currentItem)
        }
        let kept = preview.complete(requestedFor: requestedItem, second: second, image: image)
        transition.receive(image: kept ? image : nil, forItem: requestedItem, reduceMotion: reduceMotion)
    }

    var body: some View {
        let now = session.playhead()
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let duration = max(model.duration ?? 0, 0.001)
            let played = state.dragFraction ?? min(max(now.position / duration, 0), 1)
            let hover = previewOverride?.fraction ?? state.dragFraction ?? state.hoverFraction
            let active = hover != nil
            let track: CGFloat = active ? FlayerMetrics.scrubberHoverHeight : FlayerMetrics.scrubberHeight
            let options = session.ui.options
            let skipSpans = skipSpans
            ZStack(alignment: .leading) {
                Capsule().fill(trackColor).frame(height: track)
                ForEach(Array(now.buffered.enumerated()), id: \.offset) { _, range in
                    if let span = ScrubberGeometry.span(from: range.lowerBound, to: range.upperBound, duration: model.duration, width: width) {
                        Capsule().fill(loadedColor)
                            .frame(width: span.width, height: track)
                            .offset(x: span.x)
                    }
                }
                if let a = model.abLoop.start,
                   let span = ScrubberGeometry.span(from: a, to: max(model.abLoop.end ?? now.position, a), duration: model.duration, width: width)
                    ?? ScrubberGeometry.position(of: a, duration: model.duration, width: width).map({ (x: $0, width: CGFloat(0)) }) {
                    Rectangle().fill(FlayerPalette.loopRange)
                        .frame(width: min(max(2, span.width), width - span.x), height: track + 4)
                        .offset(x: span.x)
                }
                Capsule().fill(FlayerPalette.played).frame(width: max(track, CGFloat(played) * width), height: track)
                if options.seekbarShowsMarkers {
                    ForEach(model.chapters.dropFirst()) { chapter in
                        if let x = ScrubberGeometry.position(of: chapter.start, duration: model.duration, width: width) {
                            Rectangle().fill(FlayerPalette.chapterMarker)
                                .frame(width: FlayerMetrics.scrubMarkerWidth, height: track)
                                .offset(x: x - FlayerMetrics.scrubMarkerWidth / 2)
                        }
                    }
                    ForEach(model.bookmarks) { mark in
                        if let x = ScrubberGeometry.position(of: mark.time, duration: model.duration, width: width) {
                            Circle().fill(FlayerPalette.warning).frame(width: FlayerMetrics.scrubBookmarkDiameter, height: FlayerMetrics.scrubBookmarkDiameter)
                                .offset(x: x - FlayerMetrics.scrubBookmarkDiameter / 2, y: -track)
                        }
                    }
                }
                if !skipSpans.isEmpty {
                    ScrubberSkipRangesLayer(spans: skipSpans, duration: model.duration, width: width, track: track)
                }
                if let hover, state.dragFraction == nil {
                    Rectangle().fill(FlayerPalette.textPrimary.opacity(0.7))
                        .frame(width: FlayerMetrics.scrubMarkerWidth, height: FlayerMetrics.scrubberHoverHeight + 4)
                        .offset(x: CGFloat(hover) * width - FlayerMetrics.scrubMarkerWidth / 2)
                        .allowsHitTesting(false)
                }
                Circle().fill(FlayerPalette.played)
                    .frame(width: active ? FlayerMetrics.scrubThumbDiameter : 0, height: active ? FlayerMetrics.scrubThumbDiameter : 0)
                    .flayerShadow(.thumb)
                    .offset(x: CGFloat(played) * width - FlayerMetrics.scrubThumbDiameter / 2)
            }
            // The scrubber's own size, always: the preview card below is an overlay and never part of this layout.
            .frame(width: proxy.size.width, height: proxy.size.height)
            .background(GeometryReader { track in
                Color.clear.preference(key: FlayerScrubberTrackFrameKey.self, value: track.frame(in: .global))
            })
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    let fraction = min(max(Double(point.x / width), 0), 1)
                    state.hoverFraction = fraction
                    requestThumbnail(at: fraction * duration)
                case .ended:
                    state.hoverFraction = nil
                    if state.dragFraction == nil { resetPreview() }
                }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { gesture in
                    guard model.capabilities.canSeek else { return }
                    let fraction = min(max(Double(gesture.location.x / width), 0), 1)
                    state.dragFraction = fraction
                    requestThumbnail(at: fraction * duration)
                }
                .onEnded { gesture in
                    guard model.capabilities.canSeek else { return }
                    let fraction = min(max(Double(gesture.location.x / width), 0), 1)
                    state.dragFraction = nil
                    if state.hoverFraction == nil { resetPreview() }
                    Self.commitSeek(fraction: fraction, duration: duration, on: session)
                })
            .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: active)
            // After every gesture and hover modifier, so the card is outside the hit area and takes no part in layout.
            .overlay(alignment: .bottomLeading) {
                if let hover {
                    let hoveredSecond = Int(hover * duration)
                    let presentation = Self.previewPresentation(
                        override: previewOverride,
                        showsThumbnail: options.seekbarShowsThumbnail,
                        transition: transition,
                        preview: state.preview,
                        hoveredSecond: hoveredSecond
                    )
                    if options.seekbarShowsTime || presentation.image != nil {
                        let time = hover * duration
                        // Chapters win. Only a skip label needs the wider card.
                        let chapter = model.chapters.last(where: { $0.start <= time })?.title
                        let skip = options.seekbarShowsTime && chapter == nil ? ScrubberSkipRanges.label(at: time, spans: skipSpans) : nil
                        ScrubberHoverCardLayout(fraction: hover, trackWidth: width, window: proxy.bounds(of: .named(FlayerChromeSpace.name)),
                                                hasSkipLabel: skip != nil) {
                            previewBubble(time: time, label: chapter ?? skip, image: presentation.image,
                                          isTall: presentation.isTall, imageOpacity: presentation.imageOpacity)
                        }
                            .offset(y: -(proxy.size.height + ScrubberPreviewGeometry.clearance(barInset: barInset)))
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
            }
        }
        .frame(height: height)
        .onChange(of: previewItemIdentity) { _, newItem in
            state.thumbnailTask?.cancel()
            state.thumbnailTask = nil
            state.preview.switchItem(to: newItem)
            transition.switchItem(to: newItem)
        }
        .onChange(of: model.capabilities.supportsThumbnails) { _, supported in
            if !supported { resetPreview() }
        }
        // Keyboard navigation: ←/→ seek like the player keys (⇧ for the long step), ↑/↓ keep the volume.
        .flayerKeyAdjustable { press in
            let prefs = FlayerPreferencesStore.shared.value
            let step = press.modifiers.contains(.shift) ? prefs.seekStepLong : prefs.seekStepShort
            switch press.key {
            case .leftArrow: session.seekRelative(-step)
            case .rightArrow: session.seekRelative(step)
            case .upArrow: session.changeVolume(by: prefs.volumeStep)
            case .downArrow: session.changeVolume(by: -prefs.volumeStep)
            default: return false
            }
            return true
        }
        .accessibilityElement()
        .accessibilityLabel(FL("播放进度"))
        .accessibilityValue(Text("\(FlayerFormat.time(now.position)) / \(FlayerFormat.time(model.duration ?? 0))"))
        .accessibilityCustomContent(AccessibilityCustomContentKey(Text(verbatim: FL("自动跳过")), id: "flayer.scrubber.autoSkip"), skipContent)
        .accessibilityAdjustableAction { direction in
            session.seekRelative(direction == .increment ? 10 : -10)
        }
    }

    /// The kinds the series skips by itself, in the order they come, for VoiceOver; nil without any.
    private var skipContent: Text? {
        let names = ScrubberSkipRanges.kindNames(spans: skipSpans)
        return names.isEmpty ? nil : Text(verbatim: FlayerL10n.list(names))
    }

    private func previewBubble(time: Double, label: String?, image: CGImage?, isTall: Bool, imageOpacity: Double) -> some View {
        let showsTime = session.ui.options.seekbarShowsTime
        let bubbleHeight: CGFloat? = showsTime
            ? (isTall ? FlayerMetrics.scrubPreviewTallHeight : FlayerMetrics.scrubPreviewShortHeight)
            : (image != nil ? FlayerMetrics.scrubPreviewImageHeight + FlayerSpace.xs * 2 : nil)
        return VStack(spacing: 0) {
            if let image, isTall {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: FlayerMetrics.scrubPreviewImageWidth, height: FlayerMetrics.scrubPreviewImageHeight)
                    .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous))
                    .opacity(imageOpacity)
                    .padding(.top, FlayerSpace.xs)
                    .transition(.opacity)
            }
            if showsTime {
                Spacer(minLength: 0)
                ScrubberPreviewTimeLine(time: time, label: label)
                    .frame(minHeight: FlayerMetrics.scrubPreviewShortHeight - FlayerSpace.xs * 2)
                    .padding(.bottom, FlayerSpace.xs)
            }
        }
        .padding(.bottom, showsTime ? 0 : FlayerSpace.xs)
        .frame(maxWidth: .infinity)
        .frame(height: bubbleHeight, alignment: .bottom)
        .clipped()
        .flayerGlass(.chrome, cornerRadius: FlayerRadius.md)
        .flayerShadow(.popover)
    }

    /// Forgets the picture and any request in flight (the pointer left, or the source cannot make pictures).
    private func resetPreview() {
        state.thumbnailTask?.cancel()
        state.thumbnailTask = nil
        state.preview.clear()
        transition.resetWithoutAnimation()
    }

    private func requestThumbnail(at seconds: Double) {
        guard previewOverride == nil else { return }
        let item = previewItemIdentity
        if state.preview.switchItem(to: item) {
            transition.switchItem(to: item)
        }
        guard model.capabilities.supportsThumbnails, session.ui.options.seekbarShowsThumbnail else {
            resetPreview()
            return
        }
        let second = Int(seconds)
        guard state.preview.beginRequest(second: second) else { return }
        state.thumbnailTask?.cancel()
        let reduceMotion = self.reduceMotion
        state.thumbnailTask = Task { @MainActor [state, transition, session] in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            let image = await session.controller.thumbnail(at: Double(second), maxPixelWidth: 344)
            guard !Task.isCancelled else { return }
            // The item may have changed while the picture was being made; both state and transition drop stale results.
            let currentItem = ScrubberView.previewItemIdentity(itemIdentity: session.controller.item.identity, model: session.model)
            ScrubberView.applyThumbnailResult(
                preview: &state.preview,
                transition: transition,
                currentItem: currentItem,
                requestedItem: item,
                second: second,
                image: image,
                reduceMotion: reduceMotion
            )
        }
    }
}

struct LiveTimelineView: View {
    let session: FlayerSession
    /// How much it says (`TransportBarView.Fit.liveDetail`).
    var detail = 2
    @Environment(\.flayerReduceMotion) private var reduceMotion

    /// Laid-out choice of the active `LiveTimelineView` row inside the transport bar (observed by layout tests).
    struct LaidOutState: Equatable, Sendable {
        var visibleElapsed: String?
        var elapsedHelp: String?
        var elapsedAccessibilityLabel: String?
        var visibleLatency: String?
        var height: CGFloat = 0
    }

    struct LaidOutStateKey: PreferenceKey {
        static let defaultValue: LaidOutState? = nil
        static func reduce(value: inout LaidOutState?, nextValue: () -> LaidOutState?) {
            if let next = nextValue() { value = next }
        }
    }

    struct ElapsedTexts: Equatable {
        var full: String
        var short: String
    }

    struct ElapsedPresentation: Equatable {
        var visible: String
        var help: String?
        var accessibilityLabel: String?
    }

    static func elapsedTexts(seconds: Double) -> ElapsedTexts {
        let short = FlayerFormat.liveElapsed(seconds)
        return ElapsedTexts(full: FL("已开播 ") + short, short: short)
    }

    static func elapsedPresentation(_ elapsed: ElapsedTexts, short: Bool) -> ElapsedPresentation {
        if short {
            return ElapsedPresentation(visible: elapsed.short, help: elapsed.full, accessibilityLabel: elapsed.full)
        }
        return ElapsedPresentation(visible: elapsed.full, help: nil, accessibilityLabel: nil)
    }

    static func latencyText(_ live: FlayerLiveState) -> String? { live.latencySeconds.map { FlayerL10n.decimal(FL("延迟 %.1fs"), $0) } }

    /// What stands after the delay, for reckoning its room: where the words can be shortened, the short form.
    static func roomFor(_ live: FlayerLiveState) -> String? {
        if live.isReconnecting { return live.reconnectAttempt > 0 ? FL("重连中（第 \(live.reconnectAttempt) 次）") : FL("重连中…") }
        guard let started = live.startedAt else { return nil }
        let texts = elapsedTexts(seconds: Date.now.timeIntervalSince(started))
        return FlayerL10n.current == .zhHans ? texts.full : texts.short
    }

    var body: some View {
        if detail < 0 {
            shortBadge
        } else if detail < 2 {
            singleLineRow(latency: detail > 0 ? session.model.live.flatMap(Self.latencyText) : nil, flexibleBadgeAndLatency: false) { EmptyView() }
                .frame(minHeight: RoomMetrics.playerLineHeight)
        } else if FlayerL10n.current == .zhHans {
            zhBody
        } else {
            localizedBody
        }
    }

    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    private var badge: LiveBadgeRules.Presentation {
        LiveBadgeRules.presentation(paused: session.model.phase == .paused, behind: session.liveIsBehindAsSeen(),
                                    returning: session.liveIsReturning, reconnecting: session.model.live?.isReconnecting == true)
    }

    /// The Simplified Chinese row keeps its existing latency and elapsed-time presentation.
    private var zhBody: some View {
        let latencyText = session.model.live.flatMap(Self.latencyText)
        return HStack(spacing: FlayerSpace.md) {
            liveBadge(flexible: false)
            if let latencyText {
                Text(latencyText).flayerFont(.time).foregroundStyle(FlayerPalette.textSecondary)
            }
            if let live = session.model.live, live.isReconnecting {
                // One line, whatever the words beside it leave.
                let status = live.reconnectAttempt > 0 ? FL("重连中（第 \(live.reconnectAttempt) 次）") : FL("重连中…")
                Text(status)
                    .flayerFont(.caption).foregroundStyle(FlayerPalette.warning)
                    .flayerSingleLine(status).layoutPriority(1)
            } else if let started = session.model.live?.startedAt {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let shown = FL("已开播 ") + FlayerFormat.liveElapsed(context.date.timeIntervalSince(started))
                    Text(shown)
                        .flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
                        .background(GeometryReader { proxy in
                            Color.clear.preference(key: LaidOutStateKey.self,
                                                   value: LaidOutState(visibleElapsed: shown, elapsedHelp: nil, elapsedAccessibilityLabel: nil,
                                                                       visibleLatency: latencyText, height: proxy.size.height))
                        })
                }
            }
        }
        .frame(minHeight: RoomMetrics.playerLineHeight)
        // Observation only (a background never takes part in sizing): reports latency and row height for the states that show no
        // elapsed text. The elapsed text above reports its own, later and therefore winning, value.
        .background(GeometryReader { proxy in
            Color.clear.preference(key: LaidOutStateKey.self,
                                   value: LaidOutState(visibleElapsed: nil, elapsedHelp: nil, elapsedAccessibilityLabel: nil,
                                                       visibleLatency: latencyText, height: proxy.size.height))
        })
    }

    /// Non-Chinese presentation (T-S8 / T6): every text stays on one line, latency is never dropped, and elapsed shortens to
    /// duration alone (with full sentence in tooltip and accessibility label) only when the full text would otherwise wrap.
    private var localizedBody: some View {
        let latencyText = session.model.live.flatMap(Self.latencyText)
        return Group {
            if let live = session.model.live, live.isReconnecting {
                let status = live.reconnectAttempt > 0 ? FL("重连中（第 \(live.reconnectAttempt) 次）") : FL("重连中…")
                singleLineRow(latency: latencyText, flexibleBadgeAndLatency: true) {
                    Text(status)
                        .flayerFont(.caption).foregroundStyle(FlayerPalette.warning)
                        .flayerSingleLine(status).layoutPriority(1)
                }
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: LaidOutStateKey.self,
                                           value: LaidOutState(visibleElapsed: nil, elapsedHelp: nil, elapsedAccessibilityLabel: nil,
                                                               visibleLatency: latencyText, height: proxy.size.height))
                })
            } else if let started = session.model.live?.startedAt {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let elapsed = Self.elapsedTexts(seconds: context.date.timeIntervalSince(started))
                    ViewThatFits(in: .horizontal) {
                        singleLineRow(latency: latencyText, flexibleBadgeAndLatency: false) {
                            elapsedText(elapsed, short: false, flexible: false, latency: latencyText)
                        }
                        singleLineRow(latency: latencyText, flexibleBadgeAndLatency: false) {
                            elapsedText(elapsed, short: true, flexible: false, latency: latencyText)
                        }
                        singleLineRow(latency: latencyText, flexibleBadgeAndLatency: true) {
                            elapsedText(elapsed, short: true, flexible: true, latency: latencyText)
                        }
                    }
                }
            } else {
                singleLineRow(latency: latencyText, flexibleBadgeAndLatency: true) { EmptyView() }
                    .background(GeometryReader { proxy in
                        Color.clear.preference(key: LaidOutStateKey.self,
                                               value: LaidOutState(visibleElapsed: nil, elapsedHelp: nil, elapsedAccessibilityLabel: nil,
                                                                   visibleLatency: latencyText, height: proxy.size.height))
                    })
            }
        }
        .frame(minHeight: RoomMetrics.playerLineHeight)
    }

    /// Only the dot, or away from the newest picture the sign of the way back; the words are in the tooltip and for VoiceOver.
    private var shortBadge: some View {
        let state = badge, title = state.title, isAway = state.isBehind || (session.model.phase == .paused && !session.liveIsReturning)
        return Button { session.returnToLive() } label: {
            Group {
                if isAway {
                    Image(systemName: LiveBadgeRules.returnSymbol).font(.flayerGlyph(FlayerGlyph.xs, weight: .semibold)).foregroundStyle(FlayerPalette.textPrimary)
                } else if state.canPulse {
                    FlayerLiveDot()
                } else {
                    Circle().fill(FlayerPalette.live).frame(width: FlayerMetrics.liveDot, height: FlayerMetrics.liveDot).opacity(state.dotOpacity)
                }
            }
            .frame(width: RoomMetrics.playerLiveShort, height: RoomMetrics.playerWordHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled()
        .disabled(!session.canReturnToLive)
        .accessibilityLabel(FL("回到直播")).accessibilityValue(title).help(title)
    }

    /// The badge is also an actual control on broadcasts that never publish a duration.
    /// Make the paused action explicit with the same localized title as the DVR button.
    private func liveBadge(flexible: Bool) -> some View {
        let state = badge
        let title = state.title
        return Button { session.returnToLive() } label: {
            HStack(spacing: FlayerSpace.xs) {
                if state.canPulse {
                    FlayerLiveDot()
                } else {
                    Circle()
                        .fill(state.isBehind ? FlayerPalette.OnVideo.textSecondary(increasedContrast: increaseContrast) : FlayerPalette.live)
                        .frame(width: FlayerMetrics.liveDot, height: FlayerMetrics.liveDot)
                        .opacity(state.dotOpacity)
                        .accessibilityHidden(true)
                }
                if flexible {
                    Text(title).flayerFont(.caption).foregroundStyle(FlayerPalette.textPrimary).flayerSingleLine(title)
                } else {
                    Text(title).flayerFont(.caption).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
                if let symbol = state.returnSymbol {
                    Image(systemName: symbol)
                        .font(.flayerGlyph(FlayerGlyph.xs, weight: .semibold))
                        .foregroundStyle(FlayerPalette.textPrimary)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .contentTransition(.opacity)
            .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: title)
        }
        .buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled()
        .disabled(!session.canReturnToLive)
        .accessibilityLabel(FL("回到直播")).accessibilityValue(title).help(FL("回到直播"))
    }

    private func singleLineRow<Trailing: View>(latency: String?, flexibleBadgeAndLatency: Bool, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: FlayerSpace.md) {
            liveBadge(flexible: flexibleBadgeAndLatency)
            if let latency {
                if flexibleBadgeAndLatency {
                    Text(latency).flayerFont(.time).foregroundStyle(FlayerPalette.textSecondary)
                        .flayerSingleLine(latency).layoutPriority(1)
                } else {
                    Text(latency).flayerFont(.time).foregroundStyle(FlayerPalette.textSecondary)
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
            }
            trailing()
        }
    }

    @ViewBuilder
    private func elapsedText(_ elapsed: ElapsedTexts, short: Bool, flexible: Bool, latency: String?) -> some View {
        let presentation = Self.elapsedPresentation(elapsed, short: short)
        let reported = LaidOutState(
            visibleElapsed: presentation.visible,
            elapsedHelp: flexible ? elapsed.full : presentation.help,
            elapsedAccessibilityLabel: flexible ? elapsed.full : presentation.accessibilityLabel,
            visibleLatency: latency
        )
        if flexible {
            Text(presentation.visible)
                .flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
                .flayerSingleLine(elapsed.full)
                .background(GeometryReader { proxy in
                    var state = reported; state.height = proxy.size.height
                    return Color.clear.preference(key: LaidOutStateKey.self, value: state)
                })
        } else {
            let base = Text(presentation.visible)
                .flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                .background(GeometryReader { proxy in
                    var state = reported; state.height = proxy.size.height
                    return Color.clear.preference(key: LaidOutStateKey.self, value: state)
                })
            if let help = presentation.help, let a11y = presentation.accessibilityLabel {
                base.help(help).accessibilityLabel(a11y)
            } else {
                base
            }
        }
    }
}

// MARK: - Volume, speed and track menus

/// The volume at the head of 声音: mute, and a slider up to twice the film's own loudness.
struct VolumeControl: View {
    let session: FlayerSession

    var body: some View {
        let model = session.model
        HStack(spacing: FlayerSpace.sm) {
            FlayerIconButton(symbol: FlayerVolumeGlyph.symbol(volume: model.volume, isMuted: model.isMuted),
                             label: model.isMuted ? FL("取消静音") : FL("静音"), size: RoomMetrics.rowButton,
                             variableValue: FlayerVolumeGlyph.variableValue(volume: model.volume, isMuted: model.isMuted)) {
                session.toggleMute()
            }
            FlayerSlider(value: Binding(get: { model.isMuted ? 0 : model.volume },
                                        set: { session.controller.setVolume($0); if model.isMuted { session.controller.setMuted(false) } }),
                         range: 0...2, centerMark: 1, accessibilityTitle: FL("音量"),
                         accessibilityText: { FlayerL10n.percent($0) })
            Text(FlayerL10n.percent(model.isMuted ? 0 : model.volume)).flayerFont(.roomCaption).monospacedDigit()
                .foregroundStyle(FlayerPalette.textSecondary)
                .frame(minWidth: RoomMetrics.playerListValue, alignment: .trailing)
                .contentTransition(.numericText(value: model.volume))
        }
        .frame(minHeight: RoomMetrics.lineHeight)
        .flayerLayoutProbe("player.audio.volume")
    }
}

/// What the speed menu knows of the series' own speed: the speed now, the one the series remembers, and the series.
struct VodRateMemoryState: Equatable {
    var current: Double
    var stored: Double?
    var titleKey: String
}

enum SpeedMenuRules {
    /// The two rows at the end of the speed menu: only for an episode of a 影视 series with the series-speed switch on (a film keeps no
    /// speed of its own).
    static func showsMemoryRows(allowsSeriesRate: Bool, isVodPlayback: Bool, episodeNumber: Int) -> Bool {
        allowsSeriesRate && isVodPlayback && episodeNumber > 0
    }

    /// 本剧记住 1.5× (the menu ticks it when the series remembers exactly this speed), and whether 恢复默认倍速 has anything to restore.
    static func memoryRows(_ state: VodRateMemoryState) -> (rememberTitle: String, remembered: Bool, canRestore: Bool) {
        let remembered = state.stored.map { abs($0 - state.current) < 0.001 } ?? false
        return (FL("本剧记住 \(FlayerFormat.rate(state.current))"), remembered,
                state.stored != nil || abs(state.current - 1) > 0.001)
    }
}

enum LiveBadgeRules {
    static let returnSymbol = "dot.radiowaves.left.and.right"

    struct Presentation {
        let title: String
        let isBehind: Bool
        let reconnecting: Bool

        var canPulse: Bool { !isBehind && !reconnecting }
        var dotOpacity: Double { reconnecting ? 0.35 : 1 }
        var returnSymbol: String? { isBehind ? LiveBadgeRules.returnSymbol : nil }
    }

    static func presentation(paused: Bool, behind: Bool, returning: Bool, reconnecting: Bool) -> Presentation {
        Presentation(title: title(paused: paused, behind: behind, returning: returning),
                     isBehind: behind && !paused && !returning, reconnecting: reconnecting)
    }

    /// What the live badge and the live pill say: on the way back, paused (the button back to the live edge), behind the edge, or live.
    static func title(paused: Bool, behind: Bool, returning: Bool) -> String {
        if returning { return FL("正在回到直播…") }
        if paused { return FL("回到直播") }
        if behind { return FL("落后直播") }
        return FL("直播中")
    }
}

/// The speeds as a line of words, one press each; the rarer ones and what the series remembers are behind the sign at its end.
struct SpeedWords: View {
    let session: FlayerSession
    static let rates: [Double] = [0.75, 1, 1.25, 1.5, 2]

    var body: some View {
        let rate = session.model.rate, isEnabled = session.model.capabilities.canChangeRate
        HStack(spacing: 0) {
            ForEach(Self.rates, id: \.self) { choice in
                let isCurrent = abs(rate - choice) < 0.001
                PlayerTextButton(title: FlayerFormat.rate(choice).replacingOccurrences(of: "×", with: ""), opacity: isCurrent ? 1 : RoomPalette.playerListWord,
                                 isEnabled: isEnabled) { session.setRate(choice) }
                    .accessibilityLabel(FL("播放速度 \(FlayerFormat.rate(choice))"))
                    .accessibilityAddTraits(isCurrent ? .isSelected : [])
                    .flayerLayoutProbe("player.video.speed.\(choice)")
            }
            Spacer(minLength: 0)
            SpeedMenu(session: session, isRest: true).flayerLayoutProbe("player.video.speed.more")
        }
        // Their text stands on the list's edge, as that of the words at its head.
        .padding(.leading, -RoomMetrics.playerWordPadding)
    }
}

struct SpeedMenu: View {
    let session: FlayerSession
    /// Only what the line of words does not have.
    var isRest = false
    static let rates: [Double] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3, 4]
    var offered: [Double] { isRest ? Self.rates.filter { !SpeedWords.rates.contains($0) } : Self.rates }

    var body: some View {
        // The series' speed is read again when the speed or what the interface noted about it changes.
        let _ = (session.model.rate, session.ui.vodPlayback.revision)
        Menu {
            ForEach(offered, id: \.self) { rate in
                Button(FlayerFormat.rate(rate) + (abs(session.model.rate - rate) < 0.001 ? "  ✓" : "")) {
                    session.setRate(rate)
                }
            }
            // An episode of a 影视 series can remember its own speed (the rows are absent for a film and with the switch off).
            if let memory = session.vodRateMemory {
                let rows = SpeedMenuRules.memoryRows(memory)
                Divider()
                Button(rows.rememberTitle + (rows.remembered ? "  ✓" : "")) { session.setVodRateMemory(!rows.remembered) }
                Button(FL("恢复默认倍速")) { session.restoreDefaultVodRate() }
                    .disabled(!rows.canRestore)
            }
        } label: {
            Group {
                if isRest, SpeedWords.rates.contains(where: { abs($0 - session.model.rate) < 0.001 }) { Image(systemName: "ellipsis") }
                else { Text(FlayerFormat.rate(session.model.rate)) }
            }
                .flayerFont(.caption)
                .flayerLineLimitOutsideZh(1)
                .foregroundStyle(FlayerPalette.textPrimary)
                .frame(minWidth: FlayerMetrics.speedMenuMinWidth, minHeight: FlayerMetrics.iconButton)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!session.model.capabilities.canChangeRate)
        .help(FL("播放速度"))
        .accessibilityLabel(FL("播放速度 \(FlayerFormat.rate(session.model.rate))"))
    }
}

func trackTitle(_ track: FlayerTrack) -> String {
    var parts = [track.title.isEmpty ? FL("轨道 \(track.id.raw)") : track.title]
    if let language = track.language, !language.isEmpty, !parts[0].contains(language) { parts.append(language) }
    if let codec = track.codec, !codec.isEmpty { parts.append(codec.uppercased()) }
    if track.isExternal { parts.append(FL("外部")) }
    return parts.joined(separator: " · ")
}

/// Play and pause: the one control of the row that is glass.
struct TransportPlayButton: View {
    let session: FlayerSession

    var body: some View {
        let playing = !session.ui.controlsWait() && session.isPlaying
        let label = playing ? FL("暂停") : FL("播放")
        Button { session.togglePlay() } label: {
            Image(systemName: playing ? "pause.fill" : "play.fill")
                .font(.flayerGlyph(RoomMetrics.playerPlayGlyph, weight: .semibold))
                .foregroundStyle(FlayerPalette.OnVideo.text)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: RoomMetrics.playerPlayButton, height: RoomMetrics.playerPlayButton)
                .roomGlass(in: Circle(), tint: RoomGlassTint.overVideo, neutral: true)
                .contentShape(Circle())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .circle)).focusEffectDisabled()
        .help(label)
        .accessibilityLabel(label)
    }
}

extension View {
    /// `.lineLimit(n)` for every language except Simplified Chinese, whose view tree stays exactly as before.
    @ViewBuilder
    func flayerLineLimitOutsideZh(_ limit: Int) -> some View {
        if FlayerL10n.current == .zhHans {
            self
        } else {
            self.lineLimit(limit)
        }
    }
}
