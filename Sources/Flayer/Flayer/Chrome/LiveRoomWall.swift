import Combine
import SwiftUI

// 最近看过 on the page of the live rooms: a wall of wide pictures, the streamer first. Everything is what the library kept from the last time (the
// streamer, the title and one picture of that evening); no platform is asked, and nothing says that a room is on air.

// MARK: - A room

/// The picture kept of a room. Its file is replaced under the same path, so it is only known by its date too.
enum LiveRoomCover: Equatable, Sendable {
    case none
    /// The library names a file; its date has not been read yet.
    case unread(path: String)
    case file(path: String, modified: Date)

    var path: String? {
        switch self {
        case .none: return nil
        case .unread(let path), .file(let path, _): return path
        }
    }
}

/// A room watched lately, as the library knows it.
struct LiveRoom: Equatable, Identifiable {
    let item: LibraryItem
    let platform: FlayerLivePlatformInfo
    /// The room's number (or name) in the address.
    let roomID: String?
    var cover: LiveRoomCover

    var id: String { item.url.absoluteString }
}

/// What the tile of a room says and shows. Pure.
struct LiveRoomTileData: Equatable {
    var title: String
    var caption: String?
    /// The platform and the day it was last watched.
    var footnote: String
    var dot: UInt32
    var platform: String
    /// What stands under the platform's name where there is no picture.
    var number: String?
    var picture: RoomTilePicture<LiveRoomBlank>.Wanted
    var spokenValue: String
    /// The tooltip: the whole room title, which the tile cuts, and the address.
    var help: String

    static func make(_ room: LiveRoom, now: Date = Date(), calendar: Calendar = .current, locale: Locale = FlayerL10n.locale) -> LiveRoomTileData {
        let url = room.item.url
        let last = url.lastPathComponent == "/" ? "" : url.lastPathComponent
        let number = [room.roomID ?? "", last].map(clean).first { !$0.isEmpty }
        let streamer = clean(room.item.artist), title = ownTitle(of: room.item, roomID: room.roomID)
        let name = !streamer.isEmpty ? streamer : title ?? number.map { FL("房间 \($0)") } ?? url.host ?? url.absoluteString
        let caption = streamer.isEmpty || title == streamer ? nil : title
        let day = LiveWatchedDay.text(room.item.lastPlayed, now: now, calendar: calendar, locale: locale)
        let place = [room.platform.displayName, day].filter { !$0.isEmpty }
        let picture: RoomTilePicture<LiveRoomBlank>.Wanted
        switch room.cover {
        case .none: picture = .none
        case .unread: picture = .waiting
        case .file(let path, let modified): picture = .art(.cover(path: path, modified: modified, width: RoomTileArt.Width.tile))
        }
        return LiveRoomTileData(title: name, caption: caption, footnote: place.joined(separator: " · "), dot: room.platform.brandColorHex, platform: room.platform.displayName,
                                // Under the picture already, when it is the room's only name.
                                number: streamer.isEmpty && title == nil ? nil : number, picture: picture, spokenValue: ([caption].compactMap { $0 } + place).joined(separator: ", "),
                                help: ([name, caption].compactMap { $0 } + place + [url.absoluteString]).joined(separator: ", "))
    }

    static func clean(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The title the platform gave. Without one a room is kept under the end of its address, whole: a dot in it is part of the name. The library writes it so.
    static func ownTitle(of item: LibraryItem, roomID: String?) -> String? {
        let kept = clean(item.title)
        let stand = [roomID ?? "", MediaSource(url: item.url).displayTitle].map(clean).filter { !$0.isEmpty }
        return kept.isEmpty || stand.contains { $0.caseInsensitiveCompare(kept) == .orderedSame } ? nil : kept
    }
}

/// The rooms of the page. The library publishes its recent list on every change; the covers' dates are read then, off the main thread, and what is on
/// screen changes only when a room or a date did.
@MainActor
final class LiveRoomsModel: ObservableObject {
    @Published private(set) var rooms: [LiveRoom]
    private let detector: LiveSiteRegistry
    private let art: RoomTileArt
    private var reading: Task<Void, Never>?
    /// Named by the library, but not there when last looked for: such a room keeps its blank while the file is looked for again.
    private var missing: Set<String> = []

    init(items: [LibraryItem], detector: LiveSiteRegistry, art: RoomTileArt = .shared) {
        self.detector = detector
        self.art = art
        rooms = Self.rooms(in: items, detector: detector, known: [], missing: [])
    }

    deinit { reading?.cancel() }

    func take(_ items: [LibraryItem]) {
        // A cover that is known keeps its date, and so its picture, until the file has been looked at again.
        let found = Self.rooms(in: items, detector: detector, known: rooms, missing: missing)
        if found != rooms { rooms = found }
        reading?.cancel()
        let paths = Set(found.compactMap { Self.path($0.item) })
        guard !paths.isEmpty else { reading = nil; return }
        reading = Task { [weak self] in
            let dates = await Task.detached(priority: .userInitiated) { Self.dates(of: paths) }.value
            guard !Task.isCancelled, let self else { return }
            missing = paths.subtracting(dates.keys)
            art.forgetCovers(of: missing)
            put(dates)
        }
    }

    private func put(_ dates: [String: Date]) {
        var next = rooms
        for index in next.indices {
            guard let path = Self.path(next[index].item) else { continue }
            next[index].cover = dates[path].map { .file(path: path, modified: $0) } ?? .none
        }
        if next != rooms { rooms = next }
    }

    private static func path(_ item: LibraryItem) -> String? { item.thumbnailPath.flatMap { $0.isEmpty ? nil : $0 } }

    private static func rooms(in items: [LibraryItem], detector: LiveSiteRegistry, known: [LiveRoom], missing: Set<String>) -> [LiveRoom] {
        let covers = Dictionary(known.compactMap { room in room.cover.path.map { ($0, room.cover) } }, uniquingKeysWith: { first, _ in first })
        // The library keeps an address as it was opened, so a room opened with a slash at the end, or over http, has a second row.
        var order: [String] = [], visits: [String: [LibraryItem]] = [:], platforms: [String: FlayerLivePlatformInfo] = [:]
        for (item, platform) in HomeView.liveRooms(from: items, detector: detector, limit: items.count) {
            let room = platform.id + " " + identity(of: item.url, detector: detector)
            if visits[room] == nil { order.append(room); platforms[room] = platform }
            visits[room, default: []].append(item)
        }
        return order.prefix(RoomMetrics.liveRoomLimit).compactMap { room in
            guard let platform = platforms[room], let item = visits[room].flatMap({ joined($0, detector: detector) }) else { return nil }
            let path = path(item)
            return LiveRoom(item: item, platform: platform, roomID: roomID(of: item.url, detector: detector), cover: path.map { covers[$0] ?? (missing.contains($0) ? .none : .unread(path: $0)) } ?? .none)
        }
    }

    /// The last visit, with what it did not tell (streamer, title, picture) from the last one that did: the library fills one row the same way.
    private static func joined(_ visits: [LibraryItem], detector: LiveSiteRegistry) -> LibraryItem? {
        guard var item = visits.first, visits.count > 1 else { return visits.first }
        func title(_ visit: LibraryItem) -> String? { LiveRoomTileData.ownTitle(of: visit, roomID: roomID(of: visit.url, detector: detector)) }
        item.artist = visits.first { !LiveRoomTileData.clean($0.artist).isEmpty }?.artist ?? item.artist
        item.title = visits.lazy.compactMap(title).first ?? item.title
        item.thumbnailPath = visits.lazy.compactMap(path).first
        return item
    }

    /// Where the number in the address is the room's name, whatever stands around it and in whatever case.
    private static let numbered: Set<String> = ["bilibili", "douyu", "huya", "douyin", "twitch"]

    /// What tells one room of a platform from another: its number where that is sure, else the address without what does not matter.
    private static func identity(of url: URL, detector: LiveSiteRegistry) -> String {
        let parts = url.pathComponents.filter { $0 != "/" }
        // The first of several parts may be a word of the site (`twitch.tv/popout/<name>/chat`), the same for many rooms.
        if let match = detector.detect(url), numbered.contains(match.platform.id), let number = match.roomID, parts.count == 1 || number != parts.first { return number.lowercased() }
        var host = url.host?.lowercased() ?? "", path = url.path
        if host.hasPrefix("www.") { host.removeFirst(4) }
        while path.hasSuffix("/") { path.removeLast() }
        return host + path + (url.query.map { "?" + $0 } ?? "")
    }

    /// Words of a site's addresses that are detected as the number of the room, and are the same for all its rooms.
    private static let routeWords: Set<String> = ["channel", "c", "user", "live"]

    /// The number in the address. For a word of the site it is the part after it (`youtube.com/channel/<id>/live`), or before it at the end (`facebook.com/<name>/live`).
    private static func roomID(of url: URL, detector: LiveSiteRegistry) -> String? {
        let found = detector.detect(url)?.roomID, parts = url.pathComponents.filter { $0 != "/" }
        guard let found, routeWords.contains(found.lowercased()), parts.count > 1, let at = parts.firstIndex(of: found) else { return found }
        return at + 1 < parts.count ? parts[at + 1] : parts[at - 1]
    }

    nonisolated static func dates(of paths: Set<String>) -> [String: Date] {
        var dates: [String: Date] = [:]
        for path in paths { dates[path] = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date }
        return dates
    }
}

/// Forgets the picture of a room as soon as the library's list does not name it any more: the room was removed, the history cleared, or keeping it was
/// switched off for that visit. It lives with the session, because all of that, and watching the room again, happens while the page is closed.
@MainActor
final class LiveCoverKeeper {
    private var named: Set<String> = []
    private var watching: AnyCancellable?

    init(library: MediaLibrary, art: RoomTileArt = .shared) {
        watching = library.$recentItems.sink { [weak self] items in
            guard let self else { return }
            let now = Set(items.compactMap(\.thumbnailPath))
            art.forgetCovers(of: named.subtracting(now))
            named = now
        }
    }
}

extension FlayerSession {
    private static let liveCoverKeeperSlot = FlayerSessionSlotKey<LiveCoverKeeper>("live.covers")

    /// The rooms of the page. No picture of a room is made before there is a page, so the keeper begins with the first one.
    func makeLiveRooms() -> LiveRoomsModel {
        let library = controller.library
        _ = slots.value(for: Self.liveCoverKeeperSlot, orInsert: { LiveCoverKeeper(library: library) })
        return LiveRoomsModel(items: library.recentItems, detector: liveDetector)
    }
}

// MARK: - The wall

/// The rooms, the last one first. The arrow keys move between the tiles, Return and Space open one.
struct LiveRoomWall: View {
    let rooms: [LiveRoom]
    let columns: Int
    let tileWidth: CGFloat
    let gap: CGFloat
    let open: (LibraryItem) -> Void

    @FocusState private var focused: String?
    /// The tile a key asked for: a lazy grid has no view to take the focus for a tile it has not built yet.
    @StateObject private var pending = FlayerLocal<String?>(nil)
    @StateObject private var geometry = HomeWallGeometry()
    @Environment(\.homeWallScroll) private var scroll

    static let rowGap = FlayerSpace.xl

    /// Whether a tile of the row that `index` stands in has a room title: the platforms of the row then stand under it, on one line.
    static func rowHasCaption(_ captions: [Bool], at index: Int, columns: Int) -> Bool {
        let first = index - index % max(columns, 1)
        return captions[first..<min(first + max(columns, 1), captions.count)].contains(true)
    }

    var body: some View {
        let captions = rooms.map { LiveRoomTileData.make($0).caption != nil }
        VStack(alignment: .leading, spacing: RoomMetrics.shelfHeadGap) {
            Text(FL("最近看过")).flayerFont(.roomShelf).foregroundStyle(FlayerPalette.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .flayerLayoutProbe("live.rooms.title")
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(tileWidth), spacing: gap, alignment: .top), count: max(columns, 1)), alignment: .leading, spacing: Self.rowGap) {
                ForEach(Array(rooms.enumerated()), id: \.element.id) { index, room in
                    LiveRoomTile(room: room, reservesCaption: Self.rowHasCaption(captions, at: index, columns: columns)) { open(room.item) }
                        .id(room.id)
                        .flayerLayoutProbe("live.room.\(index)")
                        // One stop of the keyboard, as the stills of the home page are, also where the system's keyboard navigation does not reach buttons.
                        .focusable(false)
                        .focusable()
                        .focused($focused, equals: room.id)
                        .focusEffectDisabled()
                        .onKeyPress(keys: [.return, .space], phases: .down) { press in
                            guard !press.modifiers.contains(.command) else { return .ignored }
                            open(room.item)
                            return .handled
                        }
                        .overlay(alignment: .top) {
                            FlayerFocusRing(shape: .rounded(RoomMetrics.posterRadius), isFocused: focused == room.id).frame(width: tileWidth, height: tileWidth * 9 / 16)
                        }
                        .onAppear { if pending.value == room.id { focused = room.id; pending.value = nil } }
                }
            }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(HomeWallGeometry.space)) }, action: { geometry.frame = $0 })
            .focusSection()
            .onChange(of: focused) { _, id in
                if id == pending.value { pending.value = nil; return }
                guard let id, let index = rooms.firstIndex(where: { $0.id == id }), let scroll else { return }
                if let anchor = HomeLayout.revealAnchor(forIndex: index, count: rooms.count, columns: columns, gridTop: geometry.frame.minY,
                                                       gridHeight: geometry.frame.height, viewportHeight: scroll.viewportHeight, gap: Self.rowGap) {
                    scroll.scrollTo(id, anchor)
                }
            }
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { move($0.key) }
        }
    }

    private func move(_ key: KeyEquivalent) -> KeyPress.Result {
        guard let from = focused, rooms.contains(where: { $0.id == from }) else { return .ignored }
        let direction: HomeLayout.Direction = key == .leftArrow ? .left : key == .rightArrow ? .right : key == .upArrow ? .up : .down
        guard let step = HomeLayout.keyStep(keys: rooms.map(\.id), from: from, columns: columns, direction: direction, gridTop: geometry.frame.minY,
                                            gridHeight: geometry.frame.height, viewportHeight: scroll?.viewportHeight ?? 0, gap: Self.rowGap) else { return .handled }
        pending.value = step.key
        if let anchor = step.anchor { scroll?.scrollTo(step.key, anchor) }
        focused = step.key
        return .handled
    }
}

struct LiveRoomTile: View {
    let room: LiveRoom
    let reservesCaption: Bool
    let action: () -> Void
    @Environment(\.flayerTextScale) private var textScale

    /// From here on a caption may take two lines.
    static let twoLinesFrom: CGFloat = 1.3

    var body: some View {
        let data = LiveRoomTileData.make(room)
        let first = room.cover.path.flatMap { RoomTileArt.shared.latestCover(path: $0, width: RoomTileArt.Width.tile) }
        FlayerPosterTile(title: data.title, caption: data.caption, help: data.help, aspect: 16 / 9,
                         pictureContent: AnyView(RoomTilePicture(wanted: data.picture, seed: data.platform, first: first) {
                             LiveRoomBlank(platform: data.platform, number: data.number, brandHex: data.dot)
                         }),
                         spokenValueOverride: data.spokenValue, size: .feature, captionLineLimit: textScale >= Self.twoLinesFrom ? 2 : 1, reservesCaption: reservesCaption,
                         footnote: data.footnote, footnoteDot: data.dot, action: action)
            .flayerLayoutProbe("live.room.name." + data.title)
    }
}

// MARK: - Without a picture

/// A room nobody has a picture of: a title card like the one of a film without a picture, in the platform's hue, with the platform and the room's number.
struct LiveRoomBlank: View {
    let platform: String
    let number: String?
    let brandHex: UInt32
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    /// The brand's hue, as strong and as light as the grounds of the films' cards (`GeneratedPosterRenderer`), and the same darker at the lower right.
    static func colours(_ hex: UInt32, increasedContrast: Bool = false) -> (top: NSColor, bottom: NSColor) {
        let brand = NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        let strength = min(brand.saturationComponent, 0.5), light = min(max(brand.brightnessComponent, 0.32), 0.42)
        var top = NSColor(hue: brand.hueComponent, saturation: strength, brightness: light, alpha: 1)
        let bottom = NSColor(hue: brand.hueComponent, saturation: strength * 1.24, brightness: light * 0.38, alpha: 1)
        if increasedContrast { top = DriveGeneratedGround.darkened(top, by: DriveGeneratedGround.increasedContrastDarkening) }
        return (top, increasedContrast ? DriveGeneratedGround.darkened(bottom, by: DriveGeneratedGround.increasedContrastDarkening) : bottom)
    }

    var body: some View {
        let ground = Self.colours(brandHex, increasedContrast: increaseContrast)
        LinearGradient(colors: [Color(nsColor: ground.top), Color(nsColor: ground.bottom)], startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay { DriveGhostLetter(label: String(platform.prefix(1)).uppercased()) }
            .overlay {
                VStack(spacing: FlayerSpace.xs) {
                    Text(platform).flayerFont(.roomShelf).lineLimit(2).minimumScaleFactor(0.7)
                    if let number { Text(number).flayerFont(.roomCaption).monospacedDigit().lineLimit(1).truncationMode(.middle) }
                }
                .foregroundStyle(FlayerPalette.OnVideo.text)
                .multilineTextAlignment(.center)
                .padding(.horizontal, FlayerSpace.md)
            }
    }
}
