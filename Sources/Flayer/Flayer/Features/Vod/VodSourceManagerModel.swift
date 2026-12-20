import Foundation

// The rules of the source manager (UI spec 1.5): what a row says, which menu items it offers and which of them work, what the address
// field accepts, what the alerts say. Pure values; `VodSourceManagerView` draws them and `VodSourceManagerLive` does what they allow.

/// Why the last test of a source failed, as the row says it.
enum VodSourceFailureReason: Equatable, CaseIterable {
    case unreachable, timeout, unsupported, unreadable

    var text: String {
        switch self {
        case .unreachable: return FL("连不上")
        case .timeout: return FL("超时")
        case .unsupported: return FL("不是支持的接口")
        case .unreadable: return FL("返回内容看不懂")
        }
    }
}

/// The last test of a source as its row shows it.
enum VodSourceOutcome: Equatable {
    /// Never tested in this session: the row shows nothing.
    case none
    case testing
    case available(milliseconds: Int)
    case failed(VodSourceFailureReason)
    /// The test did not run or was refused for a reason of the network settings (spec 7.6).
    case policy(VodNetworkPolicyError)

    init(_ state: VodSourceTestState?, policyError: VodNetworkPolicyError? = nil) {
        if let policyError {
            self = policyError == .cancelled ? .none : .policy(policyError)
            return
        }
        switch state {
        case nil, .idle?: self = .none
        case .testing?: self = .testing
        case .finished(let result)?:
            switch result {
            case .reachable(let latency): self = .available(milliseconds: max(0, latency))
            case .unreachable: self = .failed(.unreachable)
            case .timeout: self = .failed(.timeout)
            case .unsupportedEndpoint: self = .failed(.unsupported)
            case .invalidResponse: self = .failed(.unreadable)
            }
        }
    }

    /// The text beside the glyph; nil for `.none`.
    var text: String? {
        switch self {
        case .none: return nil
        case .testing: return FL("正在测试…")
        case .available(let ms): return FL("可用 · \(ms) 毫秒")
        case .failed(let reason): return reason.text
        case .policy(let error): return VodSourceSettingsRules.networkErrorText(error)
        }
    }

    /// The SF Symbol beside the text (the spinner for `.testing` is drawn by the view); nil for `.none` and `.testing`.
    var symbol: String? {
        switch self {
        case .none, .testing: return nil
        case .available: return "checkmark.circle.fill"
        case .failed, .policy: return "xmark.octagon.fill"
        }
    }

    var isTesting: Bool { self == .testing }
}

/// One source of the list.
struct VodSourceRow: Identifiable, Equatable {
    var id: UUID
    var name: String
    /// The host only (and a non-default port): never the path or the query.
    var host: String
    var enabled: Bool
    var outcome: VodSourceOutcome
    var canMoveUp: Bool
    var canMoveDown: Bool
    /// The health mark; nil when the row has none to show (the health switch is off, or there is no record yet).
    var health: VodSourceHealthModel? = nil
    var network: VodSourceNetworkMark = .none
    var adult: VodSourceAdultMark = .none
    /// Where the source came from, as far as the row may say it: `.manual` when the switch of that origin (import, subscription) is off.
    var origin: VodSourceOrigin = .manual
    /// False while the master switch is off: the store does not test then.
    var canTest = true
    var offersRestore = false
    var offersSettings = false
    /// A row of the expanded 已隐藏 list.
    var isHidden = false
    /// What the last action of this row (other than a test) failed with.
    var actionError: String? = nil

    /// The VoiceOver label of the checkbox.
    var enableLabel: String { FL("启用 \(verbatim: name)") }
    /// The VoiceOver label and tooltip of the `…` button.
    var moreLabel: String { FL("\(verbatim: name) 的更多操作") }
}

/// What the `…` menu can do to a source.
enum VodSourceAction: Hashable, CaseIterable {
    case test, restore, settings, rename, moveUp, moveDown, moveToTop, delete

    var title: String {
        switch self {
        case .test: return FL("测试连通")
        case .restore: return FL("立即恢复")
        case .settings: return FL("源设置…")
        case .rename: return FL("重命名…")
        case .moveUp: return FL("上移")
        case .moveDown: return FL("下移")
        case .moveToTop: return FL("移到最前")
        case .delete: return FL("删除…")
        }
    }
}

struct VodSourceMenuItem: Equatable {
    var action: VodSourceAction
    var isEnabled: Bool
    var isDestructive: Bool
    /// A divider stands above the item (before 删除…).
    var dividerAbove: Bool
}

/// What the address field says about its text.
enum VodAddressCheck: Equatable {
    case empty
    case valid(URL)
    case invalid
}

/// The two fields of the add section and whether the address has been left (or sent) since it was last edited.
struct VodSourceDraft: Equatable {
    var address = ""
    var name = ""
    /// The address field lost the focus or 添加 was pressed: only now a wrong address is called wrong, never while the user types.
    var addressVisited = false
    /// The text of the last refusal of the store (the same address twice); cleared by the next edit.
    var storeError: String?

    static let empty = VodSourceDraft()
}

/// Where the keyboard focus starts when the manager opens.
enum VodSourceManagerFocus: Equatable {
    case firstSource, address
}

/// The texts of the two alerts.
struct VodSourceAlertText: Equatable {
    var title: String
    var message: String
    var confirm: String
    var cancel: String
}

@MainActor
enum VodSourceManagerRules {
    // MARK: List

    static func rows(sources: [VodSource], states: [UUID: VodSourceTestState]) -> [VodSourceRow] {
        sources.enumerated().map { index, source in
            VodSourceRow(id: source.id, name: source.name, host: source.hostDisplay, enabled: source.enabled,
                         outcome: VodSourceOutcome(states[source.id]), canMoveUp: index > 0, canMoveDown: index + 1 < sources.count)
        }
    }

    /// 全部测试 works when there is a source, the master switch is on and no test is running.
    static func canTestAll(_ rows: [VodSourceRow]) -> Bool {
        !rows.isEmpty && rows.allSatisfy(\.canTest) && !rows.contains { $0.outcome.isTesting }
    }

    /// The `…` menu of a row: only the items the row offers. 测试连通 waits for a running test of the same source (and the master switch),
    /// the moves stop at the ends of the list and are not there for a hidden row.
    static func menu(for row: VodSourceRow) -> [VodSourceMenuItem] {
        VodSourceAction.allCases.compactMap { action in
            let enabled: Bool
            switch action {
            case .test: enabled = row.canTest && !row.outcome.isTesting
            case .restore:
                guard row.offersRestore else { return nil }
                enabled = true
            case .settings:
                guard row.offersSettings else { return nil }
                enabled = true
            case .moveUp, .moveToTop:
                guard !row.isHidden else { return nil }
                enabled = row.canMoveUp
            case .moveDown:
                guard !row.isHidden else { return nil }
                enabled = row.canMoveDown
            case .rename, .delete: enabled = true
            }
            return VodSourceMenuItem(action: action, isEnabled: enabled, isDestructive: action == .delete, dividerAbove: action == .delete)
        }
    }

    /// The empty list says it in one line, and nothing else.
    static var emptyListNote: String { FL("还没有源。在下面添加一个接口地址。") }

    /// Where the focus starts: the first source's checkbox, or the address field when there is no source (or the empty state's 添加源… asked).
    static func initialFocus(rowCount: Int, focusAddress: Bool) -> VodSourceManagerFocus {
        focusAddress || rowCount == 0 ? .address : .firstSource
    }

    // MARK: Add

    /// A host alone gets `https://`; a pasted `…/api.php/provide/vod/…` is cut back before `/api.php` (both are `VodSource`'s rules).
    static func check(_ address: String) -> VodAddressCheck {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        switch VodStore.validateAddress(trimmed) {
        case .success(let url): return .valid(url)
        case .failure: return .invalid
        }
    }

    /// 添加 is dimmed while the address is empty or not an http(s) address.
    static func canAdd(_ draft: VodSourceDraft) -> Bool {
        if case .valid = check(draft.address) { return true }
        return false
    }

    /// Whether the address field is drawn as wrong: after it was left (or 添加 was pressed), and only for text that is not an address.
    static func addressIsInvalid(_ draft: VodSourceDraft) -> Bool {
        draft.addressVisited && check(draft.address) == .invalid
    }

    /// The line under the fields: the format error, or what the store refused.
    static func addressNote(_ draft: VodSourceDraft) -> String? {
        if addressIsInvalid(draft) { return FL("这不是一个网址。示例：https://example.invalid") }
        return draft.storeError
    }

    // MARK: Alerts

    static func deleteAlert(name: String) -> VodSourceAlertText {
        VodSourceAlertText(title: FL("删除“\(verbatim: name)”？"), message: FL("看过的内容会留在最近播放里，但用这个源的条目将打不开，需要换源。"),
                           confirm: FL("删除", context: "button"), cancel: FL("取消"))
    }

    static func renameAlert() -> VodSourceAlertText {
        VodSourceAlertText(title: FL("重命名源"), message: "", confirm: FL("好"), cancel: FL("取消"))
    }

    // MARK: Settings page

    /// The sentence that the sidebar shows no 影视 and nothing searches stands on the page only while the switch is off. The sources
    /// themselves stay editable either way (a source is set up first, then the section is switched on).
    static func showsOffNote(vodEnabled: Bool) -> Bool { !vodEnabled }

    // MARK: Sheet

    /// The sheet is 520 pt wide and as tall as its content, 560 pt at most (UI spec 1.5): two sections, the title and the footer take
    /// `base`, each source a row.
    static func sheetHeight(rowCount: Int) -> CGFloat {
        min(FlayerMetrics.vodSourceSheetMaxHeight,
            max(FlayerMetrics.vodSourceSheetMinHeight, FlayerMetrics.vodSourceSheetBase + FlayerMetrics.vodSourceSheetRow * CGFloat(rowCount)))
    }
}

// MARK: - 0.7.0: switches, marks and the rules that read them

/// Which entrances of the manager exist (spec 8). All false is the 0.6 picture; `make` reads them from the preferences.
struct VodSourceManagerFeatures: Equatable {
    var vodEnabled = false
    /// 源健康度.
    var health = false
    /// 导入影视源.
    var importing = false
    /// 源列表订阅 (with the import switch above it, `allowsVod(.sourceFeeds)`).
    var feeds = false
    var perSourceSearch = false
    var network = false
    /// The adult filter is in force: hidden sources exist and are listed under 已隐藏.
    var adultFilterActive = false
    var policiesUnreadable = false

    static func make(_ p: FlayerPreferences) -> Self {
        Self(vodEnabled: p.vodEnabled, health: p.allowsVod(.sourceHealth), importing: p.allowsVod(.sourceImport), feeds: p.allowsVod(.sourceFeeds),
             perSourceSearch: p.allowsVod(.streamSearch), network: p.allowsVod(.networkPolicy),
             adultFilterActive: p.vodEnabled && !p.featureOptedIn(.includeAdultResults),
             policiesUnreadable: p.vodEnabled && p.vodSourcePolicies.unreadable)
    }
}

/// What the row says about the source's own network settings.
enum VodSourceNetworkMark: Equatable {
    case none
    case active
    /// There is a record that is not used: `.sourceChanged`, `.importedRouteNotAllowed`, or `.disabled` (the switch is off).
    case paused(VodNetworkPolicyError)
}

enum VodSourceAdultMark: Equatable {
    case none
    /// 显示成人内容 is on: a visible row says 成人.
    case shown
    /// A row of the 已隐藏 list; the reason is the back end's (`hiddenReason(for:)`).
    case hidden(VodSourceHiddenReason?)
}

/// A mark of the second line of a row (at most two are drawn, in this order).
enum VodSourceRowBadge: Equatable {
    case health(VodSourceHealthModel)
    case network(active: Bool)
    case adult
}

/// The third line of a row.
struct VodSourceNoteLine: Equatable {
    var text: String
    var isWarning: Bool
}

enum VodSourceSection: Equatable {
    case sources, addSource, importExport, feeds
}

/// What the sheet's height depends on (spec 10.3).
struct VodSourceSheetLayout: Equatable {
    var rows = 0
    /// Rows with a third line.
    var tallRows = 0
    var hasHiddenSummary = false
    var hiddenRows = 0
    var hasImportSection = false
    /// nil: no subscription section; otherwise the number of subscriptions.
    var feedRows: Int? = nil
}

/// What an action of the manager failed in; the error texts depend on it (spec 5.6).
enum VodSupplyContext: Equatable {
    case importConfig, subscribe, refresh, interval, unsubscribe, configure, restore, export
}

@MainActor
extension VodSourceRow {
    /// The marks of the second line: health, network, adult, at most two.
    var badges: [VodSourceRowBadge] {
        var all: [VodSourceRowBadge] = []
        if let health { all.append(.health(health)) }
        switch network {
        case .none: break
        case .active: all.append(.network(active: true))
        case .paused: all.append(.network(active: false))
        }
        if adult != .none { all.append(.adult) }
        return Array(all.prefix(2))
    }

    /// The mark that did not fit in the second line's two places: it is voiced, not drawn.
    var allBadgeCount: Int {
        (health == nil ? 0 : 1) + (network == .none ? 0 : 1) + (adult == .none ? 0 : 1)
    }

    /// The text the second line adds after the host: 来自导入 or 来自订阅.
    var originNote: String? { VodSourceManagerRules.originNote(origin) }

    /// The third line: the first of the conditions of spec 3.2 that holds.
    func noteLine(now: Date) -> VodSourceNoteLine? { VodSourceManagerRules.noteLine(for: self, now: now) }

    /// What VoiceOver reads after the host: where it came from, then every mark (also the one that is not drawn).
    func spokenBadges(now: Date) -> [String] {
        var spoken: [String] = []
        if let originNote { spoken.append(originNote) }
        if let health { spoken.append(VodSourceHealthRules.spoken(health, now: now)) }
        switch network {
        case .none: break
        case .active: spoken.append(FL("有单独的网络设置"))
        case .paused: spoken.append(FL("网络设置未生效"))
        }
        if adult != .none { spoken.append(FL("成人源")) }
        return spoken
    }
}

@MainActor
extension VodSourceManagerRules {
    // MARK: Rows

    /// The rows of one list (the visible sources, or the hidden ones when `hidden` is true) with every mark the switches allow. With
    /// the master switch off the rows carry no new mark and cannot be tested (spec 2.5).
    static func rows(sources: [VodSource], states: [UUID: VodSourceTestState], features: VodSourceManagerFeatures,
                     health: [UUID: VodSourceHealthModel], network: [UUID: VodSourceNetworkMark],
                     hidden: Bool, errors: [UUID: String], hiddenReasons: [UUID: VodSourceHiddenReason] = [:],
                     policyErrors: [UUID: VodNetworkPolicyError] = [:]) -> [VodSourceRow] {
        sources.enumerated().map { index, source in
            // A finished test that the network settings refused says that (spec 11.3); a running one says nothing yet.
            var refusal: VodNetworkPolicyError?
            if case .finished? = states[source.id] { refusal = policyErrors[source.id] }
            var row = VodSourceRow(id: source.id, name: source.name, host: source.hostDisplay, enabled: source.enabled,
                                   outcome: VodSourceOutcome(states[source.id], policyError: refusal), canMoveUp: !hidden && index > 0,
                                   canMoveDown: !hidden && index + 1 < sources.count)
            row.isHidden = hidden
            row.canTest = features.vodEnabled
            row.offersSettings = features.vodEnabled
            row.actionError = errors[source.id]
            guard features.vodEnabled else { return row }
            if features.health, let model = health[source.id] {
                row.health = model
                if case .autoPaused = model.state { row.offersRestore = true }
            }
            switch network[source.id] ?? .none {
            case .none: break
            case .active: if features.network { row.network = .active }
            case .paused(let error): row.network = .paused(error)
            }
            if hidden {
                row.adult = .hidden(hiddenReasons[source.id])
            } else if !features.adultFilterActive, source.adult {
                row.adult = .shown
            }
            switch source.origin {
            case .manual: break
            case .importedConfig: if features.importing { row.origin = .importedConfig }
            case .feed: if features.feeds && features.importing { row.origin = source.origin }
            }
            return row
        }
    }

    /// The network mark of a source: only a source with a stored record has one (a hidden or a paused record still says so).
    static func networkMark(for source: VodSource, preferences p: FlayerPreferences) -> VodSourceNetworkMark {
        guard p.vodEnabled, !p.vodSourcePolicies.unreadable, p.vodSourcePolicies.rows[source.id.uuidString] != nil else { return .none }
        do {
            _ = try p.networkPolicy(for: source)
            return .active
        } catch let error as VodNetworkPolicyError {
            switch error {
            case .sourceChanged, .importedRouteNotAllowed, .disabled: return .paused(error)
            default: return .none
            }
        } catch {
            return .none
        }
    }

    // MARK: Sections and entrances

    /// The sections of the manager, in order (spec 1.2). Those that a switch withholds are not in the list.
    static func sections(_ f: VodSourceManagerFeatures) -> [VodSourceSection] {
        var all: [VodSourceSection] = [.sources, .addSource]
        // Every entrance needs the master switch as well as its own.
        if f.vodEnabled && f.importing { all.append(.importExport) }
        if f.vodEnabled && f.importing && f.feeds { all.append(.feeds) }
        return all
    }

    /// The banner of damaged network settings: master switch and the damaged flag only (it blocks every source, whatever the
    /// 按源设置网络 switch says).
    static func showsPoliciesBanner(_ f: VodSourceManagerFeatures) -> Bool { f.vodEnabled && f.policiesUnreadable }

    /// The 已隐藏 row: the filter is in force and something is hidden.
    static func showsHiddenSummary(_ f: VodSourceManagerFeatures, hiddenCount: Int) -> Bool {
        f.vodEnabled && f.adultFilterActive && hiddenCount > 0
    }

    static func hiddenSummaryTitle(count: Int) -> String { count == 1 ? FL("已隐藏 1 个源") : FL("已隐藏 \(count) 个源") }
    static var hiddenSummaryNote: String { FL("“显示成人内容”关闭时，标为成人的源不参与搜索和播放。") }
    static func hiddenToggleTitle(expanded: Bool) -> String { expanded ? FL("收起") : FL("显示", context: "show") }
    static func hiddenToggleLabel(expanded: Bool) -> String { expanded ? FL("收起已隐藏的源") : FL("显示已隐藏的源") }
    static var hiddenValue: String { FL("已隐藏") }

    /// The sentence under the empty list when the import is there.
    static func emptyListImportNote(_ f: VodSourceManagerFeatures) -> String? {
        f.importing ? FL("也可以在“导入与导出”里导入 TVBox 配置。") : nil
    }

    /// The line under 全部测试 while the master switch is off.
    static func testAllNote(_ f: VodSourceManagerFeatures) -> String? { f.vodEnabled ? nil : FL("打开“影视”后才能测试。") }

    static var policiesBannerText: String { FL("网络设置数据已损坏，所有源暂时无法联网。") }
    static var policiesBannerButton: String { FL("重置所有网络设置…") }
    static func restoredAnnouncement(name: String) -> String { FL("已恢复“\(verbatim: name)”") }

    static func originNote(_ origin: VodSourceOrigin) -> String? {
        switch origin {
        case .manual: return nil
        case .importedConfig: return FL("来自导入")
        case .feed: return FL("来自订阅")
        }
    }

    // MARK: The third line

    static func noteLine(for row: VodSourceRow, now: Date) -> VodSourceNoteLine? {
        if let error = row.actionError { return .init(text: error, isWarning: true) }
        if case .paused(let error) = row.network {
            switch error {
            case .sourceChanged:
                return .init(text: FL("源地址变了，原来的网络设置已暂停使用。打开“源设置…”重新保存。"), isWarning: true)
            case .importedRouteNotAllowed:
                return .init(text: FL("从配置导入的源不能使用 DoH 或代理，这个源暂时无法联网。打开“源设置…”清除。"), isWarning: true)
            case .disabled:
                return .init(text: FL("这个源有单独的网络设置；“按源设置网络”关闭时它不会联网。"), isWarning: true)
            default: break
            }
        }
        if let health = row.health, let text = VodSourceHealthRules.detailLine(health, now: now) { return .init(text: text, isWarning: false) }
        if case .hidden(let reason) = row.adult {
            switch reason {
            case .flag?: return .init(text: FL("已标为成人源。可在“源设置…”里取消标记。"), isWarning: false)
            case .nameMatch?: return .init(text: FL("名称看起来像成人分类。改名后会重新判断。"), isWarning: false)
            case .flagAndNameMatch?: return .init(text: FL("已标为成人源，名称也像成人分类。"), isWarning: false)
            case nil: return .init(text: FL("不参与搜索和播放。"), isWarning: false)
            }
        }
        return nil
    }

    // MARK: Order

    /// The arguments of `VodStore.reorderSources(fromOffsets:toOffset:)` for a drag in the visible list: the store's list also holds the
    /// hidden sources, which stay where they are.
    static func storeMove(visible: [UUID], all: [UUID], fromOffsets: IndexSet, toOffset: Int) -> (offsets: IndexSet, destination: Int) {
        let moved = IndexSet(fromOffsets.compactMap { visible.indices.contains($0) ? all.firstIndex(of: visible[$0]) : nil })
        let destination: Int
        if toOffset < visible.count, let index = all.firstIndex(of: visible[max(0, toOffset)]) {
            destination = index
        } else if let last = visible.last, let index = all.firstIndex(of: last) {
            destination = index + 1
        } else {
            destination = 0
        }
        return (moved, destination)
    }

    /// The `toOffset` that moves `id` one place up or down among the visible rows, in the store's list; nil at the ends.
    static func storeStep(of id: UUID, up: Bool, visible: [UUID], all: [UUID]) -> (offsets: IndexSet, destination: Int)? {
        guard let position = visible.firstIndex(of: id), let from = all.firstIndex(of: id) else { return nil }
        if up {
            guard position > 0, let target = all.firstIndex(of: visible[position - 1]) else { return nil }
            return (IndexSet(integer: from), target)
        }
        guard position + 1 < visible.count, let target = all.firstIndex(of: visible[position + 1]) else { return nil }
        return (IndexSet(integer: from), target + 1)
    }

    // MARK: Sizes

    /// The sheet's height from what it holds (spec 10.3), between the 0.6 limits.
    static func sheetHeight(layout: VodSourceSheetLayout) -> CGFloat {
        var height = FlayerMetrics.vodSourceSheetBase
        height += FlayerMetrics.vodSourceSheetRow * CGFloat(layout.rows - layout.tallRows)
        height += FlayerMetrics.vodSourceSheetRowTall * CGFloat(layout.tallRows)
        if layout.hasHiddenSummary { height += FlayerMetrics.vodSourceSheetHiddenRow }
        height += FlayerMetrics.vodSourceSheetRow * CGFloat(layout.hiddenRows)
        if layout.hasImportSection { height += FlayerMetrics.vodSourceSheetSectionImport }
        if let feeds = layout.feedRows { height += FlayerMetrics.vodSourceSheetSectionFeeds + FlayerMetrics.vodSourceSheetFeedRow * CGFloat(feeds) }
        return min(FlayerMetrics.vodSourceSheetMaxHeight, max(FlayerMetrics.vodSourceSheetMinHeight, height))
    }

    /// The height of a sub-page of the manager (spec 10.3).
    static func subpageHeight(_ page: VodSourceSubpage) -> CGFloat {
        switch page {
        case .importConfig: return FlayerMetrics.vodSourceImportHeight
        case .importResult(let summary):
            return max(FlayerMetrics.vodSourceImportResultMin,
                       min(FlayerMetrics.vodSourceSheetMaxHeight,
                           FlayerMetrics.vodSourceImportResultBase + FlayerMetrics.vodSourceImportResultRow * CGFloat(summary.skipped.count)))
        case .addFeed: return FlayerMetrics.vodSourceFeedHeight
        case .sourceSettings: return FlayerMetrics.vodSourceSettingsHeight
        }
    }

    /// Whether the answer of an import is shown: a file or pasted text (`generation` nil) always is; the answer of an address request
    /// only while it is still the latest one (cancelling, or a newer request, makes it stale).
    static func importAnswerIsShown(generation: Int?, current: Int) -> Bool { generation == nil || generation == current }

    /// The sources the list shows: with the master switch off every source is a row; otherwise the ones the store displays (spec 11.5 item 3).
    static func listedSources(vodEnabled: Bool, all: [VodSource], displayed: [VodSource]) -> [VodSource] { vodEnabled ? displayed : all }

    // MARK: Error texts (spec 5.6)

    /// What an error of the supply or the import says; nil when nothing is shown (the user cancelled, or the switch that offered the
    /// action has been switched off since).
    static func supplyErrorText(_ error: Error, context: VodSupplyContext, userCancelled: Bool = false) -> String? {
        if error is CancellationError { return nil }
        if let client = error as? VodClientError { return client.errorDescription }
        guard let supply = error as? VodSupplyError else { return FL("无法完成，请重试。") }
        switch supply {
        case .disabled:
            switch context {
            case .importConfig, .export: return FL("“导入影视源”已关闭。")
            case .subscribe, .refresh, .interval, .unsubscribe: return FL("“源列表订阅”已关闭。")
            case .restore: return nil
            case .configure: return FL("打开“影视”后才能修改。")
            }
        case .invalidConfig:
            switch context {
            case .subscribe, .refresh: return FL("这个列表里没有可以导入的源。")
            default: return FL("这不是可以识别的 TVBox 配置。")
            }
        case .invalidAddress: return FL("这个地址不能用。只支持公开的 http 或 https 地址，不能带登录信息。")
        case .tooLarge:
            return context == .export ? FL("配置超过 1 MiB，无法导出。") : FL("配置超过 1 MB，无法导入。")
        case .tooManySources:
            switch context {
            case .subscribe: return FL("数量超出上限：最多 32 个订阅，源列表最多 1024 个源。")
            case .refresh: return FL("源列表已满 1024 个源，这次更新没有完成。")
            case .export: return FL("一份配置最多可导出 256 个站点。")
            default: return FL("数量超出上限：一份配置最多 256 个站点，源列表最多 1024 个源。")
            }
        case .invalidOptions:
            return context == .interval ? FL("更新间隔要在 1 到 90 天之间。") : FL("超时要在 0.25 到 60 秒之间，页数要在 1 到 20 之间。")
        case .unknownSource: return FL("这个源已不存在。")
        case .unknownFeed: return FL("这个订阅已不存在。")
        case .duplicateFeed: return FL("已经订阅过这个地址。")
        case .busy: return FL("这个订阅正在更新，请稍后再试。")
        case .stale: return userCancelled ? nil : FL("设置在读取期间改变了，这次没有完成。")
        case .cooldown: return FL("这个源已自动停用，恢复后才能使用。")
        case .storage: return FL("无法保存设置。")
        }
    }

    // MARK: Alerts

    static func resetPoliciesAlert() -> VodSourceAlertText {
        VodSourceAlertText(title: FL("重置所有网络设置？"),
                           message: FL("网络设置数据已损坏。重置后，所有源的 User-Agent、DoH 与代理设置都会清除，源会改用默认方式联网。"),
                           confirm: FL("重置"), cancel: FL("取消"))
    }
}

// MARK: - 0.7.0: import, export and subscriptions

/// What the last export said, under the buttons of 导入与导出.
struct VodExportNote: Equatable {
    var text: String
    var isFailure: Bool
}

/// The result row under a subscription (the newest action of that subscription; spec 6.3).
struct VodFeedNote: Equatable {
    enum Kind: Equatable {
        case subscribed(added: Int)
        case updated(VodImportSummary)
        case failed(String)
    }

    var kind: Kind

    var isFailure: Bool {
        if case .failed = kind { return true }
        return false
    }

    /// The summary 查看详情… opens; only a refresh has one (a new subscription returns no report).
    var summary: VodImportSummary? {
        if case .updated(let summary) = kind { return summary }
        return nil
    }

    var text: String {
        switch kind {
        case .subscribed(let added): return FL("已订阅，新增 \(added) 个源。")
        case .updated(let summary):
            let changed = summary.added + summary.skipped.count
            return changed == 0 ? FL("已更新，没有变化。") : FL("已更新：新增 \(summary.added) 个源，跳过 \(summary.skipped.count) 个站点。")
        case .failed(let text): return text
        }
    }
}

/// One subscription as its row shows it.
struct VodSourceFeedRow: Identifiable, Equatable {
    var id: UUID
    /// `url.absoluteString`, as it is.
    var address: String
    /// `url.host`: the alert's title and the VoiceOver label of the `…` button.
    var host: String
    var intervalDays: Int
    var lastSuccess: Date?
    var lastFailure: VodHealthCause?
    var nextCheck: Date
    var memberCount: Int
    /// Set by the live view: the store does not publish it.
    var isRefreshing = false
    var note: VodFeedNote? = nil
}

/// The menu of a subscription (the `…` button and the right click).
enum VodFeedAction: Hashable, CaseIterable {
    case refresh, interval, unsubscribe

    var title: String {
        switch self {
        case .refresh: return FL("立即更新")
        case .interval: return FL("修改间隔…")
        case .unsubscribe: return FL("取消订阅…")
        }
    }
}

struct VodFeedMenuItem: Equatable {
    var action: VodFeedAction
    var isEnabled: Bool
    var dividerAbove: Bool
}

extension VodImportSummary {
    /// Nothing came of the file: no site at all.
    var hasNoSites: Bool { added == 0 && existing == 0 && skipped.isEmpty }
    /// Sites were there and none could be taken over.
    var importedNothing: Bool { added == 0 && existing == 0 && !skipped.isEmpty }
}

@MainActor
extension VodSourceManagerRules {
    // MARK: Gates of the sub-pages (spec 1.3)

    /// The page a switch change leaves open: the page itself while its switch is on, else nil (the host returns to the list or closes).
    static func gatedPage(_ page: VodSourceSubpage?, features f: VodSourceManagerFeatures) -> VodSourceSubpage? {
        guard let page else { return nil }
        switch page {
        case .importConfig, .importResult: return f.vodEnabled && f.importing ? page : nil
        case .addFeed: return f.vodEnabled && f.importing && f.feeds ? page : nil
        case .sourceSettings: return f.vodEnabled ? page : nil
        }
    }

    // MARK: 导入与导出

    static var importExportTitle: String { FL("导入与导出") }
    static var importButton: String { FL("导入 TVBox 配置…") }
    static var exportButton: String { FL("导出影视源…") }
    static var importExportNote: String { FL("导入会把配置里能直接访问的苹果CMS 接口站点加进源列表。导出的文件不含订阅地址、健康记录与网络设置。") }
    static var exportFileName: String { FL("Flayer 影视源.json") }

    static func exportDone(fileName: String) -> VodExportNote { .init(text: FL("已导出到“\(verbatim: fileName)”。"), isFailure: false) }

    static func exportFailed(_ error: Error) -> VodExportNote {
        if let supply = error as? VodSupplyError,
           supply == .disabled || supply == .tooLarge || supply == .tooManySources {
            return .init(text: supplyErrorText(supply, context: .export) ?? FL("无法写入这个文件。"), isFailure: true)
        }
        return .init(text: FL("无法写入这个文件。"), isFailure: true)
    }

    // MARK: S3 (spec 5)

    /// http or https with a host, after the edges are cut. Finer rules (a query, a private address, credentials) are the back end's.
    static func importAddressCheck(_ address: String) -> VodAddressCheck {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return .invalid }
        return .valid(url)
    }

    /// 导入 works for an address that is one, or a JSON that has text, and not while a request runs.
    static func canImport(_ draft: VodImportDraft) -> Bool {
        guard !draft.isBusy else { return false }
        switch draft.mode {
        case .address:
            if case .valid = importAddressCheck(draft.address) { return true }
            return false
        case .json:
            return !draft.json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    static func importAddressIsInvalid(_ draft: VodImportDraft) -> Bool {
        draft.mode == .address && draft.addressVisited && importAddressCheck(draft.address) == .invalid
    }

    /// The line under the address field: the format error (the same sentence as the add section's), else what the page says about it.
    static func importAddressNote(_ draft: VodImportDraft, feedsOffered: Bool) -> String {
        if importAddressIsInvalid(draft) { return FL("这不是一个网址。示例：https://example.invalid") }
        return importAddressHint(feedsOffered: feedsOffered)
    }

    static func importAddressHint(feedsOffered: Bool) -> String {
        guard feedsOffered else { return FL("Flayer 会读取这个地址一次。") }
        // Two sentences of one note: Chinese and Japanese write them without a space.
        let joint: String
        switch FlayerL10n.current {
        case .zhHans, .zhHant, .ja: joint = ""
        default: joint = " "
        }
        return FL("Flayer 会读取这个地址一次。") + joint + FL("要按间隔自动更新，请改用“添加订阅…”。")
    }

    static var importFileNote: String { FL("只导入能直接访问的苹果CMS 接口站点；需要脚本或插件的站点会被跳过并列出原因。配置不超过 1 MB，最多 256 个站点。") }
    static var importPageTitle: String { FL("导入 TVBox 配置") }
    static var importBusyStatus: String { FL("正在读取配置…") }

    // MARK: S4 (spec 5.7)

    static var importResultTitle: String { FL("导入结果") }
    static var skippedSitesTitle: String { FL("跳过的站点") }

    /// The sentence of the notice: the segments with a count above 0 joined by " · ", or the one of the two special cases.
    static func importSummaryText(_ s: VodImportSummary) -> String {
        if s.hasNoSites { return FL("配置里没有站点。") }
        if s.importedNothing { return FL("没有可以导入的站点") }
        var parts: [String] = []
        if s.added > 0 { parts.append(s.added == 1 ? FL("新增 1 个源") : FL("新增 \(s.added) 个源")) }
        if s.existing > 0 { parts.append(s.existing == 1 ? FL("1 个已在源列表里") : FL("\(s.existing) 个已在源列表里")) }
        if !s.skipped.isEmpty { parts.append(s.skipped.count == 1 ? FL("跳过 1 个站点") : FL("跳过 \(s.skipped.count) 个站点")) }
        return parts.joined(separator: " · ")
    }

    enum ImportSummaryTone: Equatable { case success, info, warning }

    static func importSummaryTone(_ s: VodImportSummary) -> ImportSummaryTone {
        s.hasNoSites ? .info : s.importedNothing ? .warning : .success
    }

    static func importSummarySymbol(_ s: VodImportSummary) -> String {
        switch importSummaryTone(s) {
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle"
        case .warning: return "exclamationmark.triangle.fill"
        }
    }

    /// The notes under the notice: what the new sources do, and how many of them the adult filter hides.
    static func importSummaryNotes(_ s: VodImportSummary) -> [String] {
        var notes: [String] = []
        if s.added > 0 { notes.append(FL("新增的源已加入源列表，和手动添加的源一起参与搜索与自动选线。")) }
        if s.hiddenAdult > 0 {
            notes.append(s.hiddenAdult == 1 ? FL("其中 1 个标为成人源，已按“显示成人内容”的设置隐藏。")
                                            : FL("其中 \(s.hiddenAdult) 个标为成人源，已按“显示成人内容”的设置隐藏。"))
        }
        return notes
    }

    /// What VoiceOver says when the page opens.
    static func importSummarySpoken(_ s: VodImportSummary) -> String { FL("导入完成：\(verbatim: importSummaryText(s))") }

    static func skipText(_ reason: VodImportSkip) -> String {
        switch reason {
        case .malformed: return FL("条目格式不正确")
        case .scriptOrPlugin: return FL("需要脚本或插件，暂不支持")
        case .xmlNotSupported: return FL("只提供 XML 接口，暂不支持")
        case .unsupportedProtocol: return FL("站点类型不支持")
        case .notDirectCMS: return FL("不是可以直接访问的苹果CMS 接口")
        case .unsafeEndpoint: return FL("地址不安全或不是公开地址")
        case .searchDisabled: return FL("站点关闭了搜索")
        case .duplicate: return FL("与配置里前面的站点重复")
        case .limit: return FL("超出数量上限")
        }
    }

    /// 第 N 个, with the configuration's name when the back end gives one.
    static func skippedLabel(_ line: VodImportSummary.VodSkippedLine) -> String {
        if let name = line.name, !name.isEmpty { return FL("第 \(line.ordinal) 个 · \(verbatim: name)") }
        return FL("第 \(line.ordinal) 个")
    }

    /// The skipped lines in the order of the configuration.
    static func orderedSkips(_ s: VodImportSummary) -> [VodImportSummary.VodSkippedLine] { s.skipped.sorted { $0.ordinal < $1.ordinal } }

    // MARK: Subscriptions (spec 6)

    /// The rows of the subscriptions: the store's records with what only the live view knows (a running refresh, the newest result).
    static func feedRows(_ feeds: [VodSourceFeed], refreshing: Set<UUID>, notes: [UUID: VodFeedNote]) -> [VodSourceFeedRow] {
        feeds.map { feed in
            VodSourceFeedRow(id: feed.id, address: feed.url.absoluteString, host: feed.url.host ?? feed.url.absoluteString,
                             intervalDays: feed.intervalDays, lastSuccess: feed.lastSuccess, lastFailure: feed.lastFailure,
                             nextCheck: feed.nextCheck, memberCount: feed.members.count, isRefreshing: refreshing.contains(feed.id),
                             note: notes[feed.id])
        }
    }
}

/// What a snapshot draws instead of the store: the sources, their last tests and the add section.
struct VodSourceManagerFixture: Equatable {
    var sources: [VodSource]
    var states: [UUID: VodSourceTestState] = [:]
    var draft = VodSourceDraft.empty
    var vodEnabled = true
    /// The switches the picture is drawn with; nil is the master switch as `vodEnabled` says it and every other switch off.
    var features: VodSourceManagerFeatures? = nil
    var healthModels: [UUID: VodSourceHealthModel] = [:]
    var network: [UUID: VodSourceNetworkMark] = [:]
    /// The sources the adult filter hides, and why.
    var hidden: [VodSource] = []
    var hiddenReasons: [UUID: VodSourceHiddenReason] = [:]
    var hiddenExpanded = false
    var errors: [UUID: String] = [:]
    /// The clock of the picture; nil is the real one.
    var now: Date? = nil
    var feeds: [VodSourceFeedRow] = []
    /// The page the picture shows instead of the list.
    var subpage: VodSourceSubpage? = nil
    var importDraft = VodImportDraft.empty
    var feedDraft = VodFeedDraft.empty
    var exportNote: VodExportNote? = nil
    /// The source-settings page of a picture: how the network settings of the source stand, the edited draft (nil shows the stored
    /// values) and what the page says besides it.
    var settingsNetworkState = VodSourceNetworkState.normal
    var settingsDraft: VodSourceSettingsDraft? = nil
    var settingsStatus = VodSourceSettingsStatus()

    var resolvedFeatures: VodSourceManagerFeatures { features ?? VodSourceManagerFeatures(vodEnabled: vodEnabled) }
}
