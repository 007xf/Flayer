import AppKit
import SwiftUI

// The 剧集更新 block of the home screen: the followed series that have news, one row each.

// MARK: - Data

/// One row of the block: a followed series and the one thing to say about it.
struct HomeFollowUpdateRowData: Equatable, Identifiable {
    /// The id of the follow record (one row per series).
    let id: UUID
    let title: String
    /// What happened: 更新了第 7 集, 已开播, ...
    let event: String
    /// The whole line, for the tooltip of a row that is cut.
    let fullText: String
    /// The episode the button plays.
    let episode: Int
    /// The pending events of this series that the button and 忽略 both mark as read.
    let eventIDs: Set<UUID>
}

struct HomeFollowUpdatesData: Equatable {
    enum Notice: Equatable {
        case readFailed(VodFollowError)
        case acknowledgeFailed(VodFollowError, Set<UUID>)
    }

    var rows: [HomeFollowUpdateRowData]
    /// How many series have news (the rows show at most the first three).
    var totalRows: Int
    var notice: Notice?
}

/// What the block says, from the follow records and their pending events. Pure.
enum HomeFollowUpdatesRules {
    /// Whether the block may show an event: the events of a follow feature that is switched off are neither shown nor marked as read
    /// (they appear again when the switch is turned back on).
    static func eventAllowed(_ kind: VodFollowEvent.Kind, allows: (VodFeature) -> Bool) -> Bool {
        VodFollowListRules.eventAllowed(kind, allows: allows)
    }

    /// The order in which one series' events are weighed: the first one that exists is what the row says.
    private static func priority(_ kind: VodFollowEvent.Kind) -> Int {
        switch kind {
        case .firstAvailable: return 0
        case .episodesAdded: return 1
        case .gapsFilled: return 2
        case .qualityUpgrade: return 3
        }
    }

    /// The text of one event. One episode, a run of episodes and a count each have their own sentence (a sentence is picked, not
    /// inflected).
    static func eventText(kind: VodFollowEvent.Kind, episodes: [Int], upgrade: VodFollowUpgrade?) -> String {
        let numbers = Array(Set(episodes)).sorted()
        switch kind {
        case .firstAvailable:
            return FL("已开播")
        case .episodesAdded:
            if numbers.count == 1 { return FL("更新了第 \(numbers[0]) 集") }
            if let first = numbers.first, let last = numbers.last, numbers.count > 1, last - first + 1 == numbers.count {
                return FL("更新了第 \(first)–\(last) 集")
            }
            return FL("更新了 \(numbers.count) 集")
        case .gapsFilled:
            if numbers.count == 1 { return FL("补上了第 \(numbers[0]) 集") }
            return FL("补上了 \(numbers.count) 集")
        case .qualityUpgrade:
            guard let upgrade else { return FL("已开播") }
            return FL("第 \(upgrade.episode) 集有更清晰的线路（\(verbatim: "\(upgrade.height)p")）")
        }
    }

    /// The episode of the button: the lowest unwatched one among the episodes of the series' pending events, else the next one to
    /// watch; a series with nothing but quality upgrades plays the upgraded episode.
    static func episodeToPlay(record: VodFollowRecord, events: [VodFollowEvent]) -> Int {
        if !events.isEmpty, events.allSatisfy({ $0.kind == .qualityUpgrade }),
           let upgrade = events.max(by: { $0.createdAt < $1.createdAt })?.upgrade {
            return upgrade.episode
        }
        let unwatched = events.flatMap(\.episodes).filter { !record.hasWatched($0) }.min()
        return unwatched ?? record.nextEpisode
    }

    /// The rows. `allows` is `FlayerPreferences.allowsVod`. Events of a record the follow list no longer has are dropped, so are
    /// those that have nothing to say (no episodes, an upgrade without its facts).
    static func data(records: [VodFollowRecord], events: [VodFollowEvent], allows: (VodFeature) -> Bool, limit: Int = 3) -> HomeFollowUpdatesData {
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let usable = visiblePending(events, allows: allows).filter { event in
            guard let record = byID[event.subscriptionID], record.enabled else { return false }
            return !record.isUpcoming || !record.waitingForPremiere || allows(.upcomingSubscriptions)
        }
        let grouped = Dictionary(grouping: usable, by: \.subscriptionID)
        let ranked: [(row: HomeFollowUpdateRowData, newest: Date)] = grouped.compactMap { id, group in
            guard let record = byID[id], let kind = group.map(\.kind).min(by: { priority($0) < priority($1) }) else { return nil }
            let ofKind = group.filter { $0.kind == kind }
            let upgrade = ofKind.max(by: { $0.createdAt < $1.createdAt })?.upgrade
            let event = eventText(kind: kind, episodes: ofKind.flatMap(\.episodes), upgrade: upgrade)
            let row = HomeFollowUpdateRowData(id: id, title: record.title, event: event, fullText: record.title + " · " + event,
                                              episode: episodeToPlay(record: record, events: group), eventIDs: Set(group.map(\.id)))
            return (row, group.map(\.createdAt).max() ?? .distantPast)
        }
        let ordered = ranked.sorted { $0.newest != $1.newest ? $0.newest > $1.newest : $0.row.title < $1.row.title }.map(\.row)
        return HomeFollowUpdatesData(rows: Array(ordered.prefix(limit)), totalRows: ordered.count, notice: nil)
    }

    /// A stale button or a retry must not acknowledge events that a feature switch has since hidden.
    static func visiblePending(_ events: [VodFollowEvent], allows: (VodFeature) -> Bool) -> [VodFollowEvent] {
        VodFollowListRules.visiblePending(events, allows: allows)
    }

    /// The data with the notice of a failed dismissal: told only while one of the events it was about is still pending (the rows stay).
    static func data(_ data: HomeFollowUpdatesData, afterFailedAcknowledge failure: (error: VodFollowError, ids: Set<UUID>)?,
                     pending: [VodFollowEvent]) -> HomeFollowUpdatesData {
        var result = data
        if let failure {
            let remaining = failure.ids.intersection(pending.map(\.id))
            if !remaining.isEmpty { result.notice = .acknowledgeFailed(failure.error, remaining) }
        }
        return result
    }

    /// A successful dismissal clears the notice only if it dealt with one of the events that failed.
    static func failureAfterAcknowledge(_ failure: (error: VodFollowError, ids: Set<UUID>)?, acknowledged: Set<UUID>)
        -> (error: VodFollowError, ids: Set<UUID>)? {
        guard let failure, failure.ids.isDisjoint(with: acknowledged) else { return nil }
        return failure
    }

    /// What a failed read shows: only the notice. Nothing when the follow feature is off, or when the user already dismissed this failure
    /// (`hiddenAt` is the revision it was dismissed at; the next change of the follow data shows it again).
    static func data(afterFailedRead error: Error, revision: Int, hiddenAt: Int?) -> HomeFollowUpdatesData? {
        let failure = (error as? VodFollowError) ?? .storage
        if failure == .disabled || hiddenAt == revision { return nil }
        return HomeFollowUpdatesData(rows: [], totalRows: 0, notice: .readFailed(failure))
    }

    /// Whether the block is drawn: it has a row or a notice.
    static func shows(_ data: HomeFollowUpdatesData?) -> Bool {
        guard let data else { return false }
        return !data.rows.isEmpty || data.notice != nil
    }

    /// The sentence of a notice; nil when the error is one that shows nothing (the follow feature is off).
    static func noticeText(_ notice: HomeFollowUpdatesData.Notice) -> String? {
        switch notice {
        case .readFailed(let error):
            return VodFollowListRules.message(for: error).map { FL("无法读取剧集更新。\($0)") }
        case .acknowledgeFailed(let error, _):
            return VodFollowListRules.message(for: error).map { FL("无法忽略这条更新。\($0)") }
        }
    }
}

struct HomeFollowUpdatesActions {
    var play: (HomeFollowUpdateRowData) -> Void = { _ in }
    var ignore: (HomeFollowUpdateRowData) -> Void = { _ in }
    var showAll: () -> Void = {}
    var retry: () -> Void = {}
    var dismissNotice: () -> Void = {}
}

// MARK: - Drawing

/// Draws the block; knows nothing of the session.
struct HomeFollowUpdatesSection: View {
    let data: HomeFollowUpdatesData
    let layout: HomeLayout.Frame
    var actions = HomeFollowUpdatesActions()

    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            header
            if let notice = data.notice, let text = HomeFollowUpdatesRules.noticeText(notice) {
                FlayerInlineNotice(text: text, actions: [
                    FlayerNoticeAction(title: FL("重试"), action: actions.retry),
                    FlayerNoticeAction(title: FL("知道了"), action: actions.dismissNotice),
                ])
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
            if !data.rows.isEmpty {
                VStack(spacing: FlayerMetrics.homeSidebarRowGap) {
                    ForEach(data.rows) { row in
                        HomeFollowUpdateRow(row: row, stacked: layout.heroStacked, play: { actions.play(row) }, ignore: { actions.ignore(row) })
                            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.rows.map(\.id))
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.notice)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            FlayerSectionHeader(title: FL("剧集更新"), count: nil)
            if data.totalRows > data.rows.count { showAllButton }
        }
    }

    /// Put the text edge, not the outside of the ghost pill, on the dismiss buttons' trailing edge.
    var showAllButton: some View {
        FlayerPillButton(title: FL("全部 \(data.totalRows) 部"), style: .ghost, size: .compact, action: actions.showAll)
            .accessibilityHint(FL("在“影视”的追更里查看全部"))
            .environment(\.flayerGhostPillAlignsText, true)
            .padding(.trailing, FlayerMetrics.homeLiveRowPadding)
    }
}

/// One row: the glyph, "片名 · 更新了第 7 集", the play button and the dismiss button. The row is not a button itself.
struct HomeFollowUpdateRow: View {
    let row: HomeFollowUpdateRowData
    /// A narrow content column: a row that does not fit on one line puts its buttons on a second one.
    var stacked = false
    let play: () -> Void
    let ignore: () -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous) }

    private var glyph: some View {
        Image(systemName: "bell.badge")
            .font(.flayerGlyph(FlayerMetrics.sidebarRowSymbolSize))
            .foregroundStyle(FlayerPalette.textSecondary)
            .accessibilityHidden(true)
    }

    private var line: Text {
        Text(verbatim: row.title).foregroundStyle(FlayerPalette.textPrimary)
            + Text(verbatim: " · ").foregroundStyle(FlayerPalette.textSecondary)
            + Text(verbatim: row.event).foregroundStyle(FlayerPalette.textSecondary)
    }

    private func text(lines: Int, fixed: Bool) -> some View {
        line
            .flayerFont(.rowLabel)
            .lineLimit(lines)
            .truncationMode(.tail)
            .fixedSize(horizontal: fixed, vertical: !fixed)
            .flayerFullText(row.fullText)
    }

    private var playButton: some View {
        FlayerPillButton(title: FL("播放第 \(row.episode) 集"), symbol: "play.fill", style: .secondary, size: .compact, action: play)
            .fixedSize()
    }

    private var ignoreButton: some View {
        FlayerIconButton(symbol: "xmark", label: FL("忽略这条更新"), size: FlayerMetrics.homeCompactButton, action: ignore)
            .help(FL("忽略这条更新"))
    }

    var body: some View {
        Group {
            if stacked {
                ViewThatFits(in: .horizontal) {
                    singleLine(fixedText: true)
                    twoLines
                }
            } else {
                singleLine(fixedText: false)
            }
        }
        .padding(.horizontal, FlayerMetrics.homeLiveRowPadding)
        .frame(maxWidth: .infinity, minHeight: FlayerMetrics.sidebarRowHeight, alignment: .leading)
        .background(shape.fill(hovering.value ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear)))
        .overlay { if hovering.value && increaseContrast { shape.strokeBorder(FlayerPalette.hairlineStrong, lineWidth: FlayerMetrics.outlineWidth) } }
        .contentShape(shape)
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: hovering.value)
        .accessibilityElement(children: .contain)
    }

    private func singleLine(fixedText: Bool) -> some View {
        HStack(spacing: FlayerSpace.md) {
            glyph
            if fixedText {
                text(lines: 1, fixed: true)
            } else {
                text(lines: 1, fixed: false).frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer(minLength: FlayerSpace.md)
            playButton
            ignoreButton
        }
    }

    private var twoLines: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.md) {
                glyph
                text(lines: 2, fixed: false).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: FlayerSpace.md) {
                Spacer(minLength: 0)
                playButton
                ignoreButton
            }
        }
        .padding(.vertical, FlayerSpace.xs)
    }
}

// MARK: - Session state

/// Asks the block to bring itself into view (a click on a system notification while the home page is already on screen). Held in the
/// session's slots; the block watches the serial.
@MainActor @Observable final class HomeFollowScrollRequest {
    private(set) var serial = 0
    func bump() { serial += 1 }
}

/// The task of the one running 播放第 %@ 集 flow (a new one cancels the old).
@MainActor private final class HomeFollowPlayHolder { var task: Task<Void, Never>? }

/// The block's data in a render sample: nothing is read from the follow store.
@MainActor private final class HomeFollowUpdatesFixture {
    let data: HomeFollowUpdatesData
    init(_ data: HomeFollowUpdatesData) { self.data = data }
}

private let followScrollRequestKey = FlayerSessionSlotKey<HomeFollowScrollRequest>("shell-home.followScroll")
private let followPlayHolderKey = FlayerSessionSlotKey<HomeFollowPlayHolder>("shell-home.followPlay")
private let followUpdatesFixtureKey = FlayerSessionSlotKey<HomeFollowUpdatesFixture>("shell-home.followUpdatesFixture")

extension FlayerSession {
    /// Render samples only: the data the block draws instead of reading the follow store.
    var snapshotFollowUpdates: HomeFollowUpdatesData? {
        get { slots.value(for: followUpdatesFixtureKey)?.data }
        set { slots.set(newValue.map(HomeFollowUpdatesFixture.init), for: followUpdatesFixtureKey) }
    }

    var homeFollowScrollRequest: HomeFollowScrollRequest { slots.value(for: followScrollRequestKey, orInsert: { HomeFollowScrollRequest() }) }

    /// The task of the running 播放第 %@ 集 flow, for the tests that wait for it.
    var followPlaybackTaskForTesting: Task<Void, Never>? { slots.value(for: followPlayHolderKey)?.task }

    /// The main button of a row: finds the follow record and plays the episode (`VodFollowPlayback.open`, the one flow of the home
    /// screen and of the 追更 list). `acknowledging` are the events the row stands for; without them every pending event of the series
    /// is meant. The flow belongs to the session, not to the view: the view is gone as soon as the page changes.
    func playFollowedEpisode(subscriptionID: UUID, episode: Int, acknowledging: Set<UUID>? = nil,
                             steps: VodFollowPlayback.Steps? = nil) {
        let preferences = (attachedPreferences ?? FlayerPreferencesStore.shared).value
        guard preferences.allowsVod(.seriesSubscriptions) else { return }
        startFollowPlayback(episode: episode, steps: steps) { session in
            let preferences = (session.attachedPreferences ?? FlayerPreferencesStore.shared).value
            let discovery = session.vod.discovery
            guard let record = try? discovery.list().first(where: { $0.id == subscriptionID }), record.enabled else { return nil }
            let pending = HomeFollowUpdatesRules.visiblePending((try? discovery.pendingEvents()) ?? [], allows: { preferences.allowsVod($0) })
            let events = Set(pending.filter { $0.subscriptionID == subscriptionID && (acknowledging?.contains($0.id) ?? true) }.map(\.id))
            if let acknowledging, !acknowledging.isEmpty, events.isEmpty { return nil }
            return (record, events)
        }
    }

    /// The flow itself. `steps` are the live ones unless a test gives its own.
    func playFollowedEpisode(_ record: VodFollowRecord, episode: Int, acknowledging: Set<UUID>, steps: VodFollowPlayback.Steps? = nil) {
        startFollowPlayback(episode: episode, steps: steps) { _ in (record, acknowledging) }
    }

    private func startFollowPlayback(episode: Int, steps: VodFollowPlayback.Steps?,
                                     resolve: @escaping @MainActor (FlayerSession) -> (VodFollowRecord, Set<UUID>)?) {
        let holder = slots.value(for: followPlayHolderKey, orInsert: { HomeFollowPlayHolder() })
        holder.task?.cancel()
        let departure = ui.vodDepartureGeneration
        holder.task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.ui.vodDepartureGeneration == departure,
                  (self.attachedPreferences ?? FlayerPreferencesStore.shared).value.allowsVod(.seriesSubscriptions),
                  let (record, events) = resolve(self) else { return }
            var flow = steps ?? VodFollowPlayback.Steps.live(session: self)
            let userMovedAway = flow.userMovedAway
            // Two rows can have the same title, so the search text alone cannot identify a replaced flow.
            flow.userMovedAway = { Task.isCancelled || userMovedAway($0) }
            await VodFollowPlayback.run(record, episode: episode, acknowledging: events, steps: flow)
        }
    }

    /// Routes a tap on a system notification of the followed series to the home screen. Called once the 影视 store exists, the notifier
    /// is installed and the follow switch is on. The tap does not mark the event as read: it stays in the block until it is dismissed
    /// or played (the discovery centre calls back only for an event that is still pending).
    func bindFollowNotificationOpened() {
        guard (attachedPreferences ?? FlayerPreferencesStore.shared).value.allowsVod(.seriesSubscriptions),
              snapshotFollowUpdates == nil else { return }
        vod.discovery.onNotificationOpened = { [weak self] _ in
            guard let self, (self.attachedPreferences ?? FlayerPreferencesStore.shared).value.allowsVod(.seriesSubscriptions) else { return }
            self.showFollowUpdatesFromNotification()
        }
    }

    /// The home page, with the 剧集更新 block in view. A home page already on screen scrolls to the very top; one
    /// that is not is built from its top (the offset it was left at is forgotten). An overlay over the home page (the palette, a
    /// browser) is closed, because the user asked to see the news; while something plays, the video and what is open over it are left
    /// alone (the home page is not on screen then, and the route is the one playback ends on).
    func showFollowUpdatesFromNotification() {
        if !hasMedia { ui.overlay = .none }
        ui.homeScrollOffsets[.home] = nil
        ui.navigation.select(.home)
        homeFollowScrollRequest.bump()
    }
}

/// A notification click must scroll an already visible page all the way up, even when the block is already on screen.
/// Use the enclosing scroll view, not an extra anchor at the block (the hero and earlier notices belong above it).
struct HomeFollowScrollTarget: NSViewRepresentable {
    let serial: Int

    final class Marker: NSView {
        var serial = 0
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker {
        let view = Marker(frame: .zero)
        view.serial = serial
        return view
    }

    func updateNSView(_ view: Marker, context: Context) {
        guard view.serial != serial else { return }
        view.serial = serial
        // The marker is already inside the home page's scrolling document. Move that document without adding an inner scroller.
        var ancestor = view.superview
        while let parent = ancestor {
            if let clip = parent as? NSClipView {
                Self.scrollToTop(clip)
                return
            }
            ancestor = parent.superview
        }
    }

    static func scrollToTop(_ clip: NSClipView) {
        guard let document = clip.documentView else { return }
        let visible = document.convert(clip.bounds, from: clip)
        let y = document.isFlipped ? document.bounds.minY : max(document.bounds.minY, document.bounds.maxY - visible.height)
        document.scroll(NSPoint(x: visible.minX, y: y))
    }
}

// MARK: - The one entry that touches the session

/// The block in the home screen. Draws nothing until the follow switch and the 影视 master switch are on; then it reads the follow
/// centre (the store is built by this: the user has opted in).
struct HomeFollowUpdatesLive: View {
    let session: FlayerSession
    let layout: HomeLayout.Frame

    /// The block's own state: a failed dismissal, the revision of the read failure the user dismissed, and a counter that makes a retry read again.
    private struct Local {
        var acknowledgeFailure: (error: VodFollowError, ids: Set<UUID>)?
        var hiddenReadFailureAt: Int?
        var retries = 0
    }

    @StateObject private var local = FlayerLocal(Local())
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var preferences: FlayerPreferencesStore { session.attachedPreferences ?? FlayerPreferencesStore.shared }

    var body: some View {
        if let fixture = session.snapshotFollowUpdates {
            block(fixture, actions: HomeFollowUpdatesActions())
        } else if preferences.value.allowsVod(.seriesSubscriptions) {
            live
        }
    }

    @ViewBuilder private var live: some View {
        let discovery = session.vod.discovery
        let revision = discovery.revision
        if let data = load(discovery, revision: revision), HomeFollowUpdatesRules.shows(data) {
            block(data, actions: actions(discovery, revision: revision, data: data))
        }
    }

    private func block(_ data: HomeFollowUpdatesData, actions: HomeFollowUpdatesActions) -> some View {
        HomeFollowUpdatesSection(data: data, layout: layout, actions: actions)
            .background(HomeFollowScrollTarget(serial: session.homeFollowScrollRequest.serial).accessibilityHidden(true))
            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
    }

    // MARK: Reading

    private func load(_ discovery: VodDiscoveryCenter, revision: Int) -> HomeFollowUpdatesData? {
        _ = local.value.retries
        do {
            let records = try discovery.list()
            let events = try discovery.pendingEvents()
            let data = HomeFollowUpdatesRules.data(records: records, events: events, allows: { preferences.value.allowsVod($0) })
            let visible = HomeFollowUpdatesRules.visiblePending(events, allows: { preferences.value.allowsVod($0) })
            return HomeFollowUpdatesRules.data(data, afterFailedAcknowledge: local.value.acknowledgeFailure, pending: visible)
        } catch {
            return HomeFollowUpdatesRules.data(afterFailedRead: error, revision: revision, hiddenAt: local.value.hiddenReadFailureAt)
        }
    }

    // MARK: Acting

    private func actions(_ discovery: VodDiscoveryCenter, revision: Int, data: HomeFollowUpdatesData) -> HomeFollowUpdatesActions {
        HomeFollowUpdatesActions(
            play: { [session] row in session.playFollowedEpisode(subscriptionID: row.id, episode: row.episode, acknowledging: row.eventIDs) },
            ignore: { row in acknowledge(row.eventIDs, in: discovery) },
            showAll: { [session] in
                guard preferences.value.allowsVod(.seriesSubscriptions) else { return }
                session.presentVod()
                session.ui.vodPageMode = .follow
            },
            retry: {
                if case .acknowledgeFailed(_, let ids)? = data.notice {
                    acknowledge(ids, in: discovery)
                } else {
                    local.value.hiddenReadFailureAt = nil
                    local.value.retries += 1
                }
            },
            dismissNotice: {
                if case .acknowledgeFailed? = data.notice {
                    local.value.acknowledgeFailure = nil
                } else {
                    local.value.hiddenReadFailureAt = revision
                }
            })
    }

    /// Marks the events as read. A failure keeps the rows and says so.
    private func acknowledge(_ ids: Set<UUID>, in discovery: VodDiscoveryCenter) {
        do {
            guard preferences.value.allowsVod(.seriesSubscriptions) else { return }
            let remaining = try withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) {
                try VodFollowListRules.acknowledgeVisible(ids, in: discovery) { preferences.value.allowsVod($0) }
            }
            local.value.acknowledgeFailure = HomeFollowUpdatesRules.failureAfterAcknowledge(local.value.acknowledgeFailure, acknowledged: remaining)
        } catch {
            local.value.acknowledgeFailure = ((error as? VodFollowError) ?? .storage, ids)
        }
    }
}
