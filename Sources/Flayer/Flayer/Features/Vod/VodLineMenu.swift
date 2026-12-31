import SwiftUI

/// What the player's line menu and the panel behind 在详情页里选… do in the session.
enum VodLinePlayback {
    /// A playing address survives a settings change. No store is needed to hide its controls.
    @MainActor static func showsControls(session: FlayerSession) -> Bool {
        prefs(session).vodEnabled && VodLineMenuRules.isVodPlayback(url: session.model.media?.sourceURL)
    }

    /// The title of the 影视 item that plays, when the store still holds it.
    @MainActor static func playingTitle(session: FlayerSession) -> VodTitle? {
        guard showsControls(session: session) else { return nil }
        return session.vod.titleForPlayback(url: session.model.media?.sourceURL)
    }

    /// The menu of what plays now: nil outside a 影视 item.
    @MainActor static func menuModel(session: FlayerSession) -> VodLineMenuModel? {
        guard showsControls(session: session), let url = session.model.media?.sourceURL else { return nil }
        if let fixed = session.snapshotVodLineMenu { return fixed }
        if session.isVodFixture { return nil }  // a picture's window never reads the store
        let store = session.vod
        let record = store.storedItem(for: url)
        guard let title = store.titleForPlayback(url: url) else {
            let name = record.flatMap { record in store.sources.first { $0.id == record.sourceID }?.name }
            return VodLineMenuRules.recordOnlyModel(record: record, sourceName: name, isSwitching: store.isSwitchingLine,
                                                    extras: extras(session: session, hasTitle: false))
        }
        let current = VodLineMenuRules.current(title: title, record: record, chosen: store.chosenLine(for: title))
        return VodLineMenuRules.model(title: title, probes: store.probeResultsByTitleKey[title.titleKey] ?? [:], current: current,
                                      manual: store.manualSelections[title.titleKey], isSwitching: store.isSwitchingLine,
                                      cooling: coolingSources(session: session, health: store.sourceHealth, now: Date()),
                                      extras: extras(session: session, hasTitle: true))
    }

    /// The sources that rest after failures, marked 已自动停用 only while the health switch (and the master above it) is on.
    @MainActor static func coolingSources(session: FlayerSession, health: [UUID: VodSourceHealth], now: Date) -> Set<UUID> {
        VodLineMenuRules.cooling(health: health, now: now, allowed: prefs(session).allowsVod(.sourceHealth))
    }

    @MainActor private static func prefs(_ session: FlayerSession) -> FlayerPreferences { (session.attachedPreferences ?? FlayerPreferencesStore.shared).value }

    /// What the menu holds beyond the lines: each entry exists only while its own switch and the master switch above it are on.
    @MainActor static func extras(session: FlayerSession, hasTitle: Bool) -> VodLineMenuExtras {
        VodLineMenuRules.extras(showsExplanations: prefs(session).allowsVod(.sourceExplanations), hasTitle: hasTitle, skip: session.vodSkipMenuState())
    }

    /// A line chosen in the menu or the panel: switches, and says what came of it.
    @MainActor static func choose(_ selection: VodLineSelection?, session: FlayerSession) {
        guard showsControls(session: session) else { return }
        let store = session.vod
        guard let url = session.model.media?.sourceURL, let title = store.titleForPlayback(url: url) else { return }
        let record = store.storedItem(for: url)
        let current = VodLineMenuRules.current(title: title, record: record, chosen: store.chosenLine(for: title))
        switch VodLineMenuRules.choice(selection, current: current, manual: store.manualSelections[title.titleKey]) {
        case .ignore:
            return
        case .pin(let line):
            store.switchLine(line, for: title, reopenIfPlaying: false)
        case .switchLine(let line):
            let before = VodLineMenuRules.name(of: current, in: title)
            let named = VodLineMenuRules.name(of: line ?? store.chosenLine(for: title, episode: record?.episode, honorManual: false), in: title)
            let finish: @MainActor (Bool) -> Void = { [weak session] accepted in
                guard let session, showsControls(session: session) else { return }
                let shown = VodLineMenuRules.osd(VodLineMenuRules.outcome(accepted: accepted, now: named, before: before))
                session.ui.showOSD(shown.text, symbol: shown.symbol)
            }
            if !store.switchLine(line, for: title, reopenIfPlaying: true, completion: finish) { finish(false) }
        }
    }

    /// 在详情页里选…: the lines and episodes of the title in a panel over the video, which goes on playing. An item the store no longer
    /// holds is looked up again first.
    @MainActor static func openDetail(session: FlayerSession) {
        guard showsControls(session: session), let url = session.model.media?.sourceURL else { return }
        let store = session.vod
        if store.titleForPlayback(url: url) == nil, let record = store.storedItem(for: url) { store.openRemembered(record) }
        session.ui.overlay = .vodDetail
    }
}

extension VodStore {
    /// The title the 影视 item at `url` belongs to: the one that was handed to playback, else the one whose detail is open.
    func titleForPlayback(url: URL?) -> VodTitle? {
        guard let url, let identity = VodURLCodec.decode(url) else { return nil }
        if let playing = playingTitle, playing.titleKey == identity.titleKey { return playing }
        if let selected = selectedTitle, selected.titleKey == identity.titleKey { return selected }
        return nil
    }
}

/// The line menu of the transport bar, for a 影视 item (UI spec 1.4): written as `WebQualityMenu` is. The label names what plays; the
/// check marks the hand-picked line, or 自动.
struct VodLineMenu: View {
    let session: FlayerSession

    var body: some View {
        if let model = VodLinePlayback.menuModel(session: session) {
            Menu {
                Button(model.automatic.title) { VodLinePlayback.choose(nil, session: session) }
                    .disabled(!model.automatic.isEnabled)
                if !model.sections.isEmpty { Divider() }
                ForEach(Array(model.sections.enumerated()), id: \.offset) { _, section in
                    Section(section.name) {
                        ForEach(section.items) { item in
                            if case .line(let selection) = item.kind {
                                Button(item.title) { VodLinePlayback.choose(selection, session: session) }.disabled(!item.isEnabled)
                            }
                        }
                    }
                }
                if model.extras.showsReasons {
                    Divider()
                    Button(FL("为什么选这条线路…")) { session.openVodLinePanel(showingReasons: true) }
                        .disabled(!model.extras.reasonsEnabled)
                }
                if let skip = model.extras.skip {
                    Divider()
                    skipMenu(skip)
                }
                Divider()
                Button(model.detail.title) { VodLinePlayback.openDetail(session: session) }
            } label: {
                Text(model.label)
                    .flayerFont(.caption)
                    .flayerLineLimitOutsideZh(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(FL("线路与影视选项"))
            .accessibilityLabel(FL("线路与影视选项"))
            .accessibilityValue(model.label)
        }
    }

    /// 跳过 ▸: the marks of the playing position and the way to the inspector's list. The mid-roll pair exists with its own switch.
    private func skipMenu(_ skip: VodSkipMenuState) -> some View {
        Menu(FL("跳过")) {
            Button(FL("片头到这里")) { session.markVodSkip(.introEnd) }.disabled(!skip.canMark)
            Button(FL("片尾从这里")) { session.markVodSkip(.outroStart) }.disabled(!skip.canMark)
            if skip.showsMidroll {
                Divider()
                Button(FL("片中段从这里开始")) { session.markVodSkip(.midrollStart) }.disabled(!skip.canMark)
                Button(FL("片中段到这里结束")) { session.markVodSkip(.midrollEnd) }.disabled(!skip.canEndMidroll)
            }
            Divider()
            Button(skip.manageTitle) { session.manageVodSkipPoints() }
        }
    }
}

/// The 本集去广告 line of the line panel (spec-player 12.3): what the ad rules did to the episode that plays.
enum VodAdStatusRules {
    /// The row exists while the ad switch (and the master above it) is on and the playback has said what it did.
    static func shows(allowsHLSEdits: Bool, status: VodAdStatus?) -> Bool { allowsHLSEdits && text(status) != nil }

    /// The sentence of the row, or nil while the row does not exist.
    static func row(allowsHLSEdits: Bool, status: VodAdStatus?) -> String? { allowsHLSEdits ? text(status) : nil }

    static func text(_ status: VodAdStatus?) -> String? {
        switch status {
        case nil: return nil
        case .skipped(let count)?: return count > 0 ? FL("本集去广告：已跳过 \(count) 个广告片段") : FL("本集去广告：没有找到广告片段")
        case .notApplied(let reason)?:
            switch reason {
            case .unchanged: return FL("本集去广告：没有找到广告片段")
            case .ambiguous: return FL("本集去广告：无法确定哪些是广告，没有跳过")
            case .unsupported: return FL("本集去广告：这种片源暂不支持")
            case .noProgramme: return FL("本集去广告：没有找到正片，没有改动")
            case .edited: return nil
            }
        }
    }
}

struct VodAdStatusRow: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
            Image(systemName: "scissors").font(.flayerGlyph(FlayerGlyph.sm)).foregroundStyle(FlayerPalette.textSecondary)
            Text(text).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, FlayerSpace.xs)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// The panel behind 在详情页里选…: the title's lines and episodes over the video. Choosing a line reopens the video at its position;
/// choosing an episode plays it. Escape and the close button leave the video where it is.
struct VodLinePanel: View {
    let session: FlayerSession
    /// Optional ink inside the scrolling document for the mounted corner test; nil in the application.
    var documentProbeInk: Color? = nil
    @Environment(\.flayerChromeBounds) private var chromeBounds
    @Environment(\.flayerTextScale) private var textScale
    @StateObject private var watch = FlayerLocal(VodTitleWatchSummary.empty)
    @StateObject private var page = FlayerLocal<Int?>(nil)
    @StateObject private var allLines = FlayerLocal(false)
    /// Whether the reasons open with the panel: what the menu asked for, kept after the request is cleared.
    @StateObject private var opensReasons = FlayerLocal<Bool?>(nil)
    @StateObject private var position = FlayerLocal(ScrollPosition(edge: .top))
    @StateObject private var reasonsFrame = FlayerLocal<ReasonsFrame?>(nil)
    @StateObject private var scrollExtents = FlayerLocal(Extents())
    @StateObject private var positionedReasons = FlayerLocal(false)
    @StateObject private var userScrolled = FlayerLocal(false)

    /// Where the reasons stand, and whether the play lists were still loading when that was measured.
    struct ReasonsFrame: Equatable {
        var frame: CGRect
        var whileLoading: Bool
    }

    struct Extents: Equatable {
        var viewport: CGFloat = 0
        var content: CGFloat = 0
        var offset: CGFloat = 0
    }

    static func didUserScroll(phase: ScrollPhase) -> Bool {
        phase == .interacting || phase == .decelerating
    }

    static func didUserScroll(offset: CGFloat) -> Bool {
        offset > 1
    }

    /// The live adapter can be empty on first appearance, and while the play lists load the reasons can stand alone at the
    /// top. Wait for the real section, the lists and the scroll geometry; afterwards leave the position entirely to the viewer.
    /// If the viewer already scrolled while waiting, do not jump away from where they are reading.
    static func reasonsJumpOffset(
        opensReasons: Bool,
        positionedReasons: Bool,
        userScrolled: Bool,
        isLoading: Bool,
        measured: ReasonsFrame?,
        extents: Extents
    ) -> CGFloat? {
        guard opensReasons, !positionedReasons, !userScrolled, !isLoading,
              let measured, !measured.whileLoading else { return nil }
        let frame = measured.frame
        guard frame.height > 0, extents.viewport > 0,
              extents.content + 1 >= frame.maxY + FlayerSpace.xl else { return nil }
        return min(max(frame.minY, 0), max(extents.content - extents.viewport, 0))
    }

    private func reasonsOffset(isLoading: Bool) -> CGFloat? {
        Self.reasonsJumpOffset(opensReasons: opensReasons.value == true, positionedReasons: positionedReasons.value,
                               userScrolled: userScrolled.value, isLoading: isLoading,
                               measured: reasonsFrame.value, extents: scrollExtents.value)
    }

    var body: some View {
        // Use the other player sheet's measured clearances. Even at the end of the scroll the last episode stays above the transport.
        GeometryReader { proxy in
            let inspectorWidth = session.ui.inspectorVisible ? FlayerMetrics.inspectorWidth(scale: textScale) : 0
            let limits = TranslateSheetLayout.verticalBounds(windowWidth: proxy.size.width, windowHeight: proxy.size.height,
                                                             hasMedia: session.hasMedia, isMiniMode: session.ui.isMiniMode,
                                                             inspectorWidth: inspectorWidth, chromeBounds: chromeBounds)
            Group {
                if let fixture = session.snapshotVodDetail {
                    panel(title: fixture.data.title, data: fixture.data, store: nil)
                } else if let title = VodLinePlayback.playingTitle(session: session) {
                    let store = session.vod
                    panel(title: title, data: store.detailData(for: title, watch: watch.value), store: store)
                } else {
                    unavailablePanel
                }
            }
            .frame(width: proxy.size.width, height: limits.maxHeight)
            .offset(y: limits.topLimit)
        }
    }

    enum Resolution: Equatable { case fixture, playing, unavailable }

    static func resolve(hasFixture: Bool, hasPlayingTitle: () -> Bool) -> Resolution {
        if hasFixture { return .fixture }
        return hasPlayingTitle() ? .playing : .unavailable
    }

    private var unavailablePanel: some View {
        FlayerSheet(title: FL("线路"), symbol: "film", width: FlayerMetrics.vodLinePanelWidth, onClose: { session.ui.overlay = .none }) {
            FlayerEmptyState(symbol: "film", title: FL("这部片现在没有能播放的线路"), scale: .small)
                .frame(maxWidth: .infinity)
                .padding(.vertical, FlayerSpace.xl)
        }
    }

    private func panel(title: VodTitle, data: VodDetailData, store: VodStore?) -> some View {
        let prefs = (session.attachedPreferences ?? FlayerPreferencesStore.shared).value
        return FlayerSheet(title: title.title, symbol: "film", width: FlayerMetrics.vodLinePanelWidth, bottomInset: 0, onClose: { session.ui.overlay = .none }) {
            FlayerScrollView {
                VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                    if let notice = VodDetailRules.originNotice(data) {
                        FlayerInlineNotice(text: notice, actions: [])
                    }
                    if VodDetailRules.showsEpisodes(data) {
                        VodEpisodesSection(data: data, page: Binding(
                            get: { page.value ?? VodEpisodePaging.initialPage(target: VodDetailRules.targetEpisode(data), total: title.maxEpisodeCount) },
                            set: { page.value = $0 }), actions: actions(title: title), headingStyle: .title)
                        .flayerLayoutProbe("player.lines.episodes")
                    }
                    VodLinesSection(data: data, expanded: allLines.value, toggle: { allLines.value.toggle() }, actions: actions(title: title), headingStyle: .title)
                        .flayerLayoutProbe("player.lines.lines")
                    if prefs.allowsVod(.sourceExplanations) {
                        VodLineReasonsSectionLive(session: session, title: title, episode: session.ui.vodPlayback.episodeNumber,
                                                  initiallyExpanded: opensReasons.value ?? session.ui.vodPlayback.linePanelShowsReasons)
                            .flayerLayoutProbe("player.lines.reasons")
                            .background {
                                // A new identity when the lists arrive: measured again, even if the section did not move.
                                Color.clear
                                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("player.linePanel.content")) }) { frame in
                                        if !positionedReasons.value { reasonsFrame.value = ReasonsFrame(frame: frame, whileLoading: data.isLoadingDetail) }
                                    }
                                    .id(data.isLoadingDetail)
                            }
                    }
                    if let text = VodAdStatusRules.row(allowsHLSEdits: prefs.allowsVod(.hlsEdits), status: session.ui.vodPlayback.adStatus) {
                        VodAdStatusRow(text: text)
                    }
                }
                .flayerLayoutProbe("player.lines.lastContent")
                .padding(.bottom, FlayerSpace.xl)
                .flayerLayoutProbe("player.lines.content")
                .padding(.horizontal, FlayerSpace.xl)
                .overlay { if let documentProbeInk { documentProbeInk.allowsHitTesting(false).accessibilityHidden(true) } }
                .coordinateSpace(name: "player.linePanel.content")
            }
            .scrollPosition($position.value)
            .onScrollPhaseChange { _, phase in
                if !positionedReasons.value, Self.didUserScroll(phase: phase) {
                    userScrolled.value = true
                }
            }
            .onScrollGeometryChange(for: Extents.self, of: {
                Extents(viewport: $0.containerSize.height, content: $0.contentSize.height,
                        offset: $0.contentOffset.y + $0.contentInsets.top)
            }, action: { _, next in
                if !positionedReasons.value {
                    if Self.didUserScroll(offset: next.offset) { userScrolled.value = true }
                    scrollExtents.value = next
                }
            })
            .onChange(of: reasonsOffset(isLoading: data.isLoadingDetail), initial: true) { _, target in
                guard let target else { return }
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { position.value.scrollTo(y: target) }
                positionedReasons.value = true
            }
            .frame(maxHeight: FlayerMetrics.vodLinePanelMaxHeight)
            .flayerLayoutProbe("player.lines.viewport")
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: FlayerRadius.panel, bottomTrailingRadius: FlayerRadius.panel))
            // FlayerSheet insets its content; let only the viewport use the sheet corners, not the inset text corners.
            .padding(.horizontal, -FlayerSpace.xl)
        }
        .flayerLayoutProbe("player.lines.sheet")
        .onAppear {
            // The request of the menu is for this appearance only: keep it for the reasons part and clear it.
            if opensReasons.value == nil { opensReasons.value = session.ui.vodPlayback.linePanelShowsReasons }
            if session.ui.vodPlayback.linePanelShowsReasons { session.ui.vodPlayback.linePanelShowsReasons = false }
        }
        .task(id: "\(title.titleKey)|\(title.maxEpisodeCount)") {
            if let store { watch.value = store.watchSummary(for: title) }
        }
    }

    private func actions(title: VodTitle) -> VodDetailActions {
        var actions = VodDetailActions()
        actions.selectLine = { VodLinePlayback.choose($0, session: session) }
        actions.playEpisode = { number in
            guard VodLinePlayback.showsControls(session: session) else { return }
            VodDetailPlayback.play(VodPlayAction(title: "", episode: number, startTime: VodDetailRules.startTime(episode: number, watch: watch.value)),
                                   title: title, session: session)
            session.ui.overlay = .none
        }
        return actions
    }
}
