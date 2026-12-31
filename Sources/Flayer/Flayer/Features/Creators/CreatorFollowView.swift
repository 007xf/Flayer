import SwiftUI

extension RoomMetrics {
    /// The list's lines end here, so that the buttons of a row stay near its words in a wide window.
    static let creatorListWidth: CGFloat = 860
    /// What the newest post of a feed gets beside the name and the state, at least; with less the facts go under the name.
    static let creatorLatestWidth: CGFloat = 150
    static let creatorPostHeight: CGFloat = 36
    static let creatorUnreadDot: CGFloat = 6
    /// The place of the unread dot before a post's title; the lines of an opened feed that are not posts begin after it too.
    static let creatorPostIndent: CGFloat = 16
    static let creatorButtonGap: CGFloat = 4
}

struct CreatorRowModel: Equatable, Identifiable {
    let id: UUID
    let name: String
    var host: String?
}

enum CreatorItemsState: Equatable {
    case unloaded, loading, loaded([CreatorItemListing], shown: Int), failed(String)
    var visible: [CreatorItemListing] {
        if case .loaded(let items, let n) = self { return Array(items.prefix(n)) }
        return []
    }
}

enum CreatorFeedProblem: Equatable { case failed(String), replacement }

struct CreatorFeedRowModel: Equatable, Identifiable {
    var listing: CreatorFeedListing
    var id: UUID { listing.id }
    var name: String { listing.name }
    var itemCount: Int { listing.itemCount }
    var enabled = true
    var recovery = false
    var lastSuccess: Date?
    var lastRoute: CreatorPublicationRoute?
    var lastError: CreatorFeedError?
    var rateLimitedUntil: Date?
    var nextRecovery: Date?
    var reviewUntil: Date?
    var isRefreshing = false
    var isExpanded = false
    var items: CreatorItemsState = .unloaded
    /// The title of the newest stored post while the posts themselves are not read into the row.
    var newest: String?

    /// The newest post, whether the row is open or not.
    var latest: String? {
        if case .loaded(let all, _) = items { return all.first?.title }
        return newest
    }
    var unread: Int? {
        if case .loaded(let all, _) = items { return all.lazy.filter { !$0.isRead }.count }
        return nil
    }
    mutating func update(_ status: CreatorSourceStatus) {
        enabled = status.enabled
        recovery = status.recoveryEnabled
        lastSuccess = status.lastSuccess
        lastError = status.lastError
        lastRoute = status.lastRoute
        rateLimitedUntil = status.rateLimitedUntil
        nextRecovery = status.nextRecovery
    }
    var deadlines: [Date] { [rateLimitedUntil, nextRecovery, reviewUntil].compactMap { $0 } }
    func canRefresh(at now: Date) -> Bool { enabled && !isRefreshing && (rateLimitedUntil ?? .distantPast) <= now }

    func problem(at now: Date) -> CreatorFeedProblem? {
        guard enabled else { return nil }
        if let reviewUntil, reviewUntil > now { return .replacement }
        guard let lastError else { return nil }
        if lastError == .reviewCandidate { return .failed(FL("这个建议已过期，请重新刷新。")) }
        return CreatorFollowRules.message(for: lastError).map(CreatorFeedProblem.failed)
    }
}

enum CreatorSelection: Hashable {
    case creator(UUID), feed(UUID), item(UUID, String)
}

enum CreatorFocus: Hashable {
    case item(CreatorSelection), more(CreatorSelection)

    var selection: CreatorSelection {
        switch self {
        case .item(let selection), .more(let selection): selection
        }
    }
}

struct CreatorFocusRequest: Equatable {
    let id = UUID()
    let selection: CreatorSelection?
    var isMore = false
}

struct CreatorFollowData: Equatable {
    var creators: [CreatorRowModel] = []
    var feeds: [CreatorFeedRowModel] = []
    var notice: String?
    var loadingSince: Date?
    var loadFailed = false

    var order: [CreatorSelection] {
        var result = creators.map { CreatorSelection.creator($0.id) }
        for row in feeds {
            result.append(.feed(row.id))
            if row.isExpanded { result += row.items.visible.map { .item(row.id, $0.id) } }
        }
        return result
    }
}

enum CreatorCommand: Equatable {
    case homepage, edit, remove, refresh, stop, pause, resume, settings, markAll, rename, replace
    case play, original, read, unread, cinema, review, toggle, retry, more

    var title: String {
        switch self {
        case .homepage: FL("打开主页")
        case .edit: FL("编辑…")
        case .remove: FL("删除…")
        case .refresh: FL("刷新")
        case .stop: FL("停止刷新")
        case .pause: FL("暂停")
        case .resume: FL("恢复", context: "feed")
        case .settings: FL("来源设置…")
        case .markAll: FL("全部标为已读")
        case .rename: FL("重命名…")
        case .replace: FL("更换地址…")
        case .play: FL("播放")
        case .original: FL("打开原文链接")
        case .read: FL("标为已读")
        case .unread: FL("标为未读")
        case .review: FL("查看…")
        case .retry: FL("重试")
        case .toggle: FL("展开")
        case .more: FL("显示更多")
        case .cinema: FL("添加到影院")
        }
    }
}

enum CreatorFollowRules {
    static let pageSize = 20
    static func canOfferCinema(_ preferences: FlayerPreferences) -> Bool {
        preferences.allowsVod(.creatorSubscriptions) && preferences.allowsLocal(.cinema)
    }
    /// With ⌘: the row goes, as with 删除….
    static let removeKeys = KeyEquivalent.backspaces
    static var creatorMenu: [[CreatorCommand]] { [[.homepage, .edit], [.remove]] }

    static func message(for error: CreatorFeedError) -> String? {
        switch error {
        case .disabled: nil
        case .invalidName: FL("名称不能为空，且不能超过 256 字节。")
        case .invalidURL: FL("请输入以 http:// 或 https:// 开头的地址。")
        case .duplicate: FL("已经添加过这个地址。")
        case .limit: FL("已达上限。创作者最多 512 位，订阅链接最多 128 个。")
        case .notFound: FL("这一项已被删除。")
        case .noAction: FL("这一条没有可以播放或打开的内容。")
        case .notPlayable: FL("这一条的媒体无法播放。")
        case .invalidXML: FL("这个地址返回的内容不是有效的订阅格式。")
        case .unsupportedFeed: FL("这个地址不是 RSS 或 Atom 订阅。")
        case .tooLarge: FL("订阅内容太大，无法读取。")
        case .busy: FL("正在刷新，请稍候。")
        case .stale: FL("列表已变化，请重试。")
        case .network: FL("网络连接失败。")
        case .timeout: FL("连接超时。")
        case .redirect: FL("地址跳转到了不允许的位置。")
        case .invalidResponse: FL("服务器返回的内容无法识别。")
        case .storage: FL("无法保存关注列表，请重试。")
        case .httpFailure: FL("服务器暂时无法访问。")
        case .cannotOpen: FL("无法打开这个链接。")
        case .privateDiagnostics: FL("发生了错误，详细信息已记录。")
        case .sourceDisabled: FL("这个订阅链接已暂停。点“恢复”后再刷新。")
        case .authorizationRequired: FL("这个地址需要登录，Flayer 不支持。")
        case .offline: FL("当前无法连接网络。")
        case .tls: FL("无法建立安全连接。")
        case .missing: FL("这个地址已不存在。")
        case .accessDenied: FL("这个地址拒绝访问。")
        case .rateLimited: FL("请求太频繁，请稍后再试。")
        case .robotsDenied: FL("这个网站不允许自动读取。")
        case .cooldown: FL("刚刚刷新过，请稍后再试。")
        case .reviewCandidate: nil
        }
    }

    static func summary(creators: Int, feeds: Int) -> String? {
        var parts: [String] = []
        if creators > 0 { parts.append(creators == 1 ? FL("1 位创作者") : FL("\(creators) 位创作者")) }
        if feeds > 0 { parts.append(feeds == 1 ? FL("1 个订阅链接") : FL("\(feeds) 个订阅链接")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func count(_ total: Int) -> String { total == 1 ? FL("1 条") : FL("\(total) 条") }

    private static func relativeTime(_ date: Date, now: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = FlayerL10n.locale
        return formatter.localizedString(for: date, relativeTo: now)
    }

    static func itemDate(_ date: Date?) -> String? {
        date?.formatted(.dateTime.month().day().locale(FlayerL10n.locale))
    }

    static func feedSubtitle(_ row: CreatorFeedRowModel, now: Date) -> String {
        guard row.enabled else { return FL("已暂停") }
        switch row.problem(at: now) {
        case .replacement: return FL("这个地址可能已经换了。")
        case .failed(let error): return FL("无法刷新：\(error)")
        case nil: break
        }
        var parts = [count(row.itemCount)]
        if let n = row.unread, n > 0 { parts.append(n == 1 ? FL("1 条未读") : FL("\(n) 条未读")) }
        if let success = row.lastSuccess {
            let relative = relativeTime(success, now: now)
            parts.append(FL("\(relative)更新"))
        }
        return parts.joined(separator: " · ")
    }

    static func route(_ value: CreatorPublicationRoute) -> String {
        switch value {
        case .directFeed: FL("订阅地址")
        case .advertisedFeed: FL("网站声明的订阅地址")
        case .publicPageIndex: FL("主页公开文章索引")
        }
    }

    static func statusLines(_ row: CreatorFeedRowModel, now: Date) -> [String] {
        var lines = [String]()
        if let date = row.lastSuccess {
            let when = relativeTime(date, now: now)
            if let value = row.lastRoute {
                let how = route(value)
                lines.append(FL("上次成功：\(when) · \(how)"))
            } else { lines.append(FL("上次成功：\(when)")) }
        }
        if let date = row.rateLimitedUntil, date > now {
            lines.append(FL("这个网站要求放慢请求，\(verbatim: relativeTime(date, now: now))可以再刷新。"))
        }
        if row.recovery, let date = row.nextRecovery, date > now {
            lines.append(FL("\(verbatim: relativeTime(date, now: now))会再尝试从主页找回订阅。"))
        }
        return lines
    }

    static func focusAfterRemoving(_ selection: CreatorSelection, from order: [CreatorSelection]) -> CreatorFocusRequest? {
        guard let i = order.firstIndex(of: selection) else { return nil }
        if case .item = selection { return nil }
        func survives(_ other: CreatorSelection) -> Bool {
            guard other != selection else { return false }
            if case .feed(let deleted) = selection, case .item(let parent, _) = other {
                return parent != deleted
            }
            return true
        }
        return CreatorFocusRequest(selection: order.dropFirst(i + 1).first(where: survives)
            ?? order.prefix(i).reversed().first(where: survives))
    }

    static var listReadNotice: String { FL("无法读取关注列表，请重试。") }

    static func sourceToggleMessage(for error: CreatorFeedError) -> String? {
        error == .authorizationRequired ? FL("需要先在“来源设置…”里重新填写主页") : message(for: error)
    }

    static func itemPrimaryAction(_ item: CreatorItemListing) -> CreatorCommand? {
        item.hasMedia ? .play : (item.canOpenOriginal ? .original : nil)
    }

    static func itemMenu(_ item: CreatorItemListing, cinema: Bool) -> [[CreatorCommand]] {
        var first: [CreatorCommand] = []
        if item.hasMedia { first.append(.play) }
        if item.canOpenOriginal { first.append(.original) }
        return [first, [item.isRead ? .unread : .read], cinema ? [.cinema] : []].filter { !$0.isEmpty }
    }

    static func feedMenu(_ row: CreatorFeedRowModel, hasAddressReader: Bool = true) -> [[CreatorCommand]] {
        var first: [CreatorCommand] = [row.isRefreshing ? .stop : .refresh, row.enabled ? .pause : .resume, .settings, .markAll]
        if hasAddressReader { first.append(.rename) }
        first.append(.replace)
        return [first, [.remove]]
    }

    static func enabled(_ command: CreatorCommand, row: CreatorFeedRowModel, now: Date,
                        hasHomepageReader: Bool = true) -> Bool {
        switch command {
        case .refresh: row.canRefresh(at: now)
        case .pause, .resume: hasHomepageReader || !row.recovery
        default: true
        }
    }
}

struct CreatorFollowActions {
    var invoke: (CreatorSelection, CreatorCommand, Bool) -> Void = { _, _, _ in }
    var cinema: (CreatorFeedListing, CreatorItemListing) -> HomeMenuAnchor.MenuItem? = { _, _ in nil }
    var addCreator: () -> Void = {}
    var addFeed: () -> Void = {}
    var dismiss: () -> Void = {}
    var reload: () -> Void = {}
}

/// What a press on a row does, as a button at its end. A row without an action keeps the place, so that the dates before it line up.
struct CreatorRowButtons: View {
    let command: CreatorCommand?
    var probe = ""
    let perform: (CreatorCommand) -> Void

    var icon: FlayerIconButton {
        let symbol = command == .homepage ? "safari" : (command == .original ? "arrow.up.right.square" : "play.fill")
        return FlayerIconButton(symbol: symbol, label: command?.title ?? "", size: RoomMetrics.rowButton,
                                monochrome: command == .homepage, action: { if let command { perform(command) } })
    }

    var body: some View {
        if command == nil {
            icon.hidden().disabled(true).accessibilityHidden(true).allowsHitTesting(false)
        } else {
            icon.flayerLayoutProbe(probe)
        }
    }
}

/// The words of a feed's row: its name, its newest post, and how many posts there are and since when. A feed that is paused or has a
/// problem says that instead, after a sign, so that colour is not the only mark of it, and under the name in every width: there it has
/// the whole row, however long the longest name of the list is.
struct CreatorFeedLabel: View {
    let row: CreatorFeedRowModel
    let subtitle: String
    let problem: CreatorFeedProblem?
    let columns: RoomRowColumns
    let action: () -> Void

    var warns: Bool { row.enabled && problem != nil }
    /// nil: nothing to point out.
    var symbol: String? { !row.enabled ? "pause.circle" : (warns ? "exclamationmark.triangle" : nil) }
    /// The newest post, unless the row has something more important to say.
    var latest: String? { symbol == nil ? row.latest : nil }

    var body: some View {
        let stacked = columns.stacked || symbol != nil
        CreatorRowLabel(title: row.name, columns: columns, stacked: stacked, action: action) {
            if let symbol {
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.gap) {
                    Image(systemName: symbol).flayerFont(.roomCaption).accessibilityHidden(true)
                    CreatorFact(text: subtitle, lines: 2)
                }
                .foregroundStyle(warns ? AnyShapeStyle(FlayerPalette.warningText) : AnyShapeStyle(FlayerPalette.textSecondary))
            } else if stacked {
                // A line each: a long title must not push out how many posts are unread and when the feed was read.
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    if let latest { CreatorFact(text: latest) }
                    CreatorFact(text: subtitle, lines: 2)
                }
                .foregroundStyle(FlayerPalette.textSecondary)
            } else {
                HStack(spacing: 0) {
                    CreatorFact(text: latest ?? "").padding(.trailing, RoomMetrics.rowColumnGap)
                    CreatorFact(text: subtitle).frame(width: columns.facts.first, alignment: .leading)
                }
                .foregroundStyle(FlayerPalette.textSecondary)
            }
        }
    }
}

private struct CreatorFact: View {
    let text: String
    var lines = 1

    var body: some View {
        Text(verbatim: text).flayerFont(.roomCaption).monospacedDigit().lineLimit(lines).truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .flayerLayoutProbe("creator.text." + text)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The part of a row that is pressed: the big name, and the facts beside it or under it.
private struct CreatorRowLabel<Facts: View>: View {
    let title: String
    let columns: RoomRowColumns
    /// The facts stand under the name.
    let stacked: Bool
    let action: () -> Void
    @ViewBuilder let facts: Facts

    var body: some View {
        Button(action: action) {
            Group {
                if stacked {
                    VStack(alignment: .leading, spacing: FlayerSpace.xxs) { name; facts }.padding(.vertical, FlayerSpace.sm)
                } else {
                    HStack(spacing: 0) {
                        name.padding(.trailing, RoomMetrics.rowColumnGap).frame(width: columns.title, alignment: .leading)
                        facts
                    }
                }
            }
            .padding(.leading, RoomMetrics.beamLead)
            .frame(maxWidth: .infinity, minHeight: RoomMetrics.folderHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
    }

    private var name: some View {
        Text(FlayerDisplayText.sanitized(title)).flayerFont(.roomFolder).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle)
            .flayerFullText(title)
            .flayerLayoutProbe("creator.text." + title)
    }
}

/// Where the rows stand, for the keyboard. A plain object: a row that moves must not draw the list again.
private final class CreatorRowPlaces { var rects: [CreatorSelection: CGRect] = [:] }

private struct CreatorListLine: View {
    enum Model {
        case creator(CreatorRowModel), feed(CreatorFeedRowModel), item(CreatorFeedListing, CreatorItemListing)

        var selection: CreatorSelection {
            switch self {
            case .creator(let creator): .creator(creator.id)
            case .feed(let row): .feed(row.id)
            case .item(let feed, let item): .item(feed.id, item.id)
            }
        }
    }

    let model: Model
    let columns: RoomRowColumns
    let now: Date
    let actions: CreatorFollowActions
    let focus: FocusState<CreatorFocus?>.Binding
    @StateObject private var anchor = HomeMenuAnchor()
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private func run(_ command: CreatorCommand, fromMore: Bool = false) { actions.invoke(model.selection, command, fromMore) }
    private func sections(fromMore: Bool) -> [[HomeMenuAnchor.MenuItem]] {
        var cinema: HomeMenuAnchor.MenuItem?
        let groups: [[CreatorCommand]]
        switch model {
        case .creator: groups = CreatorFollowRules.creatorMenu
        case .feed(let row): groups = CreatorFollowRules.feedMenu(row)
        case .item(let feed, let item):
            cinema = actions.cinema(feed, item)
            groups = CreatorFollowRules.itemMenu(item, cinema: cinema != nil)
        }
        return groups.map { group in
            group.compactMap { command -> HomeMenuAnchor.MenuItem? in
                if command == .cinema { return cinema }
                var enabled = true
                if case .feed(let row) = model {
                    enabled = CreatorFollowRules.enabled(command, row: row, now: now)
                }
                return .init(title: command.title, isEnabled: enabled, run: { run(command, fromMore: fromMore) })
            }
        }
    }

    private func showMenu(returnToMore: Bool = false) {
        anchor.popUp(sections: sections(fromMore: returnToMore), atTrailingEdge: true,
                     onCancel: returnToMore ? { focus.wrappedValue = .more(model.selection) } : nil)
    }
    private func menu(_ name: String) -> some View {
        FlayerIconButton(symbol: "ellipsis", label: FL("“\(verbatim: name)”的更多操作"),
                         size: RoomMetrics.rowButton) { showMenu(returnToMore: true) }
            .focused(focus, equals: .more(model.selection))
            .flayerLayoutProbe(model.selection.probe + ".menu")
            .background(HomeMenuAnchorView(anchor: anchor))
    }

    /// The row is one stop of the keyboard whether or not the system's keyboard navigation reaches buttons.
    private func stop(_ row: some View) -> some View {
        row.focusable(false).focusable().focused(focus, equals: .item(model.selection)).focusEffectDisabled()
            .overlay { FlayerFocusRing(shape: .rounded(RoomMetrics.beamRadius), isFocused: focus.wrappedValue == .item(model.selection)) }
    }

    private func creatorLine(_ row: CreatorRowModel) -> some View {
        HStack(spacing: RoomMetrics.creatorButtonGap) {
            stop(CreatorRowLabel(title: row.name, columns: columns, stacked: columns.stacked, action: { run(.homepage) }) {
                if row.host != nil || !columns.stacked { CreatorFact(text: row.host ?? "").foregroundStyle(FlayerPalette.textSecondary) }
            }
            .accessibilityLabel(row.name).accessibilityValue(row.host ?? "")
            .accessibilityHint(FL("在浏览器中打开主页")))
            CreatorRowButtons(command: .homepage, probe: model.selection.probe + ".homepage", perform: { run($0) })
            menu(row.name)
        }
    }

    private func feedLine(_ row: CreatorFeedRowModel) -> some View {
        let subtitle = CreatorFollowRules.feedSubtitle(row, now: now)
        let problem = row.problem(at: now)
        let toggle = row.isExpanded ? FL("收起") : FL("展开")
        let refresh = FL("刷新“\(verbatim: row.name)”")
        let label = CreatorFeedLabel(row: row, subtitle: subtitle, problem: problem, columns: columns) { run(.toggle) }
        let said = [label.latest, subtitle].compactMap { $0 }.joined(separator: " · ")
        let spoken = row.isExpanded ? [said, FL("已展开")].joined(separator: " · ") : said
        return HStack(spacing: RoomMetrics.creatorButtonGap) {
            stop(label
                .help(said)
                .accessibilityLabel(row.name).accessibilityValue(spoken)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(named: Text(toggle)) { run(.toggle) })
            if problem == .replacement {
                FlayerPillButton(title: FL("查看…"), size: .compact) { run(.review) }
                    .fixedSize().accessibilityLabel(FL("查看…"))
                    .flayerLayoutProbe(model.selection.probe + ".review")
            }
            if row.isRefreshing {
                VodBusySpinner().frame(width: RoomMetrics.rowButton).accessibilityLabel(FL("正在刷新，请稍候。"))
            } else {
                FlayerIconButton(symbol: "arrow.clockwise", label: refresh, size: RoomMetrics.rowButton,
                                 isEnabled: row.canRefresh(at: now)) { run(.refresh) }
                    .flayerLayoutProbe(model.selection.probe + ".refresh")
            }
            FlayerIconButton(symbol: "chevron.right", label: toggle, size: RoomMetrics.rowButton) { run(.toggle) }
                .flayerLayoutProbe(model.selection.probe + ".toggle")
                .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                .animation(reduceMotion ? nil : FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: false), value: row.isExpanded)
            menu(row.name)
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: row.isRefreshing)
    }

    private func itemLine(_ item: CreatorItemListing) -> some View {
        let date = CreatorFollowRules.itemDate(item.date)
        let spoken = [item.isRead ? nil : FL("未读"), date, item.hasMedia ? FL("有可播放的媒体") : nil]
            .compactMap { $0 }.joined(separator: " · ")
        let primary = CreatorFollowRules.itemPrimaryAction(item)
        let hint = primary == .play ? FL("播放这一条") : (primary == .original ? FL("在浏览器中打开") : "")
        return HStack(spacing: RoomMetrics.creatorButtonGap) {
            stop(Button {
                if let primary { run(primary) }
            } label: {
                HStack(spacing: 0) {
                    Circle().fill(FlayerPalette.mark).opacity(item.isRead ? 0 : 1)
                        .frame(width: RoomMetrics.creatorUnreadDot, height: RoomMetrics.creatorUnreadDot)
                        .frame(width: RoomMetrics.creatorPostIndent, alignment: .leading)
                        .accessibilityHidden(true)
                    Text(verbatim: item.title).flayerFont(size: FlayerTextStyle.roomMeta.baseSize, weight: item.isRead ? .regular : .semibold)
                        .foregroundStyle(item.isRead ? FlayerPalette.textSecondary : FlayerPalette.textPrimary)
                        .lineLimit(1).truncationMode(.middle).flayerFullText(item.title)
                    Spacer(minLength: RoomMetrics.rowColumnGap)
                    if let date {
                        Text(date).flayerFont(.roomCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary).fixedSize()
                    }
                }
                .padding(.leading, RoomMetrics.beamLead)
                .padding(.trailing, FlayerSpace.sm)
                .frame(maxWidth: .infinity, minHeight: RoomMetrics.creatorPostHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
            .accessibilityLabel(item.title).accessibilityValue(spoken).accessibilityHint(hint))
            .background(HomeMenuAnchorView(anchor: anchor))
            CreatorRowButtons(command: primary, probe: model.selection.probe + ".action", perform: { run($0) })
        }
    }

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        guard focus.wrappedValue == .item(model.selection) else { return .ignored }
        if press.key == .space { showMenu(); return .handled }
        if CreatorFollowRules.removeKeys.contains(press.key), press.modifiers.contains(.command) {
            if case .item = model { return .ignored }
            run(.remove)
            return .handled
        }
        switch model {
        case .creator where press.key == .return: run(.homepage)
        case .feed(let row):
            guard press.key == .return || (press.key == .rightArrow && !row.isExpanded)
                    || (press.key == .leftArrow && row.isExpanded) else { return .ignored }
            run(.toggle)
        case .item(let feed, let item):
            if press.key == .leftArrow { focus.wrappedValue = .item(.feed(feed.id)) }
            else if press.key == .return, let primary = CreatorFollowRules.itemPrimaryAction(item) { run(primary) }
            else { return .ignored }
        default: return .ignored
        }
        return .handled
    }

    var body: some View {
        Group {
            switch model {
            case .creator(let row): creatorLine(row)
            case .feed(let row): feedLine(row)
            case .item(_, let item): itemLine(item)
            }
        }
        .roomBeamRow(model.selection)
        .accessibilityElement(children: .contain)
        .contextMenu { VodFollowContextMenu(sections: sections(fromMore: false)) }
        .onKeyPress(keys: CreatorFollowRules.removeKeys.union([.leftArrow, .rightArrow, .space, .return]), phases: .down, action: handle)
    }
}

/// The creators and the feeds, one line each. The list scrolls by itself under the words of the page, and what scrolls away there fades
/// out. A notice stands above it and does not scroll: what failed may have been a row far down the list.
struct CreatorFollowBody: View {
    let data: CreatorFollowData
    var actions = CreatorFollowActions()
    /// Render fixtures can supply a fixed date; live rows update only at actual cooldown / review deadlines.
    var referenceDate: Date?
    var requestedFocus: CreatorFocusRequest?
    @FocusState private var focused: CreatorFocus?
    @FocusState private var focusAddCreator: Bool
    @StateObject private var places = FlayerLocal(CreatorRowPlaces())
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerTextScale) private var textScale

    private static let space = "creatorFollowList"
    /// What scrolls away under the words or a notice fades out over this height.
    private static let fadeHeight = RoomMetrics.scrollFadeStart - RoomMetrics.scrollFadeEnd

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let message = data.notice {
                FlayerInlineNotice(text: message, actions: [.init(title: FL("知道了"), action: actions.dismiss)])
                    .frame(maxWidth: RoomMetrics.creatorListWidth)
                    .flayerLayoutProbe("creator.notice")
                    .padding(.top, FlayerSpace.sm)
            }
            rows
        }
        .onChange(of: data.order) { old, new in
            guard let focused, let i = old.firstIndex(of: focused.selection), !new.contains(focused.selection) else { return }
            // The posts of a creator were folded away: the keyboard stays with that creator.
            if case .item(let feed, _) = focused.selection, new.contains(.feed(feed)) { self.focused = .item(.feed(feed)); return }
            self.focused = new.isEmpty ? nil : .item(new[min(i, new.count - 1)])
        }
        .onChange(of: requestedFocus, initial: true) { _, request in
            guard let request else { return }
            let rows = data.order
            if let selection = request.selection, rows.contains(selection) {
                let target: CreatorFocus = request.isMore ? .more(selection) : .item(selection)
                DispatchQueue.main.async { focused = target }
            } else {
                focused = rows.first.map(CreatorFocus.item)
            }
            if rows.isEmpty { focusAddCreator = true }
        }
    }

    private var rows: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                FlayerScrollView {
                    content(size: geometry.size)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    // At rest nothing stands in the fade.
                    .padding(.top, Self.fadeHeight)
                    .padding(.bottom, FlayerMetrics.homeBottomInset)
                    // The band of light begins left of the words; the scroll view is that much wider, or it would cut the band.
                    .padding(.horizontal, RoomMetrics.beamLead)
                }
                .coordinateSpace(name: Self.space)
                .mask { fade }
                .onChange(of: focused) { _, target in
                    guard let selection = target?.selection else { return }
                    guard let rect = places.value.rects[selection] else { return proxy.scrollTo(selection) }
                    if rect.minY < Self.fadeHeight, geometry.size.height > rect.height + Self.fadeHeight {
                        // Below the fade, not in it.
                        proxy.scrollTo(selection, anchor: UnitPoint(x: 0, y: Self.fadeHeight / (geometry.size.height - rect.height)))
                    } else {
                        proxy.scrollTo(selection)
                    }
                }
            }
            .padding(.horizontal, -RoomMetrics.beamLead)
        }
    }

    private var fade: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: Self.fadeHeight)
            Rectangle()
        }
    }

    @ViewBuilder private func content(size: CGSize) -> some View {
        if let start = data.loadingSince {
            let reveal = start.addingTimeInterval(0.6)
            TimelineView(.explicit([start, reveal])) { context in
                if context.date >= reveal { skeleton }
            }
        } else if data.loadFailed {
            FlayerPillButton(title: FL("重试"), action: actions.reload).accessibilityLabel(FL("重试"))
        } else if data.creators.isEmpty && data.feeds.isEmpty {
            FlayerEmptyState(symbol: "person.2", title: FL("还没有关注的创作者或订阅链接"),
                             message: FL("创作者是你常看的人或频道的主页；订阅链接是任何 RSS 或 Atom 地址。Flayer 不带任何内置地址。"),
                             actionTitle: FL("添加创作者…"), action: actions.addCreator, scale: .adaptive,
                             secondActionTitle: FL("添加订阅链接…"), secondAction: actions.addFeed)
                .focused($focusAddCreator)
                .frame(maxWidth: .infinity, minHeight: max(size.height - FlayerMetrics.homeBottomInset
                    - RoomMetrics.folderHeight, RoomMetrics.emptyStateMinimum), alignment: .topLeading)
        } else if let referenceDate {
            list(width: size.width, now: referenceDate)
        } else {
            TimelineView(.explicit(([Date()] + data.feeds.flatMap(\.deadlines)).sorted())) { context in
                list(width: size.width, now: context.date)
            }
        }
    }

    /// Lines where the names will be.
    private var skeleton: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<5, id: \.self) { row in
                Capsule().fill(FlayerPalette.quietFill)
                    .frame(width: RoomMetrics.rowTitleWidth * (row.isMultiple(of: 2) ? 0.9 : 0.65), height: FlayerSpace.lg)
                    .frame(height: RoomMetrics.folderHeight)
            }
        }
        .accessibilityHidden(true)
    }

    /// One set of columns for both groups, so that the names and the facts stand under each other down the page.
    private func columns(width: CGFloat, now: Date) -> RoomRowColumns {
        let buttons = 3 * (RoomMetrics.rowButton + RoomMetrics.creatorButtonGap)
        let states = data.feeds.filter { $0.enabled && $0.problem(at: now) == nil }.map { CreatorFollowRules.feedSubtitle($0, now: now) }
        return RoomRowColumns.fit(titles: data.creators.map(\.name) + data.feeds.map(\.name), facts: [states],
                                  available: min(width, RoomMetrics.creatorListWidth) - buttons - RoomMetrics.creatorLatestWidth, textScale: textScale,
                                  minimumTitle: RoomMetrics.rowTitleWidth, minimumFact: RoomMetrics.rowFactWidth)
    }

    private func list(width: CGFloat, now: Date) -> some View {
        let columns = columns(width: width, now: now)
        return VStack(alignment: .leading, spacing: FlayerSpace.xl) {
            VStack(alignment: .leading, spacing: 0) {
                CreatorGroupHead(title: FL("创作者"), button: FL("添加创作者…"), add: actions.addCreator)
                if data.creators.isEmpty { caption(FL("还没有创作者。")) }
                ForEach(data.creators) { creator in line(.creator(creator), columns: columns, now: now) }
            }
            .focusSection()
            VStack(alignment: .leading, spacing: 0) {
                CreatorGroupHead(title: FL("订阅链接"), button: FL("添加订阅链接…"), add: actions.addFeed)
                if data.feeds.isEmpty { caption(FL("还没有订阅链接。")) }
                ForEach(data.feeds) { row in
                    line(.feed(row), columns: columns, now: now)
                    if row.isExpanded {
                        expanded(row, columns: columns, now: now)
                            .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                    }
                }
                Text(FL("订阅链接不会自动刷新。点刷新按钮获取最新条目。"))
                    .flayerFont(.roomNote).foregroundStyle(FlayerPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, FlayerSpace.lg)
            }
            .focusSection()
        }
        .frame(maxWidth: RoomMetrics.creatorListWidth, alignment: .leading)
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: data.feeds.map(\.isExpanded))
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            let keys = data.order
            guard let focused, let i = keys.firstIndex(of: focused.selection), let arrow = VodFocusMove.arrow(of: press.key),
                  let target = VodFocusMove.target(from: i, arrow: arrow, count: keys.count, columns: 1) else { return .ignored }
            self.focused = .item(keys[target])
            return .handled
        }
    }

    private func line(_ model: CreatorListLine.Model, columns: RoomRowColumns, now: Date) -> some View {
        let places = places.value, id = model.selection
        return CreatorListLine(model: model, columns: columns, now: now, actions: actions, focus: $focused)
            .padding(.leading, -RoomMetrics.beamLead)
            .id(id)
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.space)) }, action: { places.rects[id] = $0 })
            .onDisappear { places.rects[id] = nil }
            .flayerLayoutProbe(id.probe)
    }

    private func caption(_ text: String) -> some View {
        Text(text).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func expanded(_ row: CreatorFeedRowModel, columns: RoomRowColumns, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            let lines = CreatorFollowRules.statusLines(row, now: now)
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: FlayerSpace.xs) { ForEach(lines, id: \.self) { caption($0) } }
                    .padding(.leading, RoomMetrics.creatorPostIndent).padding(.bottom, FlayerSpace.xs)
            }
            itemRows(row, columns: columns, now: now)
        }
        .padding(.bottom, FlayerSpace.md)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func itemRows(_ row: CreatorFeedRowModel, columns: RoomRowColumns, now: Date) -> some View {
        switch row.items {
        case .unloaded, .loading:
            VodBusySpinner().accessibilityLabel(FL("正在读取…")).padding(.leading, RoomMetrics.creatorPostIndent)
        case .failed(let reason):
            FlayerInlineNotice(text: FL("无法读取条目：\(reason)"), actions: [
                .init(title: FL("重试"), action: { actions.invoke(.feed(row.id), .retry, false) })
            ])
            .padding(.leading, RoomMetrics.creatorPostIndent)
        case .loaded(let items, let shown):
            if items.isEmpty { caption(FL("还没有条目。点刷新按钮获取。")).padding(.leading, RoomMetrics.creatorPostIndent) }
            ForEach(row.items.visible) { item in line(.item(row.listing, item), columns: columns, now: now) }
            if items.count > shown {
                let left = items.count - shown
                let title = FL("显示更多（还有 \(left) 条）")
                FlayerPillButton(title: title, style: .ghost, size: .compact) { actions.invoke(.feed(row.id), .more, false) }
                    .accessibilityLabel(title).padding(.top, FlayerSpace.xs)
            }
        }
    }
}

private extension CreatorSelection {
    /// The name a test finds the row under.
    var probe: String {
        switch self {
        case .creator(let id): "creator.\(id)"
        case .feed(let id): "feed.\(id)"
        case .item(let id, let item): "feed.\(id).\(item)"
        }
    }
}

/// The head of a group with its 添加 beside it.
private struct CreatorGroupHead: View {
    let title: String
    let button: String
    let add: () -> Void

    var body: some View {
        HStack(spacing: FlayerSpace.md) {
            Text(title).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).accessibilityAddTraits(.isHeader)
            FlayerPillButton(title: button, symbol: "plus", style: .ghost, size: .compact, action: add).accessibilityLabel(button)
        }
        .frame(minHeight: RoomMetrics.rowGroupHead, alignment: .leading)
    }
}

// A view-scoped reader. Only Live supplies a store. No singleton, URL cache or polling.
// Every write comes back through the store, and every deferred read is bound to the
// original page and feed. A refresh in another row cannot replace this row's items.
@MainActor
final class CreatorFollowDriver: ObservableObject {
    @Published private(set) var data = CreatorFollowData(loadingSince: Date())
    @Published private(set) var focusRequest: CreatorFocusRequest?
    let store: CreatorSubscriptionStore
    private let authorized: () -> Bool
    private let summary: (Int, Int) -> Void
    private let announce: (String) -> Void
    private var active = true
    private var listToken = UUID()
    private var reads: [UUID: UUID] = [:]
    private var refreshes: [UUID: UUID] = [:]
    private var recentErrors: [UUID: CreatorFeedError] = [:]
    private var lastCounts: [Int] = []

    init(store: CreatorSubscriptionStore, authorized: @escaping () -> Bool,
         summary: @escaping (Int, Int) -> Void = { _, _ in }, announce: @escaping (String) -> Void = { _ in }) {
        self.store = store
        self.authorized = authorized
        self.summary = summary
        self.announce = announce
    }

    var current: Bool { active && authorized() && !Task.isCancelled }
    func dismiss() { data.notice = nil }
    /// Shows a notice and has VoiceOver say it: nothing else tells that it is there.
    private func notify(_ message: String) {
        data.notice = message
        announce(message)
    }
    func row(_ id: UUID) -> CreatorFeedRowModel? { data.feeds.first { $0.id == id } }
    private func update(_ id: UUID, _ change: (inout CreatorFeedRowModel) -> Void) {
        guard current, let i = data.feeds.firstIndex(where: { $0.id == id }) else { return }
        change(&data.feeds[i])
    }

    func stop() {
        let outstanding = Array(refreshes.keys)
        active = false
        listToken = UUID()
        reads.removeAll()
        refreshes.removeAll()
        recentErrors.removeAll()
        lastCounts = []
        focusRequest = nil
        data = .init(loadingSince: Date())
        if !outstanding.isEmpty {
            Task { [store] in for id in outstanding { await store.cancel(id) } }
        }
    }

    func load() async {
        guard authorized(), !Task.isCancelled else { return }
        active = true
        let token = UUID()
        listToken = token
        if data.loadFailed { data = .init(loadingSince: Date()) }
        do {
            let creators = try await store.creators()
            guard current, token == listToken else { return }
            let feeds = try await store.subscriptions()
            guard current, token == listToken else { return }
            // Don't expose a newly loaded feed as refreshable until we know its pause/backoff state.
            let previousIDs = Set(data.feeds.map(\.id))
            var newRows: [UUID: CreatorFeedRowModel] = [:]
            for feed in feeds where !previousIDs.contains(feed.id) {
                let status = try await store.sourceStatus(feed.id)
                guard current, token == listToken else { return }
                var entry = CreatorFeedRowModel(listing: feed)
                entry.update(status)
                // Stored posts only: nothing is fetched for this line.
                entry.newest = try await store.items(for: feed.id).first?.title
                guard current, token == listToken else { return }
                if status.enabled, status.lastError == .reviewCandidate {
                    let preview = try await store.replacementCandidate(for: feed.id)
                    guard current, token == listToken else { return }
                    entry.reviewUntil = preview?.discovered.addingTimeInterval(86_400)
                }
                newRows[feed.id] = entry
            }
            let old = Dictionary(uniqueKeysWithValues: data.creators.map { ($0.id, $0.host) })
            let existing = Dictionary(uniqueKeysWithValues: data.feeds.map { ($0.id, $0) })
            let keys = Set(feeds.map(\.id))
            reads = reads.filter { keys.contains($0.key) }
            recentErrors = recentErrors.filter { keys.contains($0.key) }
            var next = CreatorFollowData(notice: data.notice)
            next.creators = creators.map { CreatorRowModel(id: $0.id, name: $0.name, host: old[$0.id] ?? nil) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            next.feeds = feeds.map { listing in
                var row = existing[listing.id] ?? newRows[listing.id] ?? CreatorFeedRowModel(listing: listing)
                row.listing = listing
                return row
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            data = next
            let counts = [creators.count, feeds.count]
            if counts != lastCounts {
                lastCounts = counts
                summary(counts[0], counts[1])
            }
        } catch {
            guard current, token == listToken else { return }
            data.loadingSince = nil
            data.loadFailed = data.creators.isEmpty && data.feeds.isEmpty
            failure(error, readingList: true)
        }
    }

    func failure(_ error: Error, opening: Bool = false, readingList: Bool = false) {
        guard current, !(error is CancellationError) else { return }
        let reason = (error as? CreatorFeedError) ?? .storage
        if readingList, reason == .storage { return notify(CreatorFollowRules.listReadNotice) }
        guard let message = CreatorFollowRules.message(for: reason) else { return }
        notify(opening && reason != .storage ? FL("无法打开这一条：\(message)") : message)
    }

    func read(_ id: UUID, items: Bool) async {
        guard current, let initial = row(id) else { return }
        let token = UUID()
        reads[id] = token
        let readItems = items || initial.items == .loading
        if readItems, initial.unread == nil { update(id) { $0.items = .loading } }
        do {
            let status = try await store.sourceStatus(id)
            guard current, reads[id] == token else { return }
            var deadline: Date?
            if status.enabled, status.lastError == .reviewCandidate || recentErrors[id] == .reviewCandidate {
                let preview = try await store.replacementCandidate(for: id)
                guard current, reads[id] == token else { return }
                deadline = preview?.discovered.addingTimeInterval(86_400)
            }
            let transient = recentErrors[id]
            update(id) { row in
                row.update(status)
                row.listing = .init(id: id, name: row.name, itemCount: status.cachedItems)
                row.lastError = transient ?? status.lastError
                row.reviewUntil = deadline
            }
            let all = try await store.items(for: id)
            guard current, reads[id] == token else { return }
            update(id) { row in
                row.newest = all.first?.title
                guard readItems else { return }
                let count = max(row.items.visible.count, CreatorFollowRules.pageSize)
                row.items = .loaded(all, shown: min(count, all.count))
                row.listing = .init(id: id, name: row.name, itemCount: all.count)
            }
        } catch {
            guard current, reads[id] == token else { return }
            let reason = (error as? CreatorFeedError) ?? .storage
            if readItems, let message = CreatorFollowRules.message(for: reason) { update(id) { $0.items = .failed(message) } }
            else { failure(error) }
        }
    }

    func toggle(_ id: UUID) async {
        guard current, let before = row(id) else { return }
        update(id) { $0.isExpanded.toggle() }
        if !before.isExpanded { await read(id, items: true) }
    }

    func more(_ id: UUID) {
        update(id) { row in
            guard case .loaded(let items, let count) = row.items else { return }
            row.items = .loaded(items, shown: min(count + CreatorFollowRules.pageSize, items.count))
        }
    }

    func refresh(_ id: UUID) async {
        guard current, let before = row(id), before.canRefresh(at: Date()), refreshes[id] == nil else { return }
        let token = UUID()
        refreshes[id] = token
        update(id) { $0.isRefreshing = true }
        do {
            let result = try await store.refresh(id)
            guard current, refreshes[id] == token else { return }
            recentErrors[id] = nil
            if result.notModified { announce(FL("没有新条目")) }
            else if result.inserted > 0 {
                announce(result.inserted == 1 ? FL("新增 1 条") : FL("新增 \(result.inserted) 条"))
            }
        } catch {
            guard current, refreshes[id] == token else { return }
            if !(error is CancellationError) {
                let reason = (error as? CreatorFeedError) ?? .storage
                recentErrors[id] = reason
                if reason == .storage { failure(reason) }
            }
        }
        refreshes[id] = nil
        update(id) { $0.isRefreshing = false }
        await read(id, items: row(id)?.items != .unloaded)
    }

    func cancel(_ id: UUID) async {
        guard current, refreshes.removeValue(forKey: id) != nil else { return }
        await store.cancel(id)
        update(id) { $0.isRefreshing = false }
    }

    func setRead(_ read: Bool, feed id: UUID, item: String? = nil) async {
        guard current, row(id) != nil else { return }
        do {
            if let item { try await store.setItemRead(read, feed: id, item: item) }
            else {
                let entries = try await store.items(for: id)
                for entry in entries where entry.isRead != read {
                    guard current, row(id) != nil else { return }
                    try await store.setItemRead(read, feed: id, item: entry.id)
                }
            }
        } catch { failure(error) }
        await self.read(id, items: true)
    }

    /// The source setter clears authorization if any argument is dropped. Round-trip the full saved policy.
    static func changeEnabled(_ enabled: Bool, id: UUID, store: CreatorSubscriptionStore,
                              stillCurrent: () -> Bool) async throws {
        let status = try await store.sourceStatus(id)
        guard stillCurrent(), status.enabled != enabled else { return }
        let home = try await store.authorizedRecoveryHomepage(for: id)
        guard stillCurrent() else { return }
        guard status.recoveryEnabled == (home != nil) else { throw CreatorFeedError.authorizationRequired }
        try await store.configureSource(id, enabled: enabled, authorizedPublicHomepage: home?.absoluteString,
                                        confirmPublicPublisher: home != nil, usePageIndex: status.pageIndexEnabled)
    }

    func setEnabled(_ enabled: Bool, feed id: UUID) async {
        guard current, let before = row(id), before.enabled != enabled else { return }
        await cancel(id)
        do {
            guard current else { return }
            try await Self.changeEnabled(enabled, id: id, store: store, stillCurrent: { current })
            guard current else { return }
            recentErrors[id] = nil
            announce(enabled ? FL("已恢复“\(verbatim: before.name)”", context: "feed") : FL("已暂停“\(verbatim: before.name)”"))
        } catch CreatorFeedError.authorizationRequired {
            if current, let message = CreatorFollowRules.sourceToggleMessage(for: .authorizationRequired) { notify(message) }
        } catch { failure(error) }
        await read(id, items: false)
    }

    func remove(_ selection: CreatorSelection) async {
        guard current, let nextFocus = CreatorFollowRules.focusAfterRemoving(selection, from: data.order) else { return }
        var deleted = false
        do {
            switch selection {
            case .creator(let id): try await store.removeCreator(id)
            case .feed(let id):
                reads[id] = nil
                refreshes[id] = nil
                try await store.unsubscribe(id)
            case .item: return
            }
            deleted = true
        } catch { failure(error) }
        guard current else { return }
        await load()
        if deleted, current, !data.loadFailed, !data.order.contains(selection) { focusRequest = nextFocus }
    }

    func reviewed(_ id: UUID, accepted: Bool) async {
        guard current else { return }
        recentErrors[id] = nil
        await read(id, items: row(id)?.items != .unloaded)
        if accepted { await refresh(id) }
    }

    func showEditor(_ kind: CreatorEditor, returnToMore: CreatorSelection? = nil, session: FlayerSession) async {
        guard current else { return }
        let outcome: CreatorEditResult? = await FlayerDialog.run(window: session.window, width: FlayerMetrics.dialogWidth) { finish in
            CreatorEditorForm(kind: kind, store: store, isCurrent: { [weak self] in self?.current == true }, finish: finish)
        }
        if let outcome { await applyEditorResult(outcome) }
        else if let returnToMore, current { focusRequest = CreatorFocusRequest(selection: returnToMore, isMore: true) }
    }

    func applyEditorResult(_ outcome: CreatorEditResult) async {
        guard current else { return }
        switch outcome {
        case .creator(let id, let host):
            await load()
            if current, let index = data.creators.firstIndex(where: { $0.id == id }) { data.creators[index].host = host }
        case .newFeed(let id):
            await load()
            await refresh(id)
        case .changedAddress(let id, let needsHomepage):
            // The store has cancelled the old-address request. Its late completion must
            // not change this row or prevent the fresh endpoint's request.
            reads[id] = nil
            refreshes[id] = nil
            recentErrors[id] = nil
            update(id) { $0.isRefreshing = false }
            await load()
            await read(id, items: row(id)?.items != .unloaded)
            if current, row(id) != nil, needsHomepage, let message = CreatorFollowRules.sourceToggleMessage(for: .authorizationRequired) {
                notify(message)
            }
            await refresh(id)
        case .settings(let id):
            recentErrors[id] = nil
            await read(id, items: false)
        case .reload: await load()
        }
    }

    func review(_ id: UUID, returnToMore: Bool = false, session: FlayerSession) async throws {
        guard current, let before = row(id) else { return }
        let preview = try await store.replacementCandidate(for: id)
        guard current else { return }
        guard let preview, let until = row(id)?.reviewUntil, until > Date(), until == preview.discovered.addingTimeInterval(86_400) else {
            recentErrors[id] = nil
            notify(FL("这个建议已过期，请重新刷新。"))
            await read(id, items: false)
            return
        }
        let accepted: Bool? = await FlayerDialog.run(window: session.window, width: FlayerMetrics.dialogWidth) { finish in
            CreatorReviewForm(id: id, name: before.name, preview: preview, store: store,
                              isCurrent: { [weak self] in self?.current == true }, finish: finish)
        }
        if let accepted { await reviewed(id, accepted: accepted) }
        else if returnToMore, current { focusRequest = CreatorFocusRequest(selection: .feed(id), isMore: true) }
    }

    func activate(feed id: UUID, item: String, route: () async throws -> CreatorActivation) async throws {
        guard current, let entry = row(id)?.items.visible.first(where: { $0.id == item }) else { return }
        _ = try await route()
        // Opening media successfully can hide the list before the route returns.
        // Mark the item read while the grant is still valid, without refreshing a hidden list.
        guard !entry.isRead, authorized(), !Task.isCancelled else { return }
        do { try await store.setItemRead(true, feed: id, item: item) }
        catch { failure(error) }
        if current { await read(id, items: true) }
    }

    func invoke(_ selection: CreatorSelection, _ command: CreatorCommand, fromMore: Bool = false, session: FlayerSession) async {
        guard current else { return }
        let returnSelection = fromMore ? selection : nil
        do {
            switch selection {
            case .creator(let id):
                guard let creator = data.creators.first(where: { $0.id == id }) else { return }
                switch command {
                case .homepage: try await session.openFollowedCreator(id)
                case .edit: await showEditor(.creator(creator), returnToMore: returnSelection, session: session)
                case .remove: await confirmDeletion(selection, name: creator.name, returnToMore: fromMore, session: session)
                default: break
                }
            case .feed(let id):
                guard let before = row(id) else { return }
                switch command {
                case .refresh: await refresh(id)
                case .stop: await cancel(id)
                case .toggle: await toggle(id)
                case .retry: await read(id, items: true)
                case .more: more(id)
                case .markAll: await setRead(true, feed: id)
                case .pause, .resume: await setEnabled(command == .resume, feed: id)
                case .settings: await showEditor(.source(before.listing), returnToMore: returnSelection, session: session)
                case .rename: await showEditor(.rename(before.listing), returnToMore: returnSelection, session: session)
                case .replace: await showEditor(.address(before.listing), returnToMore: returnSelection, session: session)
                case .review: try await review(id, returnToMore: fromMore, session: session)
                case .remove: await confirmDeletion(selection, name: before.name, returnToMore: fromMore, session: session)
                default: break
                }
            case .item(let id, let item):
                guard row(id)?.items.visible.contains(where: { $0.id == item }) == true else { return }
                switch command {
                case .read, .unread: await setRead(command == .read, feed: id, item: item)
                case .play, .original:
                    try await activate(feed: id, item: item) {
                        try await session.openSubscriptionItem(feed: id, item: item, originalOnly: command == .original)
                    }
                default: break
                }
            }
        } catch {
            if case .item = selection { failure(error, opening: true) }
            else { failure(error) }
        }
    }

    private func confirmDeletion(_ selection: CreatorSelection, name: String, returnToMore: Bool = false, session: FlayerSession) async {
        let confirmed: Bool? = await FlayerDialog.run(window: session.window, width: FlayerMetrics.dialogWidth) { finish in
            CreatorDeleteForm(selection: selection, name: name, finish: finish)
        }
        if confirmed == true { await remove(selection) }
        else if returnToMore, current { focusRequest = CreatorFocusRequest(selection: selection, isMore: true) }
    }
}

struct CreatorFollowLive: View {
    let session: FlayerSession

    var body: some View {
        let prefs = session.attachedPreferences ?? FlayerPreferencesStore.shared
        if let grant = prefs.creatorGrant {
            CreatorAuthorizedList(session: session, grant: grant)
                .id(grant)
        }
    }
}

private struct CreatorAuthorizedList: View {
    let session: FlayerSession
    @StateObject private var driver: CreatorFollowDriver

    init(session: FlayerSession, grant: UInt64) {
        self.session = session
        let prefs = session.attachedPreferences ?? FlayerPreferencesStore.shared
        _driver = StateObject(wrappedValue: CreatorFollowDriver(store: session.creatorSubscriptions,
            authorized: { prefs.creatorGrant == grant },
            summary: { count, feeds in
                // The header belongs to the page owner. Only counts cross this window-scoped boundary.
                NotificationCenter.default.post(name: Notification.Name("Flayer.VodCreators.SummaryChanged"), object: session,
                                                userInfo: ["creators": count, "feeds": feeds])
            }, announce: { VodFollowVoice.announce($0) }))
    }

    var body: some View {
        CreatorFollowBody(data: driver.data, actions: CreatorFollowActions(
            invoke: { selection, command, fromMore in Task { @MainActor in await driver.invoke(selection, command, fromMore: fromMore, session: session) } },
            cinema: { feed, item in
                let prefs = session.attachedPreferences ?? FlayerPreferencesStore.shared
                guard driver.current, CreatorFollowRules.canOfferCinema(prefs.value) else { return nil }
                return CinemaMenuItems.menuItem(.creator(feed, item), session: session)
            },
            addCreator: { Task { @MainActor in await driver.showEditor(.creator(nil), session: session) } },
            addFeed: { Task { @MainActor in await driver.showEditor(.feed, session: session) } },
            dismiss: { driver.dismiss() },
            reload: { Task { @MainActor in await driver.load() } }), requestedFocus: driver.focusRequest)
            .task { await driver.load() }
            .onDisappear { driver.stop() }
    }
}
