import SwiftUI

// 直播: the page of the live rooms. The field of the top row takes the address of a room, 常用 shows the rooms watched lately (`LiveRoomWall`) and
// 全部平台 the platforms, which open in the web window. Nothing here asks a network anything: a room is what the library kept of it.

extension RoomMetrics {
    /// The platform's dot before its name, and the gap after it.
    static let liveDot: CGFloat = 7
    static let liveDotGap: CGFloat = 7
    /// A column of 全部平台, at most.
    static let livePlatformWidth: CGFloat = 300
    /// The note in the address field never takes more than this part of the field.
    static let liveNoteShare: CGFloat = 0.45
    static let liveRoomLimit = 24
}

// MARK: - Rules

/// What the address field says about its text, at its right. Pure.
enum LiveFieldNote: Equatable {
    case none
    case platform(String)
    /// An address of no platform Flayer knows: Return still tries the page.
    case unknown
    /// An address that is never opened (a private host, a name and a password in it): Return only says so.
    case refused(LiveResolverError)
    /// A magnet or share link: Return gives it to another application.
    case handoff
    case invalidMagnet
    /// Words without an address.
    case noAddress

    /// `handoff`: what the hand-off would take out of the text. It is asked first, as Return does: a tracker's address inside a magnet
    /// link is no page.
    static func of(_ text: String, detect: (URL) -> FlayerLivePlatformMatch?, handoff: (String) -> HandoffTextSplit? = { _ in nil }) -> LiveFieldNote {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .none }
        if let split = handoff(text) { return split.items.isEmpty ? .invalidMagnet : .handoff }
        switch LinkExtractor.extract(from: text) {
        case .address(let url): return detect(url).map { .platform($0.platform.displayName) } ?? .unknown
        case .rejected(let error): return .refused(error)
        case .noAddress: return .noAddress
        }
    }

    /// The text holds the address of a page, which can be shown short.
    var isPage: Bool {
        switch self {
        case .platform, .unknown: return true
        case .none, .refused, .handoff, .invalidMagnet, .noAddress: return false
        }
    }

    /// The same said at length and in short, for a field without the room.
    var texts: [String] {
        switch self {
        case .none: return []
        case .platform(let name): return [FL("\(name) · 按回车播放"), name]
        case .unknown: return [FL("未识别平台 · 按回车尝试播放"), FL("未识别平台")]
        case .refused(.privateHostNotAllowed): return [LiveResolverError.privateHostNotAllowed.localizedDescription, FL("不能打开内网地址")]
        case .refused(.credentialsNotAllowed): return [LiveResolverError.credentialsNotAllowed.localizedDescription, FL("不能打开带密码的网址")]
        case .refused(let error): return [error.localizedDescription]
        case .handoff: return [FL("按回车转交给其他应用"), FL("按回车转交")]
        case .invalidMagnet: return [FL("这不是有效的磁力链接"), FL("无效的磁力链接")]
        case .noAddress: return [FL("请输入完整的网址")]
        }
    }

    /// The longest text that fits; the shortest one when none does.
    func text(width: CGFloat, measure: (String) -> CGFloat) -> String? { texts.first { measure($0) <= width } ?? texts.last }
}

/// How a long address is shown while it is not being edited. What is opened is always the text itself. Pure.
enum LiveAddressText {
    static let ellipsis = "…"

    /// `text` when it fits, or when there is no address in it to shorten. Else the address in it: first without what follows the question mark, then cut in the middle. The room (its
    /// number, or the last part of the path) stays; where it stands behind the question mark, so does what leads to it.
    static func shown(_ text: String, room: String?, fits: (String) -> Bool) -> String {
        guard !fits(text), let full = LinkExtractor.url(in: text)?.absoluteString else { return text }
        var short = full.firstIndex(where: { $0 == "?" || $0 == "#" }).map { String(full[..<$0]) } ?? full
        while short.hasSuffix("/") { short.removeLast() }
        if let room, !room.isEmpty, short.range(of: room, options: .caseInsensitive) == nil,
           let found = full.range(of: room, options: [.caseInsensitive, .backwards]) { short = String(full[..<found.upperBound]) }
        if fits(short) { return short }
        // The part that stays: from the room (or the last part of the path) on, with the character before it.
        let place = room.flatMap { short.range(of: $0, options: [.caseInsensitive, .backwards])?.lowerBound } ?? short.lastIndex(of: "/").map { short.index(after: $0) }
        let start = place.map { $0 > short.startIndex ? short.index(before: $0) : $0 } ?? short.endIndex
        let tail = String(short[start...]), head = Array(short[..<start])
        var low = 0, high = head.count
        while low < high {
            let middle = (low + high + 1) / 2
            if fits(String(head[..<middle]) + ellipsis + tail) { low = middle } else { high = middle - 1 }
        }
        return String(head[..<low]) + ellipsis + tail
    }
}

/// When a room was last watched, as one word: 今天, 昨天, the day of the week, then the date. Pure.
enum LiveWatchedDay {
    static func text(_ date: Date?, now: Date = Date(), calendar: Calendar = .current, locale: Locale = FlayerL10n.locale) -> String {
        guard let date else { return "" }
        // A time in the future (another Mac's clock) counts as today.
        if date >= calendar.startOfDay(for: now) { return FL("今天") }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days == 1 { return FL("昨天") }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(days < 7 ? "EEEE" : calendar.isDate(date, equalTo: now, toGranularity: .year) ? "MMMd" : "yMMMd")
        return formatter.string(from: date)
    }
}

/// The two lists of the page. Pure.
enum LiveSection: Hashable {
    case recent, platforms

    /// Without a room watched there is nothing in 常用: the page is the platforms.
    static func shown(_ chosen: LiveSection, hasRooms: Bool) -> LiveSection { hasRooms ? chosen : .platforms }

    /// Down the first column, then down the second.
    static func columns<Item>(_ items: [Item], count: Int) -> [[Item]] {
        guard count > 1, items.count > 1 else { return [items] }
        let height = (items.count + count - 1) / count
        return stride(from: 0, to: items.count, by: height).map { Array(items[$0..<min($0 + height, items.count)]) }
    }
}

// MARK: - The page

struct LivePage: View {
    let session: FlayerSession
    let height: CGFloat
    /// Stands in for the web window in a test.
    let openPlatform: ((String) -> Void)?

    @StateObject private var live: LiveRoomsModel
    @StateObject private var scrolled = FlayerLocal(false)
    @StateObject private var position = FlayerLocal(ScrollPosition(edge: .top))
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerReduceMotion) private var reduceMotion

    /// The rooms are there from the first frame. Were they to come after it, the page would show the platforms for a moment, and the words
    /// would move away under a quick click.
    init(session: FlayerSession, height: CGFloat, openPlatform: ((String) -> Void)? = nil) {
        self.session = session
        self.height = height
        self.openPlatform = openPlatform
        _live = StateObject(wrappedValue: session.makeLiveRooms())
    }

    var body: some View {
        let shown = LiveSection.shown(session.ui.liveSection, hasRooms: !live.rooms.isEmpty)
        ScrollViewReader { proxy in
            RoomPage(page: HomePage.live, focus: .soft, scroll: RoomPageScroll(
                position: Binding(get: { position.value }, set: { position.value = $0 }), moved: moved)) { frame in
                VStack(alignment: .leading, spacing: 0) {
                    LiveOpenFailure(session: session)
                    RoomWords(items: words, selection: Binding(get: { shown }, set: { session.ui.liveSection = $0 }), label: FL("直播"))
                    Group {
                        switch shown {
                        case .recent:
                            let wall = frame.stillWall(textScale: textScale)
                            LiveRoomWall(rooms: live.rooms, columns: wall.columns, tileWidth: wall.width, gap: frame.pictureGap,
                                         open: { session.open(.init(source: .url($0.url))) })
                        case .platforms: LivePlatformList(platforms: LiveBrowserWindowController.browsable(session.liveDetector.supportedPlatforms),
                                                          columns: frame.sidebarVisible ? 2 : 1, width: frame.innerWidth, open: browse)
                        }
                    }
                    .padding(.top, RoomMetrics.wordsBodyGap)
                    .transition(.opacity)
                    Text(FL("只有在“设置 › 账号”中开启“使用浏览器中的登录状态”并按“读取”时，Flayer 才读取浏览器。不绕过登录、付费或 DRM。"))
                        .flayerFont(.roomNote).foregroundStyle(FlayerPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: RoomMetrics.textColumn, alignment: .leading)
                        .padding(.top, FlayerSpace.xxl)
                        .flayerLayoutProbe("live.note")
                }
                .padding(.bottom, FlayerMetrics.homeBottomInset)
                .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: session.ui.liveSection)
            }
            .coordinateSpace(.named(HomeWallGeometry.space))
            .environment(\.homeWallScroll, HomeWallScroll(viewportHeight: height, scrollTo: { id, anchor in
                withAnimation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion)) { proxy.scrollTo(id, anchor: anchor) }
            }))
        }
        .roomBar(RoomBarItems(page: .live, scrolled: scrolled.value, trailing: AnyView(LiveBrowseButton(session: session)),
                              field: AnyView(LiveAddressField(session: session)))) {
            RoomTopBar { EmptyView() } search: { LiveAddressField(session: session) } trailing: { LiveBrowseButton(session: session) }
        }
        .onReceive(session.controller.library.$recentItems) { live.take($0) }
    }

    private var words: [RoomWord<LiveSection>] {
        let all = RoomWord(id: LiveSection.platforms, title: FL("全部平台"))
        return live.rooms.isEmpty ? [all] : [RoomWord(id: .recent, title: FL("常用")), all]
    }

    private func moved(_ y: CGFloat) {
        let past = HomeLayout.isScrolled(contentOffsetY: y)
        if scrolled.value != past { scrolled.value = past }
    }

    private func browse(_ id: String) {
        if let openPlatform { openPlatform(id) } else { LiveBrowserWindowController.show(session: session, platformID: id) }
    }
}

/// The error of a room that did not open, with the room it needs above the words. A view of its own: see `RoomOpenFailure`.
private struct LiveOpenFailure: View {
    let session: FlayerSession

    var body: some View {
        if session.openFailure != nil { RoomOpenFailure(session: session).padding(.bottom, FlayerSpace.xl) }
    }
}

/// 在网页中浏览: at the address in the field, or the web window's start page without one.
private struct LiveBrowseButton: View {
    let session: FlayerSession

    var body: some View {
        FlayerIconButton(symbol: "safari", label: FL("在网页中浏览"), size: FlayerMetrics.homeCompactButton, monochrome: true) {
            session.browseLiveText(session.ui.liveAddress)
        }
        .help(FL("在网页中浏览"))
        .flayerLayoutProbe("live.browse")
    }
}

// MARK: - The field

/// The address of a room, in the place of the search field. It plays on Return. A long address is shown short until it is edited.
struct LiveAddressField: View {
    let session: FlayerSession

    @FocusState private var focused: Bool
    @StateObject private var width = FlayerLocal<CGFloat>(0)
    @StateObject private var inputWidth = FlayerLocal<CGFloat>(0)
    /// The person is changing the text by hand, so the field shows all of it.
    @StateObject private var editing = FlayerLocal(false)
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerFocusOverride) private var focusOverride

    /// A text put into the empty field (⌘V, the clipboard's address) is not being edited; every change to what stands there is, whether a
    /// letter, a word that is deleted or a piece that is pasted. Pure.
    static func isEditing(from old: String, to new: String) -> Bool { !old.isEmpty && !new.isEmpty }

    var body: some View {
        let ui = session.ui
        let text = ui.liveAddress
        // Only what the person changes comes through here. Once begun, editing lasts until the field is left or emptied: the letters
        // being changed stay in sight.
        let typed = Binding(get: { ui.liveAddress }, set: { new in
            if focused, new != ui.liveAddress, Self.isEditing(from: ui.liveAddress, to: new) { editing.value = true }
            ui.liveAddress = new
        })
        let note = LiveFieldNote.of(text, detect: session.liveDetector.detect, handoff: { session.handoffSplit(of: $0) })
        let room = note.isPage ? LinkExtractor.url(in: text).flatMap(session.liveDetector.detect)?.roomID : nil
        let placeholder = FL("粘贴直播间网址或分享文字")
        let font = FlayerFit.nsFont(.roomButton, scale: textScale)
        let noteFont = FlayerFit.nsFont(.roomCaption, scale: textScale)
        let said = note.text(width: width.value * RoomMetrics.liveNoteShare) { FlayerFit.textWidth($0, font: noteFont) }
        let short = inputWidth.value > 0 && note.isPage ? LiveAddressText.shown(text, room: room) { FlayerFit.textWidth($0, font: font) <= inputWidth.value } : text
        let isShort = short != text && !(editing.value && focused)
        HStack(spacing: FlayerSpace.control) {
            Image(systemName: "link").flayerFont(size: RoomMetrics.searchGlyph, weight: .medium).foregroundStyle(FlayerPalette.textSecondary)
                .frame(width: FlayerMetrics.fieldSymbolWidth).accessibilityHidden(true)
            TextField(placeholder, text: typed, prompt: Text(placeholder))
                .textFieldStyle(.plain)
                .flayerFont(size: FlayerTextStyle.roomButton.baseSize)
                .foregroundStyle(isShort ? AnyShapeStyle(Color.clear) : AnyShapeStyle(FlayerPalette.textPrimary))
                .focused($focused)
                .onSubmit { if !FlayerInputOwnership.composingForCurrentEvent { session.openLiveText(session.ui.liveAddress) } }
                .accessibilityLabel(placeholder)
                .accessibilityHint(note.texts.first ?? "")
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }, action: { inputWidth.value = $0 })
                .overlay(alignment: .leading) {
                    if isShort {
                        Text(short).flayerFont(size: FlayerTextStyle.roomButton.baseSize).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1)
                            .truncationMode(.middle)
                            .flayerLayoutProbe("live.field.short." + short)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture { editing.value = true; focused = true }
                            .help(text)
                            .accessibilityHidden(true)
                    }
                }
            if let said {
                Text(said).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.tail)
                    .frame(width: min(FlayerFit.textWidth(said, font: noteFont).rounded(.up) + 1, max(width.value * RoomMetrics.liveNoteShare, 1)))
                    .help(note.texts.first ?? "")
                    .flayerLayoutProbe("live.field.note." + said)
            }
            if !text.isEmpty {
                Button { ui.liveAddress = ""; focused = true } label: {
                    Image(systemName: "xmark").flayerFont(size: FlayerMetrics.fieldSymbolSize, weight: .medium).foregroundStyle(FlayerPalette.textSecondary)
                        .frame(width: FlayerMetrics.rowButton, height: FlayerMetrics.rowButton).contentShape(Circle())
                }
                .buttonStyle(FlayerPlainButtonStyle(focusShape: .circle)).focusEffectDisabled()
                .help(FL("清除")).accessibilityLabel(FL("清除"))
                .flayerLayoutProbe("live.field.clear")
            }
        }
        .padding(.horizontal, RoomMetrics.searchPadding)
        .frame(height: RoomMetrics.topBarHeight)
        .contentShape(Capsule())
        .onTapGesture { focused = true }
        .roomGlass(in: Capsule())
        .overlay { if focusOverride ?? focused { Capsule().strokeBorder(FlayerPalette.focusRing, lineWidth: RoomMetrics.fieldRing) } }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }, action: { width.value = $0 })
        .onExitCommand { focused = false }
        .onChange(of: text.isEmpty) { _, empty in if empty { editing.value = false } }
        .onChange(of: focused) { _, now in if !now { editing.value = false } }
        .task(id: ui.liveFieldWantsFocus) {
            guard ui.liveFieldWantsFocus else { return }
            // Once the page is there: its own change sends the keyboard to the head of the page.
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            ui.liveFieldWantsFocus = false
            // The entrance may have put another address in.
            editing.value = false
            focused = true
        }
        .flayerLayoutProbe("live.field")
    }
}

// MARK: - 全部平台

/// The platforms as big words, down the first column and then the second. A press opens the web window at that platform.
struct LivePlatformList: View {
    let platforms: [FlayerLivePlatformInfo]
    let columns: Int
    let width: CGFloat
    let open: (String) -> Void

    var body: some View {
        let parts = LiveSection.columns(platforms, count: columns)
        RoomBeamList(selection: String?.none) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(part, id: \.id) { platform in row(platform) }
                    }
                    .frame(width: min(RoomMetrics.livePlatformWidth, width / CGFloat(max(columns, 1))))
                }
            }
        }
        .padding(.leading, -RoomMetrics.beamLead)
    }

    private func row(_ platform: FlayerLivePlatformInfo) -> some View {
        Button { open(platform.id) } label: {
            Text(platform.displayName).flayerFont(.roomFolder).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
                .padding(.leading, RoomMetrics.beamLead)
                .frame(maxWidth: .infinity, minHeight: RoomMetrics.folderHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
        .help(platform.displayName)
        .accessibilityLabel(platform.displayName)
        .roomBeamRow(platform.id) { open(platform.id) }
        .modifier(RoomRowRest(id: platform.id, rest: {}, leave: {}))
        .id(platform.id)
        .flayerLayoutProbe("live.platform.\(platform.id)")
    }
}
