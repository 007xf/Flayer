import AppKit
import SwiftUI

/// Picks the watch summary that belongs to the currently open title, preventing stale playback state from leaking across title switches.
enum VodDetailWatchSelection {
    static func summary(watch: VodTitleWatchSummary, watchTitleKey: String?, for titleKey: String) -> VodTitleWatchSummary {
        watchTitleKey == titleKey ? watch : .empty
    }
}

/// What the detail layer asks of whoever hosts it.
struct VodDetailActions {
    /// A button of the card: the episode and where to start.
    var play: (VodPlayAction) -> Void = { _ in }
    /// Explicit fallback playback when every line failed pre-probing.
    var forcePlay: (VodPlayAction) -> Void = { _ in }
    /// Force-refresh line probing for this title (clears cached failures).
    var reprobe: () -> Void = {}
    /// Search other enabled sources not yet on this detail card.
    var findMoreSources: () -> Void = {}
    /// An episode button.
    var playEpisode: (Int) -> Void = { _ in }
    /// A line row; nil is the 自动 row.
    var selectLine: (VodLineSelection?) -> Void = { _ in }
    /// 管理源 of the notice.
    var manageSources: () -> Void = {}
    /// 重新搜索 of the notice.
    var searchAgain: () -> Void = {}
    /// The card's buttons have scrolled under the top row (or back).
    var sticky: (Bool) -> Void = { _ in }
    /// 追更 (or 开播提醒, `followUpcoming`) of the card's third slot, and the items of its menu.
    var follow: () -> Void = {}
    var followUpcoming: () -> Void = {}
    var checkFollow: () -> Void = {}
    var unfollow: () -> Void = {}
    var setFollowPreferences: (VodFollowPreferences) -> Void = { _ in }
    /// The corner button: add the title to the cinema, or (after asking) remove it.
    var toggleCinema: () -> Void = {}
    var panSou = VodPanSouActions()
}

/// Snapshots only: the layer as `FlayerSession.snapshotVodDetail` fixes it, in place of the store.
struct VodDetailFixture {
    var data: VodDetailData
    var poster: NSImage?
    /// The episode page shown (0-based); nil: the page the primary button leads to.
    var episodePage: Int?
    var linesExpanded = false
    /// The card's buttons have scrolled under the top row.
    var sticky = false
    /// The values of the follow preferences popover (the pictures of the popover itself use `VodFollowPreferencesPopover` directly).
    var followPreferences: VodFollowPreferencesModel?
    var tab: VodDetailTab = .lines
    var reasonsExpanded = false
    var panSou: VodPanSouTabData?
}

extension FlayerMetrics {
    /// What the card's text column gives up on its right while the corner button is there: the button (32) and the gap beside it (12).
    static let vodCardCornerReserve: CGFloat = 44
}

// MARK: - The live layer

/// The detail layer of the 影视 section (UI spec 1.3): over the page while `session.vod.selectedTitle` is set. It draws the column's top
/// row itself (back pill; once the card's buttons have scrolled away, the title and a compact play button), as the drive browser's detail
/// level does. Every rule it applies is in `VodDetailRules`.
struct VodDetailLayer: View {
    let session: FlayerSession
    let layout: HomeLayout.Frame
    let page: HomePage
    let selectPage: (HomePage) -> Void
    /// 管理源 of the notice: opens the source manager the section hosts.
    var manageSources: () -> Void = {}

    @StateObject private var sticky = FlayerLocal(false)
    @StateObject private var poster = FlayerLocal<NSImage?>(nil)
    @StateObject private var watch = FlayerLocal(VodTitleWatchSummary.empty)
    @StateObject private var watchTitleKey = FlayerLocal<String?>(nil)
    @StateObject private var followGeneration = FlayerLocal(UUID())
    @StateObject private var cloud = FlayerLocal(VodPanSouOperations())
    /// What the follow button last did, for the title it was done to only.
    @StateObject private var followNote = FlayerLocal<VodFollowNoteEntry?>(nil)
    /// The key of the title whose cinema change is under way.
    @StateObject private var cinemaBusy = FlayerLocal<String?>(nil)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var fixture: VodDetailFixture? { session.snapshotVodDetail }

    var body: some View {
        if let fixture {
            frame(data: fixture.data, poster: fixture.poster, sticky: fixture.sticky, fixture: fixture, actions: VodDetailActions(),
                  followPreferences: fixture.followPreferences, panSou: fixture.panSou)
        } else if let title = session.vod.selectedTitle {
            let store = session.vod
            let live = liveData(store: store, title: title)
            let scope = live.data.showsPanSouTab ? VodPanSouScope(titleKey: title.titleKey, revision: live.data.panSouRevision) : nil
            let resources = scope.map { cloud.value.model(session: session, key: $0, query: title.title) }
            frame(data: live.data, poster: poster.value, sticky: sticky.value, fixture: nil, actions: liveActions(store: store, title: title, scope: scope),
                  followPreferences: live.preferences, panSou: resources)
                .onChange(of: scope) { _, key in
                    if cloud.value.scope != key { cloud.value.reset() }
                }
                .onChange(of: cloud.value.authState(session, key: scope)) { _, state in
                    cloud.value.authenticationChanged(state, session: session, key: scope)
                }
                .onChange(of: live.data.follow?.recordID) { followGeneration.value = UUID(); followNote.value = nil }
                .onChange(of: live.data.follow == nil) { if live.data.follow == nil { followGeneration.value = UUID(); followNote.value = nil } }
                .onDisappear {
                    followGeneration.value = UUID()
                    followNote.value = nil
                    cloud.value.reset()
                }
                .task(id: title.posterURL) {
                    poster.value = nil
                    if let url = title.posterURL {
                        let loaded = await VodPosterCache.shared.image(for: url)
                        if !Task.isCancelled, store.selectedTitle?.posterURL == url { poster.value = loaded }
                    }
                }
                .task(id: "\(title.titleKey)|\(title.maxEpisodeCount)") {
                    guard !Task.isCancelled, store.selectedTitle?.titleKey == title.titleKey else { return }
                    watch.value = store.watchSummary(for: title)
                    watchTitleKey.value = title.titleKey
                }
                .task(id: followNote.value) {
                    // A finished check is told for eight seconds, then the usual line comes back.
                    guard let entry = followNote.value, case .checked = entry.note else { return }
                    try? await Task.sleep(for: .seconds(FlayerMetrics.vodFollowCheckedNoteSeconds))
                    if !Task.isCancelled, followNote.value == entry { followNote.value = nil }
                }
                .onChange(of: title.titleKey) {
                    sticky.value = false
                    watch.value = .empty
                    watchTitleKey.value = nil
                    followGeneration.value = UUID()
                    followNote.value = nil
                    cinemaBusy.value = nil
                }
        }
    }

    /// The data of the open title as the store has it now, with what the switches add: the follow button, the cinema mark and the health
    /// of the sources. Each of them is read only while its switch is on, so a switch that is off builds nothing behind it.
    private func liveData(store: VodStore, title: VodTitle) -> (data: VodDetailData, preferences: VodFollowPreferencesModel?) {
        var data = store.detailData(for: title, watch: VodDetailWatchSelection.summary(watch: watch.value, watchTitleKey: watchTitleKey.value, for: title.titleKey))
        let prefs = session.attachedPreferences ?? FlayerPreferencesStore.shared
        let entries = VodDetailEntryPoints(prefs.value)
        let switches = entries.follow
        var preferences: VodFollowPreferencesModel?
        if switches.follow {
            let discovery = store.discovery
            let records = Result { try discovery.list() }.mapError(VodFollowOperations.error)
            let record = (try? records.get()).flatMap { VodFollowRules.record(for: title, in: $0) }
            var note = followNote.value.flatMap { $0.titleKey == title.titleKey ? $0.note : nil }
            if note == nil, let record, let error = discovery.lastCheckErrors[record.id] { note = .checkFailed(error) }
            data.follow = VodFollowRules.model(title: title, data: data, records: records, switches: switches, checking: discovery.checkingIDs, note: note)
            if let record, data.follow?.recordID == record.id, switches.preferences || switches.upgrades {
                preferences = VodFollowOperations.preferencesModel(record: record, title: title, store: store, switches: switches, note: note)
            }
        }
        if entries.cinema {
            data.inCinema = session.cinema.isVodTitleInCinema(title.titleKey)
            data.cinemaIsBusy = cinemaBusy.value == title.titleKey
        }
        if entries.health {
            data.sourceHealth = store.sourceHealth
            data.probingSourceIDs = store.probingSourceIDs
        }
        if entries.explanations { VodLineReasonRules.fill(&data, store: store, episode: VodLineReasonRules.episode(data)) }
        data.showsPanSouTab = entries.cloud
        if entries.cloud { data.panSouRevision = prefs.vodPanSouRevision }
        return (data, preferences)
    }

    private func frame(data: VodDetailData, poster: NSImage?, sticky showsSticky: Bool, fixture: VodDetailFixture?, actions: VodDetailActions,
                       followPreferences: VodFollowPreferencesModel?, panSou: VodPanSouTabData?) -> some View {
        let buttons = VodDetailRules.buttons(data)
        let bar = HomeTopRow.DetailBar(
            backTitle: FL("影视"), backLabel: FL("返回影视"), back: { session.vod.closeDetail() },
            stickyTitle: showsSticky ? data.title.title : nil,
            play: showsSticky ? HomeTopRow.DetailBar.Play(title: buttons.primary.title, isEnabled: buttons.isEnabled) { actions.play(buttons.primary) } : nil)
        return ZStack(alignment: .top) {
            VodDetailBody(data: data, poster: poster, actions: actions, episodePage: fixture?.episodePage, linesExpanded: fixture?.linesExpanded ?? false,
                          followPreferences: followPreferences, panSou: panSou, initialTab: fixture?.tab, reasonsExpanded: fixture?.reasonsExpanded ?? false,
                          reasons: VodLineReasonRules.model(for: data))
                .id(data.title.titleKey)
            HomeTopRow(compact: layout.compactTopRow, scrolled: showsSticky, page: page, selectPage: selectPage,
                       openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette }, openAction: { $0.run(session: session) }, detail: bar)
                .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: showsSticky)
        }
    }

    private func liveActions(store: VodStore, title: VodTitle, scope: VodPanSouScope?) -> VodDetailActions {
        var actions = VodDetailActions()
        actions.play = { VodDetailPlayback.play($0, title: title, session: session) }
        actions.forcePlay = { VodDetailPlayback.forcePlay($0, title: title, session: session) }
        actions.reprobe = { store.probeLines(for: title, forceRefresh: true) }
        actions.findMoreSources = { store.findMoreSources(for: title) }
        actions.playEpisode = { number in
            let currentWatch = VodDetailWatchSelection.summary(watch: watch.value, watchTitleKey: watchTitleKey.value, for: title.titleKey)
            VodDetailPlayback.play(VodPlayAction(title: "", episode: number, startTime: VodDetailRules.startTime(episode: number, watch: currentWatch)),
                                   title: title, session: session)
        }
        actions.selectLine = { VodDetailPlayback.selectLine($0, title: title, session: session) }
        actions.manageSources = manageSources
        actions.searchAgain = {
            let query = title.title
            store.closeDetail()
            store.search(query)
        }
        actions.sticky = { if sticky.value != $0 { sticky.value = $0 } }
        if let scope { actions.panSou = cloud.value.actions(session: session, key: scope, query: title.title) }
        addFollowActions(to: &actions, store: store, title: title)
        return actions
    }

    /// The record of the open title, read now (an action acts on what the store holds at the moment, not on what was drawn).
    private func currentRecord(store: VodStore, title: VodTitle) -> VodFollowRecord? {
        (try? store.discovery.list()).flatMap { VodFollowRules.record(for: title, in: $0) }
    }

    private func addFollowActions(to actions: inout VodDetailActions, store: VodStore, title: VodTitle) {
        let key = title.titleKey
        let current = { store.selectedTitle?.titleKey == key }
        let allowed = { (feature: VodFeature) in current() && (session.attachedPreferences ?? .shared).value.allowsVod(feature) }
        let follow = { (error: VodFollowError?) in
            followNote.value = error.map { VodFollowNoteEntry(titleKey: key, note: .followFailed($0)) }
        }
        actions.follow = {
            guard allowed(.seriesSubscriptions) else { return }
            let summary = watchTitleKey.value == key ? watch.value : store.watchSummary(for: title)
            follow(VodFollowOperations.follow(title: title, watch: summary, store: store))
        }
        actions.followUpcoming = {
            guard allowed(.upcomingSubscriptions) else { return }
            follow(VodFollowOperations.followUpcoming(title: title, store: store))
        }
        actions.checkFollow = {
            guard allowed(.seriesSubscriptions), let record = currentRecord(store: store, title: title),
                  !store.discovery.checkingIDs.contains(record.id),
                  !record.isUpcoming || !record.waitingForPremiere || allowed(.upcomingSubscriptions) else { return }
            let id = record.id, mine = UUID()
            followGeneration.value = mine
            followNote.value = nil
            Task { @MainActor in
                guard mine == followGeneration.value, allowed(.seriesSubscriptions) else { return }
                let note = await VodFollowOperations.check(id: id, store: store)
                // The answer belongs to the title that asked; the layer may show another one by now.
                guard mine == followGeneration.value, allowed(.seriesSubscriptions), currentRecord(store: store, title: title)?.id == id else { return }
                followNote.value = VodFollowNoteEntry(titleKey: key, note: note)
            }
        }
        actions.unfollow = {
            guard allowed(.seriesSubscriptions), let record = currentRecord(store: store, title: title) else { return }
            let window = session.window
            Task { @MainActor in
                let outcome = await VodFollowOperations.unfollow(id: record.id, name: record.title, store: store, window: window)
                guard session.vod.selectedTitle?.titleKey == key else { return }
                switch outcome {
                case .cancelled: break
                case .done:
                    followNote.value = nil
                    followGeneration.value = UUID()
                case .failed(let error): followNote.value = VodFollowNoteEntry(titleKey: key, note: .followFailed(error))
                }
            }
        }
        actions.setFollowPreferences = { preferences in
            guard allowed(.subscriptionPreferences) || allowed(.subscriptionUpgrades), let record = currentRecord(store: store, title: title) else { return }
            if let error = VodFollowOperations.setPreferences(preferences, id: record.id, store: store) {
                followNote.value = VodFollowNoteEntry(titleKey: key, note: .prefsFailed(error))
            } else if case .prefsFailed? = followNote.value?.note {
                followNote.value = nil
            }
        }
        actions.toggleCinema = {
            let canChange = { current() && VodDetailEntryPoints((session.attachedPreferences ?? .shared).value).cinema }
            guard canChange(), cinemaBusy.value == nil else { return }
            let isIn = session.cinema.isVodTitleInCinema(key)
            let offer = store.chosenLine(for: title).flatMap { VodDetailRules.resolve($0, in: title)?.offer }
            cinemaBusy.value = key
            Task { @MainActor in
                if isIn {
                    if await VodFollowDialogs.confirmCinemaRemove(name: title.title, window: session.window), canChange() {
                        await session.cinemaRemove(.vod(title, offer: nil))
                    }
                } else if canChange() {
                    await session.cinemaAdd(.vod(title, offer: offer))
                }
                if cinemaBusy.value == key { cinemaBusy.value = nil }
            }
        }
    }
}

extension FlayerMetrics {
    /// How long the result of 立即检查 stays under the buttons before the usual line returns.
    static let vodFollowCheckedNoteSeconds = 8
}

/// What the layer's buttons do in the session: the one place the layer calls into the store and the opener.
enum VodDetailPlayback {
    /// Plays an episode through the session's opener: the store records which source and line it plays from and hands back the stable
    /// address; the opener resolves it as it does any other.
    @MainActor static func play(_ action: VodPlayAction, title: VodTitle, session: FlayerSession) {
        guard let source = session.vod.playbackSource(for: title, episode: action.episode > 0 ? action.episode : nil) else { return }
        session.open(FlayerOpenRequest(source: .url(source.url), startTime: action.startTime))
    }

    /// Explicit fallback when every line failed pre-probing: lets the player attempt playback directly.
    @MainActor static func forcePlay(_ action: VodPlayAction, title: VodTitle, session: FlayerSession) {
        guard let source = session.vod.playbackSourceAllowingUnverified(for: title, episode: action.episode > 0 ? action.episode : nil) else { return }
        session.open(FlayerOpenRequest(source: .url(source.url), startTime: action.startTime))
    }

    /// Hand-picks a line (nil: back to the automatic choice). While the title plays, the store reopens it at its position.
    @MainActor static func selectLine(_ selection: VodLineSelection?, title: VodTitle, session: FlayerSession) {
        session.vod.switchLine(selection, for: title)
    }
}

extension VodStore {
    /// The data the detail layer and the panel over the video draw for `title`.
    func detailData(for title: VodTitle, watch: VodTitleWatchSummary) -> VodDetailData {
        let present = Set(title.offers.map(\.source.id))
        let others = enabledSources.filter { !present.contains($0.id) }.count
        var data = VodDetailData(title: title, isLoadingDetail: isLoadingDetail && selectedTitle?.titleKey == title.titleKey,
                             detailFailures: selectedTitle?.titleKey == title.titleKey ? detailFailures : [],
                             isProbing: isProbingLines && selectedTitle?.titleKey == title.titleKey, isSwitching: isSwitchingLine,
                             probes: probeResultsByTitleKey[title.titleKey] ?? [:], manual: manualSelections[title.titleKey],
                             chosen: chosenLine(for: title), watch: watch, origin: rememberedOrigin,
                             isFindingMoreSources: isFindingMoreSources && selectedTitle?.titleKey == title.titleKey,
                             otherEnabledSourceCount: others)
        if VodDetailRules.hasNoPlayableLine(data) {
            data.fallbackAvailable = canOfferUnverifiedPlayback(for: title, episode: VodDetailRules.buttons(data).primary.episode)
        }
        return data
    }
}

/// D5 has its own keyboard focus target. The shared controls still draw the segments and menu;
/// focus belongs to this group after Esc leaves an empty keyword field.
struct VodDetailSectionControl: View {
    @Binding var selection: VodDetailTab
    let items: [FlayerSegmentItem<VodDetailTab>]
    let compact: Bool
    let focusRequest: Int
    @Environment(\.flayerTextScale) private var textScale
    @StateObject private var nativeFocus = FlayerLocal(false)

    var body: some View {
        let title = FL("详情内容")
        Group {
            if compact {
                FlayerSegmentPopup(label: title, selection: $selection, items: items.map { ($0.value, $0.title) }, form: .compact)
            } else {
                let naturalWidth = FlayerFit.segmentedNaturalWidth(titles: items.map(\.title), symbols: items.map(\.symbol),
                                                                  style: .caption, scale: textScale, compact: false)
                FlayerFittingSegmented(label: title, selection: $selection, items: items, menuForm: .compact, menuAlignment: .leading)
                    .frame(maxWidth: naturalWidth, alignment: .leading)
            }
        }
        .background {
            VodSectionKeyboardTarget(request: focusRequest, move: selectAdjacent,
                                     focusChanged: { nativeFocus.value = $0 })
                .frame(width: 1, height: 1).accessibilityHidden(true)
        }
        .overlay { FlayerFocusRing(shape: .rounded(FlayerRadius.control), isFocused: nativeFocus.value) }
        .accessibilityLabel(title)
        .accessibilityValue(items.first { $0.value == selection }?.title ?? "")
    }

    private func selectAdjacent(_ direction: Int) {
        guard let index = items.firstIndex(where: { $0.value == selection }) else { return }
        let next = index + direction
        if items.indices.contains(next), items[next].isEnabled { selection = items[next].value }
    }
}

/// When an AppKit field editor owns the keys, focusing a SwiftUI Group does not ask it to resign.
/// This responder is mounted on the D5 control, not on the window. It handles only the two segment keys;
/// normal Tab navigation and the existing detail Escape route still use the usual responder chain.
private struct VodSectionKeyboardTarget: NSViewRepresentable {
    let request: Int
    let move: (Int) -> Void
    let focusChanged: (Bool) -> Void

    func makeNSView(context: Context) -> Target { Target() }

    func updateNSView(_ view: Target, context: Context) {
        view.request = request
        view.move = move
        view.focusChanged = focusChanged
        view.requestFocusIfAttached()
    }

    final class Target: NSView {
        var request = 0
        var move: ((Int) -> Void)?
        var focusChanged: ((Bool) -> Void)?
        private var offered = 0
        private var scheduled = false

        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            requestFocusIfAttached()
        }

        func requestFocusIfAttached() {
            guard let window, request != 0, request != offered, !scheduled else { return }
            scheduled = true
            // Outside the representable's update, when the field editor and the target are in the same window.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self else { return }
                self.scheduled = false
                guard let window, self.window === window, self.offered != self.request else { return }
                self.offered = self.request
                _ = window.makeFirstResponder(self)
            }
        }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            focusChanged?(true)
            return true
        }

        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            focusChanged?(false)
            return true
        }

        override func keyDown(with event: NSEvent) {
            if event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                if event.keyCode == 123 { move?(-1); return }
                if event.keyCode == 124 { move?(1); return }
            }
            super.keyDown(with: event)
        }
    }
}

// MARK: - The body

/// The layer's content under the top row, drawn from plain values: the card, the lines and the episodes. The live layer, the panel over
/// the video's sibling and the render fixtures all feed it.
struct VodDetailBody: View {
    let data: VodDetailData
    var poster: NSImage?
    var actions: VodDetailActions
    /// Snapshots: the episode page and the state of the line list the picture fixes.
    var episodePage: Int?
    var linesExpanded = false
    /// The popover of the follow button; nil while the title is not followed or both preference switches are off.
    var followPreferences: VodFollowPreferencesModel?
    var panSou: VodPanSouTabData?
    var initialTab: VodDetailTab?
    var reasonsExpanded = false
    var reasons: VodLineReasonsModel?

    @StateObject private var chosenTab = FlayerLocal<VodDetailTab?>(nil)
    @StateObject private var showReasons = FlayerLocal<Bool?>(nil)
    @StateObject private var tabsFocusRequest = FlayerLocal(0)
    @StateObject private var overviewExpanded = FlayerLocal(false)
    @StateObject private var preferencesOpen = FlayerLocal(false)
    @StateObject private var allLines = FlayerLocal(false)
    @StateObject private var page = FlayerLocal<Int?>(nil)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private static let scrollSpace = "vodDetailScroll"

    var body: some View {
        GeometryReader { proxy in
            let inner = max(proxy.size.width - FlayerMetrics.homeMargin * 2, 0)
            let compact = VodDetailRules.isCompact(innerWidth: inner)
            FlayerScrollView {
                VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
                    if let notice = VodDetailRules.originNotice(data) {
                        FlayerInlineNotice(text: notice, actions: [FlayerNoticeAction(title: FL("重新搜索"), action: actions.searchAgain),
                                                                  FlayerNoticeAction(title: FL("管理源"), action: actions.manageSources)])
                    }
                    VodDetailCard(data: data, poster: poster, compact: compact, scrollSpace: Self.scrollSpace, expanded: overviewExpanded.value,
                                  toggleExpanded: { withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { overviewExpanded.value.toggle() } },
                                  actions: actions, followPreferences: followPreferences, preferencesOpen: $preferencesOpen.value)
                    sections(compact: compact)
                        .frame(maxWidth: FlayerMetrics.detailContentMaxWidth, alignment: .leading)
                }
                .padding(.horizontal, FlayerMetrics.homeMargin)
                .padding(.top, FlayerSpace.xs)
                .padding(.bottom, FlayerMetrics.homeBottomInset)
                .frame(maxWidth: .infinity, minHeight: max(proxy.size.height - FlayerMetrics.homeTopRowHeight, 0), alignment: .topLeading)
            }
            // The scroll view starts under the top row, so nothing that has scrolled above it shows through the row's scrim.
            .coordinateSpace(.named(Self.scrollSpace))
            .padding(.top, FlayerMetrics.homeTopRowHeight)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var tab: VodDetailTab { VodDetailTabRules.effectiveTab(chosenTab.value ?? initialTab ?? .lines, data) }

    @ViewBuilder private func sections(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            if let items = VodDetailTabRules.items(data) {
                let selection = Binding(get: { tab }, set: { chosenTab.value = $0 })
                VodDetailSectionControl(selection: selection, items: items, compact: compact, focusRequest: tabsFocusRequest.value)
            }
            if tab == .panSou, let panSou {
                VodPanSouTab(data: panSou, actions: actions.panSou, compact: compact, revision: data.panSouRevision, focusTabs: { tabsFocusRequest.value &+= 1 })
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            } else {
                linesAndEpisodes.transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: tab)
        .onChange(of: data.showsPanSouTab) { _, enabled in if !enabled { chosenTab.value = .lines } }
        .onChange(of: data.follow?.showsPreferencesItem) { _, offered in if offered != true { preferencesOpen.value = false } }
        .onChange(of: data.follow?.recordID) { preferencesOpen.value = false }
        .onChange(of: reasons == nil) { if reasons == nil { showReasons.value = nil } }
    }

    private var linesAndEpisodes: some View {
        VStack(alignment: .leading, spacing: FlayerMetrics.detailSectionGap) {
            if let reasons {
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    lines
                    VodLineReasonsSection(model: reasons, expanded: showReasons.value ?? reasonsExpanded) {
                        showReasons.value = !(showReasons.value ?? reasonsExpanded)
                    }
                }
            } else { lines }
            if VodDetailRules.showsEpisodes(data) {
                VodEpisodesSection(data: data, page: pageBinding, actions: actions)
            }
        }
    }

    private var lines: some View {
        VodLinesSection(data: data, expanded: allLines.value || linesExpanded, toggle: { allLines.value.toggle() }, actions: actions)
    }

    private var pageBinding: Binding<Int> {
        Binding(get: {
            page.value ?? episodePage ?? VodEpisodePaging.initialPage(target: VodDetailRules.targetEpisode(data), total: data.title.maxEpisodeCount)
        }, set: { page.value = $0 })
    }
}

// MARK: - The card

/// The dark card (UI spec 1.3): poster, eyebrow, title, overview, buttons and the line that says which line plays. The poster, blurred,
/// is its ground (the panel colour alone while there is no poster).
struct VodDetailCard: View {
    let data: VodDetailData
    var poster: NSImage?
    let compact: Bool
    let scrollSpace: String
    let expanded: Bool
    let toggleExpanded: () -> Void
    var actions: VodDetailActions
    var followPreferences: VodFollowPreferencesModel? = nil
    /// Whether the follow preferences popover is open; the body owns it so that it follows the title.
    var preferencesOpen: Binding<Bool> = .constant(false)

    @FocusState private var focus: Focus?
    @Environment(\.flayerReduceMotion) private var reduceMotion
    private enum Focus { case primary }

    var body: some View {
        let title = data.title
        let width = compact ? FlayerMetrics.posterWidth : FlayerMetrics.vodDetailPosterWidth
        let face = HomePosterFace(image: poster, width: width, progress: nil, finished: false, shadow: .heroPoster).accessibilityHidden(true)
        Group {
            if compact {
                VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                    face
                    texts(title)
                }
            } else {
                HStack(alignment: .center, spacing: FlayerMetrics.detailCardGap) {
                    face
                    texts(title)
                }
            }
        }
        .padding(FlayerSpace.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VodDetailGround(poster: poster))
        .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.hero, style: .continuous))
        .overlay(alignment: .topTrailing) {
            if let inCinema = data.inCinema {
                CinemaAddButton(isInCinema: inCinema, isBusy: data.cinemaIsBusy, action: actions.toggleCinema).padding(FlayerSpace.md)
            }
        }
        .flayerFamilyRoot(.onVideo)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(VodDetailRules.cardLabel(title))
    }

    private func texts(_ title: VodTitle) -> some View {
        let buttons = VodDetailRules.buttons(data)
        let using = VodDetailRules.usingLine(data)
        let eyebrow = VodDetailRules.eyebrow(title)
        return VStack(alignment: .leading, spacing: 0) {
            if !eyebrow.isEmpty {
                Text(eyebrow).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.tail)
            }
            Text(title.title).flayerFont(.heroTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(2).truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true).help(title.title)
                .padding(.top, eyebrow.isEmpty ? 0 : FlayerSpace.gap)
            overview(title).padding(.top, FlayerSpace.md)
            buttonRow(buttons)
                .padding(.top, FlayerSpace.pill)
                .onGeometryChange(for: Bool.self, of: { VodDetailRules.showsStickyPlay(buttonsBottom: $0.frame(in: .named(scrollSpace)).maxY + FlayerMetrics.homeTopRowHeight) },
                                  action: { actions.sticky($0) })
            if let follow = data.follow {
                VodFollowStatusLine(model: follow).padding(.top, VodDetailRules.followStatusGap)
            }
            VodUsingLineView(using: using).padding(.top, VodDetailRules.usingLineTopGap(after: data.follow))
            if VodDetailRules.canFallbackPlay(data) {
                HStack(spacing: FlayerSpace.sm) {
                    FlayerCapsuleButton(title: FL("仍尝试播放"), symbol: "play.fill", style: .onImageSecondary, isEnabled: true) {
                        actions.forcePlay(buttons.primary)
                    }
                    FlayerCapsuleButton(title: FL("重新测速"), symbol: "arrow.clockwise", style: .onImageSecondary, isEnabled: true) {
                        actions.reprobe()
                    }
                }
                .padding(.top, FlayerSpace.sm)
            }
        }
        .frame(maxWidth: FlayerMetrics.detailTextMaxWidth, alignment: .leading)
        .padding(.trailing, data.inCinema == nil ? 0 : FlayerMetrics.vodCardCornerReserve)
    }

    @ViewBuilder private func overview(_ title: VodTitle) -> some View {
        if let text = VodDetailRules.overview(title) {
            TitleDetailOverview(text: text, expanded: expanded, toggle: toggleExpanded)
        } else if VodDetailRules.showsOverviewSkeleton(data) {
            VodOverviewSkeleton()
        }
    }

    private func buttonRow(_ buttons: VodButtons) -> some View {
        DriveHeroButtons {
            FlayerCapsuleButton(title: buttons.primary.title, symbol: "play.fill", style: .onImagePrimary, isEnabled: buttons.isEnabled) {
                actions.play(buttons.primary)
            }
            .focused($focus, equals: .primary)
            .task(id: buttons.isEnabled) { if buttons.isEnabled { focus = .primary } }
        } second: {
            if let secondary = buttons.secondary {
                FlayerCapsuleButton(title: secondary.title, style: .onImageSecondary, isEnabled: buttons.isEnabled) { actions.play(secondary) }
            }
        } third: {
            if let follow = data.follow {
                VodFollowButton(model: follow, actions: actions, preferences: followPreferences, preferencesOpen: preferencesOpen)
            }
        }
    }
}

/// The card's ground: the poster, scaled up and blurred, under the panel fill; the solid panel while there is no poster (and under Reduce
/// Transparency).
struct VodDetailGround: View {
    var poster: NSImage?
    @Environment(\.flayerReduceTransparency) private var reduceTransparency

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                FlayerPalette.OnVideo.solidPanel
                if let poster, !reduceTransparency {
                    Image(nsImage: poster).resizable().aspectRatio(contentMode: .fill)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .scaleEffect(FlayerMetrics.vodDetailBackdropScale)
                        .blur(radius: FlayerMetrics.vodDetailBackdropBlur)
                        .clipped()
                    FlayerPalette.OnVideo.panelFill
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .clipped()
    }
}

/// `正在用：…`, the picking text with a spinner, or the warning that no line plays.
struct VodUsingLineView: View {
    let using: VodUsingLine

    var body: some View {
        if let text = VodDetailRules.usingText(using) {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.gap) {
                switch using {
                case .picking:
                    VodBusySpinner()
                case .unavailable:
                    Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(13)).foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
                case .using, .none:
                    EmptyView()
                }
                if using == .unavailable {
                    Text(text).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(text).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.tail).flayerFullText(text)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }
}

/// Two bars where the overview will be while the detail loads.
struct VodOverviewSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            bar(1)
            bar(0.6)
        }
        .frame(maxWidth: FlayerMetrics.detailOverviewMaxWidth, alignment: .leading)
        .accessibilityHidden(true)
    }

    private func bar(_ share: CGFloat) -> some View {
        GeometryReader { proxy in
            RoundedRectangle(cornerRadius: FlayerRadius.xxs, style: .continuous).fill(FlayerPalette.quietFill).frame(width: proxy.size.width * share)
        }
        .frame(height: FlayerMetrics.vodOverviewSkeletonBar)
    }
}

// MARK: - Sections

/// A section's title with its small summary beside it.
struct VodSectionHeading: View {
    let title: String
    var caption: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerMetrics.sectionHeaderGap) {
            Text(title).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1)
            if let caption {
                Text(caption).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.tail).help(caption)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The lines of the title: 自动, then a group per source, each line with its measured status.
struct VodLinesSection: View {
    let data: VodDetailData
    let expanded: Bool
    let toggle: () -> Void
    var actions: VodDetailActions

    @FocusState private var focusedRow: String?

    /// The rows the up and down arrows move among, top to bottom: 自动, the lines, and the row that opens or closes the long list.
    private func focusOrder(_ section: VodLineSection) -> [(id: String, enabled: Bool)] {
        var order: [(id: String, enabled: Bool)] = [(Self.autoRowID, true)]
        for group in section.groups { for row in group.rows { order.append((row.id, row.isEnabled)) } }
        if section.hiddenCount > 0 || section.canCollapse { order.append((Self.toggleRowID, true)) }
        return order
    }

    private static let autoRowID = "auto", toggleRowID = "toggle"

    private func move(_ press: KeyPress, in section: VodLineSection) -> KeyPress.Result {
        guard press.modifiers.isEmpty, let arrow = VodFocusMove.arrow(of: press.key) else { return .ignored }
        let order = focusOrder(section)
        guard let current = focusedRow, let index = order.firstIndex(where: { $0.id == current }) else { return .ignored }
        guard let next = VodFocusMove.target(from: index, arrow: arrow, count: order.count, columns: 1, isEnabled: { order[$0].enabled }) else { return .handled }
        focusedRow = order[next].id
        return .handled
    }

    var body: some View {
        if let section = VodDetailRules.lineSection(data, expanded: expanded) {
            VStack(alignment: .leading, spacing: 0) {
                VodSectionHeading(title: FL("线路", context: "section")).padding(.bottom, FlayerSpace.xs)
                if section.showsNoOtherSource {
                    FlayerRow(title: FL("没有其他源有这部片"), symbol: "exclamationmark.triangle") {}.disabled(true)
                } else {
                    autoRow(section.auto)
                    ForEach(section.groups) { group in groupView(group) }
                    if section.hiddenCount > 0 {
                        FlayerRow(title: VodDetailRules.showAllText(count: section.totalCount), symbol: "chevron.down", action: toggle)
                            .focused($focusedRow, equals: Self.toggleRowID)
                    } else if section.canCollapse {
                        FlayerRow(title: FL("收起"), symbol: "chevron.up", action: toggle)
                            .focused($focusedRow, equals: Self.toggleRowID)
                    }
                    if VodDetailRules.canFindMoreSources(data) {
                        FlayerRow(
                            title: data.isFindingMoreSources
                                ? FL("正在其他源中查找…")
                                : FL("从其他 \(data.otherEnabledSourceCount) 个源查找线路"),
                            symbol: "magnifyingglass",
                            action: actions.findMoreSources
                        ) {
                            if data.isFindingMoreSources { ProgressView().controlSize(.small).accessibilityHidden(true) }
                        }
                        .disabled(data.isFindingMoreSources)
                    }
                }
            }
            .focusSection()
            .onKeyPress(keys: [.upArrow, .downArrow]) { move($0, in: section) }
        }
    }

    private func autoRow(_ auto: VodAutoRowModel) -> some View {
        FlayerRow(title: FL("自动"), subtitle: auto.subtitle, symbol: "wand.and.stars", isSelected: auto.isSelected, showsCheckmark: true) {
            actions.selectLine(nil)
        }
        .focused($focusedRow, equals: Self.autoRowID)
        .flayerFullText(auto.subtitle)
        .accessibilityLabel(FL("自动"))
        .accessibilityValue(auto.spokenValue)
    }

    private func groupView(_ group: VodLineGroup) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            groupHeader(group)
                .padding(.top, FlayerMetrics.groupLabelTop).padding(.bottom, FlayerMetrics.groupLabelBottom)
                .accessibilityAddTraits(.isHeader)
            ForEach(group.rows) { row in lineRow(row) }
            switch group.placeholder {
            case .loading?:
                RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.quietFill)
                    .frame(height: FlayerMetrics.rowHeightTwoLines).accessibilityHidden(true)
            case .failed(let reason)?:
                FlayerRow(title: FL("打不开"), subtitle: reason, symbol: "exclamationmark.triangle") {}.disabled(true).help(reason)
            case nil:
                EmptyView()
            }
        }
    }

    /// The source's name, and beside it the health mark of the source while 源健康度 is on and the source has a record.
    @ViewBuilder private func groupHeader(_ group: VodLineGroup) -> some View {
        let name = Text(group.sourceName).flayerFont(.groupLabel).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.middle)
        if let id = group.sourceID, let model = VodSourceHealthModel.make(data.sourceHealth[id], probing: data.probingSourceIDs.contains(id)) {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                name.flayerFullText(group.sourceName)
                VodSourceHealthBadge(model: model)
            }
            .accessibilityElement(children: .combine)
        } else {
            name
        }
    }

    private func lineRow(_ row: VodLineRowModel) -> some View {
        FlayerRow(title: row.title, subtitle: row.subtitle, symbol: "network", isSelected: row.isSelected, showsCheckmark: true, action: { actions.selectLine(row.selection) }) {
            if row.state == .probing { ProgressView().controlSize(.small).accessibilityHidden(true) }
        }
        .secondarySubtitle()
        .attributedSubtitle(row.warnings.isEmpty ? nil : VodDetailRules.attributedStatus(row.subtitle, warnings: row.warnings))
        .focused($focusedRow, equals: row.id)
        .frame(minHeight: FlayerMetrics.rowHeightTwoLines)
        .disabled(!row.isEnabled)
        .help(row.help)
        .accessibilityLabel(row.title)
        .accessibilityValue(row.spokenValue)
    }
}

/// The episodes: a grid of buttons, in pages of 50 for a long series; twelve skeleton buttons while the play lists load.
struct VodEpisodesSection: View {
    let data: VodDetailData
    @Binding var page: Int
    var actions: VodDetailActions

    @FocusState private var focusedEpisode: Int?
    @StateObject private var gridWidth = FlayerLocal<CGFloat>(0)
    /// The episodes of the page shown, for the arrow keys.
    @StateObject private var shown = FlayerLocal<[VodEpisodeModel]>([])

    private func move(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isEmpty, let arrow = VodFocusMove.arrow(of: press.key) else { return .ignored }
        let episodes = shown.value
        guard let current = focusedEpisode, let index = episodes.firstIndex(where: { $0.number == current }) else { return .ignored }
        // Named episodes flow like text: any arrow steps through them one by one.
        let columns = episodes.contains(where: \.isNamed) ? 1
            : VodFocusMove.columns(width: gridWidth.value, minimum: FlayerMetrics.vodEpisodeButtonMinWidth, spacing: FlayerSpace.sm)
        guard let next = VodFocusMove.target(from: index, arrow: arrow, count: episodes.count, columns: columns,
                                             isEnabled: { episodes[$0].isEnabled }) else { return .handled }
        focusedEpisode = episodes[next].number
        return .handled
    }

    var body: some View {
        let total = data.title.maxEpisodeCount
        let skeleton = VodDetailRules.showsEpisodeSkeleton(data)
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.md) {
                VodSectionHeading(title: FL("选集"), caption: skeleton ? nil : VodDetailRules.episodeSummary(data))
                Spacer(minLength: FlayerSpace.md)
                if !skeleton, VodEpisodePaging.isPaged(total: total) { pager(total: total) }
            }
            if skeleton {
                skeletonGrid
            } else {
                let episodes = VodDetailRules.episodes(data, range: VodEpisodePaging.range(page: page, total: total))
                grid(episodes)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }, action: { gridWidth.value = $0 })
                    .task(id: episodes.map(\.number)) { shown.value = episodes }
            }
        }
        .focusSection()
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { move($0) }
    }

    private func pager(total: Int) -> some View {
        let items = (0..<VodEpisodePaging.pageCount(total: total)).map {
            FlayerSegmentItem(value: $0, title: VodEpisodePaging.title(page: $0, total: total))
        }
        return FlayerFittingSegmented(label: FL("选集"), selection: $page, items: items, compact: true, menuForm: .compact)
    }

    @ViewBuilder private func grid(_ episodes: [VodEpisodeModel]) -> some View {
        if episodes.contains(where: \.isNamed) {
            FlayerFlowLayout(spacing: FlayerSpace.sm, lineSpacing: FlayerSpace.sm) {
                ForEach(episodes) { episode in VodEpisodeButton(model: episode) { actions.playEpisode(episode.number) }.focused($focusedEpisode, equals: episode.number) }
            }
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: FlayerMetrics.vodEpisodeButtonMinWidth), spacing: FlayerSpace.sm)], alignment: .leading, spacing: FlayerSpace.sm) {
                ForEach(episodes) { episode in VodEpisodeButton(model: episode) { actions.playEpisode(episode.number) }.focused($focusedEpisode, equals: episode.number) }
            }
        }
    }

    private var skeletonGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: FlayerMetrics.vodEpisodeButtonMinWidth), spacing: FlayerSpace.sm)], alignment: .leading, spacing: FlayerSpace.sm) {
            ForEach(0..<FlayerMetrics.vodSkeletonCount, id: \.self) { _ in
                RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.quietFill)
                    .frame(height: FlayerMetrics.vodEpisodeButtonHeight)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Episode button

/// One episode (UI spec 1.3): its number, a check once watched, a thin progress line along the bottom while it is half watched, and an accent
/// outline on the episode the primary button leads to.
struct VodEpisodeButton: View {
    let model: VodEpisodeModel
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride

    private var isHovering: Bool { (hoverOverride ?? hovering.value) && model.isEnabled }

    var body: some View {
        Button(action: action) {
            Text(model.text)
                .flayerFont(.headline).monospacedDigit()
                .foregroundStyle(model.isWatched ? FlayerPalette.textSecondary : FlayerPalette.textPrimary)
                .lineLimit(1).truncationMode(.tail)
                .padding(.horizontal, FlayerSpace.sm)
                .frame(minWidth: FlayerMetrics.vodEpisodeButtonMinWidth, maxWidth: model.isNamed ? FlayerMetrics.vodEpisodeNamedMaxWidth : .infinity)
                .frame(height: FlayerMetrics.vodEpisodeButtonHeight)
        }
        .buttonStyle(VodEpisodeStyle(model: model, isHovering: isHovering))
        .focusEffectDisabled()
        .disabled(!model.isEnabled)
        .onHover { hovering.value = $0 }
        .help(model.help)
        .accessibilityLabel(model.spokenLabel)
        .accessibilityValue(model.spokenValue)
        .modifier(OptionalHint(hint: model.spokenHint))
    }
}

private struct OptionalHint: ViewModifier {
    let hint: String?

    @ViewBuilder func body(content: Content) -> some View {
        if let hint { content.accessibilityHint(hint) } else { content }
    }
}

/// The fill, the marks and the focus ring of an episode button; the pressed state is the style's.
private struct VodEpisodeStyle: ButtonStyle {
    let model: VodEpisodeModel
    let isHovering: Bool

    func makeBody(configuration: Configuration) -> some View {
        VodEpisodeBody(model: model, isHovering: isHovering, isPressed: configuration.isPressed, label: configuration.label)
    }
}

private struct VodEpisodeBody<Label: View>: View {
    let model: VodEpisodeModel
    let isHovering: Bool
    let isPressed: Bool
    let label: Label
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous) }

    private var fill: AnyShapeStyle {
        if isPressed { return AnyShapeStyle(FlayerPalette.fillPressed) }
        if isHovering { return AnyShapeStyle(FlayerPalette.fillHover) }
        return AnyShapeStyle(FlayerPalette.quietFill)
    }

    var body: some View {
        label
            .background(shape.fill(fill))
            .overlay(alignment: .topTrailing) {
                if model.isWatched {
                    Image(systemName: "checkmark").flayerFont(size: FlayerMetrics.vodEpisodeMarkSize, weight: .bold)
                        .foregroundStyle(FlayerPalette.textSecondary).padding(.top, FlayerSpace.xxs).padding(.trailing, FlayerSpace.xs).accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottomLeading) {
                // The progress line lies inside the accent outline of the episode the primary button leads to (which is usually the one
                // in progress): the outline must not paint over it.
                if let progress = model.progress {
                    let inset = VodDetailRules.progressInset(isTarget: model.isTarget)
                    GeometryReader { proxy in
                        Rectangle().fill(FlayerPalette.played).frame(width: max(proxy.size.width - inset * 2, 0) * min(max(progress, 0), 1),
                                                                    height: FlayerMetrics.vodEpisodeProgressHeight)
                            .padding(.leading, inset).padding(.bottom, inset)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    }
                    .accessibilityHidden(true)
                }
            }
            .clipShape(shape)
            .overlay { if model.isTarget { shape.strokeBorder(FlayerPalette.accent, lineWidth: FlayerMetrics.selectionOutlineWidth) } }
            .overlay(FlayerFocusRing(shape: .rounded(FlayerRadius.control), isFocused: isFocused))
            .opacity(isEnabled ? 1 : FlayerMetrics.vodEpisodeDisabledOpacity)
            .contentShape(shape)
    }
}
