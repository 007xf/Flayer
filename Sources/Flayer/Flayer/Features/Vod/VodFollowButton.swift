import AppKit
import SwiftUI

// The follow button of the 影视 detail card (third slot), its menu and status line, the dialog that asks before 取消追更, and what the
// layer does to the store when the user follows, checks, unfollows or changes the preferences. The rules are pure; the views read plain
// values; the operations are the one place that calls `VodDiscoveryCenter`.

// MARK: - Model

/// What the third slot shows. nil in `VodDetailData.follow`: nothing is drawn there.
struct VodFollowButtonModel: Equatable {
    enum Kind: Equatable { case follow, following, offerUpcoming, waitingPremiere }

    var kind: Kind
    var recordID: UUID?
    /// The title as the follow record names it, for the confirmation.
    var titleName: String
    var watchedThrough: Int = 0
    var isPaused = false
    var isChecking = false
    /// The record waits for the premiere while 提前追更未开播的剧 is off.
    var upcomingSwitchOff = false
    var showsPreferencesItem = false
    /// `list()` failed: the button is there, disabled, and the line says why.
    var isUnreadable = false
    var note: VodFollowNote? = nil
}

/// What this session knows about the last thing the follow button did.
enum VodFollowNote: Equatable {
    case checked(newEpisodes: [Int])
    case checkFailed(VodFollowError)
    case followFailed(VodFollowError)
    case prefsFailed(VodFollowError)
}

/// A note, with the title it was made for: it is shown for that title only.
struct VodFollowNoteEntry: Equatable {
    var titleKey: String
    var note: VodFollowNote
}

/// The four switches that decide what the third slot offers (each already includes the master and the parent switch).
struct VodFollowSwitches: Equatable {
    var follow: Bool
    var preferences: Bool
    var upgrades: Bool
    var upcoming: Bool

    static let off = VodFollowSwitches(follow: false, preferences: false, upgrades: false, upcoming: false)

    init(follow: Bool, preferences: Bool, upgrades: Bool, upcoming: Bool) {
        self.follow = follow
        self.preferences = preferences
        self.upgrades = upgrades
        self.upcoming = upcoming
    }

    init(_ prefs: FlayerPreferences) {
        self.init(follow: prefs.allowsVod(.seriesSubscriptions), preferences: prefs.allowsVod(.subscriptionPreferences),
                  upgrades: prefs.allowsVod(.subscriptionUpgrades), upcoming: prefs.allowsVod(.upcomingSubscriptions))
    }
}

struct VodFollowMenuItem: Equatable {
    enum Kind: Equatable { case preferences, checkNow, unfollow }
    var kind: Kind
    var title: String
    var isEnabled = true
}

// MARK: - Rules

extension VodFollowRules {
    /// The episodes seen from 1 on without a gap: {1,2,3,5} is 3.
    static func watchedThrough(_ watch: VodTitleWatchSummary) -> Int {
        var n = 0
        while watch.watchedEpisodes.contains(n + 1) { n += 1 }
        return n
    }

    /// The title has loaded and has nothing to play yet.
    static func isUnaired(_ data: VodDetailData) -> Bool {
        !data.isLoadingDetail && !data.title.needsDetailLoad && VodDetailRules.allSelections(data.title).isEmpty
    }

    /// The third slot of `title`, or nil when it offers nothing (spec 9: every entry needs its switch and the master).
    static func model(title: VodTitle, data: VodDetailData, records: Result<[VodFollowRecord], VodFollowError>, switches: VodFollowSwitches,
                      checking: Set<UUID>, note: VodFollowNote?) -> VodFollowButtonModel? {
        guard switches.follow else { return nil }
        let isSeries = VodDetailRules.kind(title) == .series
        let offersUpcoming = switches.upcoming && isUnaired(data)
        let list: [VodFollowRecord]
        switch records {
        case .failure(let error):
            if error == .disabled { return nil }
            guard isSeries || offersUpcoming else { return nil }
            return VodFollowButtonModel(kind: offersUpcoming ? .offerUpcoming : .follow, recordID: nil, titleName: title.title, isUnreadable: true, note: note)
        case .success(let records):
            list = records
        }
        let showsPreferences = switches.preferences || switches.upgrades
        if let record = record(for: title, in: list) {
            let waiting = record.isUpcoming && record.waitingForPremiere
            let kind: VodFollowButtonModel.Kind = waiting && switches.upcoming ? .waitingPremiere : .following
            return VodFollowButtonModel(kind: kind, recordID: record.id, titleName: record.title, watchedThrough: record.watchedThrough,
                                        isPaused: !record.enabled, isChecking: checking.contains(record.id),
                                        upcomingSwitchOff: waiting && !switches.upcoming, showsPreferencesItem: showsPreferences, note: note)
        }
        if offersUpcoming { return VodFollowButtonModel(kind: .offerUpcoming, recordID: nil, titleName: title.title, note: note) }
        if isSeries { return VodFollowButtonModel(kind: .follow, recordID: nil, titleName: title.title, note: note) }
        return nil
    }

    static func buttonTitle(_ m: VodFollowButtonModel) -> String {
        switch m.kind {
        case .follow: return FL("追更", context: "按钮")  // l10n-ignore: context tag
        case .following: return FL("追更中")
        case .offerUpcoming: return FL("开播提醒")
        case .waitingPremiere: return FL("等待开播")
        }
    }

    static func buttonSymbol(_ m: VodFollowButtonModel) -> String {
        switch m.kind {
        case .follow, .offerUpcoming: return "bell"
        case .following, .waitingPremiere: return "bell.fill"
        }
    }

    /// Only the two states that follow something have a menu.
    static func hasMenu(_ m: VodFollowButtonModel) -> Bool { m.kind == .following || m.kind == .waitingPremiere }

    /// The menu in groups: 追更偏好… (only when a preference switch is on) and 立即检查, then 取消追更….
    static func menu(_ m: VodFollowButtonModel) -> [[VodFollowMenuItem]] {
        guard hasMenu(m) else { return [] }
        var first: [VodFollowMenuItem] = []
        if m.showsPreferencesItem { first.append(VodFollowMenuItem(kind: .preferences, title: FL("追更偏好…"))) }
        first.append(VodFollowMenuItem(kind: .checkNow, title: m.isChecking ? FL("正在检查…") : FL("立即检查"),
                                       isEnabled: !m.isChecking && !m.upcomingSwitchOff))
        return [first, [VodFollowMenuItem(kind: .unfollow, title: FL("取消追更…"))]]
    }

    /// The one line under the buttons. Order: a failure, a check in progress, a finished check, paused, the wait for a premiere, the usual line.
    static func statusLine(_ m: VodFollowButtonModel) -> (text: String, isWarning: Bool, showsSpinner: Bool)? {
        if m.isUnreadable { return (FL("无法读取追更记录。"), true, false) }
        switch m.note {
        case .checkFailed(let error)?:
            if let text = VodFollowListRules.message(for: error) { return (FL("无法检查：\(verbatim: text)"), true, false) }
        case .followFailed(let error)?:
            if let text = VodFollowListRules.message(for: error) { return (FL("无法追更：\(verbatim: text)"), true, false) }
        default: break
        }
        guard hasMenu(m) else { return nil }
        if m.isChecking { return (FL("正在检查新集…"), false, true) }
        if case .checked(let episodes)? = m.note { return (checkedText(newEpisodes: episodes), false, false) }
        if m.isPaused { return (FL("已暂停追更。可以在“影视 › 追更”里继续。"), false, false) }
        if m.upcomingSwitchOff { return (FL("“提前追更未开播的剧”已关闭，开播前不会检查这部剧。"), false, false) }
        if m.kind == .waitingPremiere { return (FL("开播后会在首页提醒你。"), false, false) }
        return (m.watchedThrough > 0 ? FL("已看到第 \(m.watchedThrough) 集") : FL("还没有看过"), false, false)
    }

    /// 检查完成，没有新集。 / 检查完成：有新的第 5、6 集。 (at most five numbers, then 等)
    static func checkedText(newEpisodes: [Int]) -> String {
        let numbers = newEpisodes.sorted()
        guard !numbers.isEmpty else { return FL("检查完成，没有新集。") }
        let listed = numbers.prefix(5).map(String.init).joined(separator: FL("、"))
        return numbers.count > 5 ? FL("检查完成：有新的第 \(verbatim: listed) 集等。") : FL("检查完成：有新的第 \(verbatim: listed) 集。")
    }

    static func confirmTitle(_ name: String) -> String { FL("取消追更“\(verbatim: name)”？") }

    static var confirmMessage: String { FL("不再检查这部剧的新集，首页也不再显示它的剧集更新。播放记录不受影响。") }

    /// What a screen reader says after the button's title, and its hint.
    static func spokenValue(_ m: VodFollowButtonModel) -> String? { statusLine(m)?.text }

    static func spokenHint(_ m: VodFollowButtonModel) -> String {
        switch m.kind {
        case .follow: return FL("有新集时在首页提示你")
        case .offerUpcoming: return FL("开播后在首页提示你")
        case .following, .waitingPremiere: return FL("打开追更菜单")
        }
    }
}

// MARK: - Views

/// The third slot: 追更, 追更中, 开播提醒 or 等待开播. The two states that follow something open the menu (a click, a right click or the
/// default action of VoiceOver); the others act at once.
struct VodFollowButton: View {
    let model: VodFollowButtonModel
    var actions: VodDetailActions
    /// The popover's content; nil: there is none to show.
    var preferences: VodFollowPreferencesModel? = nil
    @Binding var preferencesOpen: Bool

    @StateObject private var anchor = HomeMenuAnchor()
    @FocusState private var focused: Bool
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        FlayerPillButton(title: VodFollowRules.buttonTitle(model), symbol: VodFollowRules.buttonSymbol(model), size: .hero,
                         isEnabled: !model.isUnreadable, action: press)
            .focused($focused)
            .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: model.kind)
            .background(HomeMenuAnchorView(anchor: anchor))
            .overlay { if VodFollowRules.hasMenu(model) { VodRightClickCatcher(action: openMenu) } }
            .roomPopover(isPresented: $preferencesOpen)
            .popover(isPresented: anchor.popoverPresentation(
                isPresented: $preferencesOpen,
                restoreFocus: { focused = true }
            ), arrowEdge: .bottom) {
                if let preferences, VodFollowPreferencesRules.hasContent(preferences) {
                    VodFollowPreferencesPopover(model: preferences, apply: actions.setFollowPreferences)
                }
            }
            .onKeyPress(keys: [.return, KeyEquivalent("\u{F735}")]) { key in
                guard VodFollowRules.hasMenu(model), !model.isUnreadable, !FlayerInputOwnership.composingForCurrentEvent,
                      key.key == KeyEquivalent("\u{F735}") || key.modifiers == .control else { return .ignored }
                openMenu()
                return .handled
            }
            .onChange(of: model.kind) { AccessibilityNotification.Announcement(VodFollowRules.buttonTitle(model)).post() }
            .accessibilityLabel(VodFollowRules.buttonTitle(model))
            .accessibilityValue(VodFollowRules.spokenValue(model) ?? "")
            .accessibilityHint(VodFollowRules.spokenHint(model))
    }

    private func press() {
        switch model.kind {
        case .follow: actions.follow()
        case .offerUpcoming: actions.followUpcoming()
        case .following, .waitingPremiere: openMenu()
        }
    }

    private func openMenu() {
        guard VodFollowRules.hasMenu(model), !model.isUnreadable else { return }
        let sections = VodFollowRules.menu(model).map { group in
            group.map { item in
                HomeMenuAnchor.MenuItem(title: item.title, isEnabled: item.isEnabled, run: { run(item.kind) })
            }
        }
        anchor.popUp(sections: sections, onCancel: { focused = true })
    }

    private func run(_ kind: VodFollowMenuItem.Kind) {
        switch kind {
        case .preferences: if model.showsPreferencesItem && preferences != nil { preferencesOpen = true }
        case .checkNow: actions.checkFollow()
        case .unfollow: actions.unfollow()
        }
    }
}

/// Takes the right mouse button over the view it covers and hands every other event to the view below.
struct VodRightClickCatcher: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> CatcherView { CatcherView(action: action) }
    func updateNSView(_ view: CatcherView, context: Context) { view.action = action }

    final class CatcherView: NSView {
        var action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let type = NSApp.currentEvent?.type, type == .rightMouseDown || type == .rightMouseUp else { return nil }
            return super.hitTest(point)
        }

        override func rightMouseDown(with event: NSEvent) { action() }
    }
}

/// The line under the buttons: the state of the follow, or what went wrong. Nothing is drawn when there is nothing to say.
struct VodFollowStatusLine: View {
    let model: VodFollowButtonModel
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let line = VodFollowRules.statusLine(model) {
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.gap) {
                    if line.showsSpinner {
                        VodBusySpinner()
                    } else if line.isWarning {
                        Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(13)).foregroundStyle(FlayerPalette.warning).accessibilityHidden(true)
                    }
                    Text(line.text).flayerFont(.roomCaption)
                        .foregroundStyle(line.isWarning ? FlayerPalette.textPrimary : FlayerPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: VodFollowRules.statusLine(model)?.text)
    }
}

// MARK: - Dialogs

/// The content of the 取消追更 confirmation: the red button is not the default, so Return answers 取消.
struct VodUnfollowDialogContent: View {
    let name: String
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        FlayerDialogFrame(title: VodFollowRules.confirmTitle(name), symbol: "bell.slash", message: VodFollowRules.confirmMessage,
                          confirmTitle: FL("取消追更"), isDestructive: true, onCancel: onCancel, onConfirm: onConfirm) { EmptyView() }
    }
}

/// The content of the confirmation of 从影院移除…: removing a title takes its list mark and tags with it.
struct VodCinemaRemoveDialogContent: View {
    let name: String
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        FlayerDialogFrame(title: FL("从影院移除“\(verbatim: name)”？"), symbol: "trash",
                          message: FL("原文件不会被删除。扫描到的影片可以在“已移除的影片”里恢复，手动添加的影片需要重新添加。"),
                          confirmTitle: FL("从影院移除"), isDestructive: true, onCancel: onCancel, onConfirm: onConfirm) { EmptyView() }
    }
}

/// The dialogs the detail layer asks. The live ones are the two panels below; a test gives its answers directly.
struct VodFollowDialogAnswers {
    var confirmUnfollow: @MainActor (_ name: String, _ window: NSWindow?) async -> Bool
    var confirmCinemaRemove: @MainActor (_ name: String, _ window: NSWindow?) async -> Bool

    @MainActor static let live = VodFollowDialogAnswers(
        confirmUnfollow: { await VodFollowDialogs.confirmUnfollow(name: $0, window: $1) },
        confirmCinemaRemove: { await VodFollowDialogs.confirmCinemaRemove(name: $0, window: $1) })
}

@MainActor
enum VodFollowDialogs {
    static func confirmUnfollow(name: String, window: NSWindow?) async -> Bool {
        let answer: Bool? = await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWidth) { finish in
            VodUnfollowDialogContent(name: name, onCancel: { finish(false) }, onConfirm: { finish(true) })
        }
        return answer == true
    }

    static func confirmCinemaRemove(name: String, window: NSWindow?) async -> Bool {
        let answer: Bool? = await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWidth) { finish in
            VodCinemaRemoveDialogContent(name: name, onCancel: { finish(false) }, onConfirm: { finish(true) })
        }
        return answer == true
    }
}

// MARK: - Operations

/// What the buttons of the third slot do to the follow store. Each returns what went wrong, nil when it worked.
@MainActor
enum VodFollowOperations {
    enum UnfollowOutcome: Equatable { case cancelled, done, failed(VodFollowError) }

    static func error(_ error: Error) -> VodFollowError { error as? VodFollowError ?? .unavailable }

    /// 追更: the record starts at the episodes the title's watch history covers without a gap.
    static func follow(title: VodTitle, watch: VodTitleWatchSummary, store: VodStore) -> VodFollowError? {
        do {
            _ = try store.discovery.subscribe(title: title.title, year: title.year, season: title.season,
                                              watchedThrough: VodFollowRules.watchedThrough(watch))
            return nil
        } catch { return Self.error(error) }
    }

    /// 开播提醒. A title that is followed already comes back as its record: nothing to report.
    static func followUpcoming(title: VodTitle, store: VodStore) -> VodFollowError? {
        do {
            _ = try store.discovery.subscribeUpcoming(title: title.title, year: title.year, season: title.season)
            return nil
        } catch { return Self.error(error) }
    }

    /// 立即检查: what became known between the call and its answer is the new episodes.
    static func check(id: UUID, store: VodStore) async -> VodFollowNote {
        let before = (try? store.discovery.list())?.first { $0.id == id }?.knownEpisodes
        do {
            let record = try await store.discovery.checkNow(id)
            return .checked(newEpisodes: record.knownEpisodes.subtracting(before ?? record.knownEpisodes).sorted())
        } catch { return .checkFailed(Self.error(error)) }
    }

    /// 取消追更…: nothing is written unless the answer is yes.
    static func unfollow(id: UUID, name: String, store: VodStore, window: NSWindow?, dialogs: VodFollowDialogAnswers? = nil) async -> UnfollowOutcome {
        let dialogs = dialogs ?? .live
        guard await dialogs.confirmUnfollow(name, window) else { return .cancelled }
        do {
            try store.discovery.unsubscribe(id)
            return .done
        } catch { return .failed(Self.error(error)) }
    }

    static func setPreferences(_ preferences: VodFollowPreferences, id: UUID, store: VodStore) -> VodFollowError? {
        do {
            try store.discovery.setPreferences(preferences, for: id)
            return nil
        } catch { return Self.error(error) }
    }

    /// The popover's values for the record of the open title; lines come from the title's offers, those of the preferred source when one is set.
    static func preferencesModel(record: VodFollowRecord, title: VodTitle, store: VodStore, switches: VodFollowSwitches,
                                 note: VodFollowNote?) -> VodFollowPreferencesModel {
        let enabled = store.enabledSources.map { VodFollowPreferencesModel.Source(id: $0.id, name: $0.name) }
        var names: [String] = []
        for offer in title.offers where record.preferences.preferredSourceID == nil || offer.source.id == record.preferences.preferredSourceID {
            for line in VodDetailRules.playableLines(offer) {
                let name = VodDetailRules.lineName(line)
                if !names.contains(name) { names.append(name) }
            }
        }
        let saved = record.preferences.preferredSourceID
        let failure: String?
        if case .prefsFailed(let error)? = note { failure = VodFollowPreferencesRules.failureText(error) } else { failure = nil }
        return VodFollowPreferencesModel(
            current: record.preferences, showsChoices: switches.preferences, showsUpgrade: switches.upgrades, sources: enabled, lineNames: names,
            failure: failure,
            unavailableSourceName: saved.flatMap { id in store.sourceRowsForDisplay.first { $0.id == id }?.name })
    }
}
