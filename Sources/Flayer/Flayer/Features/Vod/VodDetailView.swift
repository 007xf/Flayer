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
    /// The play button of the top row, which reads what the page is about when it is pressed; nil: `play` with what was drawn.
    var playShown: (() -> Void)?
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
    /// The scroll view has moved beyond the resting threshold; independent of the hero controls.
    var scrolled: (Bool) -> Void = { _ in }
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

/// The home grade brings the average brightness to a target. Bound any remaining highlights before
/// the shared scrim, so every pixel keeps enough contrast for white type even on a mostly dark poster.
private enum VodDetailPosterBackdrop {
    static func prepare(from poster: NSImage) -> NSImage? {
        HomeBackdrop.prepare(from: poster).flatMap(limitingHighlights)?.image
    }

    private nonisolated static func limitingHighlights(_ graded: HomeBackdrop.Result) -> HomeBackdrop.Result? {
        guard let image = graded.image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: sRGB,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let ceiling = Int(FlayerMetrics.vodHeroHighlightCeiling * 255)
        var changed = false
        for y in 0..<image.height {
            for x in 0..<image.width {
                let pixel = bytes + y * context.bytesPerRow + x * 4
                let peak = max(Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
                let cap = Int(pixel[3]) * ceiling / 255
                if peak > cap {
                    // Scale the three premultiplied channels together to preserve the poster's hue and transparency.
                    for channel in 0..<3 { pixel[channel] = UInt8(Int(pixel[channel]) * cap / peak) }
                    changed = true
                }
            }
        }
        if !changed { return graded }
        guard let capped = context.makeImage() else { return nil }
        return .init(image: NSImage(cgImage: capped, size: NSSize(width: image.width, height: image.height)), gain: graded.gain)
    }
}

/// Snapshots only: the layer as `FlayerSession.snapshotVodDetail` fixes it, in place of the store.
struct VodDetailFixture {
    var data: VodDetailData
    var poster: NSImage? {
        didSet { backdrop = poster.flatMap(VodDetailPosterBackdrop.prepare(from:)) }
    }
    private(set) var backdrop: NSImage?

    init(data: VodDetailData, poster: NSImage?) {
        self.data = data
        self.poster = poster
        backdrop = poster.flatMap(VodDetailPosterBackdrop.prepare(from:))
    }
    /// The episode page shown (0-based); nil: the page the primary button leads to.
    var episodePage: Int?
    var linesExpanded = false
    /// The card's buttons have scrolled under the top row.
    var sticky = false
    var scrolled = false
    /// The values of the follow preferences popover (the pictures of the popover itself use `VodFollowPreferencesPopover` directly).
    var followPreferences: VodFollowPreferencesModel?
    var tab: VodDetailTab = .lines
    var reasonsExpanded = false
    var panSou: VodPanSouTabData?
    /// The layer draws its top row itself, also inside the home window.
    var ownRow = false
}

extension RoomMetrics {
    /// In a window with the room for it the head of the page stands this much higher than on a title page of the library, so that the
    /// first rows of episodes are on the first screen.
    static let vodHeroLift: CGFloat = 62
    static let vodHeroLiftFrom: CGFloat = 600
    /// Narrower than this the plot does not make way for the poster beside it.
    static let vodWordsMinimum: CGFloat = 280
    /// One cell of the field of episodes.
    static let episodeCell = CGSize(width: 52, height: 40)
    static let episodeBeam: Double = 1.5
    static let episodeHoverBeam: Double = 0.6
    static let episodeProgressWidth: CGFloat = 22
    static let episodeProgressBottom: CGFloat = 4
    static let episodeSkeleton = CGSize(width: 24, height: 12)
    /// The picture quality and the speed of a line, in columns after its name.
    static let vodLineQualityWidth: CGFloat = 72
    static let vodLineSpeedWidth: CGFloat = 100
}

/// The ground can appear while the hero's real controls are still visible.
struct VodDetailHeaderState: Equatable {
    let scrolled: Bool
    let heroButtonsOffscreen: Bool
    var showsGround: Bool { scrolled || heroButtonsOffscreen }
    var showsControls: Bool { heroButtonsOffscreen }
}

// MARK: - The live layer

/// The detail layer of the 影视 section (UI spec 1.3): over the page while `session.vod.selectedTitle` is set. It draws the column's top
/// row (back pill; once the page's own buttons have scrolled away, the title and a compact play button) through `roomBar`. The poster of the
/// title is the ground of the window. Every rule it applies is in `VodDetailRules`.
struct VodDetailLayer: View {
    let session: FlayerSession
    let layout: HomeLayout.Frame
    let page: HomePage
    let selectPage: (HomePage) -> Void
    /// 管理源 of the notice: opens the source manager the section hosts.
    var manageSources: () -> Void = {}
    /// How clear the ground is while the layer is open. The stage takes only what changes, so the page underneath asks for the same
    /// and names no film meanwhile; when the layer has gone it asks for its own again, and the ground is its again:
    ///
    ///     @StateObject private var detailFocus = FlayerLocal(RoomFocus.clear)
    ///     page.roomSubject(isOpen ? nil : own).roomFocus(isOpen ? detailFocus.value : ownFocus)
    ///     if isOpen { VodDetailLayer(…, focus: detailFocus) }
    ///     // on the whole: .onChange(of: isOpen) { detailFocus.value = .clear }
    var focus: FlayerLocal<RoomFocus>?

    @StateObject private var sticky = FlayerLocal(false)
    @StateObject private var poster = FlayerLocal<NSImage?>(nil)
    /// The poster is still on its way: until then the ground stays as it is.
    @StateObject private var awaitsPoster = FlayerLocal(true)
    @StateObject private var scrolled = FlayerLocal(false)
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
            frame(data: fixture.data, poster: fixture.poster, sticky: fixture.sticky, scrolled: fixture.scrolled, fixture: fixture, actions: VodDetailActions(),
                  followPreferences: fixture.followPreferences, panSou: fixture.panSou)
        } else if let title = session.vod.selectedTitle {
            let store = session.vod
            let live = liveData(store: store, title: title)
            let scope = live.data.showsPanSouTab ? VodPanSouScope(titleKey: title.titleKey, revision: live.data.panSouRevision) : nil
            let resources = scope.map { cloud.value.model(session: session, key: $0, query: title.title) }
            frame(data: live.data, poster: poster.value, awaitsPoster: awaitsPoster.value && title.posterURL != nil, sticky: sticky.value, scrolled: scrolled.value, fixture: nil, actions: liveActions(store: store, title: title, scope: scope),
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
                    awaitsPoster.value = true
                    guard let url = title.posterURL else { awaitsPoster.value = false; return }
                    let loaded = await VodPosterCache.shared.image(for: url)
                    guard !Task.isCancelled, store.selectedTitle?.posterURL == url else { return }
                    poster.value = loaded
                    awaitsPoster.value = false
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
                    scrolled.value = false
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

    private func frame(data: VodDetailData, poster: NSImage?, awaitsPoster: Bool = false, sticky: Bool, scrolled: Bool, fixture: VodDetailFixture?,
                       actions: VodDetailActions, followPreferences: VodFollowPreferencesModel?, panSou: VodPanSouTabData?) -> some View {
        let header = VodDetailHeaderState(scrolled: scrolled, heroButtonsOffscreen: sticky)
        let row = topRow(data: data, header: header, actions: actions)
        return VodDetailBody(data: data, poster: poster, awaitsPoster: awaitsPoster, session: session, actions: actions, episodePage: fixture?.episodePage,
                             linesExpanded: fixture?.linesExpanded ?? false, followPreferences: followPreferences, panSou: panSou, initialTab: fixture?.tab,
                             reasonsExpanded: fixture?.reasonsExpanded ?? false, reasons: VodLineReasonRules.model(for: data), isSoft: header.showsControls,
                             softened: { out in if let focus, focus.value != (out ? .soft : .clear) { focus.value = out ? .soft : .clear } })
            .id(data.title.titleKey)
            .roomBar(RoomBarItems(page: page, detail: row.detail, scrolled: header.showsGround)) {
                row.animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: header)
            }
            .transformEnvironment(\.roomBar) { if fixture?.ownRow == true { $0 = nil } }
            .onChange(of: data.title.titleKey) { focus?.value = .clear }
    }

    func topRow(data: VodDetailData, header: VodDetailHeaderState, actions: VodDetailActions) -> HomeTopRow {
        let buttons = VodDetailRules.buttons(data)
        let bar = HomeTopRow.DetailBar(
            backTitle: FL("影视"), backLabel: FL("返回影视"), back: { session.vod.closeDetail() },
            stickyTitle: header.showsControls ? data.title.title : nil,
            play: header.showsControls ? HomeTopRow.DetailBar.Play(title: buttons.primary.title, isEnabled: buttons.isEnabled) {
                if let playShown = actions.playShown { playShown() } else { actions.play(buttons.primary) }
            } : nil)
        return HomeTopRow(compact: layout.compactTopRow, scrolled: header.showsGround, page: page, selectPage: selectPage,
                          openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette },
                          openAction: { $0.run(session: session) }, detail: bar)
    }

    private func liveActions(store: VodStore, title: VodTitle, scope: VodPanSouScope?) -> VodDetailActions {
        var actions = VodDetailActions()
        actions.play = { VodDetailPlayback.play($0, title: title, session: session) }
        actions.playShown = { playShown(store: store) }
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
        actions.scrolled = { if scrolled.value != $0 { scrolled.value = $0 } }
        if let scope { actions.panSou = cloud.value.actions(session: session, key: scope, query: title.title) }
        addFollowActions(to: &actions, store: store, title: title)
        return actions
    }

    /// Plays what the first button of the page stands for now. The top row keeps its closures while nothing of it looks different
    /// (`RoomBarItems`), and meanwhile the title can have got another source and another line.
    private func playShown(store: VodStore) {
        guard let title = store.selectedTitle else { return }
        let buttons = VodDetailRules.buttons(liveData(store: store, title: title).data)
        if buttons.isEnabled { VodDetailPlayback.play(buttons.primary, title: title, session: session) }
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

/// The layer's content, drawn from plain values: the title over its own poster, then the episodes and the lines (or what the drives
/// have). The live layer and the render fixtures both feed it.
struct VodDetailBody: View {
    let data: VodDetailData
    /// The picture of the window's ground.
    var poster: NSImage?
    var awaitsPoster = false
    /// Where a failed opening is told; nil: nowhere.
    var session: FlayerSession?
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
    /// The head has scrolled away: the ground is out of focus whatever the scroll view says.
    var isSoft = false
    var softened: (Bool) -> Void = { _ in }

    @StateObject private var chosenTab = FlayerLocal<VodDetailTab?>(nil)
    @StateObject private var showReasons = FlayerLocal<Bool?>(nil)
    @StateObject private var tabsFocusRequest = FlayerLocal(0)
    @StateObject private var overviewExpanded = FlayerLocal(false)
    @StateObject private var preferencesOpen = FlayerLocal(false)
    @StateObject private var allLines = FlayerLocal(false)
    @StateObject private var page = FlayerLocal<Int?>(nil)
    @StateObject private var position = FlayerLocal(ScrollPosition())
    @StateObject private var soft = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private static let scrollSpace = "vodDetailScroll"

    var body: some View {
        RoomPage(page: data.title.titleKey, focus: soft.value || isSoft ? .soft : .clear, subject: subject, scroll: RoomPageScroll(
            position: Binding(get: { position.value }, set: { position.value = $0 }), moved: { offset in
                actions.scrolled(HomeLayout.isScrolled(contentOffsetY: offset))
                let out = HomeLayout.isSoft(offset: offset)
                if soft.value != out { soft.value = out }
            })) { frame in
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                    if let session { RoomOpenFailure(session: session) }
                    if let notice = VodDetailRules.originNotice(data) {
                        FlayerInlineNotice(text: notice, actions: [FlayerNoticeAction(title: FL("重新搜索"), action: actions.searchAgain),
                                                                  FlayerNoticeAction(title: FL("管理源"), action: actions.manageSources)])
                            .frame(maxWidth: RoomMetrics.lineWidth, alignment: .leading)
                    }
                    Spacer(minLength: 0)
                    VodDetailCard(data: data, wordsWidth: poster == nil ? nil : VodDetailRules.wordsWidth(beside: frame), scrollSpace: Self.scrollSpace,
                                  expanded: overviewExpanded.value,
                                  toggleExpanded: { withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { overviewExpanded.value.toggle() } },
                                  actions: actions, followPreferences: followPreferences, preferencesOpen: $preferencesOpen.value)
                }
                .frame(minHeight: VodDetailRules.headHeight(frame), alignment: .bottomLeading)
                sections(compact: VodDetailRules.isCompact(innerWidth: frame.innerWidth))
                    .frame(maxWidth: FlayerMetrics.detailContentMaxWidth, alignment: .leading)
                    .padding(.top, RoomMetrics.heroShelfGap)
            }
            .padding(.bottom, FlayerMetrics.homeBottomInset)
        }
        .coordinateSpace(.named(Self.scrollSpace))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The same as the page itself asks for, or the two would leave the stage with different answers.
        .onChange(of: soft.value || isSoft, initial: true) { _, out in softened(out) }
    }

    /// The title's poster. While it is on its way the ground stays as it is (nil); a title without one stands on the bare ground.
    private var subject: RoomSubject? {
        if let poster { return RoomSubject(id: data.title.titleKey, source: .pictures(still: nil, poster: poster)) }
        return awaitsPoster ? nil : .empty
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
        let series = VodDetailRules.showsEpisodes(data)
        return VStack(alignment: .leading, spacing: series ? FlayerMetrics.detailSectionGap : FlayerSpace.sm) {
            if series {
                VodEpisodesSection(data: data, page: pageBinding, actions: actions, headingStyle: .roomShelf, style: .room)
                    .flayerLayoutProbe("vod.detail.episodes")
            }
            lines.flayerLayoutProbe("vod.detail.lines")
            if let reasons {
                VodLineReasonsSection(model: reasons, expanded: showReasons.value ?? reasonsExpanded, toggle: {
                    showReasons.value = !(showReasons.value ?? reasonsExpanded)
                }, style: .room)
                .frame(maxWidth: RoomMetrics.lineWidth, alignment: .leading)
                .flayerLayoutProbe("vod.detail.reasons")
            }
        }
    }

    private var lines: some View {
        VodLinesSection(data: data, expanded: allLines.value || linesExpanded, toggle: { allLines.value.toggle() }, actions: actions, headingStyle: .roomShelf, style: .room)
    }

    private var pageBinding: Binding<Int> {
        Binding(get: {
            page.value ?? episodePage ?? VodEpisodePaging.initialPage(target: VodDetailRules.targetEpisode(data), total: data.title.maxEpisodeCount)
        }, set: { page.value = $0 })
    }
}

// MARK: - The head of the page

/// The words over the title's own poster: what it is, the plot, which line plays, the state of the follow, how far it was watched, and
/// the buttons.
struct VodDetailCard: View {
    let data: VodDetailData
    /// What the poster of the ground leaves for the plot; nil where nothing stands beside it.
    var wordsWidth: CGFloat? = nil
    let scrollSpace: String
    let expanded: Bool
    let toggleExpanded: () -> Void
    var actions: VodDetailActions
    var followPreferences: VodFollowPreferencesModel? = nil
    /// Whether the follow preferences popover is open; the body owns it so that it follows the title.
    var preferencesOpen: Binding<Bool> = .constant(false)

    @FocusState private var focus: Focus?
    private enum Focus { case primary }

    var body: some View {
        let progress = VodDetailRules.heroProgress(data.watch)
        RoomHero(title: data.title.title, meta: VodDetailRules.eyebrow(data.title), progress: progress?.fraction, remaining: progress?.remaining,
                 isLarge: true, detail: hasDetail ? AnyView(detail) : nil) {
            // The buttons too end before the poster: what does not fit goes into a second row.
            FlayerFlowLayout(spacing: RoomMetrics.heroActionGap) { buttonRow }.frame(maxWidth: wordsWidth, alignment: .leading)
        }
            .accessibilityLabel(VodDetailRules.cardLabel(data.title))
    }

    private var followLine: Bool { data.follow.flatMap { VodFollowRules.statusLine($0) } != nil }
    private var usingText: String? { VodDetailRules.usingText(VodDetailRules.usingLine(data)) }
    private var hasDetail: Bool {
        VodDetailRules.overview(data.title) != nil || VodDetailRules.showsOverviewSkeleton(data) || usingText != nil || followLine
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.md) {
            if let text = VodDetailRules.overview(data.title) {
                TitleDetailOverview(text: text, expanded: expanded, toggle: toggleExpanded)
            } else if VodDetailRules.showsOverviewSkeleton(data) {
                VodOverviewSkeleton()
            }
            if usingText != nil || followLine {
                VStack(alignment: .leading, spacing: FlayerSpace.gap) {
                    VodUsingLineView(using: VodDetailRules.usingLine(data))
                    if let follow = data.follow { VodFollowStatusLine(model: follow) }
                }
            }
        }
        .frame(maxWidth: wordsWidth, alignment: .leading)
        .flayerLayoutProbe("vod.detail.words")
        .padding(.top, RoomMetrics.heroOverviewTop)
    }

    @ViewBuilder private var buttonRow: some View {
        let buttons = VodDetailRules.buttons(data)
        FlayerPillButton(title: buttons.primary.title, symbol: "play.fill", style: .prominent, size: .hero, isEnabled: buttons.isEnabled) {
            actions.play(buttons.primary)
        }
        .focused($focus, equals: .primary)
        .task(id: buttons.isEnabled) { if buttons.isEnabled { focus = .primary } }
        .flayerLayoutProbe("vod.detail.play")
        .onGeometryChange(for: Bool.self, of: { VodDetailRules.showsStickyPlay(buttonsBottom: $0.frame(in: .named(scrollSpace)).maxY) },
                          action: { actions.sticky($0) })
        if let secondary = buttons.secondary {
            FlayerPillButton(title: secondary.title, size: .hero, isEnabled: buttons.isEnabled) { actions.play(secondary) }
        }
        if VodDetailRules.canFallbackPlay(data) {
            FlayerPillButton(title: FL("仍尝试播放"), symbol: "play.fill", size: .hero) { actions.forcePlay(buttons.primary) }
                .flayerLayoutProbe("vod.detail.force")
            FlayerPillButton(title: FL("重新测速"), symbol: "arrow.clockwise", size: .hero) { actions.reprobe() }
                .flayerLayoutProbe("vod.detail.reprobe")
        }
        if let follow = data.follow {
            VodFollowButton(model: follow, actions: actions, preferences: followPreferences, preferencesOpen: preferencesOpen)
                .flayerLayoutProbe("vod.detail.follow")
        }
        if let inCinema = data.inCinema {
            FlayerIconButton(symbol: inCinema ? "checkmark" : "plus", label: CinemaMenuItems.title(isInCinema: inCinema), size: RoomMetrics.heroButton,
                             isOn: inCinema, isEnabled: !data.cinemaIsBusy, action: actions.toggleCinema)
                .accessibilityValue(inCinema ? FL("已在影院") : "")
                .help(CinemaAddRules.help(isInCinema: inCinema))
                .flayerLayoutProbe("vod.detail.cinema")
        }
    }
}

/// A small, already graded poster under the home hero scrim, or a solid ground for Reduce Transparency.
struct VodDetailGround: View {
    var backdrop: NSImage?
    @Environment(\.flayerReduceTransparency) private var reduceTransparency

    var body: some View {
        if let backdrop, !reduceTransparency {
            HomeHeroGround(art: HomeArt(backdrop: backdrop), stripShown: true)
        } else {
            FlayerPalette.OnVideo.solidPanel
        }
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
                    Text(text).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textPrimary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(text).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.tail).flayerFullText(text)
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
        .frame(maxWidth: RoomMetrics.overviewWidth, alignment: .leading)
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

/// The title page lays its parts on the window's ground; the panel over the video has plates of its own.
enum VodSectionStyle { case panel, room }

/// A section's title with its small summary beside it.
struct VodSectionHeading: View {
    let title: String
    var caption: String?
    var titleStyle: FlayerTextStyle = .sectionTitle

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerMetrics.sectionHeaderGap) {
            Text(title).flayerFont(titleStyle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1)
            if let caption {
                Text(caption).flayerFont(titleStyle == .roomShelf ? .roomCaption : .cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(1).truncationMode(.tail).help(caption)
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
    var headingStyle: FlayerTextStyle = .sectionTitle
    var style = VodSectionStyle.panel

    @FocusState private var focusedRow: String?

    /// The rows the up and down arrows move among, top to bottom: 自动, the lines, the expand/collapse row, and find-more-sources.
    static func focusOrder(_ section: VodLineSection, data: VodDetailData) -> [(id: String, enabled: Bool)] {
        var order: [(id: String, enabled: Bool)] = [(Self.autoRowID, true)]
        for group in section.groups { for row in group.rows { order.append((row.id, row.isEnabled)) } }
        if section.hiddenCount > 0 || section.canCollapse { order.append((Self.toggleRowID, true)) }
        if VodDetailRules.canFindMoreSources(data) { order.append((Self.findMoreRowID, !data.isFindingMoreSources)) }
        return order
    }

    static let autoRowID = "auto", toggleRowID = "toggle", findMoreRowID = "findMore"

    private func move(_ press: KeyPress, in section: VodLineSection) -> KeyPress.Result {
        guard press.modifiers.isEmpty, let arrow = VodFocusMove.arrow(of: press.key) else { return .ignored }
        let order = Self.focusOrder(section, data: data)
        guard let current = focusedRow, let index = order.firstIndex(where: { $0.id == current }) else { return .ignored }
        guard let next = VodFocusMove.target(from: index, arrow: arrow, count: order.count, columns: 1, isEnabled: { order[$0].enabled }) else { return .handled }
        focusedRow = order[next].id
        return .handled
    }

    var body: some View {
        if let section = VodDetailRules.lineSection(data, expanded: expanded) {
            VStack(alignment: .leading, spacing: 0) {
                VodSectionHeading(title: FL("线路", context: "section"), titleStyle: headingStyle)
                    .flayerLayoutProbe("vod.heading.lines")
                    // On the page the band behind 自动 starts at the top of its row, so the title needs more air than a plain row leaves.
                    .padding(.bottom, style == .room ? FlayerSpace.control : FlayerSpace.xs)
                if style == .room {
                    VodRoomLines(data: data, section: section, toggle: toggle, actions: actions)
                } else if section.showsNoOtherSource {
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
                        .focused($focusedRow, equals: Self.findMoreRowID)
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
                VodUnavailableLineRow(title: FL("打不开"), reason: reason, symbol: "exclamationmark.triangle", spokenValue: reason)
                    .help(reason)
            case nil:
                EmptyView()
            }
        }
    }

    @ViewBuilder private func groupHeader(_ group: VodLineGroup) -> some View {
        VodLineGroupHeader(group: group, data: data)
    }

    @ViewBuilder private func lineRow(_ row: VodLineRowModel) -> some View {
        if row.isEnabled {
            FlayerRow(title: row.title, subtitle: row.subtitle, symbol: "network", isSelected: row.isSelected, showsCheckmark: true, action: { actions.selectLine(row.selection) }) {
                if row.state == .probing { ProgressView().controlSize(.small).accessibilityHidden(true) }
            }
            .secondarySubtitle()
            .attributedSubtitle(row.warnings.isEmpty ? nil : VodDetailRules.attributedStatus(row.subtitle, warnings: row.warnings))
            .focused($focusedRow, equals: row.id)
            .frame(minHeight: FlayerMetrics.rowHeightTwoLines)
            .help(row.help)
            .accessibilityLabel(row.title)
            .accessibilityValue(row.spokenValue)
            .flayerLayoutProbe("vod.line.row.\(row.id)")
        } else {
            VodUnavailableLineRow(row: row)
                .help(row.help)
                .flayerLayoutProbe("vod.line.row.\(row.id)")
        }
    }
}

/// The source's name, and beside it the health mark of the source while 源健康度 is on and the source has a record.
private struct VodLineGroupHeader: View {
    let group: VodLineGroup
    let data: VodDetailData
    var style = FlayerTextStyle.groupLabel

    var body: some View {
        let name = Text(group.sourceName).flayerFont(style).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.middle)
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
}

// MARK: - The lines on the title page

/// The lines as rows of text over one band of light, which lies on the choice (自动 or a line). A small play mark stands before the line
/// that plays.
private struct VodRoomLines: View {
    let data: VodDetailData
    let section: VodLineSection
    let toggle: () -> Void
    let actions: VodDetailActions

    private var selection: String? {
        section.auto.isSelected ? VodLinesSection.autoRowID : section.groups.flatMap(\.rows).first(where: \.isSelected)?.id
    }

    var body: some View {
        if section.showsNoOtherSource {
            Text(FL("没有其他源有这部片")).flayerFont(.roomBody).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
        } else {
            let facts = Dictionary(uniqueKeysWithValues: section.groups.flatMap(\.rows).map { ($0.id, VodDetailRules.lineFacts($0, result: data.probes[$0.selection])) })
            let columns = VodRoomLineRow.Columns(quality: facts.values.contains { $0.quality != nil }, speed: facts.values.contains { $0.speed != nil })
            RoomBeamList(selection: selection) {
                VodRoomLineRow(title: FL("自动"), status: section.auto.subtitle ?? "", spokenValue: section.auto.spokenValue) { actions.selectLine(nil) }
                    .roomBeamRow(VodLinesSection.autoRowID) { actions.selectLine(nil) }
                    .flayerLayoutProbe("vod.line.row.auto")
                ForEach(section.groups) { group in
                    VodLineGroupHeader(group: group, data: data, style: .roomCaption)
                        .padding(.leading, RoomMetrics.beamLead).padding(.top, FlayerSpace.md).padding(.bottom, FlayerSpace.xxs)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(group.rows) { row in line(row, facts: facts[row.id], columns: columns) }
                    placeholder(group.placeholder)
                }
                if section.hiddenCount > 0 {
                    command(VodDetailRules.showAllText(count: section.totalCount), symbol: "chevron.down", id: VodLinesSection.toggleRowID, perform: toggle)
                } else if section.canCollapse {
                    command(FL("收起"), symbol: "chevron.up", id: VodLinesSection.toggleRowID, perform: toggle)
                }
                if VodDetailRules.canFindMoreSources(data) { findMore }
            }
            .frame(maxWidth: RoomMetrics.lineWidth, alignment: .leading)
            .padding(.leading, -RoomMetrics.beamLead)
        }
    }

    @ViewBuilder private func line(_ row: VodLineRowModel, facts: VodLineFacts?, columns: VodRoomLineRow.Columns) -> some View {
        let action = { actions.selectLine(row.selection) }
        if row.isEnabled {
            VodRoomLineRow(title: row.title, facts: facts ?? VodLineFacts(), columns: columns, status: row.subtitle, warnings: row.warnings,
                           isCurrent: data.chosen == row.selection, isBusy: row.state == .probing, tip: row.help, spokenValue: row.spokenValue, id: row.id, action: action)
                .roomBeamRow(row.id, perform: action)
                .flayerLayoutProbe("vod.line.row.\(row.id)")
        } else {
            let failed = VodUnavailableLineRow(row: row)
            VodRoomLineRow(title: row.title, status: failed.reason, tip: row.help, spokenValue: failed.spokenValue, id: row.id, action: nil)
                .roomBeamRow(row.id)
                .environment(\.flayerHoverOverride, false)
                .flayerLayoutProbe("vod.line.row.\(row.id)")
        }
    }

    @ViewBuilder private func placeholder(_ placeholder: VodLinePlaceholder?) -> some View {
        switch placeholder {
        case .loading?:
            Capsule().fill(FlayerPalette.quietFill).frame(width: RoomMetrics.lineTitleWidth, height: RoomMetrics.episodeSkeleton.height)
                .padding(.leading, RoomMetrics.beamLead + RoomMetrics.lineGlyphWidth).frame(height: RoomMetrics.lineHeight).accessibilityHidden(true)
        case .failed(let reason)?:
            VodRoomLineRow(title: FL("打不开"), status: reason, tip: reason, spokenValue: reason, action: nil)
        case nil:
            EmptyView()
        }
    }

    private func command(_ title: String, symbol: String, id: String, perform: @escaping () -> Void) -> some View {
        RoomLine(title: title, symbol: symbol, action: perform).roomBeamRow(id, perform: perform)
    }

    private var findMore: some View {
        let busy = data.isFindingMoreSources
        return RoomLine(title: busy ? FL("正在其他源中查找…") : FL("从其他 \(data.otherEnabledSourceCount) 个源查找线路"), symbol: "magnifyingglass", action: actions.findMoreSources)
            .overlay(alignment: .trailing) { if busy { VodBusySpinner().padding(.trailing, FlayerSpace.md) } }
            .disabled(busy)
            .roomBeamRow(VodLinesSection.findMoreRowID, perform: busy ? nil : actions.findMoreSources)
    }
}

/// One line: its name, then quality, speed and the rest in columns, words that warn in their own colour. Where the columns do not fit the
/// whole status goes under the name. Without an action the line cannot be chosen, and says why.
struct VodRoomLineRow: View {
    /// Which columns the rows of the list have, so that they line up.
    struct Columns: Equatable { var quality = false, speed = false }

    let title: String
    var facts: VodLineFacts?
    var columns = Columns()
    var status: String
    var warnings: [String] = []
    var isCurrent = false
    var isBusy = false
    var tip = ""
    var spokenValue: String
    /// Names the parts of the row for `flayerLayoutProbe`.
    var id = VodLinesSection.autoRowID
    let action: (() -> Void)?

    @Environment(\.flayerTextScale) private var textScale

    var body: some View {
        if let action {
            Button(action: action) { label }
                .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
                .help(help)
                .accessibilityLabel(title)
                .accessibilityValue(spokenValue)
        } else {
            label.help(help).accessibilityRepresentation {
                Button(title, action: {}).disabled(true).accessibilityLabel(title).accessibilityValue(spokenValue)
            }
        }
    }

    private var help: String { [title, tip.isEmpty ? status : tip].filter { !$0.isEmpty }.joined(separator: "\n") }

    private var label: some View {
        HStack(spacing: 0) {
            Image(systemName: action == nil ? "exclamationmark.triangle" : "play.fill").flayerFont(size: RoomMetrics.linePlayGlyph, weight: .medium)
                .foregroundStyle(action == nil ? FlayerPalette.textTertiary : FlayerPalette.textPrimary)
                .opacity(isCurrent || action == nil ? 1 : 0)
                .frame(width: RoomMetrics.lineGlyphWidth, alignment: .leading)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                inColumns
                stacked
            }
            Spacer(minLength: FlayerSpace.sm)
            if isBusy { VodBusySpinner() }
        }
        .padding(.leading, RoomMetrics.beamLead)
        .padding(.trailing, FlayerSpace.md)
        .padding(.vertical, FlayerSpace.xs)
        .frame(maxWidth: .infinity, minHeight: RoomMetrics.lineHeight, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var name: some View {
        Text(title).flayerFont(.roomLine).foregroundStyle(action == nil ? FlayerPalette.textSecondary : FlayerPalette.textPrimary)
    }

    private func fact(_ text: String) -> some View {
        Text(VodDetailRules.attributedStatus(text, warnings: warnings)).flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary)
    }

    private var inColumns: some View {
        let scale = max(textScale, 1)
        return HStack(alignment: .firstTextBaseline, spacing: 0) {
            name.lineLimit(1).truncationMode(.middle).padding(.trailing, FlayerSpace.sm).frame(width: RoomMetrics.lineTitleWidth * scale, alignment: .leading)
            if let facts, facts.isMeasured {
                if columns.quality { fact(facts.quality ?? "").lineLimit(1).flayerLayoutProbe("vod.line.quality.\(id)").frame(width: RoomMetrics.vodLineQualityWidth * scale, alignment: .leading) }
                if columns.speed { fact(facts.speed ?? "").lineLimit(1).flayerLayoutProbe("vod.line.speed.\(id)").frame(width: RoomMetrics.vodLineSpeedWidth * scale, alignment: .leading) }
                fact(facts.rest).lineLimit(1).fixedSize().flayerLayoutProbe("vod.line.status.\(id)")
            } else {
                fact(status).lineLimit(1).fixedSize().flayerLayoutProbe("vod.line.status.\(id)")
            }
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            name.lineLimit(2).fixedSize(horizontal: false, vertical: true)
            if !status.isEmpty { fact(status).fixedSize(horizontal: false, vertical: true).flayerLayoutProbe("vod.line.status.\(id)") }
        }
    }
}

/// No visible button or keyboard target. The accessibility representation is explicitly disabled,
/// without letting the system's disabled button style wash out the explanation.
struct VodUnavailableLineRow: View {
    let title: String
    let reason: String
    let symbol: String
    let spokenValue: String
    var isSelected = false

    var body: some View {
        HStack(spacing: FlayerSpace.control) {
            Image(systemName: symbol).font(.flayerGlyph(FlayerMetrics.rowSymbolSize))
                .foregroundStyle(FlayerPalette.textTertiary)
                .frame(width: FlayerMetrics.rowGlyph, height: FlayerMetrics.rowGlyph)
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(title).flayerFont(.rowLabel, emphasized: isSelected).foregroundStyle(FlayerPalette.textTertiary)
                    .lineLimit(1).truncationMode(.middle)
                Text(reason).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .flayerLayoutProbe("vod.unavailable.reason.\(reason)")
            }
            Spacer(minLength: FlayerSpace.xs)
            if isSelected {
                Image(systemName: "checkmark").flayerFont(size: FlayerMetrics.rowCheckmarkSize, weight: .bold)
                    .foregroundStyle(FlayerPalette.textSecondary)
            }
        }
        .padding(.horizontal, FlayerSpace.control)
        .padding(.vertical, FlayerSpace.xxs)
        .frame(maxWidth: .infinity, minHeight: FlayerMetrics.rowHeightTwoLines, alignment: .leading)
        .background {
            if isSelected { RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.selectedFill) }
        }
        .accessibilityRepresentation {
            Button(title, action: {}).disabled(true)
                .accessibilityLabel(title).accessibilityValue(spokenValue)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }
}

extension VodUnavailableLineRow {
    init(row: VodLineRowModel) {
        let hasCause = !row.help.isEmpty && row.help != row.subtitle
        let reason = hasCause ? row.subtitle + " · " + row.help : row.subtitle
        self.init(title: row.title, reason: reason, symbol: "network", spokenValue: hasCause ? reason : row.spokenValue, isSelected: row.isSelected)
    }
}

/// The episodes: a grid of buttons, in pages of 50 for a long series; twelve skeleton buttons while the play lists load.
struct VodEpisodesSection: View {
    let data: VodDetailData
    @Binding var page: Int
    var actions: VodDetailActions
    var headingStyle: FlayerTextStyle = .sectionTitle
    var style = VodSectionStyle.panel

    @FocusState private var focusedEpisode: Int?
    @StateObject private var gridWidth = FlayerLocal<CGFloat>(0)
    /// The episodes of the page shown, for the arrow keys.
    @StateObject private var shown = FlayerLocal<[VodEpisodeModel]>([])
    @Environment(\.roomFrame) private var roomFrame
    @Environment(\.flayerTextScale) private var textScale

    /// The cells of the title page's field, for the episodes given.
    private func field(_ episodes: [VodEpisodeModel]) -> VodEpisodeField {
        let column = min(roomFrame?.innerWidth ?? RoomMetrics.textColumn, RoomMetrics.textColumn)
        return .fit(episodes.map(\.text), available: column + RoomMetrics.beamLead, textScale: textScale)
    }

    private func move(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isEmpty, let arrow = VodFocusMove.arrow(of: press.key) else { return .ignored }
        let episodes = shown.value
        guard let current = focusedEpisode, let index = episodes.firstIndex(where: { $0.number == current }) else { return .ignored }
        // Named episodes of the panel flow like text: any arrow steps through them one by one.
        let columns = style == .room ? field(episodes).columns : episodes.contains(where: \.isNamed) ? 1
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
                VodSectionHeading(title: FL("选集"), caption: skeleton ? nil : VodDetailRules.episodeSummary(data), titleStyle: headingStyle)
                    .flayerLayoutProbe("vod.heading.episodes")
                Spacer(minLength: FlayerSpace.md)
                if style == .panel, !skeleton, VodEpisodePaging.isPaged(total: total) { pager(total: total) }
            }
            if style == .room, !skeleton, VodEpisodePaging.isPaged(total: total) {
                pages(total: total)
                    .frame(maxWidth: RoomMetrics.textColumn, alignment: .leading)
                    .flayerLayoutProbe("vod.detail.episodePages")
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

    static func pageWords(total: Int) -> [RoomWord<Int>] {
        (0..<VodEpisodePaging.pageCount(total: total)).map { RoomWord(id: $0, title: VodEpisodePaging.title(page: $0, total: total)) }
    }

    /// The pages as words while they fit in one line. A series of many hundred episodes gets them as a menu, which leads to every page
    /// at once: a line that scrolls does not show that it goes on to the left.
    @ViewBuilder private func pages(total: Int) -> some View {
        let words = Self.pageWords(total: total)
        let column = min(roomFrame?.innerWidth ?? RoomMetrics.textColumn, RoomMetrics.textColumn)
        if RoomWords.naturalWidth(words, style: .small, scale: textScale) <= column {
            RoomWords(items: words, selection: $page, style: .small, label: FL("选集"))
        } else {
            VodEpisodePagesMenu(words: words, selection: $page)
        }
    }

    private func pager(total: Int) -> some View {
        let items = (0..<VodEpisodePaging.pageCount(total: total)).map {
            FlayerSegmentItem(value: $0, title: VodEpisodePaging.title(page: $0, total: total))
        }
        return FlayerFittingSegmented(label: FL("选集"), selection: $page, items: items, compact: true, menuForm: .compact)
    }

    @ViewBuilder private func grid(_ episodes: [VodEpisodeModel]) -> some View {
        if style == .room {
            let field = field(episodes)
            LazyVGrid(columns: field.gridItems, alignment: .leading, spacing: 0) {
                ForEach(episodes) { episode in
                    VodRoomEpisode(model: episode) { actions.playEpisode(episode.number) }
                        .focused($focusedEpisode, equals: episode.number)
                        .flayerLayoutProbe("vod.episode.cell.\(episode.number)")
                }
            }
            .padding(.leading, -RoomMetrics.beamLead)
        } else if episodes.contains(where: \.isNamed) {
            FlayerFlowLayout(spacing: FlayerSpace.sm, lineSpacing: FlayerSpace.sm) {
                ForEach(episodes) { episode in VodEpisodeButton(model: episode) { actions.playEpisode(episode.number) }.focused($focusedEpisode, equals: episode.number) }
            }
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: FlayerMetrics.vodEpisodeButtonMinWidth), spacing: FlayerSpace.sm)], alignment: .leading, spacing: FlayerSpace.sm) {
                ForEach(episodes) { episode in VodEpisodeButton(model: episode) { actions.playEpisode(episode.number) }.focused($focusedEpisode, equals: episode.number) }
            }
        }
    }

    @ViewBuilder private var skeletonGrid: some View {
        if style == .room {
            LazyVGrid(columns: field([]).gridItems, alignment: .leading, spacing: 0) {
                ForEach(0..<FlayerMetrics.vodSkeletonCount, id: \.self) { _ in
                    Capsule().fill(FlayerPalette.quietFill).frame(width: RoomMetrics.episodeSkeleton.width, height: RoomMetrics.episodeSkeleton.height)
                        .frame(height: RoomMetrics.episodeCell.height)
                }
            }
            .accessibilityHidden(true)
        } else {
            skeletonPlates
        }
    }

    private var skeletonPlates: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: FlayerMetrics.vodEpisodeButtonMinWidth), spacing: FlayerSpace.sm)], alignment: .leading, spacing: FlayerSpace.sm) {
            ForEach(0..<FlayerMetrics.vodSkeletonCount, id: \.self) { _ in
                RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.quietFill)
                    .frame(height: FlayerMetrics.vodEpisodeButtonHeight)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The pages of a very long series: the one shown as a word with an arrow, all of them in its menu.
struct VodEpisodePagesMenu: View {
    let words: [RoomWord<Int>]
    @Binding var selection: Int

    /// The page shown; the last one while the series has fewer pages than were asked for.
    var current: RoomWord<Int>? { words.first { $0.id == selection } ?? words.last }

    var body: some View {
        Menu {
            Picker(FL("选集"), selection: $selection) {
                ForEach(words) { word in Text(verbatim: word.title).tag(word.id) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: FlayerSpace.gap) {
                Text(verbatim: current?.title ?? "").flayerFont(.roomButton).monospacedDigit().lineLimit(1)
                Image(systemName: "chevron.down").flayerFont(size: FlayerMetrics.handoffMenuChevronPointSize, weight: .semibold)
                    .foregroundStyle(FlayerPalette.textSecondary).accessibilityHidden(true)
            }
            .foregroundStyle(FlayerPalette.textPrimary)
            .padding(.vertical, FlayerSpace.xs)
            .contentShape(Rectangle())
            .flayerLayoutProbe("vod.detail.episodePagesMenu")
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(RoomMetrics.fieldRadius))).focusEffectDisabled()
        .fixedSize()
        .accessibilityLabel(FL("选集"))
        .accessibilityValue(current?.title ?? "")
    }
}

// MARK: - The field of episodes on the title page

/// Cells of one width, as many beside each other as fit. The width is that of a number, or of the longest name: no name is cut. Names
/// that leave no room for a second column stand one under the other and may wrap. Pure.
struct VodEpisodeField: Equatable {
    var cellWidth: CGFloat
    var columns: Int

    static func fit(_ texts: [String], available: CGFloat, textScale: CGFloat) -> VodEpisodeField {
        let longest = texts.map { FlayerFit.textWidth($0, font: font(textScale)) }.max() ?? 0
        let width = max(ceil(longest) + RoomMetrics.beamLead + FlayerSpace.xs, RoomMetrics.episodeCell.width * max(textScale, 1))
        let columns = Int((available / width).rounded(.down))
        return columns < 2 ? VodEpisodeField(cellWidth: available, columns: 1) : VodEpisodeField(cellWidth: width, columns: columns)
    }

    /// The cells draw digits of one width: a 1 takes more room there than in the plain font.
    static func font(_ textScale: CGFloat) -> NSFont {
        let plain = FlayerFit.nsFont(.roomButton, scale: textScale)
        let digits: [NSFontDescriptor.FeatureKey: Int] = [.typeIdentifier: kNumberSpacingType, .selectorIdentifier: kMonospacedNumbersSelector]
        return NSFont(descriptor: plain.fontDescriptor.addingAttributes([.featureSettings: [digits]]), size: plain.pointSize) ?? plain
    }

    var gridItems: [GridItem] { Array(repeating: GridItem(.fixed(cellWidth), spacing: 0, alignment: .leading), count: columns) }
}

/// One episode in the field: a step darker once watched, a thin line under it while it is half watched, a band of light on the one the
/// first button plays.
struct VodRoomEpisode: View {
    let model: VodEpisodeModel
    let action: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerTextScale) private var textScale

    /// How bright the band behind the cell is.
    static func beam(isTarget: Bool, hovering: Bool) -> Double { isTarget ? RoomMetrics.episodeBeam : hovering ? RoomMetrics.episodeHoverBeam : 0 }

    var body: some View {
        let beam = Self.beam(isTarget: model.isTarget, hovering: (hoverOverride ?? hovering.value) && model.isEnabled)
        Button(action: action) {
            Text(model.text).flayerFont(.roomButton).monospacedDigit()
                .foregroundStyle(model.isWatched ? FlayerPalette.textTertiary : FlayerPalette.textPrimary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, RoomMetrics.beamLead).padding(.trailing, FlayerSpace.xs).padding(.vertical, FlayerSpace.sm)
                .frame(maxWidth: .infinity, minHeight: RoomMetrics.episodeCell.height * max(textScale, 1), alignment: .leading)
                .overlay(alignment: .bottomLeading) {
                    if let progress = model.progress {
                        RoomProgressLine(fraction: progress, width: RoomMetrics.episodeProgressWidth)
                            .padding(.leading, RoomMetrics.beamLead).padding(.bottom, RoomMetrics.episodeProgressBottom)
                    }
                }
                .background { if beam > 0 { RoomBeam(strength: beam) } }
                .opacity(model.isEnabled ? 1 : FlayerMetrics.vodEpisodeDisabledOpacity)
                .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
        .disabled(!model.isEnabled)
        .onHover { hovering.value = $0 }
        .help(model.help)
        .accessibilityLabel(model.spokenLabel)
        .accessibilityValue(model.spokenValue)
        .modifier(OptionalHint(hint: model.spokenHint))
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
                if let progress = model.progress {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(FlayerPalette.trackBackground)
                                .flayerLayoutProbe("vod.episode.track.\(model.number)")
                            Capsule().fill(FlayerPalette.played)
                                .frame(width: proxy.size.width * min(max(progress, 0), 1))
                                .flayerLayoutProbe("vod.episode.played.\(model.number)")
                        }
                    }
                    .frame(height: FlayerMetrics.vodEpisodeProgressHeight)
                    .padding(.horizontal, VodDetailRules.progressInset(isTarget: model.isTarget))
                    .padding(.bottom, FlayerSpace.gap)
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
