import AppKit
import SwiftUI

enum VodFollowGroup: Int, CaseIterable {
    case updated, active, waiting, paused

    var title: String {
        switch self {
        case .updated: FL("有更新")
        case .active: FL("追更中")
        case .waiting: FL("等待开播")
        case .paused: FL("已暂停")
        }
    }
    var symbol: String {
        switch self {
        case .updated: "bell.badge"
        case .active: "bell.fill"
        case .waiting: "bell"
        case .paused: "bell.slash"
        }
    }
}

enum VodFollowListMenuItem: Equatable {
    case check, stopCheck, preferences, markWatched(Int), ignore, search, pause, resume, unsubscribe

    var title: String {
        switch self {
        case .check: FL("立即检查")
        case .stopCheck: FL("停止检查")
        case .preferences: FL("追更偏好…")
        case .markWatched(let n): FL("把第 \(n) 集标为已看")
        case .ignore: FL("忽略这条更新")
        case .search: FL("搜索这部剧")
        case .pause: FL("暂停追更")
        case .resume: FL("恢复追更")
        case .unsubscribe: FL("取消追更…")
        }
    }
}

struct VodFollowRowModel: Equatable, Identifiable {
    let record: VodFollowRecord
    let group: VodFollowGroup
    let subtitleAttributed: AttributedString
    let playEpisode: Int?
    let eventIDs: Set<UUID>
    let isChecking: Bool
    let menu: [[VodFollowListMenuItem]]
    let spokenValue: String
    var id: UUID { record.id }
    var title: String { record.title }
    var subtitle: String { String(subtitleAttributed.characters) }
    var symbol: String { group.symbol }
}

struct VodFollowListData: Equatable {
    var rows: [VodFollowRowModel] = []
    var intervalHours: Int?
    var noSources = false
    var loadFailed = false
    var writeFailure: String?
    var canAddUpcoming = false
}

extension VodFollowListRules {
    static func episodeList(_ numbers: [Int], limit: Int) -> String {
        Set(numbers).sorted().prefix(limit).map(String.init).joined(separator: FL("、"))
    }

    static func rowMessage(for error: VodFollowError) -> String? {
        error == .stale ? nil : message(for: error)
    }

    static func eventText(_ event: VodFollowEvent) -> String? {
        let numbers = Set(event.episodes).sorted()
        switch event.kind {
        case .firstAvailable: return FL("已开播")
        case .episodesAdded:
            guard !numbers.isEmpty else { return nil }
            return numbers.count > 3 ? FL("新增 \(numbers.count) 集") : FL("第 \(episodeList(numbers, limit: 3)) 集已更新")
        case .gapsFilled:
            guard !numbers.isEmpty else { return nil }
            return FL("补上了第 \(episodeList(numbers, limit: numbers.count)) 集")
        case .qualityUpgrade:
            guard let upgrade = event.upgrade else { return nil }
            let quality = "\(upgrade.height)p"
            return FL("第 \(upgrade.episode) 集有更清晰的线路（\(quality)）")
        }
    }

    static func playEpisode(_ record: VodFollowRecord, events: [VodFollowEvent]) -> Int? {
        guard record.enabled else { return nil }
        if events.isEmpty { return record.availableUnwatched.first }
        let regular = events.filter { $0.kind != .qualityUpgrade }
        if !regular.isEmpty {
            return regular.flatMap(\.episodes).filter { $0 > 0 && !record.hasWatched($0) }.min()
        }
        return events.compactMap(\.upgrade?.episode).first
    }

    static func menu(_ record: VodFollowRecord, hasEvents: Bool, checking: Bool,
                     availability: VodPageAvailability) -> [[VodFollowListMenuItem]] {
        guard availability.follow, availability.upcoming || !record.isUpcoming || !record.waitingForPremiere else { return [] }
        var first: [VodFollowListMenuItem] = []
        if record.enabled { first.append(checking ? .stopCheck : .check) }
        if availability.followPreferences || availability.followUpgrades { first.append(.preferences) }
        if record.enabled && record.knownEpisodes.contains(record.nextEpisode) { first.append(.markWatched(record.nextEpisode)) }
        if hasEvents && record.enabled { first.append(.ignore) }
        first.append(.search)
        return [first, [record.enabled ? .pause : .resume], [.unsubscribe]]
    }

    static func listSummary(count: Int, updated: Int) -> String? {
        guard count > 0 else { return nil }
        let total = count == 1 ? FL("1 部在追更") : FL("\(count) 部在追更")
        let news = updated == 1 ? FL("1 部有更新") : FL("\(updated) 部有更新")
        return [total, news].joined(separator: " · ")
    }

    static func footer(hours: Int) -> String {
        hours == 1 ? FL("每 1 小时检查一次。可以在“设置 › 影视 › 追更”里修改。")
            : FL("每 \(hours) 小时检查一次。可以在“设置 › 影视 › 追更”里修改。")
    }

    static func subtitle(_ record: VodFollowRecord, events: [VodFollowEvent], error: VodFollowError?,
                         availability: VodPageAvailability, checking: Bool) -> (text: AttributedString, spoken: String) {
        var parts = [String](), progress = [String]()
        if let year = record.resolvedYear ?? record.year { parts.append(String(year)) }
        if let season = record.season { parts.append(FL("第 \(season) 季")) }
        let news = events.compactMap(eventText)
        let failure = error.flatMap { rowMessage(for: $0) }.map { FL("检查失败：\($0)") }
        if let failure {
            progress.append(failure)
        } else if record.enabled && !(record.isUpcoming && record.waitingForPremiere) {
            progress.append(record.watchedThrough > 0 ? FL("看到第 \(record.watchedThrough) 集") : FL("还没开始看"))
            if let last = record.knownEpisodes.max(), last > record.watchedThrough {
                progress.append(FL("已更新到第 \(last) 集"))
            }
            if availability.followPreferences {
                let missing = record.missingNumbers
                if !missing.isEmpty {
                    progress.append(missing.count > 4 ? FL("缺 \(missing.count) 集") : FL("缺第 \(episodeList(missing, limit: 4)) 集"))
                }
            }
        }
        let separator = " · "
        var result = AttributedString(parts.joined(separator: separator))
        func append(_ strings: [String], color: Color?) {
            guard !strings.isEmpty else { return }
            if !result.characters.isEmpty { result += AttributedString(separator) }
            var section = AttributedString(strings.joined(separator: separator))
            if let color { section.foregroundColor = color }
            result += section
        }
        append(news, color: FlayerPalette.accent)
        append(progress, color: failure == nil ? nil : FlayerPalette.warningText)
        let voice = (checking ? [FL("正在检查…")] : []) + news + parts + progress
        return (result, voice.joined(separator: separator))
    }

    /// Both entry points use these feature gates before displaying or acting on an event.
    static func eventAllowed(_ kind: VodFollowEvent.Kind, allows: (VodFeature) -> Bool) -> Bool {
        allows(kind.requiredFeature.appFeature)
    }

    static func visiblePending(_ events: [VodFollowEvent], allows: (VodFeature) -> Bool) -> [VodFollowEvent] {
        events.filter { event in event.isVisible { allows($0.appFeature) } }
    }

    static func allowsEventFeature(_ feature: VodFeature, availability: VodPageAvailability) -> Bool {
        switch feature {
        case .seriesSubscriptions: return availability.follow
        case .upcomingSubscriptions: return availability.upcoming
        case .subscriptionPreferences: return availability.followPreferences
        case .subscriptionUpgrades: return availability.followUpgrades
        default: return false
        }
    }

    /// A late button or retry cannot acknowledge something hidden by a switch in the meantime.
    @MainActor static func acknowledgeVisible(_ requested: Set<UUID>, in discovery: VodDiscoveryCenter,
                                               allows: (VodFeature) -> Bool) throws -> Set<UUID> {
        guard !requested.isEmpty, allows(.seriesSubscriptions) else { return [] }
        let ids = requested.intersection(visiblePending(try discovery.pendingEvents(), allows: allows).map(\.id))
        if !ids.isEmpty { try discovery.acknowledgeEvents(ids) }
        return ids
    }

    @MainActor static func markWatched(_ episode: Int, row: VodFollowRowModel, in discovery: VodDiscoveryCenter,
                                       availability: VodPageAvailability) throws {
        let allows = { allowsEventFeature($0, availability: availability) }
        let visible = visiblePending(try discovery.pendingEvents(), allows: allows)
        try discovery.markWatched(episode, for: row.id)
        guard let updated = try discovery.list().first(where: { $0.id == row.id }) else { return }
        let covered = visible.filter { event in
            guard event.subscriptionID == row.id, row.eventIDs.contains(event.id), event.kind != .qualityUpgrade else { return false }
            // Do not also dismiss new episodes from the same update the user hasn't watched.
            let numbers = event.kind == .firstAvailable && event.episodes.isEmpty ? [1] : event.episodes
            return numbers.contains(episode) && numbers.allSatisfy { updated.hasWatched($0) }
        }
        if !covered.isEmpty { try discovery.acknowledgeEvents(Set(covered.map(\.id))) }
    }

    static func rows(records: [VodFollowRecord], events: [VodFollowEvent], checking: Set<UUID>,
                     errors: [UUID: VodFollowError], availability: VodPageAvailability, now: Date) -> [VodFollowRowModel] {
        guard availability.follow else { return [] }
        let visible = visiblePending(events) { allowsEventFeature($0, availability: availability) }
        let groups = Dictionary(grouping: visible.sorted { $0.createdAt > $1.createdAt }, by: \.subscriptionID)
        var result: [VodFollowRowModel] = []
        for record in records {
            let waiting = record.isUpcoming && record.waitingForPremiere
            guard !waiting || availability.upcoming else { continue }
            let pending = record.enabled ? groups[record.id] ?? [] : []
            let group: VodFollowGroup = !record.enabled ? .paused : !pending.isEmpty ? .updated : waiting ? .waiting : .active
            let busy = record.enabled && checking.contains(record.id)
            let sub = subtitle(record, events: pending, error: errors[record.id], availability: availability, checking: busy)
            result.append(VodFollowRowModel(
                record: record, group: group, subtitleAttributed: sub.text, playEpisode: playEpisode(record, events: pending),
                eventIDs: Set(pending.map(\.id)), isChecking: busy,
                menu: menu(record, hasEvents: !pending.isEmpty, checking: busy, availability: availability), spokenValue: sub.spoken))
        }
        return result.sorted { lhs, rhs in
            if lhs.group != rhs.group { return lhs.group.rawValue < rhs.group.rawValue }
            if lhs.group == .updated, let a = groups[lhs.id]?.first, let b = groups[rhs.id]?.first, a.createdAt != b.createdAt {
                return a.createdAt > b.createdAt
            }
            if lhs.group == .waiting, lhs.record.subscribedAt != rhs.record.subscribedAt {
                return lhs.record.subscribedAt > rhs.record.subscribedAt
            }
            let order = lhs.title.localizedStandardCompare(rhs.title)
            return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
        }
    }
}

// The pop-up and the secondary click use the same sections (including disabled items).
struct VodFollowContextMenu: View {
    let sections: [[HomeMenuAnchor.MenuItem]]
    var body: some View {
        let visible = sections.filter { !$0.isEmpty }
        ForEach(visible.indices, id: \.self) { i in
            if i != 0 { Divider() }
            ForEach(visible[i].indices, id: \.self) { j in
                let item = visible[i][j]
                Button(item.title) { item.run?() }
                    .disabled(!item.isEnabled || item.run == nil)
                    .accessibilityLabel(item.title)
            }
        }
    }
}

struct VodFollowSectionHeading: View {
    let title: String
    let button: String?
    let narrow: Bool
    let add: () -> Void

    var body: some View {
        if let button {
            let pill = FlayerPillButton(title: button, symbol: "plus", style: .secondary, size: .compact, action: add)
                .accessibilityLabel(button)
            if narrow {
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    FlayerSectionHeader(title: title)
                    FlayerFlowLayout { pill }
                }
            } else {
                FlayerSectionHeader(title: title, trailing: AnyView(pill))
            }
        } else {
            Text(title).flayerFont(.groupLabel).foregroundStyle(FlayerPalette.textSecondary)
                .accessibilityAddTraits(.isHeader)
        }
    }
}

@MainActor
enum VodFollowVoice {
    static func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
}

struct VodFollowListActions {
    var open: (VodFollowRowModel, Int?) -> Void = { _, _ in }
    var perform: (VodFollowListMenuItem, VodFollowRowModel, Bool) -> Void = { _, _, _ in }
    var preferences: (VodFollowRecord) -> AnyView = { _ in AnyView(EmptyView()) }
    var addUpcoming: () -> Void = {}
    var goSearch: () -> Void = {}
    var manageSources: () -> Void = {}
    var dismissFailure: () -> Void = {}
    var reload: () -> Void = {}
    var consumedFocus: () -> Void = {}
}

enum VodFollowFocus: Hashable {
    case row(UUID), more(UUID)

    var rowID: UUID {
        switch self {
        case .row(let id), .more(let id): id
        }
    }
}

private struct VodFollowingRow: View {
    let row: VodFollowRowModel
    let compact: Bool
    let noSources: Bool
    let actions: VodFollowListActions
    let focus: FocusState<VodFollowFocus?>.Binding
    @StateObject private var anchor = HomeMenuAnchor()
    @StateObject private var showingPreferences = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private func sections(fromMore: Bool) -> [[HomeMenuAnchor.MenuItem]] {
        row.menu.map { section in
            section.map { item in
                HomeMenuAnchor.MenuItem(title: item.title, isEnabled: item != .check || !noSources) {
                    if item == .preferences {
                        // Wait until the menu tracking loop exits before opening a popover.
                        DispatchQueue.main.async { showingPreferences.value = true }
                    } else {
                        actions.perform(item, row, fromMore)
                    }
                }
            }
        }
    }
    private func showMenu(returnToMore: Bool = false) {
        anchor.popUp(sections: sections(fromMore: returnToMore), atTrailingEdge: true,
                     onCancel: returnToMore ? { focus.wrappedValue = .more(row.id) } : nil)
    }
    private var accessory: some View {
        HStack(spacing: FlayerSpace.sm) {
            if let episode = row.playEpisode {
                let label = FL("播放第 \(episode) 集")
                if compact {
                    FlayerIconButton(symbol: "play.fill", label: label, size: FlayerMetrics.rowButton) { actions.open(row, episode) }
                } else {
                    FlayerPillButton(title: label, style: .secondary, size: .compact) { actions.open(row, episode) }
                        .accessibilityLabel(label)
                }
            } else if row.group == .waiting || row.group == .paused {
                FlayerBadge(text: row.group.title, tone: row.group == .waiting ? .info : .neutral)
            }
            if !row.eventIDs.isEmpty {
                FlayerIconButton(symbol: "xmark", label: FL("忽略这条更新"), size: FlayerMetrics.rowButton) {
                    actions.perform(.ignore, row, false)
                }
            }
            FlayerIconButton(symbol: "ellipsis", label: FL("“\(verbatim: row.title)”的更多操作"), size: FlayerMetrics.rowButton) {
                showMenu(returnToMore: true)
            }
                .focused(focus, equals: .more(row.id))
                .background(HomeMenuAnchorView(anchor: anchor))
                .popover(isPresented: anchor.popoverPresentation(
                    isPresented: $showingPreferences.value,
                    hasOtherFocus: { focus.wrappedValue != nil && focus.wrappedValue != .more(row.id) },
                    restoreFocus: { focus.wrappedValue = .more(row.id) }
                )) {
                    if row.menu.joined().contains(.preferences) {
                        actions.preferences(row.record).flayerTextScaleRoot().flayerHostedRoot()
                    }
                }
                .onChange(of: row.menu) { _, items in
                    if !items.joined().contains(.preferences) { showingPreferences.value = false }
                }
        }
        .fixedSize()
    }

    var body: some View {
        HStack(spacing: 0) {
            if row.isChecking {
                VodBusySpinner().frame(width: FlayerMetrics.rowGlyph).padding(.leading, FlayerSpace.control)
            }
            // Sibling buttons, rather than buttons embedded in the row's button, keep Tab and VoiceOver independent.
            FlayerRow(title: row.title, subtitle: row.subtitle, symbol: row.isChecking ? nil : row.symbol) {
                actions.open(row, nil)
            }
            .attributedSubtitle(row.subtitleAttributed)
            .frame(minHeight: FlayerMetrics.rowHeightTwoLines)
            .help(row.subtitle)
            .accessibilityLabel(row.title)
            .accessibilityValue(row.spokenValue)
            .accessibilityHint(FL("打开这部影片的详情"))
            .focused(focus, equals: .row(row.id))
            .onKeyPress(keys: [.space, .return, .delete]) { press in
                if press.key == .delete, press.modifiers.contains(.command) {
                    actions.perform(.unsubscribe, row, false)
                } else if press.key == .space {
                    showMenu()
                } else if press.key == .return {
                    actions.open(row, nil)
                } else { return .ignored }
                return .handled
            }
            accessory
        }
        .accessibilityElement(children: .contain)
        .contextMenu { VodFollowContextMenu(sections: sections(fromMore: false)) }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: row.isChecking)
    }
}

struct VodFollowListBody: View {
    let data: VodFollowListData
    var actions = VodFollowListActions()
    var requestedFocus: VodFollowFocus?
    @FocusState private var focused: VodFollowFocus?
    @FocusState private var focusSearch: Bool
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            if let text = data.writeFailure {
                FlayerInlineNotice(text: text, actions: [.init(title: FL("知道了"), action: actions.dismissFailure)])
            }
            if data.loadFailed {
                FlayerEmptyState(symbol: "exclamationmark.triangle", title: FL("无法读取追更记录"),
                                 message: FL("追更记录无法读取，可能已损坏。"), actionTitle: FL("重试"), action: actions.reload, scale: .adaptive)
            } else if data.rows.isEmpty {
                FlayerEmptyState(symbol: "bell", title: FL("还没有追更的剧"), message: FL("在影视详情里点“追更”。有新一集时，这里和首页都会显示。"),
                                 actionTitle: FL("去搜索"), action: actions.goSearch, actionStyle: .prominent, scale: .adaptive,
                                 secondActionTitle: data.canAddUpcoming ? FL("提前追更…") : nil, secondAction: data.canAddUpcoming ? actions.addUpcoming : nil,
                                 secondActionStyle: .secondary)
                    .focused($focusSearch)
            } else {
                GeometryReader { geometry in
                    list(narrow: VodPageRules.isNarrow(width: geometry.size.width))
                }
            }
        }
        .padding(.top, FlayerSpace.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: data.rows.map(\.id)) { old, new in
            guard let focused, let i = old.firstIndex(of: focused.rowID), !new.contains(focused.rowID) else { return }
            if new.isEmpty { focusSearch = true }
            else { self.focused = .row(new[min(i, new.count - 1)]) }
        }
    }

    private func list(narrow: Bool) -> some View {
        ScrollViewReader { proxy in
            FlayerScrollView {
                VStack(alignment: .leading, spacing: FlayerSpace.xl) {
                    if data.noSources {
                        FlayerInlineNotice(text: FL("没有可用的影视源，暂时无法检查更新。"),
                                           actions: [.init(title: FL("管理源"), action: actions.manageSources)])
                    }
                    ForEach(VodFollowGroup.allCases, id: \.self) { group in
                        let members = data.rows.filter { $0.group == group }
                        if !members.isEmpty {
                            section(group, rows: members, narrow: narrow)
                        }
                    }
                    if let hours = data.intervalHours {
                        Text(VodFollowListRules.footer(hours: hours)).flayerFont(.caption)
                            .foregroundStyle(FlayerPalette.textTertiary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: FlayerMetrics.vodListMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.bottom, FlayerSpace.xl)
                .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.rows.map(\.group))
                .focusSection()
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    guard let focused, let i = data.rows.firstIndex(where: { $0.id == focused.rowID }),
                          let arrow = VodFocusMove.arrow(of: press.key),
                          let next = VodFocusMove.target(from: i, arrow: arrow, count: data.rows.count, columns: 1) else { return .ignored }
                    self.focused = .row(data.rows[next].id)
                    return .handled
                }
            }
            .onChange(of: requestedFocus, initial: true) { _, target in
                guard let target else { return }
                if data.rows.contains(where: { $0.id == target.rowID }) {
                    proxy.scrollTo(target.rowID)
                    DispatchQueue.main.async { focused = target }
                }
                actions.consumedFocus()
            }
            .onChange(of: focused) { _, target in if let target { proxy.scrollTo(target.rowID) } }
        }
    }

    private func section(_ group: VodFollowGroup, rows: [VodFollowRowModel], narrow: Bool) -> some View {
        let add = data.canAddUpcoming && group == data.rows.first?.group
        return VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            VodFollowSectionHeading(title: group.title, button: add ? FL("提前追更未开播的剧…") : nil,
                                    narrow: narrow, add: actions.addUpcoming)
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    if row.id != rows.first?.id { Divider() }
                    VodFollowingRow(row: row, compact: narrow, noSources: data.noSources, actions: actions, focus: $focused)
                        .id(row.id).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
            }
        }
    }
}

struct VodUnsubscribeConfirmation: View {
    let title: String
    var finish: (Bool?) -> Void = { _ in }
    var body: some View {
        VodUnfollowDialogContent(name: title, onCancel: { finish(nil) }, onConfirm: { finish(true) })
    }
}

@MainActor @Observable final class VodFollowFocusRequest {
    var target: VodFollowFocus?
    var id: UUID? {
        get { target?.rowID }
        set { target = newValue.map(VodFollowFocus.row) }
    }
    static func current(_ session: FlayerSession) -> VodFollowFocusRequest {
        let key = FlayerSessionSlotKey<VodFollowFocusRequest>("vod-follow.requestedFocus")
        return session.slots.value(for: key, orInsert: { VodFollowFocusRequest() })
    }
}

struct VodFollowListLive: View {
    let session: FlayerSession
    @StateObject private var failure = FlayerLocal<String?>(nil)
    @StateObject private var retry = FlayerLocal(0)
    @StateObject private var manager = FlayerLocal(false)
    @StateObject private var presentingSheet = FlayerLocal(false)
    private var availability: VodPageAvailability {
        VodPageAvailability((session.attachedPreferences ?? FlayerPreferencesStore.shared).value)
    }

    var body: some View {
        if availability.follow {
            let request = VodFollowFocusRequest.current(session)
            let data = Self.snapshot(discovery: session.vod.discovery, availability: availability,
                                     noSources: session.vod.enabledSources.isEmpty, failure: failure.value, retry: retry.value)
            VodFollowListBody(data: data, actions: actions(request), requestedFocus: request.target)
                .sheet(isPresented: $manager.value) {
                    VodSourceManagerSheet(session: session, focusAddress: false) { manager.value = false }
                }
                .onDisappear {
                    request.id = nil
                    manager.value = false
                    failure.value = nil
                }
        }
    }

    static func snapshot(discovery: VodDiscoveryCenter, availability: VodPageAvailability, noSources: Bool,
                         failure: String? = nil, retry: Int = 0) -> VodFollowListData {
        guard availability.follow else { return .init() }
        _ = discovery.revision
        do {
            let rows = VodFollowListRules.rows(records: try discovery.list(), events: try discovery.pendingEvents(),
                                               checking: discovery.checkingIDs, errors: discovery.lastCheckErrors,
                                               availability: availability, now: Date())
            return .init(rows: rows, intervalHours: try discovery.checkIntervalHours(), noSources: noSources,
                         writeFailure: failure, canAddUpcoming: availability.upcoming)
        } catch VodFollowError.disabled {
            return .init()
        } catch {
            return .init(loadFailed: true)
        }
    }

    private func actions(_ request: VodFollowFocusRequest) -> VodFollowListActions {
        VodFollowListActions(open: { row, episode in
            Task { @MainActor in
                guard current(row) else { return }
                if let episode {
                    session.playFollowedEpisode(subscriptionID: row.id, episode: episode, acknowledging: row.eventIDs)
                } else {
                    await VodFollowPlayback.open(row.record, episode: nil, acknowledging: [], session: session)
                }
            }
        }, perform: { command, row, fromMore in
            Task { @MainActor in await perform(command, row, fromMore: fromMore) }
        }, preferences: { record in
            AnyView(VodFollowPreferencesPopover(record: record, session: session))
        }, addUpcoming: {
            guard !presentingSheet.value else { return }
            presentingSheet.value = true
            Task { @MainActor in
                defer { presentingSheet.value = false }
                _ = await VodUpcomingDialog.present(session: session)
            }
        }, goSearch: {
            guard availability.follow else { return }
            session.ui.vodPageMode = .search
            DispatchQueue.main.async { if session.ui.vodPageMode == .search { session.ui.vodSearchFocus += 1 } }
        }, manageSources: { if availability.follow { manager.value = true } },
           dismissFailure: { failure.value = nil }, reload: { retry.value &+= 1 }, consumedFocus: { request.id = nil })
    }

    private func current(_ row: VodFollowRowModel) -> Bool {
        guard availability.follow, availability.upcoming || !row.record.isUpcoming || !row.record.waitingForPremiere else { return false }
        return (try? session.vod.discovery.list().contains { $0.id == row.id }) == true
    }

    func perform(_ item: VodFollowListMenuItem, _ row: VodFollowRowModel, fromMore: Bool = false) async {
        guard current(row) else { return }
        let discovery = session.vod.discovery
        do {
            switch item {
            case .stopCheck:
                discovery.cancelCheck(row.id)
            case .check:
                guard !session.vod.enabledSources.isEmpty else { return }
                _ = try await discovery.checkNow(row.id)
            case .markWatched(let n):
                try VodFollowListRules.markWatched(n, row: row, in: discovery, availability: availability)
            case .ignore:
                _ = try VodFollowListRules.acknowledgeVisible(row.eventIDs, in: discovery) {
                    VodFollowListRules.allowsEventFeature($0, availability: availability)
                }
            case .search:
                session.ui.vodPageMode = .search
                session.vod.query = row.title
                _ = session.vod.search(row.title)
            case .pause, .resume:
                try discovery.setSubscriptionEnabled(row.id, item == .resume)
            case .unsubscribe:
                guard !presentingSheet.value else { return }
                presentingSheet.value = true
                let answer: Bool? = await FlayerDialog.run(window: session.window) { finish in
                    VodUnsubscribeConfirmation(title: row.title, finish: finish)
                }
                presentingSheet.value = false
                guard answer == true else {
                    if fromMore, current(row) { VodFollowFocusRequest.current(session).target = .more(row.id) }
                    return
                }
                guard current(row) else { return }
                let before = Self.snapshot(discovery: discovery, availability: availability, noSources: false).rows
                try discovery.unsubscribe(row.id)
                if let i = before.firstIndex(where: { $0.id == row.id }), before.count > 1 {
                    VodFollowFocusRequest.current(session).id = before[i + 1 < before.count ? i + 1 : i - 1].id
                }
                VodFollowVoice.announce(FL("已取消追更“\(verbatim: row.title)”"))
            case .preferences: break // The anchor presents the popover.
            }
        } catch let reason as VodFollowError {
            guard availability.follow else { return }
            if reason == .stale { retry.value &+= 1 }
            else if item != .check || discovery.lastCheckErrors[row.id] == nil {
                failure.value = VodFollowListRules.message(for: reason)
            }
        } catch is CancellationError { return }
        catch { failure.value = VodFollowListRules.message(for: .storage) }
    }
}
