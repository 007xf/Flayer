import AppKit
import SwiftUI

// The subscriptions of the source manager (UI spec 1.6, 6): the section that lists them, the form that adds one and the pop-over that
// changes an interval. The words and the numbers are in `VodSourceFeedRules`; the calls to the store are in `VodSourceManagerLive`
// (refresh, interval, unsubscribe) and in `VodSourceFeedLive` (subscribe).

@MainActor
enum VodSourceFeedRules {
    /// The back end's limit of subscriptions.
    static let maximumFeeds = 32
    nonisolated static let defaultDays = 3
    static let dayRange = 1...90

    static var title: String { FL("源列表订阅") }
    static var emptyNote: String { FL("还没有订阅。") }
    static var addButton: String { FL("添加订阅…") }
    static var detailsButton: String { FL("查看详情…") }
    static var detailsLabel: String { FL("查看这次更新的详情") }
    static var refreshingText: String { FL("正在更新…") }
    static var limitNote: String { FL("最多 32 个订阅。") }
    static var explanation: String {
        FL("订阅后，Flayer 会按间隔重新读取列表：列表里新增的源会加入；由这个订阅加入、列表里已不再有的源会被移除。你手动添加或单独导入的源不受影响。")
    }

    static func canAdd(count: Int) -> Bool { count < maximumFeeds }

    static func intervalText(_ days: Int) -> String { days == 1 ? FL("每 1 天") : FL("每 \(days) 天") }

    static func membersText(_ count: Int) -> String { count == 1 ? FL("共 1 个源") : FL("共 \(count) 个源") }

    /// 每 3 天 · 上次更新：2小时前 · 共 18 个源, or 每 1 天 · 还没有更新过.
    private static func captionParts(_ row: VodSourceFeedRow, now: Date) -> [String] {
        var parts = [intervalText(row.intervalDays)]
        if let last = row.lastSuccess {
            let elapsed = now.timeIntervalSince(last)
            parts.append(elapsed < 60 ? FL("上次更新：刚刚") : FL("上次更新：\(verbatim: VodSourceHealthRules.relative(-elapsed))"))
            parts.append(membersText(row.memberCount))
        } else {
            parts.append(FL("还没有更新过"))
        }
        return parts
    }

    /// Every line is assembled from whole parts. A separator belongs only between two parts
    /// on the same line, never to the end of one of them.
    static func captionVariants(_ row: VodSourceFeedRow, now: Date) -> [[String]] {
        let parts = captionParts(row, now: now)
        var variants = [[parts.joined(separator: " · ")]]
        if parts.count == 3 {
            variants.append([parts.prefix(2).joined(separator: " · "), parts[2]])
            variants.append([parts[0], parts.suffix(2).joined(separator: " · ")])
        }
        return variants + [parts]
    }

    /// VoiceOver keeps the entire caption without visual line breaks.
    static func secondLine(_ row: VodSourceFeedRow, now: Date) -> String {
        captionParts(row, now: now).joined(separator: " · ")
    }

    /// The warning of a failed update; the time of the next try only while it is still to come.
    static func failureLine(_ row: VodSourceFeedRow, now: Date) -> String? {
        guard let cause = row.lastFailure else { return nil }
        let text = VodSourceHealthRules.causeText(cause)
        let wait = row.nextCheck.timeIntervalSince(now)
        guard wait > 0 else { return FL("上次更新失败：\(verbatim: text)。") }
        return FL("上次更新失败：\(verbatim: text)。\(verbatim: VodSourceHealthRules.relative(wait))会再试。")
    }

    /// What VoiceOver reads after the address: the second and the third line.
    static func spokenValue(_ row: VodSourceFeedRow, now: Date) -> String {
        var parts: [String] = [secondLine(row, now: now)]
        if row.isRefreshing { parts.append(refreshingText) }
        if let line = failureLine(row, now: now) { parts.append(line) }
        return parts.joined(separator: FL("，"))
    }

    /// The `…` menu and the right click: 立即更新 waits while a refresh runs.
    static func menu(for row: VodSourceFeedRow) -> [VodFeedMenuItem] {
        [VodFeedMenuItem(action: .refresh, isEnabled: !row.isRefreshing, dividerAbove: false),
         VodFeedMenuItem(action: .interval, isEnabled: true, dividerAbove: false),
         VodFeedMenuItem(action: .unsubscribe, isEnabled: true, dividerAbove: true)]
    }

    static func moreLabel(host: String) -> String { FL("\(verbatim: host) 的更多操作") }

    /// A1: 取消订阅 keeps the sources, so it is not a destructive button and is the default one; Esc cancels.
    static func unsubscribeAlert(host: String) -> VodSourceAlertText {
        VodSourceAlertText(title: FL("取消订阅“\(verbatim: host)”？"), message: FL("已经导入的源会留在源列表里，以后不再自动更新。"),
                           confirm: FL("取消订阅"), cancel: FL("取消"))
    }

    // MARK: S6 and S7

    static var formTitle: String { FL("添加订阅") }
    static var formBusyStatus: String { FL("正在读取列表…") }
    static var formNote: String { FL("Flayer 会先读取一次，之后每隔这段时间自动重新读取。") }

    static func canSubscribe(_ draft: VodFeedDraft) -> Bool {
        guard !draft.isBusy else { return false }
        if case .valid = VodSourceManagerRules.importAddressCheck(draft.address) { return true }
        return false
    }

    static func addressIsInvalid(_ draft: VodFeedDraft) -> Bool {
        draft.addressVisited && VodSourceManagerRules.importAddressCheck(draft.address) == .invalid
    }

    static func nextUpdateText(days: Int) -> String { FL("下次更新：\(verbatim: VodSourceHealthRules.relative(Double(days) * 86400))") }
}

/// What the add form holds.
struct VodFeedDraft: Equatable {
    var address = ""
    var days = VodSourceFeedRules.defaultDays
    var addressVisited = false
    var isBusy = false
    var error: String? = nil

    static let empty = VodFeedDraft()
}

// MARK: - S5 the section

/// The 源列表订阅 section: a row per subscription, the result row of the newest manual action, and 添加订阅….
struct VodSourceFeedsSection: View {
    let feeds: [VodSourceFeedRow]
    var now: Date? = nil
    @Binding var intervalFeed: UUID?
    /// The focus of the manager: 添加订阅… is a control of it, and the focus comes back to it.
    var focus: FocusState<VodSourceFocusTarget?>.Binding
    var actions = VodSourceManagerActions()

    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        Section(VodSourceFeedRules.title) {
            ForEach(feeds) { row in
                VodMinuteClock(now: now) { date in
                    VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                        feedRow(row, now: date)
                        if let note = row.note { noteRow(row, note) }
                    }
                }
                .contextMenu { contextMenu(row) }
            }
            if feeds.isEmpty {
                LabeledContent {
                    addButton
                } label: {
                    Text(VodSourceFeedRules.emptyNote).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary)
                }
            } else {
                LabeledContent {
                    addButton
                } label: {
                    EmptyView()
                }
            }
            if !VodSourceFeedRules.canAdd(count: feeds.count) { SettingsNote(text: VodSourceFeedRules.limitNote) }
            SettingsNote(text: VodSourceFeedRules.explanation)
        }
    }

    private var addButton: some View {
        SettingsButton(VodSourceFeedRules.addButton, action: actions.addFeed)
            .focused(focus, equals: .addFeed)
            .disabled(!VodSourceFeedRules.canAdd(count: feeds.count)).fixedSize()
    }

    private func feedRow(_ row: VodSourceFeedRow, now date: Date) -> some View {
        LabeledContent {
            HStack(spacing: FlayerSpace.sm) {
                if row.isRefreshing {
                    VodBusySpinner()
                    Text(VodSourceFeedRules.refreshingText).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
                VodSourceFeedMoreButton(row: row, perform: { actions.performFeed($0, row) }, isPresented: popoverBinding(row),
                                        onCancel: { focus.wrappedValue = .feedMore(row.id) },
                                        hasOtherFocus: { focus.wrappedValue != nil && focus.wrappedValue != .feedMore(row.id) },
                                        restoreFocus: { focus.wrappedValue = .feedMore(row.id) }) {
                    VodSourceIntervalPopover(days: row.intervalDays, apply: { actions.setFeedInterval(row.id, $0) })
                }
                .focused(focus, equals: .feedMore(row.id))
            }
        } label: {
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(verbatim: row.address)
                    .flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary)
                    .lineLimit(1).truncationMode(.middle).flayerFullText(row.address)
                let variants = VodSourceFeedRules.captionVariants(row, now: date)
                ViewThatFits(in: .horizontal) {
                    ForEach(variants.indices, id: \.self) { index in
                        Text(verbatim: variants[index].joined(separator: "\n"))
                            .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                            .lineLimit(nil)
                            // If a single part exceeds the entire column, let that part wrap too.
                            .fixedSize(horizontal: index < variants.count - 1, vertical: true)
                    }
                }
                if let line = VodSourceFeedRules.failureLine(row, now: date) {
                    HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(FlayerGlyph.sm))
                            .foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
                        Text(verbatim: line).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warningText)
                    }
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(row.address)
            .accessibilityValue(VodSourceFeedRules.spokenValue(row, now: date))
        }
    }

    /// The result of the newest manual action of one subscription, with 查看详情… when it has a list to show.
    private func noteRow(_ row: VodSourceFeedRow, _ note: VodFeedNote) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.md) {
                noteText(note)
                Spacer(minLength: 0)
                detailsButton(row, note)
            }
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                noteText(note)
                detailsButton(row, note)
            }
        }
        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: note)
    }

    private func noteText(_ note: VodFeedNote) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
            if note.isFailure {
                Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(FlayerGlyph.sm))
                    .foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
            }
            Text(verbatim: note.text).flayerFont(.cardCaption)
                .foregroundStyle(note.isFailure ? AnyShapeStyle(FlayerPalette.warningText) : AnyShapeStyle(FlayerPalette.textSecondary))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func detailsButton(_ row: VodSourceFeedRow, _ note: VodFeedNote) -> some View {
        if note.summary != nil {
            SettingsButton(VodSourceFeedRules.detailsButton) { actions.showFeedResult(row.id) }
                .accessibilityLabel(VodSourceFeedRules.detailsLabel)
                .fixedSize()
        }
    }

    private func popoverBinding(_ row: VodSourceFeedRow) -> Binding<Bool> {
        Binding(get: { intervalFeed == row.id }, set: { if !$0, intervalFeed == row.id { intervalFeed = nil } })
    }

    @ViewBuilder private func contextMenu(_ row: VodSourceFeedRow) -> some View {
        ForEach(VodSourceFeedRules.menu(for: row), id: \.action) { item in
            if item.dividerAbove { Divider() }
            Button(item.action.title) { actions.performFeed(item.action, row) }.disabled(!item.isEnabled)
        }
    }
}

/// The `…` button of a subscription: its menu, and the pop-over 修改间隔… opens, which hangs from the same button.
struct VodSourceFeedMoreButton<Popover: View>: View {
    let row: VodSourceFeedRow
    let perform: (VodFeedAction) -> Void
    @Binding var isPresented: Bool
    var onCancel: () -> Void = {}
    var hasOtherFocus: @MainActor () -> Bool = { false }
    var restoreFocus: @MainActor () -> Void = {}
    @ViewBuilder let popover: () -> Popover

    @StateObject private var anchor = HomeMenuAnchor()

    var body: some View {
        FlayerIconButton(symbol: "ellipsis", label: VodSourceFeedRules.moreLabel(host: row.host), size: FlayerMetrics.rowButton) {
            anchor.popUp(sections: Self.sections(for: row, perform: perform), onCancel: onCancel)
        }
        .background(HomeMenuAnchorView(anchor: anchor))
        .popover(isPresented: anchor.popoverPresentation(
            isPresented: $isPresented,
            hasOtherFocus: hasOtherFocus,
            restoreFocus: restoreFocus
        ), arrowEdge: .bottom) { popover() }
    }

    static func sections(for row: VodSourceFeedRow, perform: @escaping (VodFeedAction) -> Void) -> [[HomeMenuAnchor.MenuItem]] {
        var groups: [[HomeMenuAnchor.MenuItem]] = [[]]
        for item in VodSourceFeedRules.menu(for: row) {
            if item.dividerAbove { groups.append([]) }
            groups[groups.count - 1].append(HomeMenuAnchor.MenuItem(title: item.action.title, isEnabled: item.isEnabled, run: { perform(item.action) }))
        }
        return groups
    }
}

// MARK: - S7 the interval pop-over

/// The content of the pop-over that changes the interval of a subscription. A change takes effect at once; one that the store refuses
/// puts the stepper back and says why.
struct VodSourceIntervalPopover: View {
    let days: Int
    /// Sets the interval; returns the text of a refusal, nil when it was taken.
    let apply: (Int) -> String?

    @StateObject private var value = FlayerLocal<Int?>(nil)
    @StateObject private var error = FlayerLocal<String?>(nil)

    @FocusState private var stepperFocused: Bool

    private var current: Int { value.value ?? days }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            Text(FL("更新间隔")).flayerFont(.groupLabel).foregroundStyle(FlayerPalette.textPrimary)
            // The value stands left of the arrows, as the steppers of the source settings do.
            HStack(spacing: FlayerSpace.sm) {
                Text(VodSourceFeedRules.intervalText(current)).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary)
                Spacer(minLength: 0)
                Stepper(FL("更新间隔"), value: Binding(get: { current }, set: change), in: VodSourceFeedRules.dayRange)
                    .labelsHidden()
                    .focused($stepperFocused)
                    .accessibilityLabel(FL("更新间隔"))
                    .accessibilityValue(VodSourceFeedRules.intervalText(current))
            }
            Text(verbatim: VodSourceFeedRules.nextUpdateText(days: current)).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
            if let error = error.value {
                Text(verbatim: error).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warningText).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(FlayerSpace.md)
        .frame(width: FlayerMetrics.vodSourceIntervalPopoverWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        // Spec 6.6: the focus is on the stepper when the pop-over opens.
        .onAppear { DispatchQueue.main.async { stepperFocused = true } }
    }

    private func change(_ days: Int) {
        let before = current
        guard days != before else { return }
        if let text = apply(days) {
            value.value = before
            error.value = text
        } else {
            value.value = days
            error.value = nil
        }
    }
}

// MARK: - S6 the add form

struct VodSourceFeedActions {
    var subscribe: () -> Void = {}
    /// 取消: stops a running request and stays; leaves the page otherwise.
    var cancel: () -> Void = {}
}

/// S6: a list address and an interval.
struct VodSourceFeedForm: View {
    @Binding var draft: VodFeedDraft
    var actions = VodSourceFeedActions()

    @FocusState private var focused: Bool

    var body: some View {
        VodSourcePanelPage(title: VodSourceFeedRules.formTitle, isBusy: draft.isBusy,
                         status: draft.isBusy ? VodSourceFeedRules.formBusyStatus : draft.error) {
            Section {
                let label = FL("列表地址")
                let prompt = "https://example.invalid/tvbox.json"
                let invalid = VodSourceFeedRules.addressIsInvalid(draft)
                VodSourceNetworkFieldLayout(column: [(label, prompt)])
                    .row(label, invalid: invalid, warning: invalid ? FL("这不是一个网址。示例：https://example.invalid") : nil) {
                        TextField(label, text: $draft.address, prompt: Text(verbatim: prompt))
                            .focused($focused)
                            .onSubmit { if !FlayerInputOwnership.composingForCurrentEvent { actions.subscribe() } }
                    }
                    .disabled(draft.isBusy)
                LabeledContent(FL("更新间隔")) {
                    HStack(spacing: FlayerSpace.sm) {
                        Text(VodSourceFeedRules.intervalText(draft.days)).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary)
                        Stepper(FL("更新间隔"), value: $draft.days, in: VodSourceFeedRules.dayRange)
                            .labelsHidden()
                            .accessibilityLabel(FL("更新间隔"))
                            .accessibilityValue(VodSourceFeedRules.intervalText(draft.days))
                    }
                    .disabled(draft.isBusy)
                }
                SettingsNote(text: VodSourceFeedRules.formNote)
            }
        } footer: {
            VodSourceSubpageFooter {
                SettingsButton(FL("取消"), isCancel: true, action: actions.cancel)
                SettingsButton(draft.isBusy ? FL("正在订阅…") : FL("订阅", context: "button"), prominent: true, isDefault: true, action: actions.subscribe)
                    .disabled(!VodSourceFeedRules.canSubscribe(draft))
            }
        }
        .autocorrectionDisabled()
        .onAppear { DispatchQueue.main.async { focused = true } }
        .onChange(of: draft.error) { if draft.error != nil { focused = true } }
        .onChange(of: focused) { old, new in
            if old, !new, !draft.address.isEmpty { draft.addressVisited = true }
        }
    }
}

/// S6 with its calls.
struct VodSourceFeedLive: View {
    let session: FlayerSession
    var fixture: VodSourceManagerFixture? = nil
    var host = VodSourceSubpageHost()

    @StateObject private var draft = FlayerLocal(VodFeedDraft.empty)
    @StateObject private var request = FlayerLocal<Task<Void, Never>?>(nil)
    /// Counts the requests: cancelling and a new request both move it, so an older answer is never shown as the newer one's.
    @StateObject private var requestGeneration = FlayerLocal(0)

    var body: some View {
        VodSourceFeedForm(draft: Binding(get: { fixture?.feedDraft ?? draft.value }, set: { if fixture == nil { draft.value = $0 } }),
                          actions: fixture == nil ? actions : VodSourceFeedActions())
            .onDisappear {
                requestGeneration.value += 1
                request.value?.cancel()
                request.value = nil
            }
    }

    private var actions: VodSourceFeedActions {
        var actions = VodSourceFeedActions()
        actions.subscribe = subscribe
        actions.cancel = cancel
        return actions
    }

    private func subscribe() {
        draft.value.addressVisited = true
        guard VodSourceFeedRules.canSubscribe(draft.value),
              case .valid(let url) = VodSourceManagerRules.importAddressCheck(draft.value.address) else { return }
        let store = session.vod
        let days = draft.value.days
        let before = store.sources.count
        draft.value.error = nil
        draft.value.isBusy = true
        requestGeneration.value += 1
        let generation = requestGeneration.value
        request.value = Task { @MainActor in
            do {
                let feed = try await store.subscribeSourceList(url.absoluteString, everyDays: days)
                guard VodSourceManagerRules.importAnswerIsShown(generation: generation, current: requestGeneration.value) else { return }
                draft.value.isBusy = false
                request.value = nil
                host.feedAdded(feed.id, max(0, store.sources.count - before))
                host.leave()
            } catch {
                guard VodSourceManagerRules.importAnswerIsShown(generation: generation, current: requestGeneration.value) else { return }
                draft.value.isBusy = false
                request.value = nil
                draft.value.error = VodSourceManagerRules.supplyErrorText(error, context: .subscribe)
            }
        }
    }

    private func cancel() {
        guard draft.value.isBusy else { host.leave(); return }
        requestGeneration.value += 1
        request.value?.cancel()
        request.value = nil
        draft.value.isBusy = false
    }
}
