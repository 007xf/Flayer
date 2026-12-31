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

    /// Resolve semantic emphasis at display time so changing the user's text scale doesn't require reloading records.
    func displaySubtitle(textScale: CGFloat) -> AttributedString {
        var displayed = subtitleAttributed
        for run in subtitleAttributed.runs where run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
            displayed[run.range].inlinePresentationIntent = nil
            displayed[run.range].font = FlayerTextStyle.cardCaption.font(scale: textScale).weight(.semibold)
        }
        return displayed
    }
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
        func append(_ strings: [String], color: Color?, emphasized: Bool = false) {
            guard !strings.isEmpty else { return }
            if !result.characters.isEmpty { result += AttributedString(separator) }
            var section = AttributedString(strings.joined(separator: separator))
            if let color { section.foregroundColor = color }
            if emphasized { section.inlinePresentationIntent = .stronglyEmphasized }
            result += section
        }
        append(news, color: FlayerPalette.Surface.text, emphasized: true)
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
    /// The poster of a series for the window's ground: a follow record has none of its own. nil when none is kept here.
    var picture: (VodFollowRecord) -> VodFollowPicture? = { _ in nil }
}

/// A poster that is kept on this Mac. `key` changes with the poster it stands for.
struct VodFollowPicture {
    let key: String
    /// In memory already.
    var held: NSImage?
    var load: @MainActor () async -> NSImage? = { nil }
}

/// How the text of the rows is laid out: the name, and beside it (under it where there is no room) what happened.
struct VodFollowColumns: Equatable {
    var title: CGFloat
    var stacked: Bool

    /// `available`: the row without its buttons. A name takes what the longest one needs, as long as what happened keeps its room. Pure.
    static func fit(titles: [String], available: CGFloat, textScale: CGFloat) -> Self {
        let scale = max(textScale, 1), least = RoomMetrics.rowTitleWidthNarrow * scale, facts = FlayerMetrics.vodFollowFactsWidth * scale
        guard available >= least + facts else { return Self(title: available, stacked: true) }
        let font = FlayerFit.nsFont(.roomFolder, scale: textScale)
        let longest = (titles.map { FlayerFit.textWidth($0, font: font) }.max() ?? 0).rounded(.up) + RoomMetrics.rowColumnGap
        return Self(title: min(max(longest, RoomMetrics.rowTitleWidth * scale), available - facts), stacked: false)
    }

    /// How wide the lines are in a room page: they end before the place where a film without a still stands as a sharp poster.
    static func lineWidth(in frame: RoomLayout.Frame) -> CGFloat {
        let poster = RoomGroundMaker.posterFrame(RoomGeometry(size: frame.size, contentX: frame.contentX))
        let free = poster.map { $0.minX - frame.lead - FlayerSpace.xl } ?? frame.innerWidth
        return min(frame.innerWidth, free, FlayerMetrics.vodListMaxWidth)
    }
}

/// Where the rows are, for a row that the keyboard reaches outside the window. Nothing is drawn from it.
private final class VodFollowPlaces: ObservableObject { var rects: [UUID: CGRect] = [:] }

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
    let columns: VodFollowColumns
    let noSources: Bool
    /// The light stands on this row, and its film on the ground.
    let isCurrent: Bool
    let actions: VodFollowListActions
    let focus: FocusState<VodFollowFocus?>.Binding
    let rest: () -> Void
    let leave: () -> Void
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @StateObject private var anchor = HomeMenuAnchor()
    @StateObject private var showingPreferences = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerTextScale) private var textScale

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
                Group {
                    if compact {
                        FlayerIconButton(symbol: "play.fill", label: label, size: FlayerMetrics.rowButton) { actions.open(row, episode) }
                    } else {
                        FlayerPillButton(title: label, style: .secondary, size: .compact) { actions.open(row, episode) }
                            .accessibilityLabel(label)
                    }
                }
                .flayerLayoutProbe("vod.follow.play.\(row.id)")
            }
            if !row.eventIDs.isEmpty {
                FlayerIconButton(symbol: "xmark", label: FL("忽略这条更新"), size: FlayerMetrics.rowButton) {
                    actions.perform(.ignore, row, false)
                }
                .flayerLayoutProbe("vod.follow.dismiss.\(row.id)")
            } else {
                Color.clear.frame(width: FlayerMetrics.rowButton, height: FlayerMetrics.rowButton)
                    .accessibilityHidden(true).allowsHitTesting(false)
                    .flayerLayoutProbe("vod.follow.slot.\(row.id)")
            }
            FlayerIconButton(symbol: "ellipsis", label: FL("“\(verbatim: row.title)”的更多操作"), size: FlayerMetrics.rowButton) {
                showMenu(returnToMore: true)
            }
                .focused(focus, equals: .more(row.id))
                .background(HomeMenuAnchorView(anchor: anchor))
                .roomPopover(isPresented: $showingPreferences.value)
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
        .flayerLayoutProbe("vod.follow.accessory.\(row.id)")
    }

    private var name: some View {
        Text(FlayerDisplayText.sanitized(row.title)).flayerFont(.roomFolder)
            .foregroundStyle(row.record.enabled ? FlayerPalette.textPrimary : FlayerPalette.textSecondary)
            .lineLimit(1).truncationMode(.middle)
    }

    private func facts(lines: Int) -> some View {
        HStack(spacing: FlayerSpace.gap) {
            if row.isChecking { VodBusySpinner() }
            Text(row.displaySubtitle(textScale: textScale)).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary)
                .lineLimit(lines).truncationMode(.tail).fixedSize(horizontal: false, vertical: lines > 1)
        }
    }

    var body: some View {
        let lit = !isCurrent && (hoverOverride ?? hovering.value)
        HStack(spacing: FlayerSpace.md) {
            // Sibling buttons, rather than buttons embedded in the row's button, keep Tab and VoiceOver independent.
            Button { actions.open(row, nil) } label: {
                Group {
                    if columns.stacked {
                        VStack(alignment: .leading, spacing: FlayerSpace.xs) { name; facts(lines: 2) }.padding(.vertical, FlayerSpace.sm)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            name.padding(.trailing, RoomMetrics.rowColumnGap).frame(width: columns.title, alignment: .leading)
                            facts(lines: 1).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.leading, RoomMetrics.beamLead)
                .frame(maxWidth: .infinity, minHeight: RoomMetrics.folderHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
            .help(row.subtitle)
            .accessibilityLabel(row.title)
            .accessibilityValue(row.spokenValue)
            .accessibilityHint(FL("打开这部影片的详情"))
            // One stop of the keyboard whether or not the system's keyboard navigation reaches buttons.
            .focusable(false)
            .focusable()
            .focused(focus, equals: .row(row.id))
            .focusEffectDisabled()
            .onKeyPress(keys: KeyEquivalent.backspaces.union([.space, .return]), phases: .down) { press in
                if KeyEquivalent.backspaces.contains(press.key), press.modifiers.contains(.command) {
                    actions.perform(.unsubscribe, row, false)
                } else if press.key == .space {
                    showMenu()
                } else if press.key == .return {
                    actions.open(row, nil)
                } else { return .ignored }
                return .handled
            }
            .overlay { FlayerFocusRing(shape: .rounded(RoomMetrics.beamRadius), isFocused: focus.wrappedValue == .row(row.id)) }
            .flayerLayoutProbe("vod.follow.row.\(row.id)")
            accessory
        }
        .background {
            RoomBeam(strength: isCurrent ? 1 : RoomPalette.hoverBeam).opacity(isCurrent || lit ? 1 : 0)
                .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: lit)
                .animation(FlayerMotion.optional(FlayerMotion.beam, reduceMotion: reduceMotion), value: isCurrent)
        }
        .onHover { inside in
            hovering.value = inside
            if inside { rest() } else { leave() }
        }
        .accessibilityElement(children: .contain)
        .contextMenu { VodFollowContextMenu(sections: sections(fromMore: false)) }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: row.isChecking)
    }
}

/// 追更: one big line for each series, in its groups; the film of the line the light rests on is on the ground. In a room page the lines
/// scroll with the page, under its words; elsewhere the list scrolls itself.
struct VodFollowListBody: View {
    let data: VodFollowListData
    var actions = VodFollowListActions()
    var requestedFocus: VodFollowFocus?
    @FocusState private var focused: VodFollowFocus?
    @FocusState private var focusSearch: Bool
    @StateObject private var chosen = FlayerLocal<UUID?>(nil)
    @StateObject private var dwell = RoomDwell()
    @StateObject private var places = VodFollowPlaces()
    @StateObject private var loaded = FlayerLocal<(key: String, image: NSImage?)?>(nil)
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.roomFrame) private var frame
    @Environment(\.homeWallScroll) private var pageScroll
    @Environment(\.vodEmptyAreaHeight) private var emptyAreaHeight
    @Environment(\.vodPageCovered) private var covered

    /// The line the light stands on: the one it last rested on while it is there, else the first.
    static func current(_ chosen: UUID?, in rows: [VodFollowRowModel]) -> VodFollowRowModel? { rows.first { $0.id == chosen } ?? rows.first }

    /// A series without a picture has a plain ground: another film's would say something untrue about it.
    private var subject: RoomSubject? {
        guard frame != nil, !covered, let row = Self.current(chosen.value, in: data.rows) else { return nil }
        let id = "vod.follow.\(row.id)"
        guard let picture = actions.picture(row.record) else { return RoomSubject(id: id, source: .none) }
        if let held = picture.held { return RoomSubject(id: id, source: .pictures(still: nil, poster: held)) }
        // Until it is read the film before it stays on the ground.
        guard let loaded = loaded.value, loaded.key == picture.key else { return nil }
        return RoomSubject(id: id, source: loaded.image.map { .pictures(still: nil, poster: $0) } ?? .none)
    }

    /// What has to be read for the line the light stands on.
    private var wanted: VodFollowPicture? {
        guard frame != nil, let row = Self.current(chosen.value, in: data.rows), let picture = actions.picture(row.record), picture.held == nil else { return nil }
        return picture
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            if let text = data.writeFailure {
                FlayerInlineNotice(text: text, actions: [.init(title: FL("知道了"), action: actions.dismissFailure)])
            }
            if data.loadFailed {
                FlayerEmptyState(symbol: "exclamationmark.triangle", title: FL("无法读取追更记录"),
                                 message: FL("追更记录无法读取，可能已损坏。"), actionTitle: FL("重试"), action: actions.reload, scale: .adaptive)
                    .frame(height: frame == nil ? nil : emptyAreaHeight)
            } else if data.rows.isEmpty {
                FlayerEmptyState(symbol: "bell", title: FL("还没有追更的剧"), message: FL("在影视详情里点“追更”。有新一集时，这里和首页都会显示。"),
                                 actionTitle: FL("去搜索"), action: actions.goSearch, actionStyle: .prominent, scale: .adaptive,
                                 secondActionTitle: data.canAddUpcoming ? FL("提前追更…") : nil, secondAction: data.canAddUpcoming ? actions.addUpcoming : nil,
                                 secondActionStyle: .secondary)
                    .focused($focusSearch)
                    .frame(height: frame == nil ? nil : emptyAreaHeight)
            } else if let frame {
                list(width: frame.innerWidth, reveal: { id in
                    guard let pageScroll, let rect = places.rects[id],
                          let anchor = RoomRowRest.anchor(for: rect, viewport: pageScroll.viewportHeight) else { return }
                    pageScroll.scrollTo(id.uuidString, anchor)
                })
            } else {
                GeometryReader { geometry in
                    ScrollViewReader { proxy in
                        FlayerScrollView { list(width: geometry.size.width, reveal: { proxy.scrollTo($0.uuidString) }) }
                    }
                }
            }
        }
        .roomSubject(subject)
        .task(id: wanted?.key) {
            guard let wanted else { return }
            let image = await wanted.load()
            if !Task.isCancelled { loaded.value = (wanted.key, image) }
        }
        .onDisappear { dwell.cancel() }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: data.rows.map(\.id)) { old, new in
            guard let focused, let i = old.firstIndex(of: focused.rowID), !new.contains(focused.rowID) else { return }
            if new.isEmpty { focusSearch = true }
            else { self.focused = .row(new[min(i, new.count - 1)]) }
        }
    }

    private func list(width: CGFloat, reveal: @escaping (UUID) -> Void) -> some View {
        let narrow = VodPageRules.isNarrow(width: width)
        // The names stand on the page's margin; the band of light begins before it.
        let inset = frame == nil ? 0 : RoomMetrics.beamLead
        let line = (frame.map(VodFollowColumns.lineWidth) ?? min(width, FlayerMetrics.vodListMaxWidth)) + inset
        let columns = VodFollowColumns.fit(titles: data.rows.map(\.title), available: line - RoomMetrics.beamLead - FlayerSpace.md
                                               - (narrow ? 3 * FlayerMetrics.rowButton + 2 * FlayerSpace.sm : FlayerMetrics.vodFollowAccessoryWidth * max(textScale, 1)),
                                           textScale: textScale)
        return VStack(alignment: .leading, spacing: RoomMetrics.rowGroupGap) {
            if data.noSources {
                FlayerInlineNotice(text: FL("没有可用的影视源，暂时无法检查更新。"),
                                   actions: [.init(title: FL("管理源"), action: actions.manageSources)])
                    .padding(.leading, inset)
            }
            ForEach(VodFollowGroup.allCases, id: \.self) { group in
                let members = data.rows.filter { $0.group == group }
                if !members.isEmpty { section(group, rows: members, narrow: narrow, columns: columns) }
            }
            if let hours = data.intervalHours {
                Text(VodFollowListRules.footer(hours: hours)).flayerFont(.caption)
                    .foregroundStyle(FlayerPalette.textTertiary).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, FlayerSpace.md)
                    .padding(.leading, inset)
            }
        }
        .frame(maxWidth: line, alignment: .leading)
        .padding(.leading, -inset)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(.bottom, frame == nil ? FlayerSpace.xl : FlayerMetrics.homeBottomInset)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.rows.map(\.group))
        .focusSection()
        .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
            guard let focused, let i = data.rows.firstIndex(where: { $0.id == focused.rowID }),
                  let arrow = VodFocusMove.arrow(of: press.key),
                  let next = VodFocusMove.target(from: i, arrow: arrow, count: data.rows.count, columns: 1) else { return .ignored }
            self.focused = .row(data.rows[next].id)
            return .handled
        }
        .onChange(of: requestedFocus, initial: true) { _, target in
            guard let target else { return }
            if data.rows.contains(where: { $0.id == target.rowID }) {
                // The rows have to be laid out before one of them can be brought into the window.
                DispatchQueue.main.async { focused = target; reveal(target.rowID) }
            }
            actions.consumedFocus()
        }
        .onChange(of: focused) { old, target in
            if let old, old.rowID != target?.rowID { dwell.leave(old.rowID) }
            guard let target else { return }
            rest(on: target.rowID)
            reveal(target.rowID)
        }
    }

    private func rest(on id: UUID) {
        guard frame != nil, id != Self.current(chosen.value, in: data.rows)?.id else { return }
        dwell.rest(on: id) { chosen.value = id }
    }

    private func groupTitle(_ group: VodFollowGroup) -> some View {
        Text(group.title).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary)
            .accessibilityAddTraits(.isHeader)
    }

    private var addButton: some View {
        FlayerPillButton(title: FL("提前追更未开播的剧…"), symbol: "plus", style: .ghost, size: .compact, action: actions.addUpcoming)
            .flayerLayoutProbe("vod.follow.add")
    }

    private func section(_ group: VodFollowGroup, rows: [VodFollowRowModel], narrow: Bool, columns: VodFollowColumns) -> some View {
        let add = data.canAddUpcoming && group == data.rows.first?.group
        let current = frame == nil ? nil : Self.current(chosen.value, in: data.rows)?.id
        return VStack(alignment: .leading, spacing: 0) {
            // A long language in a narrow window: the button goes under the title instead of losing its words.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: FlayerSpace.md) {
                    groupTitle(group)
                    Spacer(minLength: 0)
                    if add { addButton }
                }
                VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                    groupTitle(group)
                    if add { addButton.environment(\.flayerGhostPillAlignsText, true) }
                }
                .padding(.vertical, FlayerSpace.xs)
            }
            .frame(minHeight: RoomMetrics.rowGroupHead)
            .padding(.leading, RoomMetrics.beamLead)
            .flayerLayoutProbe("vod.follow.group.\(group)")
            ForEach(rows) { row in
                VodFollowingRow(row: row, compact: narrow, columns: columns, noSources: data.noSources, isCurrent: row.id == current,
                                actions: actions, focus: $focused, rest: { rest(on: row.id) }, leave: { dwell.leave(row.id) })
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(HomeWallGeometry.space)) }, action: { places.rects[row.id] = $0 })
                    .id(row.id.uuidString).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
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
    /// The line whose run opened a detail, and the title of that detail (`VodTitle.id`): closing it leads back to the line. A detail that was opened in
    /// another way does not.
    @ObservationIgnored var opened: (row: UUID, id: String)?
    /// The detail of `closed` has gone, and that of `shown` is there. The line to go back to, once. Whatever other detail comes or goes ends
    /// the way back, so that it is not taken by the same title on a later visit.
    func takeOpened(closed: String?, shown: String?) -> UUID? {
        guard let opened, opened.id != shown else { return nil }
        self.opened = nil
        return shown == nil && opened.id == closed ? opened.row : nil
    }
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
                .onDisappear {
                    request.id = nil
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
                    _ = await VodFollowPlayback.open(row.record, episode: nil, acknowledging: [], session: session,
                                                     opens: { request.opened = (row.id, $0.id) })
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
        }, manageSources: {
            guard availability.follow, !presentingSheet.value else { return }
            presentingSheet.value = true
            Task { @MainActor in
                defer { presentingSheet.value = false }
                await VodSourceManagerSheet.open(session: session, focusAddress: false, window: session.window)
            }
        },
           dismissFailure: { failure.value = nil }, reload: { retry.value &+= 1 }, consumedFocus: { request.id = nil },
           picture: { Self.picture(for: $0, among: session.home.model.model.allTitles, posters: session.home.posters) })
    }

    /// A series that was watched here is a title of the home page too, and its poster may be kept already. Only what is kept is shown:
    /// nothing is matched or fetched because the light rests on a line.
    static func picture(for record: VodFollowRecord, among titles: [HomeTitle], posters: FlayerPosterStore) -> VodFollowPicture? {
        guard let title = title(for: record, among: titles) else { return nil }
        let width = RoomPictureProvider.posterPixels
        return VodFollowPicture(key: title.key, held: posters.cachedUpdate(for: title, pixelWidth: width)?.image) {
            await posters.storedImage(for: title, pixelWidth: width)
        }
    }

    /// The watched series that a record follows. A film of the same name is another title.
    static func title(for record: VodFollowRecord, among titles: [HomeTitle]) -> HomeTitle? {
        let year = record.resolvedYear ?? record.year
        return titles.first { $0.kind != .film && $0.displayTitle == record.title && ($0.year == nil || year == nil || $0.year == year) }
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
