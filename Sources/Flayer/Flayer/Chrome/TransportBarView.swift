import SwiftUI

/// Floating glass transport. In windows wide enough it is one capsule with a single row; narrower than
/// `FlayerMetrics.transportSingleRowBreakpoint` it keeps the two-row layout (timeline above, controls below).
struct TransportBarView: View {
    let session: FlayerSession
    @ObservedObject private var playlist: PlaylistStore
    init(session: FlayerSession) {
        self.session = session
        self.playlist = session.controller.playlist
    }
    private var model: FlayerPlayerModel { session.model }
    private var ui: FlayerUIState { session.ui }

    /// How much of the control set fits in the bar at the available width. What does not fit lives in the
    /// overflow menu (`TransportMoreMenu`), so every control stays reachable.
    enum Tier: Equatable {
        /// Single row that keeps ±10 s and, with a queue, next beside the play button.
        case full
        /// Single row; ±10 s and next move to the overflow menu as well.
        case medium
        /// Two rows.
        case compact

        init(width: CGFloat) {
            if width < FlayerMetrics.transportSingleRowBreakpoint { self = .compact }
            else if width < FlayerMetrics.transportFullBreakpoint { self = .medium }
            else { self = .full }
        }
    }

    /// One control of the bar. Previous, the audio-track menu, 画面效果, AirPlay (unless a route is in use or was
    /// revealed), 截图 and the inspector are not in the bar at any width: they live in `TransportMoreMenu`.
    enum Control: Hashable {
        case seekBack, play, seekForward, next, timeline, volume, speed, subtitles, airPlay, fullscreen, more
    }

    /// The controls the bar shows, in order, for a window content width and playback state. The view is built from this
    /// list, so it is the single place that decides what each tier carries. The quality menu of a web or live source is
    /// not listed: it is the same in every tier and depends on the source, not on the width.
    static func controls(width: CGFloat, queueCount: Int, seekable: Bool, airPlayShown: Bool) -> [Control] {
        let tier = Tier(width: width)
        var list: [Control] = []
        switch tier {
        case .compact:
            // The two-row layout keeps ±10 s, dimmed when the source cannot seek.
            list = [.seekBack, .play, .seekForward, .timeline, .volume, .speed, .subtitles]
        case .medium:
            list = [.play, .timeline, .volume, .speed, .subtitles]
        case .full:
            // A live stream that cannot seek has no use for the ±10 s buttons, so they are left out rather than dimmed.
            if seekable { list.append(.seekBack) }
            list.append(.play)
            if seekable { list.append(.seekForward) }
            if queueCount > 1 { list.append(.next) }
            list += [.timeline, .volume, .speed, .subtitles]
        }
        if airPlayShown { list.append(.airPlay) }
        list += [.fullscreen, .more]
        return list
    }

    var body: some View {
        GeometryReader { proxy in
            let tier = Tier(width: proxy.size.width)
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                Group {
                    if tier == .compact {
                        twoRows
                            .padding(.horizontal, FlayerSpace.pill)
                            .padding(.vertical, FlayerSpace.control)
                            .flayerGlass(.chrome, cornerRadius: FlayerRadius.transport)
                    } else {
                        singleRow(width: proxy.size.width)
                            .padding(.horizontal, FlayerSpace.md)
                            .padding(.vertical, FlayerSpace.sm)
                            .flayerGlass(.chrome, in: Capsule())
                    }
                }
                .flayerShadow(.hud)
                .frame(maxWidth: FlayerMetrics.transportMaxWidth)
                .background(GeometryReader { barProxy in
                    Color.clear.preference(key: FlayerTransportMinYKey.self,
                                           value: barProxy.frame(in: .named(FlayerChromeSpace.name)).minY)
                })
                .frame(maxWidth: .infinity)
            }
        }
        .frame(height: FlayerMetrics.transportHeight)
    }

    // MARK: Single row

    private func singleRow(width: CGFloat) -> some View {
        let controls = TransportBarView.controls(width: width, queueCount: playlist.items.count,
                                                 seekable: model.live == nil || model.capabilities.canSeek,
                                                 airPlayShown: AirPlayRouteButton.isShown(compact: true, session: session))
        return HStack(spacing: FlayerSpace.sm) {
            if controls.contains(.seekBack) { seekButton(-10, symbol: "gobackward.10", label: FL("后退 10 秒")) }
            TransportPlayButton(session: session)
            if controls.contains(.seekForward) { seekButton(10, symbol: "goforward.10", label: FL("前进 10 秒")) }
            if controls.contains(.next) { nextButton }
            timeline(barInset: FlayerSpace.sm + (FlayerMetrics.transportRowHeight - FlayerMetrics.transportScrubberHeight) / 2)
            qualityMenu.padding(.horizontal, FlayerSpace.sm)
            HStack(spacing: FlayerSpace.xxs) {
                VolumeControl(session: session, compact: false)
                SpeedMenu(session: session)
                TrackMenu(session: session, kind: .subtitle)
                if controls.contains(.airPlay) { AirPlayRouteButton(session: session) }
                fullscreenButton
                // ±10 s is in the menu exactly when the tier leaves them out of the bar.
                TransportMoreMenu(session: session, showsSeek: Tier(width: width) == .medium)
            }
        }
        .frame(minHeight: FlayerMetrics.transportRowHeight)
    }

    // MARK: Two rows

    private var twoRows: some View {
        VStack(spacing: FlayerSpace.gap) {
            timeline(barInset: FlayerSpace.control)
            HStack(spacing: FlayerSpace.xs) {
                HStack(spacing: FlayerSpace.xxs) {
                    seekButton(-10, symbol: "gobackward.10", label: FL("后退 10 秒"))
                    playButton(size: FlayerMetrics.iconButtonLarge)
                    seekButton(10, symbol: "goforward.10", label: FL("前进 10 秒"))
                }
                Spacer(minLength: FlayerSpace.sm)
                qualityMenu
                Spacer(minLength: FlayerSpace.sm)
                HStack(spacing: FlayerSpace.xxs) {
                    VolumeControl(session: session, compact: true)
                    SpeedMenu(session: session)
                    TrackMenu(session: session, kind: .subtitle)
                    if AirPlayRouteButton.isShown(compact: true, session: session) { AirPlayRouteButton(session: session) }
                    fullscreenButton
                    TransportMoreMenu(session: session, showsSeek: false)
                }
            }
        }
    }

    // MARK: Pieces

    /// Elapsed, timeline and duration (or the live timeline), as one flexible group.
    @ViewBuilder
    private func timeline(barInset: CGFloat) -> some View {
        if model.live != nil && model.duration == nil {
            LiveTimelineView(session: session)
        } else {
            HStack(spacing: FlayerSpace.control) {
                Text(FlayerFormat.time(model.position))
                    .flayerFont(.time)
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .flayerLineLimitOutsideZh(1)
                    .frame(minWidth: FlayerMetrics.transportTimeWidth, alignment: .trailing)
                ScrubberView(session: session, barInset: barInset)
                Button {
                    ui.showRemainingTime.toggle()
                } label: {
                    Text(durationText)
                        .flayerFont(.time)
                        .foregroundStyle(FlayerPalette.textSecondary)
                        .flayerLineLimitOutsideZh(1)
                        .frame(minWidth: FlayerMetrics.transportDurationWidth, alignment: .leading)
                }
                .buttonStyle(FlayerPlainButtonStyle()).focusEffectDisabled()
                .help(FL("切换总时长/剩余时间"))
                .accessibilityLabel(ui.showRemainingTime ? FL("剩余时间") : FL("总时长"))
                .accessibilityValue(durationText)
                .accessibilityHint(FL("切换总时长/剩余时间"))
                // Live with a seekable window: one click back to the newest picture.
                if model.live != nil {
                    let returning = session.liveIsReturning
                    let pill = FlayerPillButton(title: returning ? FL("正在回到直播…") : FL("回到直播"), symbol: "dot.radiowaves.left.and.right",
                                                style: .secondary, size: .compact, isEnabled: session.canReturnToLive) {
                        session.returnToLive()
                    }
                    .accessibilityLabel(FL("回到直播"))
                    .accessibilityValue(LiveBadgeRules.title(paused: false, behind: session.liveIsBehind, returning: returning))
                    if FlayerL10n.current == .zhHans {
                        pill
                    } else {
                        pill.fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
    }

    private func playButton(size: CGFloat) -> some View {
        FlayerIconButton(symbol: session.isPlaying ? "pause.fill" : "play.fill",
                         label: session.isPlaying ? FL("暂停") : FL("播放"),
                         size: size, symbolSize: FlayerGlyph.lg) {
            session.togglePlay()
        }
    }

    private func seekButton(_ seconds: Double, symbol: String, label: String) -> some View {
        FlayerIconButton(symbol: symbol, label: label, isEnabled: model.capabilities.canSeek) { session.seekRelative(seconds) }
    }

    private var nextButton: some View {
        FlayerIconButton(symbol: "forward.end.fill", label: FL("下一个"),
                         isEnabled: playlist.canGoNext) {
            playlist.requestNext()
        }
    }

    private var fullscreenButton: some View {
        FlayerIconButton(symbol: ui.isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                         label: ui.isFullscreen ? FL("退出全屏") : FL("全屏")) {
            session.onToggleFullscreen?()
        }
    }

    private var durationText: String {
        guard let duration = model.duration else { return "--:--" }
        return ui.showRemainingTime ? "-" + FlayerFormat.time(max(duration - model.position, 0)) : FlayerFormat.time(duration)
    }

    /// The quality picker of a live room or of a web video; nothing for local files.
    @ViewBuilder
    private var qualityMenu: some View {
        if let live = model.live {
            Menu {
                ForEach(live.variants) { variant in
                    Button(FlayerL10n.displayWords(variant.label) + (variant.id == live.selectedVariantID ? " ✓" : "")) {
                        Task { try? await session.controller.selectLiveVariant(variant.id) }
                    }
                }
            } label: {
                Text(live.variants.first(where: { $0.id == live.selectedVariantID }).map { FlayerL10n.displayWords($0.label) } ?? FL("自动画质"))
                    .flayerFont(.caption)
                    .flayerLineLimitOutsideZh(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(FL("切换画质"))
        } else if session.controller.webQuality.isAvailable {
            WebQualityMenu(session: session)
        } else if VodLinePlayback.showsControls(session: session) {
            VodLineMenu(session: session)
        }
    }
}

extension FlayerMetrics {
    /// How far above the bottom edge of a window of this width the visible transport reaches, plus a gap. Subtitles
    /// are lifted by this much while the transport shows, so they never run behind it.
    static func transportClearance(windowWidth: CGFloat) -> CGFloat {
        let tier = TransportBarView.Tier(width: windowWidth - FlayerSpace.chromeInset * 2)
        let bar = tier == .compact ? transportHeight : transportRowHeight + FlayerSpace.sm * 2
        return bar + FlayerSpace.chromeInset + FlayerSpace.md
    }
}

/// Quality of a non-live web video (YouTube, Bilibili VOD…), where live rooms show theirs.
/// The label names what plays now; the check mark is on the choice.
struct WebQualityMenu: View {
    let session: FlayerSession

    var body: some View {
        let quality = session.controller.webQuality
        let automatic = quality.choice == .automatic
        Menu {
            Button(FL("自动（最高）") + (automatic ? " ✓" : "")) { session.selectWebQuality(nil) }
            ForEach(quality.entries) { entry in
                Button(entry.label + (!automatic && entry.id == quality.selectedEntryID ? " ✓" : "")) { session.selectWebQuality(entry.id) }
            }
        } label: {
            Text(quality.isSwitching ? FL("正在切换…") : quality.playingLabel ?? FL("自动画质"))
                .flayerFont(.caption)
                .flayerLineLimitOutsideZh(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(FL("切换清晰度"))
        .accessibilityLabel(FL("清晰度"))
        .accessibilityValue(quality.playingLabel ?? FL("自动画质"))
    }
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
    /// Distance from the top of the scrubber to the top of the glass bar around it; the preview card sits a fixed gap above that.
    var barInset: CGFloat = FlayerSpace.sm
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

    private var displayedBufferedRanges: [ClosedRange<Double>] {
        ScrubberTimelineRanges.displayedBufferedRanges(
            buffered: model.bufferedRanges,
            cacheStatus: session.controller.remoteCacheStatus,
            itemIdentity: session.controller.item.identity,
            duration: model.duration
        )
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
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let duration = max(model.duration ?? 0, 0.001)
            let played = state.dragFraction ?? min(max(model.position / duration, 0), 1)
            let hover = previewOverride?.fraction ?? state.dragFraction ?? state.hoverFraction
            let active = hover != nil
            let track: CGFloat = active ? FlayerMetrics.scrubberHoverHeight : FlayerMetrics.scrubberHeight
            let options = session.ui.options
            let skipSpans = skipSpans
            ZStack(alignment: .leading) {
                Capsule().fill(FlayerPalette.trackBackground).frame(height: track)
                ForEach(Array(displayedBufferedRanges.enumerated()), id: \.offset) { _, range in
                    if let span = ScrubberGeometry.span(from: range.lowerBound, to: range.upperBound, duration: model.duration, width: width) {
                        Capsule().fill(FlayerPalette.trackBuffered)
                            .frame(width: span.width, height: track)
                            .offset(x: span.x)
                    }
                }
                if let a = model.abLoop.start,
                   let span = ScrubberGeometry.span(from: a, to: max(model.abLoop.end ?? model.position, a), duration: model.duration, width: width)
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
        .frame(height: FlayerMetrics.transportScrubberHeight)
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
        .accessibilityValue(Text("\(FlayerFormat.time(model.position)) / \(FlayerFormat.time(model.duration ?? 0))"))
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

    var body: some View {
        if FlayerL10n.current == .zhHans {
            zhBody
        } else {
            localizedBody
        }
    }

    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    private var badge: LiveBadgeRules.Presentation {
        LiveBadgeRules.presentation(paused: session.model.phase == .paused, behind: session.liveIsBehind,
                                    returning: session.liveIsReturning, reconnecting: session.model.live?.isReconnecting == true)
    }

    private var liveBar: some View {
        Capsule()
            .fill(badge.isBehind ? FlayerPalette.OnVideo.trackBuffered : FlayerPalette.liveTrack)
            .frame(minWidth: FlayerSpace.xl, minHeight: FlayerMetrics.scrubberHeight, maxHeight: FlayerMetrics.scrubberHeight)
    }

    /// The Simplified Chinese row keeps its existing latency and elapsed-time presentation.
    private var zhBody: some View {
        let latencyText = session.model.live?.latencySeconds.map { FlayerL10n.decimal(FL("延迟 %.1fs"), $0) }
        return HStack(spacing: FlayerSpace.md) {
            liveBadge(flexible: false)
            liveBar
            if let latencyText {
                Text(latencyText).flayerFont(.time).foregroundStyle(FlayerPalette.textSecondary)
            }
            if let live = session.model.live, live.isReconnecting {
                // One line: the live line (the flexible capsule) gives way, so the status does not wrap inside the bar.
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
        .frame(minHeight: FlayerMetrics.transportScrubberHeight)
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
        let latencyText = session.model.live?.latencySeconds.map { FlayerL10n.decimal(FL("延迟 %.1fs"), $0) }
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
        .frame(minHeight: FlayerMetrics.transportScrubberHeight)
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
            liveBar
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

struct VolumeControl: View {
    let session: FlayerSession
    let compact: Bool
    @StateObject private var hovering = FlayerLocal(false)
    /// Keyboard focus on the mute button or the slider keeps the slider out, as hovering does.
    @StateObject private var focusInside = FlayerLocal(false)
    @StateObject private var focusScope = FlayerLocal(FlayerKeyboardFocus())
    @Environment(\.flayerKeyboardFocus) private var windowFocus
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    var body: some View {
        let model = session.model
        HStack(spacing: FlayerSpace.xs) {
            FlayerIconButton(symbol: FlayerVolumeGlyph.symbol(volume: model.volume, isMuted: model.isMuted),
                             label: model.isMuted ? FL("取消静音") : FL("静音"),
                             variableValue: FlayerVolumeGlyph.variableValue(volume: model.volume, isMuted: model.isMuted)) {
                session.toggleMute()
            }
            if hovering.value || focusInside.value || snapshot?.expandedControls == true {
                FlayerSlider(value: Binding(get: { model.isMuted ? 0 : model.volume },
                                            set: { session.controller.setVolume($0); if model.isMuted { session.controller.setMuted(false) } }),
                             range: 0...2, centerMark: 1, accessibilityTitle: FL("音量"),
                             accessibilityText: { FlayerL10n.percent($0) })
                    .frame(width: compact ? FlayerMetrics.volumeSliderCompactWidth : FlayerMetrics.volumeSliderWidth)
                    .transition(FlayerMotion.transition(.move(.leading), reduceMotion: reduceMotion))
            }
        }
        .environment(\.flayerKeyboardFocus, focusScope.value)
        .onAppear {
            focusScope.value.parent = windowFocus
            focusScope.value.onChange = { [focusInside] focused in focusInside.value = focused }
        }
        .onHover { inside in withAnimation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion)) { hovering.value = inside } }
        .onScrollWheel { delta in
            let step = FlayerPreferencesStore.shared.value.volumeStep
            session.changeVolume(by: delta > 0 ? step : -step)
        }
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
    struct Presentation {
        let title: String
        let isBehind: Bool
        let reconnecting: Bool

        var canPulse: Bool { !isBehind && !reconnecting }
        var dotOpacity: Double { reconnecting ? 0.35 : 1 }
        var returnSymbol: String? { isBehind ? "dot.radiowaves.left.and.right" : nil }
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

struct SpeedMenu: View {
    let session: FlayerSession
    private let rates: [Double] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3, 4]

    var body: some View {
        // The series' speed is read again when the speed or what the interface noted about it changes.
        let _ = (session.model.rate, session.ui.vodPlayback.revision)
        Menu {
            ForEach(rates, id: \.self) { rate in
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
            Text(FlayerFormat.rate(session.model.rate))
                .flayerFont(.caption)
                .flayerLineLimitOutsideZh(1)
                .foregroundStyle(FlayerPalette.style(abs(session.model.rate - 1) > 0.001, FlayerPalette.accent, else: FlayerPalette.textPrimary))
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

struct TrackMenu: View {
    let session: FlayerSession
    let kind: FlayerTrackKind

    var body: some View {
        let model = session.model
        let tracks = model.tracks.filter { $0.id.kind == kind }
        let selected = model.selectedTracks[kind]
        Menu {
            if kind == .subtitle {
                Button(FL("关闭字幕") + (selected == nil ? "  ✓" : "")) { session.perform(SubtitleCommands.off) }
                Divider()
            }
            ForEach(tracks) { track in
                Button(trackTitle(track) + (track.id == selected ? "  ✓" : "")) {
                    session.controller.select(track: track.id, kind: kind)
                }
            }
            Divider()
            Button(kind == .subtitle ? FL("加载字幕文件…") : FL("加载外部音轨…")) { session.loadExternal(kind: kind) }
            if kind == .subtitle {
                Button(FL("翻译字幕…")) { session.ui.overlay = .translate }
                Button(FL("字幕设置…")) { session.ui.toggleInspector(.subtitles) }
            } else {
                Button(FL("音频设置…")) { session.ui.toggleInspector(.audio) }
            }
        } label: {
            Image(systemName: kind == .subtitle ? (selected == nil ? "captions.bubble" : "captions.bubble.fill") : "waveform")
                .font(.flayerGlyph(FlayerGlyph.md, weight: .semibold))
                .foregroundStyle(FlayerPalette.textPrimary)
                .frame(width: FlayerMetrics.iconButton, height: FlayerMetrics.iconButton)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(kind == .subtitle ? FL("字幕") : FL("音轨"))
        .accessibilityLabel(kind == .subtitle ? FL("字幕") : FL("音轨"))
    }
}

func trackTitle(_ track: FlayerTrack) -> String {
    var parts = [track.title.isEmpty ? FL("轨道 \(track.id.raw)") : track.title]
    if let language = track.language, !language.isEmpty, !parts[0].contains(language) { parts.append(language) }
    if let codec = track.codec, !codec.isEmpty { parts.append(codec.uppercased()) }
    if track.isExternal { parts.append(FL("外部")) }
    return parts.joined(separator: " · ")
}

private struct ScrollWheelModifier: ViewModifier {
    let action: (CGFloat) -> Void
    func body(content: Content) -> some View {
        content.background(ScrollWheelCatcher(action: action))
    }
}

private struct ScrollWheelCatcher: NSViewRepresentable {
    let action: (CGFloat) -> Void
    func makeNSView(context: Context) -> CatcherView { CatcherView(action: action) }
    func updateNSView(_ nsView: CatcherView, context: Context) { nsView.action = action }

    final class CatcherView: NSView {
        var action: (CGFloat) -> Void
        init(action: @escaping (CGFloat) -> Void) { self.action = action; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func scrollWheel(with event: NSEvent) {
            guard abs(event.scrollingDeltaY) > 0.5 else { return }
            action(event.scrollingDeltaY)
        }
    }
}

extension View {
    func onScrollWheel(_ action: @escaping (CGFloat) -> Void) -> some View {
        modifier(ScrollWheelModifier(action: action))
    }
}

/// The overflow menu of the transport. It carries what is not in the bar at any width, so every control stays
/// reachable under its own label: 上一个 / 下一个, ±10 s (single row without the full tier), 音轨…, 画面效果, AirPlay,
/// 截图 and, last, 检查器.
struct TransportMoreMenu: View {
    enum Item: Hashable {
        case previous, next, seekBack, seekForward, audio, effects, airPlay, snapshot, inspector

        /// The title the item is announced and shown with. AirPlay's entry changes with the route; this is its lead title.
        var title: String {
            switch self {
            case .previous: return FL("上一个")
            case .next: return FL("下一个")
            case .seekBack: return FL("后退 10 秒")
            case .seekForward: return FL("前进 10 秒")
            case .audio: return FL("音轨…")
            case .effects: return FL("画面效果")
            case .airPlay: return "AirPlay…"
            case .snapshot: return FL("截图")
            case .inspector: return FL("检查器")
            }
        }
    }

    let session: FlayerSession
    /// ±10 s are not in the bar.
    let showsSeek: Bool
    @ObservedObject private var playlist: PlaylistStore
    init(session: FlayerSession, showsSeek: Bool) {
        self.session = session
        self.showsSeek = showsSeek
        self.playlist = session.controller.playlist
    }

    /// The items in order, split into the groups the menu separates with dividers.
    static func groups(showsSeek: Bool) -> [[Item]] {
        var groups: [[Item]] = [[.previous, .next]]
        if showsSeek { groups.append([.seekBack, .seekForward]) }
        groups.append([.audio, .effects, .airPlay, .snapshot, .inspector])
        return groups
    }

    var body: some View {
        let groups = Self.groups(showsSeek: showsSeek)
        Menu {
            ForEach(groups.indices, id: \.self) { index in
                if index > 0 { Divider() }
                ForEach(groups[index], id: \.self) { item in entry(item) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.flayerGlyph(FlayerGlyph.md, weight: .semibold))
                .foregroundStyle(FlayerPalette.textPrimary)
                .frame(width: FlayerMetrics.iconButton, height: FlayerMetrics.iconButton)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(FL("更多"))
        .accessibilityLabel(FL("更多"))
    }

    @ViewBuilder
    private func entry(_ item: Item) -> some View {
        let canSeek = session.model.capabilities.canSeek
        switch item {
        case .previous: Button(item.title) { playlist.requestPrevious() }.disabled(!playlist.canGoPrevious)
        case .next: Button(item.title) { playlist.requestNext() }.disabled(!playlist.canGoNext)
        case .seekBack: Button(item.title) { session.seekRelative(-10) }.disabled(!canSeek)
        case .seekForward: Button(item.title) { session.seekRelative(10) }.disabled(!canSeek)
        case .audio: Button(item.title) { session.ui.toggleInspector(.audio) }
        case .effects: Button(item.title) { session.ui.toggleInspector(.video) }
        case .airPlay: AirPlayMoreMenuItems(session: session)
        // The command 文件 › 截图 runs.
        case .snapshot: Button(item.title) { session.snapshot() }
        case .inspector: Button(item.title) { session.ui.toggleInspector() }
        }
    }
}

/// The play / pause button of the single-row bar: a 40 pt circle in the prominent fill with a dark glyph.
struct TransportPlayButton: View {
    let session: FlayerSession
    @StateObject private var hovering = FlayerLocal(false)

    var body: some View {
        let playing = session.isPlaying
        let label = playing ? FL("暂停") : FL("播放")
        Button { session.togglePlay() } label: {
            Image(systemName: playing ? "pause.fill" : "play.fill")
                .font(.flayerGlyph(FlayerGlyph.lg, weight: .semibold))
                .foregroundStyle(FlayerPalette.onProminent)
                .frame(width: FlayerMetrics.transportPlayButton, height: FlayerMetrics.transportPlayButton)
                .background(Circle().fill(FlayerPalette.prominentFill.opacity(hovering.value ? FlayerMetrics.capsuleHoverOpacity : 1)))
                .contentShape(Circle())
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(FlayerPressStyle(focusShape: .circle)).focusEffectDisabled()
        .onHover { hovering.value = $0 }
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
