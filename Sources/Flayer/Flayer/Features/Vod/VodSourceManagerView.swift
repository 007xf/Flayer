import AppKit
import SwiftUI
import UniformTypeIdentifiers

// The source manager (UI spec 1.5): one view that two hosts use. It outputs the sections of a grouped form (the list of sources and the
// add section) and brings no form of its own: the sheet wraps it in `UtilityPanelPage`, the settings page puts it into its own form.

/// What the sections ask of whoever hosts them.
struct VodSourceManagerActions {
    var setEnabled: (UUID, Bool) -> Void = { _, _ in }
    var perform: (VodSourceAction, VodSourceRow) -> Void = { _, _ in }
    var testAll: () -> Void = {}
    var add: () -> Void = {}
    /// A drag of rows in the list (`ForEach.onMove`): the same reorder the `…` menu's moves make.
    var move: (IndexSet, Int) -> Void = { _, _ in }
    /// 重置所有网络设置… of the banner.
    var resetPolicies: () -> Void = {}
    /// 导入 TVBox 配置… and 导出影视源…
    var importConfig: () -> Void = {}
    var export: () -> Void = {}
    /// 添加订阅…
    var addFeed: () -> Void = {}
    var refreshFeed: (UUID) -> Void = { _ in }
    /// Sets the interval of a subscription; returns the text of a refusal, nil when it was taken.
    var setFeedInterval: (UUID, Int) -> String? = { _, _ in nil }
    var unsubscribe: (UUID) -> Void = { _ in }
    /// 查看详情… of a result row.
    var showFeedResult: (UUID) -> Void = { _ in }
    /// 修改间隔… opens the pop-over of that subscription.
    var openInterval: (UUID) -> Void = { _ in }

    func performFeed(_ action: VodFeedAction, _ row: VodSourceFeedRow) {
        switch action {
        case .refresh: refreshFeed(row.id)
        case .interval: openInterval(row.id)
        case .unsubscribe: unsubscribe(row.id)
        }
    }
}

/// What the manager remembers while its list is not on the screen (the main window's sheet shows a sub-page in its place) and between
/// two redraws: the add section's draft, the open 已隐藏 list, the result rows, the open sub-page.
@MainActor
final class VodSourceManagerState: ObservableObject {
    @Published var draft = VodSourceDraft.empty
    @Published var hiddenExpanded = false
    @Published var errors: [UUID: String] = [:]
    @Published var policiesError: String?
    @Published var refreshing: Set<UUID> = []
    @Published var feedNotes: [UUID: VodFeedNote] = [:]
    @Published var exportNote: VodExportNote?
    @Published var intervalFeed: UUID?
    @Published var subpage: VodSourceSubpage?
    /// The control that opened the sub-page: the focus goes back to it when the page closes.
    @Published var returnTarget: VodSourceFocusTarget?
    /// Incremented when a synchronous modal alert finishes and wants focus restored immediately.
    @Published var focusRestoreSerial = 0
    /// The window the manager is in, for the save and open panels.
    let window = FlayerDialogWindowHolder()
    let returnGate = VodSourceReturnGate()

    init(subpage: VodSourceSubpage? = nil) { self.subpage = subpage }

    func requestImmediateFocus(_ target: VodSourceFocusTarget) {
        returnTarget = target
        focusRestoreSerial &+= 1
    }
}

/// A control of the manager the keyboard focus can be on or come back to.
enum VodSourceFocusTarget: Hashable {
    case firstSource, address, name
    case importButton, addFeed
    /// The `…` of a source row.
    case more(UUID)
    /// The `…` of a source-feed subscription row.
    case feedMore(UUID)
}

/// The clock of the texts that count time ("23小时后重试"): a given date in a picture or idle row, else the real one once a minute,
/// keeping a single `TimelineView` structure so SwiftUI identity never resets when state transitions.
struct VodMinuteClock<Content: View>: View {
    var now: Date?
    @ViewBuilder let content: (Date) -> Content

    var schedule: VodMinuteClockSchedule {
        now.map(VodMinuteClockSchedule.init(fixed:)) ?? VodMinuteClockSchedule(everyMinute: true)
    }

    var body: some View {
        TimelineView(schedule) { context in content(context.date) }
    }
}

/// The right end of a source row: its switch, or the mark of a hidden source. Both row kinds reserve the same slot.
struct VodSourceMarker<Control: View>: View {
    let hidden: Bool
    var width = FlayerMetrics.vodSourceMarkerWidth
    @ViewBuilder let control: () -> Control

    var body: some View {
        Group {
            if hidden {
                Image(systemName: "eye.slash")
                    .font(.flayerGlyph(FlayerGlyph.md))
                    .foregroundStyle(FlayerPalette.textTertiary)
                    .accessibilityHidden(true)
            } else {
                control()
            }
        }
        .frame(width: width, alignment: .trailing)
    }
}

/// What a dragged row carries: a property list with a key of its own, so that a row takes only another row. It is no text: the identifier
/// could otherwise be dropped into the address field or into another application. (A type of the application's own would have to be
/// declared in its Info.plist; without that a drop arrives empty.)
struct VodSourceRowToken: Codable, Equatable, Transferable {
    let id: UUID

    private enum CodingKeys: String, CodingKey { case id = "app.flayer.vod-source-row" }

    static let type = UTType.binaryPropertyList

    static func encoder() -> PropertyListEncoder {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return encoder
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: type, encoder: encoder(), decoder: PropertyListDecoder())
    }
}

/// The row of a source in the settings' form, drawn as the form of the room draws it: the end of the row keeps its width and the name
/// gives way. The form's own style puts the whole end under a long name.
private struct VodSourceRowContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: FlayerSpace.md) {
            configuration.label.frame(maxWidth: .infinity, alignment: .leading)
            configuration.content.fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct VodSourceRowLayout: ViewModifier {
    let inRoom: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if inRoom { content } else { content.labeledContentStyle(VodSourceRowContentStyle()) }
    }
}

/// A row that is dragged onto another one takes its place. The system form does this by itself (`onMove`); the form of the room is a plain
/// column and does not.
struct VodSourceRowDrag: ViewModifier {
    let id: UUID
    let isOn: Bool
    let drop: (UUID) -> Bool

    /// What the row hands to a drag.
    static func carried(by id: UUID) -> some Transferable { VodSourceRowToken(id: id) }

    @StateObject private var targeted = FlayerLocal(false)

    @ViewBuilder func body(content: Content) -> some View {
        if isOn {
            content
                .contentShape(Rectangle())
                .background { if targeted.value { RoomBeam(strength: RoomPalette.hoverBeam).padding(.horizontal, -RoomMetrics.beamLead) } }
                .draggable(Self.carried(by: id))
                .dropDestination(for: VodSourceRowToken.self) { values, _ in values.first.map { drop($0.id) } ?? false }
                    isTargeted: { targeted.value = $0 }
        } else {
            content
        }
    }
}

/// 只有全空的草稿让回车落到“完成”；无效但仍在编辑的草稿归文本框。
enum VodSourcePanelReturn {
    case add, edit, done

    @MainActor init(_ draft: VodSourceDraft) {
        if VodSourceManagerRules.canAdd(draft) {
            self = .add
        } else {
            self = draft.address.isEmpty && draft.name.isEmpty ? .done : .edit
        }
    }

    @MainActor func button(_ item: Self, action: @escaping () -> Void) -> SettingsButton {
        SettingsButton(item == .add ? FL("添加") : FL("完成"), prominent: true, isDefault: item == self, action: action)
    }
}

/// 文本框和默认按钮可能收到同一次回车；先占用事件，写入草稿之后也不能再次响应。
@MainActor
final class VodSourceReturnGate {
    private weak var claimedReturn: NSEvent?
    private let currentEvent: @MainActor () -> NSEvent?
    private let composing: @MainActor () -> Bool

    convenience init() {
        self.init(currentEvent: { NSApp?.currentEvent }, composing: { FlayerInputOwnership.composingForCurrentEvent })
    }

    init(currentEvent: @escaping @MainActor () -> NSEvent?, composing: @escaping @MainActor () -> Bool) {
        self.currentEvent = currentEvent
        self.composing = composing
    }

    var returnEvent: NSEvent? {
        guard let event = currentEvent(), event.type == .keyDown,
              event.keyCode == 36 || event.keyCode == 76 else { return nil } // Return / numeric Enter
        return event
    }

    func claim() -> Bool {
        guard !composing() else { return false }
        guard let event = returnEvent else { return true }
        guard !event.isARepeat, claimedReturn !== event else { return false }
        claimedReturn = event
        return true
    }
}

private struct VodFlexibleHealthBadgeKey: LayoutValueKey {
    static let defaultValue = false
}

/// Give the host its own line before wrapping badges. The success rate is indivisible; only the
/// other health marks may elide their text if wider than an entire line.
struct VodSourceDetailLayout: Layout {
    static var hostTruncation: Text.TruncationMode { .tail }

    static func frames(_ sizes: [CGSize], available: CGFloat, flexibleBadges: Set<Int> = []) -> [CGRect] {
        guard let host = sizes.first else { return [] }
        let gap = FlayerSpace.sm
        let badges = sizes.dropFirst().map(\.width)
        let inline = badges.reduce(host.width) { $0 + gap + $1 } <= available
        var lines = [0..<(inline ? sizes.count : 1)]
        if !inline {
            lines += FlayerFlowLayout.breakLines(widths: badges, available: available, spacing: gap)
                .map { ($0.lowerBound + 1)..<($0.upperBound + 1) }
        }

        var frames: [CGRect] = []
        var y: CGFloat = 0
        for line in lines {
            let height = sizes[line].map(\.height).max() ?? 0
            var x: CGFloat = 0
            for index in line {
                var size = sizes[index]
                if index == 0 || flexibleBadges.contains(index) { size.width = min(size.width, max(0, available)) }
                frames.append(CGRect(origin: CGPoint(x: x, y: y + (height - size.height) / 2), size: size))
                x += size.width + gap
            }
            y += height + FlayerSpace.xxs
        }
        return frames
    }

    private func frames(for subviews: Subviews, width: CGFloat) -> [CGRect] {
        Self.frames(subviews.map { $0.sizeThatFits(.unspecified) }, available: width,
                    flexibleBadges: Set(subviews.indices.filter { subviews[$0][VodFlexibleHealthBadgeKey.self] }))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(for: subviews, width: proposal.width ?? .infinity)
        // Even a minimum-width probe still reserves indivisible badges.
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = frames(for: subviews, width: bounds.width)
        for (view, frame) in zip(subviews, frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

/// Measure the real notice at the space left by the button. Its padding is counted just once
/// in the two-line limit. On a narrow card the notice gets the whole first row instead.
private struct VodSourceBannerLayout: Layout {
    private func frames(_ subviews: Subviews, width: CGFloat?) -> (notice: CGRect, button: CGRect) {
        let single = subviews[0].sizeThatFits(.unspecified)
        let button = subviews[1].sizeThatFits(.unspecified)
        let ideal = single.width + FlayerSpace.md + button.width
        let available = max(button.width, width.flatMap { $0.isFinite ? $0 : nil } ?? ideal)
        let beside = available - FlayerSpace.md - button.width
        let limit = 2 * (single.height - FlayerMetrics.noticePaddingVertical) + FlayerSpace.xxs
        let height = subviews[0].sizeThatFits(.init(width: max(0, beside), height: nil)).height
        if beside > 0 && height <= limit {
            let middle = max(height, button.height) / 2
            return (CGRect(x: 0, y: middle - height / 2, width: beside, height: height),
                    CGRect(x: available - button.width, y: middle - button.height / 2, width: button.width, height: button.height))
        }
        let full = subviews[0].sizeThatFits(.init(width: available, height: nil)).height
        return (CGRect(x: 0, y: 0, width: available, height: full),
                CGRect(x: available - button.width, y: full + FlayerSpace.sm, width: button.width, height: button.height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let row = frames(subviews, width: proposal.width)
        return row.notice.union(row.button).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let row = frames(subviews, width: bounds.width)
        for (view, frame) in zip(subviews, [row.notice, row.button]) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

/// The list section and the add section, drawn from plain values. Every rule is in `VodSourceManagerRules`.
struct VodSourceManagerSections: View {
    let rows: [VodSourceRow]
    /// The sources the adult filter hides (drawn only while the 已隐藏 row is open).
    var hiddenRows: [VodSourceRow] = []
    var features = VodSourceManagerFeatures(vodEnabled: true)
    var hiddenExpanded: Binding<Bool> = .constant(false)
    /// What a failed 重置所有网络设置… says, under the banner.
    var policiesError: String? = nil
    @Binding var draft: VodSourceDraft
    var initialFocus: VodSourceManagerFocus? = nil
    /// The clock of the pictures; nil reads the real one.
    var now: Date? = nil
    var exportNote: VodExportNote? = nil
    var feeds: [VodSourceFeedRow] = []
    var intervalFeed: Binding<UUID?> = .constant(nil)
    /// The settings window's own sheet (spec 1.3): the open sub-page and what it shows. nil when the host swaps the page itself.
    var subpage: Binding<VodSourceSubpage?>? = nil
    var subpageContent: (VodSourceSubpage) -> AnyView = { _ in AnyView(EmptyView()) }
    var window: FlayerDialogWindowHolder? = nil
    var actions = VodSourceManagerActions()
    var returnGate = VodSourceReturnGate()

    /// The control the focus returns to when the sub-page that it opened closes (the state of the host keeps it while the list is gone).
    var returnTarget: Binding<VodSourceFocusTarget?> = .constant(nil)
    var focusRestoreSerial: Int = 0
    /// The host's form does not move rows by itself.
    var dragsRows = false

    @StateObject private var initialFocusApplied = FlayerLocal(false)
    @FocusState private var focus: VodSourceFocusTarget?
    @Environment(\.roomInk) private var ink
    @Environment(\.flayerFamily) private var family
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.roomForm) private var roomForm
    @Environment(\.flayerTextScale) private var textScale

    static var addFields: [(label: String, prompt: String)] {
        [(FL("接口地址"), "https://example.invalid"), (FL("名字（可选）"), FL("不填就用网站地址"))]
    }

    /// The actions that open a sub-page note the control they came from.
    private var routed: VodSourceManagerActions {
        var routed = actions
        routed.importConfig = { returnTarget.wrappedValue = .importButton; actions.importConfig() }
        routed.addFeed = { returnTarget.wrappedValue = .addFeed; actions.addFeed() }
        routed.perform = { action, row in
            if action == .settings { returnTarget.wrappedValue = .more(row.id) }
            actions.perform(action, row)
        }
        return routed
    }

    var body: some View {
        sourcesSection
        addSection
        if VodSourceManagerRules.sections(features).contains(.importExport) { importExportSection }
        if VodSourceManagerRules.sections(features).contains(.feeds) {
            VodSourceFeedsSection(feeds: feeds, now: now, intervalFeed: intervalFeed, focus: $focus, actions: routed)
        }
    }

    // MARK: 源

    private var sourcesSection: some View {
        Section {
            if VodSourceManagerRules.showsPoliciesBanner(features) { policiesBanner }
            if rows.isEmpty && hiddenRows.isEmpty {
                SettingsNote(text: VodSourceManagerRules.emptyListNote)
                if let note = VodSourceManagerRules.emptyListImportNote(features) { SettingsNote(text: note) }
            } else {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    sourceRow(row, isFirst: index == 0)
                        .flayerLayoutProbe("vod.source.rows.\(index)")
                        .modifier(VodSourceRowDrag(id: row.id, isOn: dragsRows || roomForm, drop: { dropped($0, on: row.id) }))
                }
                // Dragging is the optional way to reorder; the menu's 上移 / 下移 / 移到最前 is the one that always works (keyboard users).
                .onMove { actions.move($0, $1) }
                if VodSourceManagerRules.showsHiddenSummary(features, hiddenCount: hiddenRows.count) {
                    hiddenSummary
                    if hiddenExpanded.wrappedValue {
                        ForEach(hiddenRows) { row in
                            sourceRow(row, isFirst: false)
                                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                        }
                    }
                }
                LabeledContent {
                    SettingsButton(FL("全部测试"), action: actions.testAll).disabled(!VodSourceManagerRules.canTestAll(rows)).fixedSize()
                } label: {
                    EmptyView()
                }
                if let note = VodSourceManagerRules.testAllNote(features) { SettingsNote(text: note) }
            }
        } header: {
            // The sheet hangs from the header: a modifier on the section would reach every row of it.
            Text(FL("源"))
                .sheet(isPresented: Binding(get: { subpage?.wrappedValue != nil }, set: { if !$0 { subpage?.wrappedValue = nil } }),
                       onDismiss: { restoreFocus() }) {
                    if let page = subpage?.wrappedValue { subpageContent(page).roomFormSheet() }
                }
                .onChange(of: features) { _, new in
                    // A page whose switch has been turned off goes away without a word.
                    if let subpage { subpage.wrappedValue = VodSourceManagerRules.gatedPage(subpage.wrappedValue, features: new) }
                }
        }
    }

    // MARK: 导入与导出

    private var importExportSection: some View {
        Section {
            FlayerFlowLayout(spacing: FlayerSpace.sm) {
                SettingsButton(VodSourceManagerRules.importButton, action: routed.importConfig)
                    .focused($focus, equals: .importButton)
                SettingsButton(VodSourceManagerRules.exportButton, action: actions.export)
            }
            SettingsNote(text: VodSourceManagerRules.importExportNote)
            // The Live view sets the note inside `withAnimation`; the row fades in and out.
            if let exportNote {
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                    if exportNote.isFailure {
                        Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(FlayerGlyph.sm))
                            .foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
                    }
                    Text(verbatim: exportNote.text).flayerFont(.cardCaption)
                        .foregroundStyle(exportNote.isFailure ? AnyShapeStyle(FlayerPalette.warningText) : AnyShapeStyle(FlayerPalette.textSecondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                .onAppear { AccessibilityNotification.Announcement(exportNote.text).post() }
            }
        } header: {
            Text(VodSourceManagerRules.importExportTitle).background {
                if let window { FlayerDialogWindowReader(holder: window) }
            }
        }
    }

    private var policiesBanner: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
            VodSourceBannerLayout {
                FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: VodSourceManagerRules.policiesBannerText)
                SettingsButton(VodSourceManagerRules.policiesBannerButton, role: .destructive, action: actions.resetPolicies).fixedSize()
            }
            if let policiesError { SettingsNote(text: policiesError) }
        }
        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
    }

    private var hiddenSummary: some View {
        let expanded = hiddenExpanded.wrappedValue
        return LabeledContent {
            SettingsButton(VodSourceManagerRules.hiddenToggleTitle(expanded: expanded)) {
                withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) { hiddenExpanded.wrappedValue.toggle() }
            }
            .accessibilityLabel(VodSourceManagerRules.hiddenToggleLabel(expanded: expanded))
            .fixedSize()
        } label: {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(VodSourceManagerRules.hiddenSummaryTitle(count: hiddenRows.count))
                    .flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary)
                Text(VodSourceManagerRules.hiddenSummaryNote).settingsCaption()
            }
        }
    }

    /// The move `onMove` would report for a row that was dropped on another: it takes the place of that one.
    static func dropMove(_ dragged: UUID, on target: UUID, in ids: [UUID]) -> (offsets: IndexSet, destination: Int)? {
        guard dragged != target, let from = ids.firstIndex(of: dragged), let to = ids.firstIndex(of: target) else { return nil }
        return (IndexSet(integer: from), to > from ? to + 1 : to)
    }

    private func dropped(_ dragged: UUID, on target: UUID) -> Bool {
        guard let move = Self.dropMove(dragged, on: target, in: rows.map(\.id)) else { return false }
        actions.move(move.offsets, move.destination)
        return true
    }

    func sourceRow(_ row: VodSourceRow, isFirst: Bool) -> some View {
        LabeledContent {
            HStack(spacing: FlayerSpace.sm) {
                result(row.outcome)
                moreMenu(row)
                VodSourceMarker(hidden: row.isHidden, width: markerWidth) {
                    enableSwitch(row, isFirst: isFirst)
                }
            }
        } label: {
            VodMinuteClock(now: now ?? (VodSourceHealthRules.rowNeedsClock(row.health) ? nil : Date())) { date in
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(verbatim: row.name)
                        .flayerFont(roomForm ? .roomButton : .rowLabel)
                        .foregroundStyle(row.isHidden ? AnyShapeStyle(FlayerPalette.textSecondary) : AnyShapeStyle(FlayerPalette.textPrimary))
                        .lineLimit(1).truncationMode(.tail)
                        .flayerFullText(row.name)
                        .accessibilityValue(row.isHidden ? VodSourceManagerRules.hiddenValue : "")
                        .flayerLayoutProbe("vod.source.row.title")
                    details(row, now: date)
                }
            }
        }
        .modifier(VodSourceRowLayout(inRoom: inRoom))
        .contextMenu { contextMenu(row) }
    }

    /// The panel over the window and the settings, which look the same; otherwise a plain system form.
    private var inRoom: Bool { family == .room || roomForm }
    /// Every form has its own size of switch, and this one is not to stand out from the others.
    private var switchSize: ControlSize { roomForm ? .regular : inRoom ? .small : .mini }
    private var markerWidth: CGFloat {
        roomForm ? FlayerMetrics.vodSourceSettingsMarkerWidth : inRoom ? FlayerMetrics.vodSourceMarkerWidth : FlayerMetrics.vodSourceSmallMarkerWidth
    }

    private func details(_ row: VodSourceRow, now date: Date) -> some View {
        let host = row.originNote.map { row.host + " · " + $0 } ?? row.host
        return VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            VodSourceDetailLayout {
                Text(verbatim: host)
                    .flayerFont(.cardCaption)
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(1).truncationMode(VodSourceDetailLayout.hostTruncation)
                    .flayerFullText(host)
                    .flayerLayoutProbe("vod.source.row.address")
                ForEach(Array(Self.displayBadges(for: row).enumerated()), id: \.offset) { _, badge in badgeView(badge, now: date) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: row.health)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(row.host)
            .accessibilityValue(row.spokenBadges(now: date).joined(separator: FL("，")))
            .accessibilityHint(Self.pauseHint(row))

            noteText(row.noteLine(now: date))
        }
    }

    /// Keep the row's two semantic slots and existing VoiceOver grouping. A pause and its independent
    /// playback cause draw as two ordinary marks so the flow can wrap between them, not inside either.
    static func displayBadges(for row: VodSourceRow) -> [VodSourceRowBadge] {
        row.badges.flatMap { badge -> [VodSourceRowBadge] in
            guard case .health(let model) = badge else { return [badge] }
            return VodSourceHealthRules.visualMarks(model).map { .health($0) }
        }
    }

    /// The explanation of an automatic pause, whichever line the badge sits on; empty for a source that is not paused.
    static func pauseHint(_ row: VodSourceRow) -> String {
        for case .health(let model) in row.badges { if let help = VodSourceHealthRules.help(model) { return help } }
        return ""
    }

    @ViewBuilder private func badgeView(_ badge: VodSourceRowBadge, now date: Date) -> some View {
        switch badge {
        case .health(let model):
            let isRate: Bool = if case .record = model.state { true } else { false }
            let id: String = switch model.state {
            case .record: "vod.source.row.rate"
            case .playbackOnly: "vod.source.row.failure"
            default: "vod.source.row.health"
            }
            VodSourceHealthBadge(model: model, now: date, fitsSourceRow: !isRate)
                .fixedSize(horizontal: isRate, vertical: false)
                .flayerLayoutProbe(id)
                .layoutValue(key: VodFlexibleHealthBadgeKey.self, value: !isRate)
        case .network(let active):
            FlayerBadge(text: active ? FL("网络设置", context: "badge") : FL("网络设置未生效"), tone: active ? .neutral : .warning, symbol: "network")
        case .adult: FlayerBadge(text: FL("成人"))
        }
    }

    /// Warnings and explanations always have a wrapping line of their own.
    @ViewBuilder private func noteText(_ line: VodSourceNoteLine?) -> some View {
        if let line {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                if line.isWarning {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.flayerGlyph(FlayerGlyph.sm))
                        .foregroundStyle(FlayerPalette.warning)
                        .accessibilityHidden(true)
                }
                Text(verbatim: line.text)
                    .flayerFont(.cardCaption)
                    .foregroundStyle(line.isWarning ? AnyShapeStyle(FlayerPalette.warningText) : AnyShapeStyle(FlayerPalette.textSecondary))
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func contextMenu(_ row: VodSourceRow) -> some View {
        ForEach(VodSourceManagerRules.menu(for: row), id: \.action) { item in
            if item.dividerAbove { Divider() }
            Button(item.action.title, role: item.isDestructive ? .destructive : nil) { routed.perform(item.action, row) }
                .disabled(!item.isEnabled)
        }
    }

    @ViewBuilder private func enableSwitch(_ row: VodSourceRow, isFirst: Bool) -> some View {
        let toggle = Toggle(isOn: Binding(get: { row.enabled }, set: { actions.setEnabled(row.id, $0) })) {
            Text(verbatim: row.enableLabel)
        }
        .toggleStyle(.switch)
        .controlSize(switchSize)
        .tint(Color(nsColor: ink.tint))
        .labelsHidden()
        .accessibilityLabel(row.enableLabel)
        if isFirst {
            toggle.focused($focus, equals: .firstSource)
        } else {
            toggle
        }
    }

    /// The last test of the row: a spinner or a glyph, then the words (the colour is never the only thing that says it).
    @ViewBuilder private func result(_ outcome: VodSourceOutcome) -> some View {
        if let text = outcome.text {
            HStack(spacing: FlayerSpace.xs) {
                if outcome.isTesting {
                    VodBusySpinner()
                } else if let symbol = outcome.symbol {
                    Image(systemName: symbol)
                        .foregroundStyle(outcome.isFailure ? FlayerPalette.warning : FlayerPalette.success)
                        .accessibilityHidden(true)
                }
                Text(verbatim: text)
                    .flayerFont(.cardCaption)
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(1).truncationMode(.tail)
                    .flayerFullText(text)
            }
            .frame(maxWidth: FlayerMetrics.vodSourceResultMaxWidth, alignment: .trailing)
            .flayerLayoutProbe("vod.source.row.outcome")
        }
    }

    private func moreMenu(_ row: VodSourceRow) -> some View {
        VodSourceMoreButton(row: row, perform: routed.perform, onCancel: { focus = .more(row.id) })
            .focused($focus, equals: .more(row.id))
    }

    // MARK: 添加源

    var addButton: SettingsButton { VodSourcePanelReturn(draft).button(.add, action: addIfPossible) }

    private func addIfPossible() {
        guard VodSourceManagerRules.canAdd(draft), returnGate.claim() else { return }
        actions.add()
    }

    func submitAddFields(acceptsReturn: Bool) {
        guard acceptsReturn else { return }
        switch VodSourcePanelReturn(draft) {
        case .add: addIfPossible()
        case .edit: draft.addressVisited = true
        case .done: break // The footer owns Return here; a field must never dismiss the panel.
        }
    }

    private var addSection: some View {
        let fields = Self.addFields
        let layout = roomForm ? VodSourceNetworkFieldLayout(column: fields, labelFont: FlayerFit.nsFont(.roomButton, scale: textScale))
            : VodSourceNetworkFieldLayout(column: fields)
        return Section(FL("添加源")) {
            let invalid = VodSourceManagerRules.addressIsInvalid(draft)
            Group {
                layout.row(fields[0].label, invalid: invalid, warning: invalid ? VodSourceManagerRules.addressNote(draft) : nil) {
                    TextField(fields[0].label, text: $draft.address, prompt: Text(verbatim: fields[0].prompt))
                }
                .focused($focus, equals: .address)
                layout.row(fields[1].label) {
                    TextField(fields[1].label, text: $draft.name, prompt: Text(verbatim: fields[1].prompt))
                }
                .focused($focus, equals: .name)
            }
            // A Return that confirms an input-method candidate must not also add the source.
            .onSubmit { submitAddFields(acceptsReturn: !FlayerInputOwnership.composingForCurrentEvent) }
            .onChange(of: focus) { old, new in
                // The address is "visited" when the focus leaves it; a wrong address is called wrong only from then on.
                if old == .address, new != .address, !draft.address.isEmpty { draft.addressVisited = true }
            }
            .onChange(of: draft.address) { draft.storeError = nil }
            .onAppear { applyInitialFocus() }
            .onChange(of: subpage?.wrappedValue) { _, page in if page == nil { restoreFocus() } }
            .onChange(of: focusRestoreSerial) { _, _ in restoreFocus() }
            if !invalid, let note = draft.storeError {
                SettingsNote(text: note)
            }
            LabeledContent {
                addButton.disabled(!VodSourceManagerRules.canAdd(draft)).fixedSize()
            } label: {
                EmptyView()
            }
        }
    }

    /// Pure focus resolution when the list appears: returning from a sub-page takes priority over initial focus,
    /// and a second appearance pass must never overwrite a restored target with `initialFocus`.
    static func appearFocusTarget(returnTarget: VodSourceFocusTarget?, initialFocus: VodSourceManagerFocus?,
                                  initialAlreadyApplied: Bool, rowsEmpty: Bool) -> (target: VodSourceFocusTarget?, consumesReturn: Bool) {
        if let target = returnTarget { return (target, true) }
        guard !initialAlreadyApplied, let initialFocus else { return (nil, false) }
        switch initialFocus {
        case .firstSource: return (rowsEmpty ? .address : .firstSource, false)
        case .address: return (.address, false)
        }
    }

    /// The focus goes back to the control that opened a sub-page or modal alert, now that it has closed.
    private func restoreFocus() {
        guard let target = returnTarget.wrappedValue else { return }
        returnTarget.wrappedValue = nil
        initialFocusApplied.value = true
        DispatchQueue.main.async { focus = target }
    }

    private func applyInitialFocus() {
        let decision = Self.appearFocusTarget(returnTarget: returnTarget.wrappedValue, initialFocus: initialFocus,
                                              initialAlreadyApplied: initialFocusApplied.value, rowsEmpty: rows.isEmpty)
        guard let target = decision.target else { return }
        if decision.consumesReturn { returnTarget.wrappedValue = nil }
        initialFocusApplied.value = true
        // The form has been laid out by the next turn of the run loop when the sheet has just appeared.
        DispatchQueue.main.async { focus = target }
    }
}

extension VodSourceOutcome {
    var isFailure: Bool {
        switch self {
        case .failed, .policy: return true
        case .none, .testing, .available: return false
        }
    }
}

// MARK: - The live view

/// The manager as the two hosts use it: it reads `session.vod`, keeps the add section's draft, and does what the menu and the buttons ask.
/// A snapshot gives a fixture in place of the store (the store is never created for it).
struct VodSourceManagerLive: View {
    let session: FlayerSession
    var initialFocus: VodSourceManagerFocus? = nil
    var fixture: VodSourceManagerFixture? = nil
    /// How a sub-page opens: the main window's sheet swaps its page; nil (the settings window) lets this view open its own sheet.
    var presentSubpage: ((VodSourceSubpage) -> Void)? = nil
    /// What the host keeps for the manager while its list is off the screen; nil keeps it here.
    var state: VodSourceManagerState? = nil
    var dragsRows = false

    @StateObject private var ownState = VodSourceManagerState()

    /// What the lists say now: the visible rows, the hidden ones, the switches, and the orders the moves need.
    struct Model {
        var rows: [VodSourceRow]
        var hidden: [VodSourceRow]
        var features: VodSourceManagerFeatures
        var allIDs: [UUID]
        var visibleIDs: [UUID]
        var feeds: [VodSourceFeedRow] = []
    }

    var body: some View {
        VodSourceManagerBody(session: session, initialFocus: initialFocus, fixture: fixture, presentSubpage: presentSubpage,
                             dragsRows: dragsRows, state: state ?? ownState)
    }

    /// The lists from the store (or the fixture): with the master switch off every source is a row; otherwise the filter splits them.
    static func model(session: FlayerSession, fixture: VodSourceManagerFixture?, errors: [UUID: String],
                      refreshing: Set<UUID> = [], feedNotes: [UUID: VodFeedNote] = [:]) -> Model {
        if let fixture {
            let features = fixture.resolvedFeatures
            let visible = VodSourceManagerRules.rows(sources: fixture.sources, states: fixture.states, features: features, health: fixture.healthModels,
                                                     network: fixture.network, hidden: false, errors: fixture.errors)
            let hidden = VodSourceManagerRules.rows(sources: fixture.hidden, states: fixture.states, features: features, health: fixture.healthModels,
                                                    network: fixture.network, hidden: true, errors: fixture.errors, hiddenReasons: fixture.hiddenReasons)
            return Model(rows: visible, hidden: hidden, features: features, allIDs: fixture.sources.map(\.id), visibleIDs: fixture.sources.map(\.id),
                         feeds: fixture.feeds)
        }
        let store = session.vod
        let preferences = store.preferencesProvider().value
        let features = VodSourceManagerFeatures.make(preferences)
        let all = store.sources
        let visibleSources = VodSourceManagerRules.listedSources(vodEnabled: features.vodEnabled, all: all, displayed: store.sourceRowsForDisplay)
        let hiddenSources = store.hiddenSourceRows
        let both = visibleSources + hiddenSources
        var health: [UUID: VodSourceHealthModel] = [:]
        var network: [UUID: VodSourceNetworkMark] = [:]
        for source in both {
            if let model = VodSourceHealthModel.make(sourceID: source.id, in: store) { health[source.id] = model }
            network[source.id] = VodSourceManagerRules.networkMark(for: source, preferences: preferences)
        }
        var reasons: [UUID: VodSourceHiddenReason] = [:]
        for source in hiddenSources { if let reason = store.hiddenReason(for: source.id) { reasons[source.id] = reason } }
        let states = store.sourceTestStates
        return Model(rows: VodSourceManagerRules.rows(sources: visibleSources, states: states, features: features, health: health, network: network,
                                                      hidden: false, errors: errors, policyErrors: store.sourceTestPolicyErrors),
                     hidden: VodSourceManagerRules.rows(sources: hiddenSources, states: states, features: features, health: health, network: network,
                                                        hidden: true, errors: errors, hiddenReasons: reasons,
                                                        policyErrors: store.sourceTestPolicyErrors),
                     features: features, allIDs: all.map(\.id), visibleIDs: visibleSources.map(\.id),
                     feeds: VodSourceManagerRules.feedRows(store.sourceFeeds, refreshing: refreshing, notes: feedNotes))
    }
}

/// The body of the live manager, which watches the state the host may share.
private struct VodSourceManagerBody: View {
    let session: FlayerSession
    var initialFocus: VodSourceManagerFocus?
    var fixture: VodSourceManagerFixture?
    var presentSubpage: ((VodSourceSubpage) -> Void)?
    var dragsRows: Bool
    @ObservedObject var state: VodSourceManagerState

    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        let model = VodSourceManagerLive.model(session: session, fixture: fixture, errors: state.errors, refreshing: state.refreshing,
                                               feedNotes: state.feedNotes)
        VodSourceManagerSections(rows: model.rows, hiddenRows: model.hidden, features: model.features,
                                 hiddenExpanded: fixture == nil ? Binding(get: { state.hiddenExpanded }, set: { state.hiddenExpanded = $0 })
                                                               : .constant(fixture?.hiddenExpanded ?? false),
                                 policiesError: state.policiesError,
                                 draft: Binding(get: { fixture?.draft ?? state.draft }, set: { if fixture == nil { state.draft = $0 } }),
                                 initialFocus: fixture == nil ? initialFocus : nil, now: fixture?.now,
                                 exportNote: fixture == nil ? state.exportNote : fixture?.exportNote, feeds: model.feeds,
                                 intervalFeed: Binding(get: { state.intervalFeed }, set: { state.intervalFeed = $0 }),
                                 subpage: fixture == nil && presentSubpage == nil ? Binding(get: { state.subpage }, set: { state.subpage = $0 }) : nil,
                                 subpageContent: { page in
                                     AnyView(VodSourceSubpageSheet(session: session, page: page, fixture: fixture, host: subpageHost))
                                 },
                                 window: state.window,
                                 actions: fixture == nil ? liveActions(model) : VodSourceManagerActions(),
                                 returnGate: state.returnGate,
                                 returnTarget: Binding(get: { state.returnTarget }, set: { state.returnTarget = $0 }),
                                 focusRestoreSerial: state.focusRestoreSerial, dragsRows: dragsRows)
    }

    /// What a sub-page does to the manager that opened it.
    private var subpageHost: VodSourceSubpageHost {
        VodSourceSubpageHost(leave: { state.subpage = nil }, show: { state.subpage = $0 },
                             feedAdded: { id, added in state.feedNotes[id] = VodFeedNote(kind: .subscribed(added: added)) })
    }

    private func open(_ page: VodSourceSubpage) {
        if let presentSubpage { presentSubpage(page) } else { state.subpage = page }
    }

    private func setExportNote(_ note: VodExportNote?) {
        withAnimation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion)) { state.exportNote = note }
    }

    private func setFeedNote(_ note: VodFeedNote?, for id: UUID) {
        withAnimation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion)) { state.feedNotes[id] = note }
        if let note { AccessibilityNotification.Announcement(note.text).post() }
    }

    private func liveActions(_ model: VodSourceManagerLive.Model) -> VodSourceManagerActions {
        let store = session.vod
        var actions = VodSourceManagerActions()
        actions.setEnabled = { id, enabled in store.setSourceEnabled(enabled, id: id) }
        actions.testAll = { store.testAllSources() }
        actions.add = { VodSourceManagerOperations.add(&state.draft, store: store) }
        actions.move = { offsets, destination in
            let move = VodSourceManagerRules.storeMove(visible: model.visibleIDs, all: model.allIDs, fromOffsets: offsets, toOffset: destination)
            store.reorderSources(fromOffsets: move.offsets, toOffset: move.destination)
        }
        actions.perform = { action, row in
            state.errors[row.id] = nil
            switch action {
            case .settings: open(.sourceSettings(row.id))
            case .restore:
                if let text = VodSourceManagerOperations.restore(id: row.id, store: store) {
                    state.errors[row.id] = text
                } else {
                    AccessibilityNotification.Announcement(VodSourceManagerRules.restoredAnnouncement(name: row.name)).post()
                }
            default:
                VodSourceManagerOperations.perform(action, on: row, store: store, visibleIDs: model.visibleIDs)
                if (action == .rename || action == .delete), store.sources.contains(where: { $0.id == row.id }) {
                    state.requestImmediateFocus(.more(row.id))
                }
            }
        }
        actions.resetPolicies = {
            state.policiesError = VodSourceManagerOperations.resetPolicies(preferences: store.preferencesProvider())
        }
        actions.importConfig = {
            setExportNote(nil)
            open(.importConfig)
        }
        actions.export = { export(store) }
        actions.addFeed = { open(.addFeed) }
        actions.refreshFeed = { id in
            guard !state.refreshing.contains(id) else { return }
            state.refreshing.insert(id)
            setFeedNote(nil, for: id)
            Task { @MainActor in
                let note = await VodSourceManagerOperations.refresh(id: id, store: store)
                state.refreshing.remove(id)
                guard store.sourceFeeds.contains(where: { $0.id == id }) else { return }
                if let note { setFeedNote(note, for: id) }
            }
        }
        actions.setFeedInterval = { id, days in VodSourceManagerOperations.setInterval(days, id: id, store: store) }
        actions.openInterval = { state.intervalFeed = $0 }
        actions.unsubscribe = { id in
            guard let feed = model.feeds.first(where: { $0.id == id }) else { return }
            if let text = VodSourceManagerOperations.unsubscribe(id: id, host: feed.host, store: store) {
                setFeedNote(VodFeedNote(kind: .failed(text)), for: id)
            } else {
                state.feedNotes[id] = nil
            }
            if store.sourceFeeds.contains(where: { $0.id == id }) {
                state.requestImmediateFocus(.feedMore(id))
            }
        }
        actions.showFeedResult = { id in
            if let summary = state.feedNotes[id]?.summary { open(.importResult(summary)) }
        }
        return actions
    }

    /// 导出影视源…: the save panel on the window the manager is in, then the store writes the file.
    private func export(_ store: VodStore) {
        setExportNote(nil)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = VodSourceManagerRules.exportFileName
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        FlayerDialog.present(panel, from: state.window.window) { response in
            guard response == .OK, let url = panel.url else { return }
            setExportNote(VodSourceManagerOperations.export(to: url, store: store))
        }
    }
}

// MARK: - What the buttons and the menu do

/// The dialogs the menu asks. The live ones are the alerts below; a test gives answers instead.
struct VodSourceDialogAnswers {
    var confirmDelete: @MainActor (_ name: String) -> Bool
    var rename: @MainActor (_ current: String) -> String?
    var confirmResetPolicies: @MainActor () -> Bool = { VodSourceDialogs.confirmResetPolicies() }
    /// The host of the subscription; true for 取消订阅.
    var confirmUnsubscribe: @MainActor (_ host: String) -> Bool = { VodSourceDialogs.confirmUnsubscribe(host: $0) }

    @MainActor static let live = VodSourceDialogAnswers(confirmDelete: { VodSourceDialogs.confirmDelete(name: $0) }, rename: { VodSourceDialogs.rename(current: $0) })
}

/// What a source row's menu and the add button do to the store.
@MainActor
enum VodSourceManagerOperations {
    /// `visibleIDs` (the ids of the rows that are listed) lets 上移 and 下移 step over the sources the filter hides; without it they
    /// move by one place in the store's list.
    static func perform(_ action: VodSourceAction, on row: VodSourceRow, store: VodStore, dialogs answers: VodSourceDialogAnswers? = nil,
                        visibleIDs: [UUID]? = nil) {
        let dialogs = answers ?? .live
        switch action {
        case .test: store.testSource(id: row.id)
        case .restore: _ = restore(id: row.id, store: store)
        case .settings: break
        case .moveUp: step(row.id, up: true, visibleIDs: visibleIDs, store: store)
        case .moveDown: step(row.id, up: false, visibleIDs: visibleIDs, store: store)
        case .moveToTop: store.moveSourceToTop(id: row.id)
        case .rename:
            if let name = dialogs.rename(row.name) { store.renameSource(id: row.id, name: name) }
        case .delete:
            if dialogs.confirmDelete(row.name) { store.removeSource(id: row.id) }
        }
    }

    private static func step(_ id: UUID, up: Bool, visibleIDs: [UUID]?, store: VodStore) {
        guard let visibleIDs else {
            if up { store.moveSourceUp(id: id) } else { store.moveSourceDown(id: id) }
            return
        }
        guard let move = VodSourceManagerRules.storeStep(of: id, up: up, visible: visibleIDs, all: store.sources.map(\.id)) else { return }
        store.reorderSources(fromOffsets: move.offsets, toOffset: move.destination)
    }

    /// 立即恢复: clears the failures in a row and the pause. Returns the text of a failure the row should show; nil when it worked
    /// (or when the health switch has just been switched off, and the item is about to go).
    static func restore(id: UUID, store: VodStore) -> String? {
        do {
            try store.restoreSource(id: id)
            return nil
        } catch {
            return VodSourceManagerRules.supplyErrorText(error, context: .restore)
        }
    }

    /// 重置所有网络设置… : asks, then drops the damaged table. Returns the text of a failure; nil when it worked or was cancelled.
    static func resetPolicies(preferences: FlayerPreferencesStore, dialogs answers: VodSourceDialogAnswers? = nil) -> String? {
        guard (answers ?? .live).confirmResetPolicies() else { return nil }
        do {
            try preferences.resetUnreadableVodNetworkPolicies(confirmed: true)
            return nil
        } catch VodNetworkPolicyError.storage {
            return FL("无法保存设置。")
        } catch {
            return nil
        }
    }

    /// 取消订阅…: asks, then drops the subscription (its sources stay). Returns the text of a failure; nil when it worked or was cancelled.
    static func unsubscribe(id: UUID, host: String, store: VodStore, dialogs answers: VodSourceDialogAnswers? = nil) -> String? {
        guard (answers ?? .live).confirmUnsubscribe(host) else { return nil }
        do {
            try store.unsubscribeSourceList(id: id)
            return nil
        } catch {
            return VodSourceManagerRules.supplyErrorText(error, context: .unsubscribe)
        }
    }

    /// 立即更新: the result row the refresh leaves; nil when nothing is to be shown (the switch was turned off meanwhile).
    static func refresh(id: UUID, store: VodStore) async -> VodFeedNote? {
        do {
            let report = try await store.refreshSourceList(id: id)
            return VodFeedNote(kind: .updated(VodImportSummary.make(report, isVisible: store.sourceVisible)))
        } catch {
            guard let text = VodSourceManagerRules.supplyErrorText(error, context: .refresh) else { return nil }
            return VodFeedNote(kind: .failed(text))
        }
    }

    /// 修改间隔…: returns the text of a refusal, nil when the store took it.
    static func setInterval(_ days: Int, id: UUID, store: VodStore) -> String? {
        do {
            try store.setSourceFeedInterval(days, id: id)
            return nil
        } catch {
            return VodSourceManagerRules.supplyErrorText(error, context: .interval)
        }
    }

    /// 导出影视源…: what the note under the buttons says after writing the file.
    static func export(to url: URL, store: VodStore) -> VodExportNote {
        do {
            try store.exportSourceJSON(to: url)
            return VodSourceManagerRules.exportDone(fileName: url.lastPathComponent)
        } catch {
            return VodSourceManagerRules.exportFailed(error)
        }
    }

    /// Checks the address, adds the source (the store tests it at once; a failed test keeps it) and empties the fields. A wrong address
    /// or one that is there already stays in the fields with its note.
    static func add(_ draft: inout VodSourceDraft, store: VodStore, testImmediately: Bool = true) {
        draft.addressVisited = true
        guard VodSourceManagerRules.canAdd(draft) else { return }
        do {
            _ = try store.addSource(address: draft.address, name: draft.name, testImmediately: testImmediately)
            draft = .empty
        } catch let error as FlayerError {
            draft.storeError = error.message
        } catch {
            draft.storeError = FL("这不是一个网址。示例：https://example.invalid")
        }
    }
}

/// The `…` button of a source row: the design system's icon button, whose press opens the row's menu where the button is.
struct VodSourceMoreButton: View {
    let row: VodSourceRow
    let perform: (VodSourceAction, VodSourceRow) -> Void
    var onCancel: () -> Void = {}

    @StateObject private var anchor = HomeMenuAnchor()

    var body: some View {
        FlayerIconButton(symbol: "ellipsis", label: row.moreLabel, size: FlayerMetrics.rowButton) {
            anchor.popUp(sections: Self.sections(for: row, perform: perform), onCancel: onCancel)
        }
        .background(HomeMenuAnchorView(anchor: anchor))
    }

    /// The menu's entries in groups (the divider stands above 删除…).
    static func sections(for row: VodSourceRow, perform: @escaping (VodSourceAction, VodSourceRow) -> Void) -> [[HomeMenuAnchor.MenuItem]] {
        var groups: [[HomeMenuAnchor.MenuItem]] = [[]]
        for item in VodSourceManagerRules.menu(for: row) {
            if item.dividerAbove { groups.append([]) }
            groups[groups.count - 1].append(HomeMenuAnchor.MenuItem(title: item.action.title, isEnabled: item.isEnabled, run: { perform(item.action, row) }))
        }
        return groups
    }
}

/// The wait of a test: the system spinner while the app runs; a still arc in a picture (the system spinner turns pale in a window
/// that is not key and in an offscreen picture, where it reads as nothing).
struct VodBusySpinner: View {
    @Environment(\.flayerSnapshot) private var snapshot

    var body: some View {
        if snapshot != nil {
            Circle().trim(from: 0, to: FlayerMetrics.vodBusySpinnerArc)
                .stroke(FlayerPalette.textSecondary, style: StrokeStyle(lineWidth: FlayerMetrics.vodBusySpinnerLine, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: FlayerMetrics.vodBusySpinnerSize, height: FlayerMetrics.vodBusySpinnerSize)
                .accessibilityHidden(true)
        } else {
            ProgressView().controlSize(.small).accessibilityHidden(true)
        }
    }
}

// MARK: - Alerts

/// The two alerts of the manager. They run modal over the window that hosts the manager.
@MainActor
enum VodSourceDialogs {
    /// 删除「名字」？ A warning whose default button (Return) is the safe one, 取消; 删除 is the destructive one. No "do not ask again".
    static func deleteAlert(name: String) -> (alert: NSAlert, cancel: NSButton, delete: NSButton) {
        let text = VodSourceManagerRules.deleteAlert(name: name)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text.title
        alert.informativeText = text.message
        // The first button is the default one (Return); Esc is mapped to it by `confirmDelete`.
        let cancel = alert.addButton(withTitle: text.cancel)
        let delete = alert.addButton(withTitle: text.confirm)
        delete.hasDestructiveAction = true
        return (alert, cancel, delete)
    }

    /// 重置所有网络设置？ A warning whose default button (Return) is the safe one, 取消; 重置 is the destructive one.
    static func resetPoliciesAlert() -> (alert: NSAlert, cancel: NSButton, reset: NSButton) {
        let text = VodSourceManagerRules.resetPoliciesAlert()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text.title
        alert.informativeText = text.message
        let cancel = alert.addButton(withTitle: text.cancel)
        let reset = alert.addButton(withTitle: text.confirm)
        reset.hasDestructiveAction = true
        return (alert, cancel, reset)
    }

    /// Returns true for 重置; Return and Esc both cancel.
    static func confirmResetPolicies() -> Bool {
        let built = resetPoliciesAlert()
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if cancelsDelete(event, in: built.alert.window) {
                built.cancel.performClick(nil)
                return nil
            }
            return event
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        return built.alert.runModal() == .alertSecondButtonReturn
    }

    /// 取消订阅“主机”？ 取消订阅 keeps the sources, so it is the default button (Return) and not a destructive one; Esc is 取消.
    static func unsubscribeAlert(host: String) -> (alert: NSAlert, confirm: NSButton, cancel: NSButton) {
        let text = VodSourceFeedRules.unsubscribeAlert(host: host)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = text.title
        alert.informativeText = text.message
        let confirm = alert.addButton(withTitle: text.confirm)
        let cancel = alert.addButton(withTitle: text.cancel)
        cancel.keyEquivalent = "\u{1b}"
        cancel.keyEquivalentModifierMask = []
        return (alert, confirm, cancel)
    }

    /// Returns true for 取消订阅.
    static func confirmUnsubscribe(host: String) -> Bool {
        unsubscribeAlert(host: host).alert.runModal() == .alertFirstButtonReturn
    }

    /// Esc with no modifier: the key that cancels the delete alert as Return does.
    static func isPlainEscape(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        keyCode == 53 && flags.intersection(.deviceIndependentFlagsMask).isEmpty
    }

    static func cancelsDelete(_ event: NSEvent, in alertWindow: NSWindow) -> Bool {
        event.type == .keyDown && event.window === alertWindow
            && isPlainEscape(keyCode: event.keyCode, flags: event.modifierFlags)
    }

    /// Returns true for 删除; Return and Esc both cancel.
    static func confirmDelete(name: String) -> Bool {
        let built = deleteAlert(name: name)
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if cancelsDelete(event, in: built.alert.window) {
                built.cancel.performClick(nil)
                return nil
            }
            return event
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        return built.alert.runModal() == .alertSecondButtonReturn
    }

    /// 重命名源: an alert with a text field holding the current name; 好 is the default button and Esc cancels.
    static func renameAlert(current: String) -> (alert: NSAlert, field: NSTextField) {
        let text = VodSourceManagerRules.renameAlert()
        let alert = NSAlert()
        alert.messageText = text.title
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = current
        alert.accessoryView = field
        alert.addButton(withTitle: text.confirm)
        let cancel = alert.addButton(withTitle: text.cancel)
        cancel.keyEquivalent = "\u{1b}"
        cancel.keyEquivalentModifierMask = []
        alert.window.initialFirstResponder = field
        return (alert, field)
    }

    /// The name the field gives: its text without the edges. Nothing left is a name too: the store turns it back into the site's address
    /// (the field's hint under 添加源 says so: 不填就用网站地址).
    static func renamedName(from fieldText: String) -> String { fieldText.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Returns the typed name (empty resets it to the host), nil for 取消.
    static func rename(current: String) -> String? {
        let built = renameAlert(current: current)
        guard built.alert.runModal() == .alertFirstButtonReturn else { return nil }
        return renamedName(from: built.field.stringValue)
    }
}

// MARK: - The sheet

extension VodSourceManagerSheet {
    /// The manager as a dialog of the main window: it lies over the page, without a frame of its own, and is never higher than the window.
    static func open(session: FlayerSession, focusAddress: Bool, initialPage: VodSourceSubpage? = nil, fixture: VodSourceManagerFixture? = nil,
                     window: NSWindow?, presented: ((NSPanel) -> Void)? = nil) async {
        let _: Bool? = await FlayerDialog.run(window: window, width: FlayerMetrics.vodSourceSheetWidth, presented: presented) { finish in
            VodSourceManagerSheet(session: session, focusAddress: focusAddress, fixture: fixture, initialPage: initialPage, isDialog: true) { finish(true) }
        }
    }
}

/// What 源 and 添加源… open (UI spec 1.5): `UtilityPanelPage` around the manager, 520 pt wide, 完成 in the footer. A sheet with the ground of
/// the film, or a dialog over the main window (`open`).
struct VodSourceManagerSheet: View {
    let session: FlayerSession
    var focusAddress: Bool
    let close: () -> Void
    var fixture: VodSourceManagerFixture? = nil
    /// Snapshots draw the sheet at the height the specification names; the real one is as tall as its list (`sheetHeight`).
    var heightOverride: CGFloat? = nil
    /// The sub-page the sheet opens on instead of the list; nil = the list.
    var initialPage: VodSourceSubpage? = nil
    /// The window under it is the ground, and Escape, which a sheet has by itself, closes the list.
    var isDialog = false

    /// What the manager keeps while a sub-page stands in the place of its list (H2: the same sheet changes page, spec 1.3).
    @StateObject private var state: VodSourceManagerState

    init(session: FlayerSession, focusAddress: Bool, fixture: VodSourceManagerFixture? = nil, heightOverride: CGFloat? = nil,
         initialPage: VodSourceSubpage? = nil, isDialog: Bool = false, close: @escaping () -> Void) {
        self.session = session
        self.focusAddress = focusAddress
        self.fixture = fixture
        self.heightOverride = heightOverride
        self.initialPage = initialPage
        self.isDialog = isDialog
        self.close = close
        _state = StateObject(wrappedValue: VodSourceManagerState(subpage: initialPage))
    }

    private var rowCount: Int { fixture?.sources.count ?? session.vod.sources.count }

    /// What the list holds now, for the sheet's height.
    private func layout(_ model: VodSourceManagerLive.Model) -> VodSourceSheetLayout {
        let now = fixture?.now ?? Date()
        return VodSourceSheetLayout(rows: model.rows.count, tallRows: model.rows.filter { $0.noteLine(now: now) != nil }.count,
                                    hasHiddenSummary: VodSourceManagerRules.showsHiddenSummary(model.features, hiddenCount: model.hidden.count),
                                    hiddenRows: state.hiddenExpanded ? model.hidden.count : 0, hasImportSection: model.features.importing,
                                    feedRows: model.features.importing && model.features.feeds ? model.feeds.count : nil)
    }

    var body: some View {
        if isDialog { panel } else { panel.modifier(VodSourceSheetGround()) }
    }

    private var panel: some View {
        let model = VodSourceManagerLive.model(session: session, fixture: fixture, errors: [:])
        let page = fixture?.subpage ?? VodSourceManagerRules.gatedPage(state.subpage, features: model.features)
        return Group {
            if let page {
                VodSourceSubpageView(session: session, page: page, fixture: fixture,
                                     host: VodSourceSubpageHost(
                                        leave: { state.subpage = nil }, show: { state.subpage = $0 },
                                        feedAdded: { id, added in state.feedNotes[id] = VodFeedNote(kind: .subscribed(added: added)) }))
                    .modifier(VodSourcePanelSize(height: heightOverride == nil ? VodSourceManagerRules.subpageHeight(page) : nil))
            } else {
                list(model)
            }
        }
        // A snapshot window is the height the specification names, title bar included: the sheet fills what is left of it.
        .frame(maxHeight: heightOverride == nil ? nil : .infinity)
        .onChange(of: model.features) { _, features in
            // A page whose switch has been turned off goes back to the list without a word.
            state.subpage = VodSourceManagerRules.gatedPage(state.subpage, features: features)
        }
        .background {
            // ⌘W closes the sheet as the other panels do (a sub-page too: Esc goes back one step); Esc is the sheet's own.
            Button(action: close) { EmptyView() }
                .keyboardShortcut("w", modifiers: .command)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }

    static func doneButton(draft: @escaping () -> VodSourceDraft, returnGate: VodSourceReturnGate,
                           close: @escaping () -> Void) -> SettingsButton {
        VodSourcePanelReturn(draft()).button(.done) {
            // An explicit click still closes. A stale keyboard callback may not close after Add emptied the fields.
            if returnGate.returnEvent != nil {
                guard VodSourcePanelReturn(draft()) == .done, returnGate.claim() else { return }
            }
            close()
        }
    }

    private func list(_ model: VodSourceManagerLive.Model) -> some View {
        VodSourcePanelPage(title: FL("影视源")) {
            VodSourceManagerLive(session: session, initialFocus: VodSourceManagerRules.initialFocus(rowCount: rowCount, focusAddress: focusAddress),
                                 fixture: fixture, presentSubpage: { state.subpage = $0 }, state: state, dragsRows: true)
        } footer: {
            VodSourceSubpageFooter {
                Self.doneButton(draft: { fixture?.draft ?? state.draft },
                                returnGate: state.returnGate, close: close)
            }
        }
        .modifier(VodSourcePanelSize(height: heightOverride == nil ? VodSourceManagerRules.sheetHeight(layout: layout(model)) : nil))
        .background {
            if isDialog {
                Button(action: close) { EmptyView() }.keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
    }
}

/// The panel's width and height; over a low window it gives way, its form scrolls and its buttons stay.
private struct VodSourcePanelSize: ViewModifier {
    let height: CGFloat?

    @ViewBuilder func body(content: Content) -> some View {
        let wide = content.frame(width: FlayerMetrics.vodSourceSheetWidth)
        if let height { wide.roomDialogHeight(exactly: height) } else { wide }
    }
}
