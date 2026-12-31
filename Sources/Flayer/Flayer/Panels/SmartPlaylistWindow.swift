import AppKit
import SwiftUI

extension FlayerMetrics {
    static let utilitySmartPlaylistsSize = CGSize(width: 780, height: 560)
    static let utilitySmartPlaylistsMinimum = CGSize(width: 520, height: 420)
    static let smartPlaylistSidebarWidth: CGFloat = 220
    /// Both columns have a header and a footer of one height, so that their rules meet.
    static let smartPlaylistHeaderHeight: CGFloat = 48
    static let smartPlaylistFooterHeight: CGFloat = 32
    static let smartPlaylistNarrowBreakpoint: CGFloat = 640
}

/// The window of the saved smart playlists: the lists on the left, the items that match the selected one on the right. The conditions are
/// saved rules; the matches are worked out again from the library each time. Playing and queueing are explicit; nothing plays by itself.
enum SmartPlaylistWindow {
    static let windowID = "smart-playlists"

    /// Whether the window may open under `p` (the master switch and its own switch).
    static func isAllowed(_ p: FlayerPreferences) -> Bool { p.allowsLocal(.smartPlaylists) }

    /// Opens the window (or brings the open one forward). With the switch off nothing opens.
    @MainActor static func present(session: FlayerSession) { present(session: session, preferences: FlayerPreferencesStore.shared.value) }

    /// The same, under the given preferences (the tests).
    @MainActor static func present(session: FlayerSession, preferences: FlayerPreferences) {
        guard isAllowed(preferences) else { return }
        if FlayerUtilityWindows.window(id: windowID) != nil, SmartPlaylistWindowRegistry.controller != nil {
            FlayerUtilityWindows.window(id: windowID)?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = SmartPlaylistController(session: session)
        SmartPlaylistWindowRegistry.controller = controller
        FlayerUtilityWindows.present(id: windowID, title: FL("智能列表"),
                                     size: NSSize(width: FlayerMetrics.utilitySmartPlaylistsSize.width, height: FlayerMetrics.utilitySmartPlaylistsSize.height),
                                     minSize: NSSize(width: FlayerMetrics.utilitySmartPlaylistsMinimum.width, height: FlayerMetrics.utilitySmartPlaylistsMinimum.height),
                                     sizingOptions: [], parent: session.window, stage: session.ui.stage, onClose: {
            controller.stop()
            if SmartPlaylistWindowRegistry.controller === controller { SmartPlaylistWindowRegistry.controller = nil }
        }) {
            SmartPlaylistWindowLive(controller: controller)
        }
        if let window = FlayerUtilityWindows.window(id: windowID) {
            controller.startWatching(window: window)
        }
    }
}

/// The controller of the open window (there is at most one).
@MainActor enum SmartPlaylistWindowRegistry {
    static weak var controller: SmartPlaylistController?
}

// MARK: - Rules

/// What the window shows for a back-end error: where, in which words, and what it asks the controller to do about it.
struct SmartPlaylistErrorPresentation: Equatable {
    enum Place: Equatable { case pane, status, silent }
    enum Action: Equatable { case none, retry, useLocalFiles, delete }
    var place: Place
    var title: String?
    var message: String
    var action: Action = .none
    /// The stored lists changed under the window: read them again.
    var reloadsLists = false
    /// The matches changed under the window: ask for the first page again.
    var refetchesFirstPage = false
    /// The scope is gone: back to the local files.
    var resetsScope = false
    /// The title can carry the whole error. Keep the status text for contexts with no title.
    var titleIsSufficient = false
    var paneMessage: String? { place == .pane && !titleIsSufficient ? message : nil }

    var actionTitle: String? {
        switch action {
        case .none: nil
        case .retry: FL("重试")
        case .useLocalFiles: FL("本机文件")
        case .delete: FL("删除…")
        }
    }
}

enum SmartPlaylistWindowRules {
    struct ScopeChoice: Equatable, Identifiable {
        let id: String
        let title: String
        let scope: SmartPlaylistScope
    }

    /// Where a back-end call was made from (the same error reads differently in each).
    enum Stage: Equatable { case list, page, more, play, remove }

    static let localScopeID = "local"
    static let pageSize = 50

    static var localChoice: ScopeChoice { ScopeChoice(id: localScopeID, title: FL("本机文件"), scope: .local) }

    /// The local files, then (history on) each connected cloud account.
    static func scopes(accounts: [CloudAccount], historyOn: Bool) -> [ScopeChoice] {
        var choices = [localChoice]
        guard historyOn else { return choices }
        for account in accounts where account.state == .connected {
            let reference = CloudAccountReference(service: account.service, key: account.id)
            choices.append(ScopeChoice(id: account.service.providerKey + "/" + account.id,
                                       title: "\(account.service.productName) · \(account.displayName)",
                                       scope: .cloud(reference)))
        }
        return choices
    }

    static func countText(shown: Int, hasMore: Bool) -> String {
        hasMore ? FL("已显示 \(shown) 项，还有更多") : FL("已显示 \(shown) 项")
    }

    /// The list that stays selected after `removed` is gone: the next one, else the one before it; nil when it was the only one.
    static func neighbour(after removed: UUID, in summaries: [SmartPlaylistSummary]) -> UUID? {
        guard let index = summaries.firstIndex(where: { $0.id == removed }) else { return nil }
        if index + 1 < summaries.count { return summaries[index + 1].id }
        return index > 0 ? summaries[index - 1].id : nil
    }

    static func isNarrow(width: CGFloat) -> Bool { width < FlayerMetrics.smartPlaylistNarrowBreakpoint }

    private final class DurationFormatterCache: @unchecked Sendable {
        private let lock = NSLock()
        private var formatters: [FlayerL10n.Language: DateComponentsFormatter] = [:]

        func string(from seconds: Double, language: FlayerL10n.Language, locale: Locale) -> String? {
            lock.lock()
            defer { lock.unlock() }
            let formatter: DateComponentsFormatter
            if let cached = formatters[language] {
                formatter = cached
            } else {
                let made = DateComponentsFormatter()
                made.unitsStyle = .full
                made.allowedUnits = [.hour, .minute, .second]
                var calendar = Calendar(identifier: .gregorian)
                calendar.locale = locale
                made.calendar = calendar
                formatters[language] = made
                formatter = made
            }
            return formatter.string(from: max(0, seconds.rounded(.down)))
        }
    }

    private static let durationFormatters = DurationFormatterCache()

    /// "24 分 10 秒", through the system's formatter in the app's language.
    static func spokenDuration(_ seconds: Double) -> String {
        durationFormatters.string(from: seconds, language: FlayerL10n.current, locale: FlayerL10n.locale) ?? FlayerFormat.time(seconds)
    }

    static var disconnectedText: String { FL("这个网盘账号已断开，已切换到本机文件。") }
    static var reloadedText: String { FL("列表内容刚刚有变化，已重新载入。") }

    /// The words and the place of each of the 14 errors, by where the call was made. Errors that belong to the editing form only
    /// (names, rules, the limit) read as an unreadable page here, which a window call never produces.
    static func errorCopy(_ error: SmartPlaylistError, stage: Stage) -> SmartPlaylistErrorPresentation {
        let unreadablePage = SmartPlaylistErrorPresentation(place: stage == .more ? .status : .pane, title: stage == .more ? nil : FL("无法显示这个列表"),
                                                            message: FL("暂时无法载入结果。"), action: stage == .more ? .none : .retry)
        switch error {
        case .cancelled:
            return SmartPlaylistErrorPresentation(place: .silent, message: "")
        case .staleCursor:
            return SmartPlaylistErrorPresentation(place: .silent, message: "", refetchesFirstPage: true)
        case .invalidScope:
            return SmartPlaylistErrorPresentation(place: .pane, title: FL("无法使用这个范围"), message: FL("请重新选择本机文件或网盘账号。"),
                                                  action: .useLocalFiles, resetsScope: true)
        case .scopeChanged:
            return SmartPlaylistErrorPresentation(place: .status, message: disconnectedText, resetsScope: true)
        case .privacyRestricted:
            return SmartPlaylistErrorPresentation(place: .pane, title: FL("播放历史已关闭"),
                                                  message: FL("这个列表用到观看记录或网盘内容，播放历史关闭时无法显示。"))
        case .notFound:
            if stage == .play {
                return SmartPlaylistErrorPresentation(place: .status, message: FL("这一项已不符合条件，或已从媒体库移除。列表已刷新。"), refetchesFirstPage: true)
            }
            return SmartPlaylistErrorPresentation(place: .status, message: FL("这个智能列表已被删除。"), reloadsLists: true)
        case .revisionConflict:
            return SmartPlaylistErrorPresentation(place: .status, message: FL("这个智能列表刚刚被修改过。请重新载入后再改。"), reloadsLists: true)
        case .corruptDefinition:
            if stage == .remove { return SmartPlaylistErrorPresentation(place: .status, message: FL("这个智能列表的条件已损坏，只能删除。")) }
            return SmartPlaylistErrorPresentation(place: .pane, title: FL("无法读取这个列表"), message: FL("这个智能列表的条件已损坏，只能删除。"), action: .delete)
        case .databaseUnavailable:
            switch stage {
            case .list, .page:
                return SmartPlaylistErrorPresentation(place: .pane, title: FL("无法读取媒体库"), message: FL("暂时无法读取媒体库。"), action: .retry,
                                                      titleIsSufficient: true)
            case .more, .play, .remove:
                return SmartPlaylistErrorPresentation(place: .status, message: FL("暂时无法读取媒体库。"))
            }
        case .invalidPage:
            return unreadablePage
        case .invalidName, .invalidRule, .duplicateName, .capacity:
            return unreadablePage
        }
    }
}

// MARK: - Data and actions

struct SmartPlaylistWindowData: Equatable {
    enum ResultsPhase: Equatable {
        /// The first page is on its way; `skeleton` once it has taken longer than 0.6 s.
        case loading(skeleton: Bool)
        case empty
        case rows([SmartPlaylistMatch], hasMore: Bool, loadingMore: Bool)
        case failed(SmartPlaylistErrorPresentation)

        /// No empty Text row: a title without a count centres next to Edit.
        var countLine: String? {
            switch self {
            case .loading: FL("正在载入…")
            case .rows(let rows, let hasMore, _): SmartPlaylistWindowRules.countText(shown: rows.count, hasMore: hasMore)
            case .empty, .failed: nil
            }
        }
    }

    var scopes: [SmartPlaylistWindowRules.ScopeChoice]
    var scope: SmartPlaylistWindowRules.ScopeChoice.ID
    var summaries: [SmartPlaylistSummary]
    var selected: UUID?
    var results: ResultsPhase
    var historyOn: Bool
    var status: String?
    /// The row drawn as hovered (the render surfaces only; the app leaves it nil).
    var forcedHover: Int64?

    var selectedSummary: SmartPlaylistSummary? { summaries.first { $0.id == selected } }
}

struct SmartPlaylistWindowActions {
    var selectScope: (String) -> Void = { _ in }
    var selectList: (UUID?) -> Void = { _ in }
    var newList: () -> Void = {}
    var edit: (UUID) -> Void = { _ in }
    var delete: (UUID) -> Void = { _ in }
    var play: (Int64) -> Void = { _ in }
    var enqueue: (Int64) -> Void = { _ in }
    var loadMore: () -> Void = {}
    var retry: () -> Void = {}
    var useLocalFiles: () -> Void = {}
}

// MARK: - The window

struct SmartPlaylistWindowView: View {
    typealias Rules = SmartPlaylistWindowRules
    let data: SmartPlaylistWindowData
    var actions = SmartPlaylistWindowActions()
    @Environment(\.flayerTextScale) private var scale
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    private var rule: FlayerToken { increaseContrast ? FlayerPalette.hairlineStrong : FlayerPalette.hairline }

    var body: some View {
        VStack(spacing: 0) {
            Text(FL("智能列表"))
                .flayerFont(.roomWord)
                .foregroundStyle(FlayerPalette.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, RoomMetrics.toolInset)
                .padding(.top, RoomMetrics.toolTitleTop)
                .padding(.bottom, RoomMetrics.toolSectionTop)
            horizontalRule
            GeometryReader { proxy in
                if Rules.isNarrow(width: proxy.size.width) {
                    narrow
                } else {
                    wide
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .flayerFamilyRoot(.room)
        .accessibilityElement(children: .contain)
    }

    private var horizontalRule: some View {
        Rectangle().fill(rule).frame(height: FlayerMetrics.hairlineWidth)
    }

    // MARK: Wide

    private var wide: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: FlayerMetrics.widened(FlayerMetrics.smartPlaylistSidebarWidth, scale: scale))
            Rectangle().fill(rule).frame(width: FlayerMetrics.hairlineWidth)
            detail
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                sidebarScope
                if !data.historyOn {
                    Text(FL("播放历史关闭时只能查看本机文件。")).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .flayerLayoutProbe("smartPlaylist.scope")
            .padding(.horizontal, FlayerMetrics.smartPlaylistTitleInset)
            // A scope row that puts its menu under the label (Russian) still fits the header; the history hint keeps more air.
            .padding(.vertical, data.historyOn ? FlayerSpace.xxs : FlayerSpace.gap)
            .frame(maxWidth: .infinity, minHeight: FlayerMetrics.smartPlaylistHeaderHeight, alignment: .leading)
            .flayerLayoutProbe("smartPlaylist.sidebarHeader")
            horizontalRule
            if data.summaries.isEmpty {
                Spacer(minLength: 0)
            } else {
                FlayerScrollView {
                    RoomBeamList(selection: data.selected) {
                        ForEach(data.summaries) { summary in
                            SmartPlaylistListRow(name: summary.name, isSelected: summary.id == data.selected) { actions.selectList(summary.id) }
                                .contextMenu {
                                    Button(FL("编辑…")) { actions.edit(summary.id) }.disabled(!data.historyOn)
                                    Button(FL("删除…")) { actions.delete(summary.id) }
                                }
                                // Without an action the row only takes the band of light: the column keeps its own arrow keys.
                                .roomBeamRow(summary.id)
                        }
                    }
                    .padding(.leading, FlayerSpace.md).padding(.vertical, FlayerSpace.xs)
                }
                .focusable()
                .focusEffectDisabled()
                .onKeyPress(.upArrow) { moveSelection(by: -1) }
                .onKeyPress(.downArrow) { moveSelection(by: 1) }
                .onKeyPress(.return) {
                    guard data.historyOn, let id = data.selected else { return .ignored }
                    actions.edit(id)
                    return .handled
                }
                .onDeleteCommand { if let id = data.selected { actions.delete(id) } }
                .accessibilityLabel(FL("智能列表"))
            }
            horizontalRule
            HStack(spacing: FlayerSpace.xs) {
                FlayerIconButton(symbol: "plus", label: FL("新建智能列表…"), size: 26, isEnabled: data.historyOn, action: actions.newList)
                    .help(data.historyOn ? FL("新建智能列表…") : FL("播放历史已关闭，不能新建或修改智能列表。"))
                FlayerIconButton(symbol: "minus", label: FL("删除智能列表…"), size: 26, isEnabled: data.selected != nil) {
                    if let id = data.selected { actions.delete(id) }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, FlayerSpace.md)
            .frame(height: FlayerMetrics.smartPlaylistFooterHeight)
            .flayerLayoutProbe("smartPlaylist.sidebarFooter")
        }
    }

    /// A language and width take one layout, measured against the local choice rather than the
    /// currently selected account. Only the visible menu's own text can be shortened.
    private var sidebarScope: some View {
        SmartPlaylistScopeLayout {
            Text(FL("范围")).flayerFont(.body).fixedSize()
            scopeMenu
            scopeLabel(Rules.localChoice.title).fixedSize().hidden().accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
    }

    private var scopeMenu: some View {
        let title = data.scopes.first { $0.id == data.scope }?.title ?? Rules.localChoice.title
        return Menu {
            Picker(FL("范围"), selection: Binding(get: { data.scope }, set: { actions.selectScope($0) })) {
                ForEach(data.scopes) { Text(verbatim: $0.title).tag($0.id) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            scopeLabel(title)
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .fixedSize(horizontal: false, vertical: true)
        .help(title)
        .accessibilityLabel(FL("范围"))
        .accessibilityValue(title)
    }

    private func scopeLabel(_ title: String) -> some View {
        HStack(spacing: FlayerSpace.gap) {
            Text(verbatim: title).flayerFont(.body)
                .foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
            Image(systemName: "chevron.up.chevron.down")
                .font(.flayerGlyph(FlayerMetrics.popupChevron, weight: .semibold))
                .foregroundStyle(FlayerPalette.textSecondary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, FlayerSpace.sm)
        .padding(.vertical, FlayerSpace.xs)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous).fill(FlayerPalette.quietFill))
        .contentShape(Rectangle())
    }

    private var scopePicker: some View {
        HStack(spacing: FlayerSpace.sm) {
            Text(FL("范围")).flayerFont(.body).fixedSize()
            scopeMenu
        }
    }


    /// Moves the selected list one row up or down (arrow keys); the first press with nothing selected takes the first row.
    private func moveSelection(by step: Int) -> KeyPress.Result {
        let ids = data.summaries.map(\.id)
        guard !ids.isEmpty else { return .ignored }
        let current = data.selected.flatMap { ids.firstIndex(of: $0) }
        let next = current.map { min(max($0 + step, 0), ids.count - 1) } ?? 0
        actions.selectList(ids[next])
        return .handled
    }

    // MARK: Narrow

    private var narrow: some View {
        VStack(spacing: 0) {
            HStack(spacing: FlayerSpace.sm) {
                scopePicker
                Menu {
                    ForEach(data.summaries) { summary in
                        Button { actions.selectList(summary.id) } label: {
                            if summary.id == data.selected { Label { Text(verbatim: summary.name) } icon: { Image(systemName: "checkmark") } } else { Text(verbatim: summary.name) }
                        }
                    }
                    if !data.summaries.isEmpty { Divider() }
                    Button(FL("新建智能列表…"), action: actions.newList).disabled(!data.historyOn)
                } label: {
                    Text(verbatim: data.selectedSummary?.name ?? FL("列表")).lineLimit(1)
                }
                .accessibilityLabel(FL("列表"))
                Spacer(minLength: 0)
                Menu {
                    Button(FL("编辑…")) { if let id = data.selected { actions.edit(id) } }.disabled(data.selected == nil || !data.historyOn)
                    Button(FL("删除…")) { if let id = data.selected { actions.delete(id) } }.disabled(data.selected == nil)
                } label: {
                    Image(systemName: "ellipsis.circle").font(.flayerGlyph(15))
                }
                .menuStyle(.borderlessButton).fixedSize()
                .tint(FlayerPalette.textSecondary)
                .accessibilityLabel(FL("列表操作"))
                .help(FL("列表操作"))
                .flayerLayoutProbe("smartPlaylist.narrowMenu")
            }
            .padding(.horizontal, FlayerSpace.lg)
            .padding(.vertical, FlayerSpace.sm)
            horizontalRule
            if !data.historyOn {
                FlayerInlineNotice(text: FL("播放历史已关闭：可以查看和删除智能列表，不能新建或修改；用到观看记录的列表暂时无法显示。"))
                    .padding(FlayerSpace.md)
            }
            if data.summaries.isEmpty { emptyLists } else { results(showsTitle: false) }
        }
    }

    // MARK: Right column

    private var detail: some View {
        VStack(spacing: 0) {
            if !data.historyOn {
                FlayerInlineNotice(text: FL("播放历史已关闭：可以查看和删除智能列表，不能新建或修改；用到观看记录的列表暂时无法显示。"))
                    .padding(FlayerSpace.md)
            }
            if data.summaries.isEmpty { emptyLists } else { results(showsTitle: true) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyLists: some View {
        FlayerEmptyState(symbol: "list.bullet.rectangle.portrait", title: FL("还没有智能列表"),
                         message: FL("智能列表按条件自动收集媒体库里的项目，例如“没看完、时长短于 30 分钟”。条件变了，列表会跟着变。"),
                         actionTitle: data.historyOn ? FL("新建智能列表…") : nil,
                         action: data.historyOn ? actions.newList : nil, scale: .small)
            .padding(.horizontal, RoomMetrics.toolInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func results(showsTitle: Bool) -> some View {
        VStack(spacing: 0) {
            header(showsTitle: showsTitle)
            horizontalRule
            Group {
                switch data.results {
                case .loading(let skeleton):
                    if skeleton { SmartPlaylistSkeleton() } else { Color.clear }
                case .empty:
                    FlayerEmptyState(symbol: "list.bullet.rectangle.portrait", title: FL("没有符合条件的项目"),
                                     message: FL("媒体库里暂时没有符合这些条件的项目。新扫描的文件或观看记录变化后，列表会自动更新。"),
                                     actionTitle: data.historyOn ? FL("编辑条件…") : nil,
                                     action: data.historyOn ? { if let id = data.selected { actions.edit(id) } } : nil, scale: .small)
                        .padding(.horizontal, RoomMetrics.toolInset)
                case .failed(let failure):
                    FlayerEmptyState(symbol: "exclamationmark.triangle", title: failure.title ?? FL("无法显示这个列表"), message: failure.paneMessage,
                                     actionTitle: failure.actionTitle, action: paneAction(failure.action), scale: .small)
                        .padding(.horizontal, RoomMetrics.toolInset)
                case .rows(let rows, let hasMore, let loadingMore):
                    SmartPlaylistResultList(rows: rows, hasMore: hasMore, loadingMore: loadingMore, forcedHover: data.forcedHover,
                                            actions: actions)
                        .id(data.selected)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            if let status = data.status {
                horizontalRule
                Text(status).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(2)
                    .padding(.horizontal, FlayerSpace.lg)
                    .frame(maxWidth: .infinity, minHeight: FlayerMetrics.smartPlaylistFooterHeight, alignment: .leading)
                    .flayerLayoutProbe("smartPlaylist.status")
                    .accessibilityLabel(status)
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.selected)
    }

    private func paneAction(_ action: SmartPlaylistErrorPresentation.Action) -> (() -> Void)? {
        switch action {
        case .none: nil
        case .retry: actions.retry
        case .useLocalFiles: actions.useLocalFiles
        case .delete: { if let id = data.selected { actions.delete(id) } }
        }
    }

    private func header(showsTitle: Bool) -> some View {
        HStack(alignment: .center, spacing: FlayerSpace.md) {
            VStack(alignment: .leading, spacing: 0) {
                if showsTitle {
                    Text(verbatim: data.selectedSummary?.name ?? "").flayerFont(.title).foregroundStyle(FlayerPalette.textPrimary)
                        .lineLimit(1).truncationMode(.tail).accessibilityAddTraits(.isHeader)
                }
                if let count = data.results.countLine {
                    Text(count).flayerFont(.caption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if showsTitle {
                SettingsButton(FL("编辑…")) { if let id = data.selected { actions.edit(id) } }
                    .disabled(data.selected == nil || !data.historyOn)
                    .help(data.historyOn ? FL("编辑…") : FL("播放历史已关闭，不能新建或修改智能列表。"))
            }
        }
        .padding(.horizontal, FlayerSpace.lg)
        // Keep at least the standard title/count inset as the two text lines grow.
        .padding(.vertical, FlayerSpace.gap)
        .frame(maxWidth: .infinity, minHeight: FlayerMetrics.smartPlaylistHeaderHeight, alignment: .leading)
        .flayerLayoutProbe("smartPlaylist.header")
    }
}

/// Eight quiet bars where the first page will be, after the 0.6 s the rows are given to arrive.
private struct SmartPlaylistSkeleton: View {
    private static let fractions: [CGFloat] = [0.6, 0.45, 0.7]

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                ForEach(0..<8, id: \.self) { index in
                    HStack(spacing: FlayerSpace.md) {
                        RoundedRectangle(cornerRadius: FlayerRadius.xxs, style: .continuous).fill(FlayerPalette.quietFill)
                            .frame(width: (proxy.size.width - 2 * FlayerSpace.lg) * Self.fractions[index % 3], height: 10)
                        Spacer(minLength: 0)
                        RoundedRectangle(cornerRadius: FlayerRadius.xxs, style: .continuous).fill(FlayerPalette.quietFill).frame(width: 36, height: 10)
                    }
                    .padding(.horizontal, FlayerSpace.lg)
                    .frame(height: FlayerMetrics.rowHeight)
                }
                Spacer(minLength: 0)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct SmartPlaylistResultList: View {
    typealias Rules = SmartPlaylistWindowRules
    let rows: [SmartPlaylistMatch]
    let hasMore: Bool
    let loadingMore: Bool
    let forcedHover: Int64?
    let actions: SmartPlaylistWindowActions
    @StateObject private var selection = FlayerLocal<Set<Int64>>([])

    var body: some View {
        List(selection: $selection.value) {
            ForEach(rows) { match in
                SmartPlaylistResultRow(match: match, isSelected: selection.value.contains(match.id), forcedHover: forcedHover == match.id, actions: actions)
                    .tag(match.id)
                    .background(RoomListPlainSelection())
                    .listRowBackground(selection.value.contains(match.id) ? AnyView(RoomBeam()) : AnyView(Color.clear))
            }
            if hasMore {
                HStack {
                    Spacer(minLength: 0)
                    if loadingMore {
                        ProgressView().controlSize(.small).accessibilityLabel(FL("正在载入…"))
                    } else {
                        SettingsButton(FL("加载更多"), action: actions.loadMore)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, FlayerSpace.sm)
                // Room under the button, so that the end of the list does not put it against the status line.
                .padding(.bottom, FlayerSpace.xl)
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .alternatingRowBackgrounds(.disabled)
        .contextMenu(forSelectionType: Int64.self) { ids in
            if let id = ids.first {
                Button(FL("播放")) { actions.play(id) }
                Button(FL("加入播放列表")) { actions.enqueue(id) }
            }
        } primaryAction: { ids in
            if let id = ids.first { actions.play(id) }
        }
    }
}

private struct SmartPlaylistResultRow: View {
    typealias Rules = SmartPlaylistWindowRules
    let match: SmartPlaylistMatch
    let isSelected: Bool
    let forcedHover: Bool
    let actions: SmartPlaylistWindowActions
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var showsButtons: Bool { hovering.value || isSelected || forcedHover }

    var body: some View {
        HStack(spacing: FlayerSpace.sm) {
            Text(verbatim: match.title).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: FlayerSpace.sm)
            if showsButtons {
                FlayerIconButton(symbol: "play.fill", label: FL("播放"), size: 26) { actions.play(match.id) }
                FlayerIconButton(symbol: "text.badge.plus", label: FL("加入播放列表"), size: 26) { actions.enqueue(match.id) }
            }
            if let duration = match.duration, duration.isFinite, duration >= 0 {
                Text(FlayerFormat.time(duration)).flayerFont(.time).foregroundStyle(FlayerPalette.textTertiary).fixedSize()
            }
        }
        .frame(minHeight: FlayerMetrics.rowHeight)
        .background(RoomBeam(strength: RoomPalette.hoverBeam)
            .opacity((hovering.value || forcedHover) && !isSelected ? 1 : 0)
            .padding(.leading, -FlayerSpace.sm))
        .contentShape(Rectangle())
        .onHover { hovering.value = $0 }
        .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: showsButtons)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(match.title)
        .accessibilityValue(match.duration.map { Rules.spokenDuration($0) } ?? "")
        .accessibilityAction(named: FL("播放")) { actions.play(match.id) }
        .accessibilityAction(named: FL("加入播放列表")) { actions.enqueue(match.id) }
    }
}

/// Only the visible menu receives focus. The hidden local-choice label supplies its minimum readable width.
private struct SmartPlaylistScopeLayout: Layout {
    private func plan(_ width: CGFloat?, subviews: Subviews) -> (width: CGFloat, label: CGSize, menu: CGSize, menuWidth: CGFloat, inline: Bool) {
        let label = subviews[0].sizeThatFits(.unspecified)
        let minInline = label.width + FlayerSpace.sm + subviews[2].sizeThatFits(.unspecified).width
        let available = width ?? minInline
        let inline = available >= minInline
        let menuWidth = max(0, available - (inline ? label.width + FlayerSpace.sm : 0))
        let menu = subviews[1].sizeThatFits(ProposedViewSize(width: menuWidth, height: nil))
        return (available, label, menu, menuWidth, inline)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let p = plan(proposal.width, subviews: subviews)
        return CGSize(width: p.width, height: p.inline ? max(p.label.height, p.menu.height) : p.label.height + FlayerSpace.xxs + p.menu.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let p = plan(bounds.width, subviews: subviews)
        let labelY = p.inline ? (bounds.height - p.label.height) / 2 : 0
        let menuX = p.inline ? p.label.width + FlayerSpace.sm : 0
        let menuY = p.inline ? (bounds.height - p.menu.height) / 2 : p.label.height + FlayerSpace.xxs
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY + labelY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: p.label.width, height: p.label.height))
        subviews[1].place(at: CGPoint(x: bounds.minX + menuX, y: bounds.minY + menuY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: p.menuWidth, height: p.menu.height))
    }
}

// MARK: - Fixtures

/// Data for the render surfaces and the tests: no service is built and nothing is read.
enum SmartPlaylistWindowFixture {
    typealias Rules = SmartPlaylistWindowRules

    static let summaries = [
        SmartPlaylistSummary(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "没看完的短片", revision: 1),  // l10n-ignore
        SmartPlaylistSummary(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, name: "最近一周添加", revision: 1),  // l10n-ignore
        SmartPlaylistSummary(id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!, name: "晚上听的音乐", revision: 1),  // l10n-ignore
    ]

    static let matches: [SmartPlaylistMatch] = [
        .init(id: 1, title: "星环战记 第 12 集", duration: 1450),  // l10n-ignore
        .init(id: 2, title: "时轨之门 第 3 集", duration: 1365),  // l10n-ignore
        .init(id: 3, title: "晴空物语 特别篇", duration: 1082),  // l10n-ignore
        .init(id: 4, title: "雾港的回声 第 1 集", duration: 1591),  // l10n-ignore
        .init(id: 5, title: "时轨之门 第 4 集", duration: 1402),  // l10n-ignore
        .init(id: 6, title: "星环战记 第 13 集", duration: 1433),  // l10n-ignore
        .init(id: 7, title: "晴空物语 第 2 集", duration: 1210),  // l10n-ignore
        .init(id: 8, title: "雾港的回声 第 2 集", duration: 1588),  // l10n-ignore
    ]

    static let cloudScope = Rules.ScopeChoice(id: "onedrive/00000000000000000000000000000001", title: "OneDrive · 示例账号",  // l10n-ignore
                                              scope: .local)

    private static func data(summaries: [SmartPlaylistSummary] = summaries, results: SmartPlaylistWindowData.ResultsPhase,
                             historyOn: Bool = true, status: String? = nil, scopes: [Rules.ScopeChoice]? = nil, scope: String = Rules.localScopeID,
                             forcedHover: Int64? = nil) -> SmartPlaylistWindowData {
        SmartPlaylistWindowData(scopes: scopes ?? [Rules.localChoice], scope: scope, summaries: summaries, selected: summaries.first?.id,
                                results: results, historyOn: historyOn, status: status, forcedHover: forcedHover)
    }

    static var empty: SmartPlaylistWindowData { data(summaries: [], results: .empty) }
    static var results: SmartPlaylistWindowData {
        data(results: .rows(matches, hasMore: true, loadingMore: false), status: FL("已加入播放列表：\(matches[1].title)"), forcedHover: 2)
    }
    static var loading: SmartPlaylistWindowData { data(results: .loading(skeleton: true)) }
    static var noMatches: SmartPlaylistWindowData { data(results: .empty) }
    static var historyOff: SmartPlaylistWindowData {
        data(results: .failed(Rules.errorCopy(.privacyRestricted, stage: .page)), historyOn: false)
    }
    static var failed: SmartPlaylistWindowData { data(results: .failed(Rules.errorCopy(.databaseUnavailable, stage: .page))) }
    static var cloud: SmartPlaylistWindowData {
        data(results: .rows(Array(matches.prefix(2)), hasMore: false, loadingMore: false), scopes: [Rules.localChoice, cloudScope], scope: cloudScope.id)
    }
}

// MARK: - Live

/// Owns the services (one per scope), the selection generation, the page cursors and the subscription to the library's changes, and turns
/// them into the window's data. Everything it needs from the session comes through the seams of `init`, so a test needs no session.
@MainActor
final class SmartPlaylistController: ObservableObject {
    typealias Rules = SmartPlaylistWindowRules
    typealias Access = @MainActor () -> SmartPlaylistAccess?

    @Published private(set) var data: SmartPlaylistWindowData
    /// The condition form while it is open (a sheet of the window).
    @Published var editor: SmartPlaylistRuleEditorController?
    /// The selection generation: raised when the scope, the accounts or the history setting change.
    private(set) var generation: UInt64 = 0
    /// Called after the controller has handled a hint of the library's changes (for a test to wait on).
    var onHandledChange: (() -> Void)?

    private let makeService: (SmartPlaylistScope, @escaping Access) throws -> SmartPlaylistService
    private let accounts: () -> [CloudAccount]
    private let historyOn: () -> Bool
    private let openMedia: (URL, Bool) -> Void
    private let confirmRemoval: (String, @escaping (Bool) -> Void) -> Void
    private let sleep: (Duration) async throws -> Void
    private let announce: (String) -> Void

    private var services: [String: SmartPlaylistService] = [:]
    private var cursor: SmartPlaylistCursor?
    private var pageTask: Task<Void, Never>?
    private var skeletonTask: Task<Void, Never>?
    private var changesTask: Task<Void, Never>?
    private var recentStale: (id: UUID, at: Date)?
    private var keyObserver: NSObjectProtocol?
    private var dayObserver: NSObjectProtocol?
    private var isConfirmingRemoval = false
    private var stopped = false

    init(makeService: @escaping (SmartPlaylistScope, @escaping Access) throws -> SmartPlaylistService,
         accounts: @escaping () -> [CloudAccount], historyOn: @escaping () -> Bool,
         openMedia: @escaping (URL, Bool) -> Void = { _, _ in },
         confirmRemoval: @escaping (String, @escaping (Bool) -> Void) -> Void = { _, done in done(false) },
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         announce: @escaping (String) -> Void = { AccessibilityNotification.Announcement($0).post() }) {
        self.makeService = makeService
        self.accounts = accounts
        self.historyOn = historyOn
        self.openMedia = openMedia
        self.confirmRemoval = confirmRemoval
        self.sleep = sleep
        self.announce = announce
        let history = historyOn()
        data = SmartPlaylistWindowData(scopes: Rules.scopes(accounts: accounts(), historyOn: history), scope: Rules.localScopeID, summaries: [],
                                       selected: nil, results: .loading(skeleton: false), historyOn: history, status: nil)
    }

    convenience init(session: FlayerSession) {
        self.init(
            makeService: { [weak session] scope, access in
                guard let session else { throw SmartPlaylistError.databaseUnavailable }
                return try session.smartPlaylists(for: scope, selection: access)
            },
            accounts: { [weak session] in session?.cloudAccounts?.accounts ?? [] },
            historyOn: { FlayerPreferencesStore.shared.value.persistHistory },
            openMedia: { [weak session] url, append in
                guard let session else { return }
                _ = session.open(append ? FlayerOpenRequest(source: .url(url), autoplay: false, appendToPlaylist: true)
                                        : FlayerOpenRequest(source: .url(url)))
            },
            confirmRemoval: { name, done in
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = FL("删除智能列表“\(name)”？")
                alert.informativeText = FL("只删除这条规则，媒体文件和播放记录不受影响。")
                alert.addButton(withTitle: FL("删除", context: "智能列表"))  // l10n-ignore: the context is a table key ("删除|智能列表"), never shown
                alert.addButton(withTitle: FL("取消"))
                alert.buttons[0].hasDestructiveAction = true
                alert.buttons[0].keyEquivalent = ""
                alert.buttons[1].keyEquivalent = "\r"
                if let window = FlayerUtilityWindows.window(id: SmartPlaylistWindow.windowID) {
                    alert.window.attachInSystemAppearance {
                        alert.beginSheetModal(for: window) { done($0 == .alertFirstButtonReturn) }
                    }
                } else {
                    done(alert.runModal() == .alertFirstButtonReturn)
                }
            })
        start()
    }

    // MARK: Environment

    /// The selection the services are given: the scope the window shows, this generation.
    var access: SmartPlaylistAccess {
        SmartPlaylistAccess(scope: currentChoice.scope, privacy: .standard, generation: generation)
    }

    private var currentChoice: Rules.ScopeChoice { data.scopes.first { $0.id == data.scope } ?? Rules.localChoice }

    /// The service of the scope on screen (nil when it cannot be built).
    var service: SmartPlaylistService? { try? service(for: currentChoice) }

    private func service(for choice: Rules.ScopeChoice) throws -> SmartPlaylistService {
        if let existing = services[choice.id] { return existing }
        let made = try makeService(choice.scope) { [weak self] in self?.access }
        services[choice.id] = made
        return made
    }

    /// Starts the window: reads the lists and the first page, subscribes to the changes, watches the accounts and the history setting.
    func start() {
        stopped = false
        rebuild()
        observeEnvironment()
    }

    /// Everything the window waits on ends (the window closed).
    func stop() {
        stopped = true
        generation &+= 1
        isConfirmingRemoval = false
        cancelWork()
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        if let dayObserver { NotificationCenter.default.removeObserver(dayObserver) }
        keyObserver = nil; dayObserver = nil
    }

    /// The window becoming the key window and the day changing both ask for the first page again (a time condition may now say more).
    func startWatching(window: NSWindow) {
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshFirstPage() }
        }
        dayObserver = NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshFirstPage() }
        }
    }

    private func observeEnvironment() {
        guard !stopped else { return }
        withObservationTracking {
            _ = accounts()
            _ = historyOn()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                self.refreshEnvironment()
                self.observeEnvironment()
            }
        }
    }

    /// Reads the accounts and the history setting again; a change of either starts a new generation.
    func refreshEnvironment() {
        let history = historyOn()
        let scopes = Rules.scopes(accounts: accounts(), historyOn: history)
        let changed = history != data.historyOn || scopes.map(\.id) != data.scopes.map(\.id)
        data.scopes = scopes
        data.historyOn = history
        guard changed else { return }
        if !scopes.contains(where: { $0.id == data.scope }) {
            let goneWithAccount = history
            data.scope = Rules.localScopeID
            services = services.filter { entry in scopes.contains { $0.id == entry.key } }
            rebuild()
            if goneWithAccount { data.status = Rules.disconnectedText }
        } else {
            rebuild()
        }
    }

    // MARK: Lists

    /// A new generation: the old pages are dropped, the lists and the first page are read again.
    private func rebuild() {
        generation &+= 1
        cancelWork()
        cursor = nil
        data.summaries = []
        data.selected = nil
        data.status = nil
        data.results = .loading(skeleton: false)
        let service: SmartPlaylistService
        do { service = try self.service(for: currentChoice) } catch {
            handleServiceFailure(error, stage: .list)
            return
        }
        do {
            data.summaries = try service.list()
        } catch {
            apply(error, stage: .list)
            return
        }
        subscribe(to: service)
        data.selected = data.summaries.first?.id
        if data.selected != nil { loadFirstPage(silently: false) } else { data.results = .empty }
    }

    /// An error of making the service: a scope the service refuses leaves the pop-up and the window goes back to the local files.
    private func handleServiceFailure(_ error: Error, stage: Rules.Stage) {
        if let failure = error as? SmartPlaylistError, failure == .invalidScope, data.scope != Rules.localScopeID {
            data.scopes.removeAll { $0.id == data.scope }
            data.scope = Rules.localScopeID
            rebuild()
            return
        }
        apply(error, stage: stage)
    }

    private func subscribe(to service: SmartPlaylistService) {
        changesTask?.cancel()
        guard let stream = try? service.changes() else { return }
        let started = generation
        changesTask = Task { @MainActor [weak self] in
            for await change in stream {
                guard !Task.isCancelled, let self, self.generation == started else { return }
                // Deviation from spec 4.5 item 4 ("any hint"), listed in the repair note: the service yields `.refresh` once on
                // subscription, which stands for a page that is read already; reading it again would reset a page loaded in between.
                if change == .refresh { continue }
                // A changed set of lists that moved the selection has started its own first page (announced); do not read it twice.
                if change == .definitionsChanged, self.reloadLists() { self.onHandledChange?(); continue }
                self.refreshFirstPage()
                self.onHandledChange?()
            }
        }
    }

    /// Reads the stored lists again, keeping the selection if its list is still there. True when the selection moved and the first
    /// page of the new one was started.
    @discardableResult
    func reloadLists() -> Bool {
        guard let service = service else { return false }
        do {
            let lists = try service.list()
            let previous = data.selected
            data.summaries = lists
            if let previous, lists.contains(where: { $0.id == previous }) {
                // The selected list may have been edited: its matches change with it.
                return false
            }
            data.selected = lists.first?.id
            cursor = nil
            if data.selected != nil { loadFirstPage(silently: false) } else { pageTask?.cancel(); data.results = .empty }
            return true
        } catch {
            apply(error, stage: .list)
            return false
        }
    }

    func selectScope(_ id: String) {
        guard id != data.scope, data.scopes.contains(where: { $0.id == id }) else { return }
        data.scope = id
        rebuild()
    }

    func selectList(_ id: UUID?) {
        guard id != data.selected, let id, data.summaries.contains(where: { $0.id == id }) else { return }
        data.selected = id
        data.status = nil
        loadFirstPage(silently: false)
    }

    // MARK: Pages

    private func cancelWork() {
        pageTask?.cancel(); pageTask = nil
        skeletonTask?.cancel(); skeletonTask = nil
        changesTask?.cancel(); changesTask = nil
    }

    /// Reads the first page again without showing the skeleton: the old rows stay until the new ones arrive.
    func refreshFirstPage() {
        guard data.selected != nil, !stopped else { return }
        loadFirstPage(silently: true)
    }

    func retry() { loadFirstPage(silently: false) }

    /// The page task of the moment, for a test to wait on.
    func waitForPage() async { await pageTask?.value }

    private func loadFirstPage(silently: Bool) {
        guard let id = data.selected, let service = service else { return }
        pageTask?.cancel()
        skeletonTask?.cancel()
        cursor = nil
        var showsRows = false
        if case .rows = data.results { showsRows = true }
        if !(silently && showsRows) {
            data.results = .loading(skeleton: false)
            skeletonTask = Task { @MainActor [weak self, sleep] in
                try? await sleep(DriveListingPhase.skeletonDelay)
                guard !Task.isCancelled, let self, case .loading = self.data.results else { return }
                self.data.results = .loading(skeleton: true)
            }
        }
        let started = generation
        pageTask = Task { @MainActor [weak self] in
            do {
                let page = try await service.page(id, limit: Rules.pageSize)
                guard let self, !Task.isCancelled, self.generation == started, self.data.selected == id else { return }
                self.skeletonTask?.cancel()
                self.cursor = page.next
                if page.items.isEmpty {
                    self.data.results = .empty
                } else {
                    self.data.results = .rows(page.items, hasMore: page.next != nil, loadingMore: false)
                    if !silently { self.announce(Rules.countText(shown: page.items.count, hasMore: page.next != nil)) }
                }
            } catch {
                guard let self, !Task.isCancelled, self.generation == started, self.data.selected == id else { return }
                self.skeletonTask?.cancel()
                self.apply(error, stage: .page)
            }
        }
    }

    func loadMore() {
        guard let id = data.selected, let service = service, let cursor, case .rows(let rows, let hasMore, false) = data.results, hasMore else { return }
        data.results = .rows(rows, hasMore: true, loadingMore: true)
        let started = generation
        pageTask = Task { @MainActor [weak self] in
            do {
                let page = try await service.page(id, after: cursor, limit: Rules.pageSize)
                guard let self, !Task.isCancelled, self.generation == started, self.data.selected == id,
                      case .rows(let current, _, _) = self.data.results else { return }
                self.cursor = page.next
                let known = Set(current.map(\.id))
                self.data.results = .rows(current + page.items.filter { !known.contains($0.id) }, hasMore: page.next != nil, loadingMore: false)
            } catch {
                guard let self, !Task.isCancelled, self.generation == started, self.data.selected == id else { return }
                if case .rows(let current, let more, _) = self.data.results { self.data.results = .rows(current, hasMore: more, loadingMore: false) }
                self.apply(error, stage: .more)
            }
        }
    }

    // MARK: Errors

    func apply(_ error: Error, stage: Rules.Stage) {
        let failure = (error as? SmartPlaylistError) ?? .databaseUnavailable
        let shown = Rules.errorCopy(failure, stage: stage)
        if shown.refetchesFirstPage {
            // A stale cursor or a vanished item: read the first page again; the second time within 10 s says so.
            if let id = data.selected, stage == .more || failure == .staleCursor {
                if let recent = recentStale, recent.id == id, Date().timeIntervalSince(recent.at) < 10 { data.status = Rules.reloadedText }
                recentStale = (id, Date())
            }
            if shown.place == .status { data.status = shown.message }
            refreshFirstPage()
            return
        }
        switch shown.place {
        case .silent: break
        case .status: data.status = shown.message
        case .pane: data.results = .failed(shown)
        }
        if shown.reloadsLists { reloadLists() }
        if shown.resetsScope && shown.place == .status {
            data.scope = Rules.localScopeID
            let message = shown.message
            rebuild()
            data.status = message
        }
    }

    func useLocalFiles() { selectScope(Rules.localScopeID) }

    // MARK: Playing and queueing

    func play(_ mediaID: Int64) { open(mediaID, append: false) }
    func enqueue(_ mediaID: Int64) { open(mediaID, append: true) }

    private func open(_ mediaID: Int64, append: Bool) {
        guard !stopped, let id = data.selected, let service = service, case .rows(let rows, _, _) = data.results,
              let match = rows.first(where: { $0.id == mediaID }) else { return }
        let started = generation
        Task { @MainActor [weak self] in
            do {
                let source = try await service.playbackSource(in: id, for: mediaID)
                guard let self, !self.stopped, self.generation == started else { return }
                self.openMedia(source.url, append)
                self.data.status = append ? FL("已加入播放列表：\(match.title)") : FL("正在打开：\(match.title)")
            } catch {
                guard let self, !self.stopped, self.generation == started else { return }
                self.apply(error, stage: .play)
            }
        }
    }

    // MARK: Editing and removing

    func newList() {
        guard data.historyOn, let service = service else { return }
        editor = makeEditor(service: service, definition: nil)
    }

    func edit(_ id: UUID) {
        guard data.historyOn, let service = service else { return }
        do {
            editor = makeEditor(service: service, definition: try service.definition(id))
        } catch {
            apply(error, stage: .list)
        }
    }

    private func makeEditor(service: SmartPlaylistService, definition: SmartPlaylistDefinition?) -> SmartPlaylistRuleEditorController {
        SmartPlaylistRuleEditorController(service: service, definition: definition) { [weak self] outcome in
            guard let self else { return }
            self.editor = nil
            switch outcome {
            case .cancelled: break
            case .saved(let summary): self.savedList(summary)
            case .scopeChanged:
                self.refreshEnvironment()
                if self.data.scope != Rules.localScopeID { self.useLocalFiles() }
                self.data.status = Rules.disconnectedText
            }
        }
    }

    private func savedList(_ summary: SmartPlaylistSummary) {
        guard let service = service, let lists = try? service.list() else { return }
        data.summaries = lists
        data.selected = summary.id
        loadFirstPage(silently: false)
    }

    /// Asks, then removes the list; the neighbour is selected afterwards.
    func remove(_ id: UUID) {
        guard !stopped, !isConfirmingRemoval, let summary = data.summaries.first(where: { $0.id == id }), let service = service else { return }
        let started = generation
        isConfirmingRemoval = true
        confirmRemoval(summary.name) { [weak self] confirmed in
            guard let self else { return }
            self.isConfirmingRemoval = false
            guard confirmed, !self.stopped, self.generation == started else { return }
            let next = Rules.neighbour(after: id, in: self.data.summaries)
            do {
                try service.remove(summary)
                self.data.summaries = (try? service.list()) ?? self.data.summaries.filter { $0.id != id }
                if self.data.selected == id {
                    self.data.selected = next
                    self.cursor = nil
                    if next != nil { self.loadFirstPage(silently: false) } else { self.pageTask?.cancel(); self.data.results = .empty }
                }
            } catch {
                self.apply(error, stage: .remove)
            }
        }
    }

    var actions: SmartPlaylistWindowActions {
        SmartPlaylistWindowActions(selectScope: { [weak self] in self?.selectScope($0) }, selectList: { [weak self] in self?.selectList($0) },
                                   newList: { [weak self] in self?.newList() }, edit: { [weak self] in self?.edit($0) },
                                   delete: { [weak self] in self?.remove($0) }, play: { [weak self] in self?.play($0) },
                                   enqueue: { [weak self] in self?.enqueue($0) }, loadMore: { [weak self] in self?.loadMore() },
                                   retry: { [weak self] in self?.retry() }, useLocalFiles: { [weak self] in self?.useLocalFiles() })
    }
}

/// The window's content: the view on the controller's state, with the condition form as a sheet.
struct SmartPlaylistWindowLive: View {
    @ObservedObject var controller: SmartPlaylistController

    @Environment(\.roomStage) private var stage

    var body: some View {
        SmartPlaylistWindowView(data: controller.data, actions: controller.actions)
            .sheet(item: sheetBinding) { editor in
                RoomToolWindow(stage: stage) { SmartPlaylistRuleEditorLive(controller: editor) }
            }
            .onDisappear { controller.stop() }
    }

    private var sheetBinding: Binding<SmartPlaylistRuleEditorController?> {
        Binding(get: { controller.editor }, set: { controller.editor = $0 })
    }
}

extension SmartPlaylistRuleEditorController: Identifiable {}

/// Turns off the system's selection plate of the table this row is in: the band of light says which rows are chosen.
private struct RoomListPlainSelection: NSViewRepresentable {
    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) { view.apply() }

    final class Finder: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            var view = superview
            while let current = view {
                if let table = current as? NSTableView {
                    if table.selectionHighlightStyle != .none { table.selectionHighlightStyle = .none }
                    return
                }
                view = current.superview
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// One stored list in the window's list column: the band of light (drawn by the column) says which is chosen.
private struct SmartPlaylistListRow: View {
    let name: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(verbatim: name).flayerFont(.rowLabel, emphasized: isSelected)
                .foregroundStyle(FlayerPalette.textPrimary)
                .lineLimit(1).truncationMode(.tail)
                .padding(.horizontal, FlayerSpace.lg)
                .frame(maxWidth: .infinity, minHeight: FlayerMetrics.sidebarRowHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
        .accessibilityLabel(name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
