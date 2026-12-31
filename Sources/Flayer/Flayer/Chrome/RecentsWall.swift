import SwiftUI

// The tiles of 最近播放 and where their pictures come from. What is asked is asked for the page as a whole; a tile only looks for more while it is in
// sight, and only where the page has no still for its film.

// MARK: - The wall

/// The films by day, each day under its heading, in one grid. The arrow keys run through all days.
struct RecentsWall: View {
    let days: [(day: RecentsDay, rows: [RecentsRow])]
    let columns: Int
    let tileWidth: CGFloat
    let gap: CGFloat
    /// The tile that takes the keyboard as soon as it is there.
    let restoring: String?
    let restored: () -> Void
    let rest: (RecentsRow) -> Void
    let leave: (String) -> Void
    let open: (HomeTitle) -> Void
    let play: (HomeTitle) -> Void
    let tile: (RecentsRow) -> RecentsTile

    @FocusState private var focused: AnyHashable?
    /// The tile an arrow asked for: a lazy grid has no view to take the focus for a tile it has not built yet.
    @StateObject private var awaited = FlayerLocal<String?>(nil)
    /// The tile that had the keyboard when it was scrolled away.
    @StateObject private var held = FlayerLocal<String?>(nil)
    @StateObject private var built = Built()
    @Environment(\.homeWallScroll) private var scroll

    /// The tiles there are views for; no change of it is drawn.
    @MainActor private final class Built: ObservableObject { var keys = Set<String>() }
    private struct Hold: Hashable {}
    private static let hold = AnyHashable(Hold())

    static let rowGap = FlayerSpace.xl
    static let dayGap = FlayerSpace.xxl

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(tileWidth), spacing: gap, alignment: .top), count: max(columns, 1)), alignment: .leading, spacing: Self.rowGap) {
            ForEach(Array(days.enumerated()), id: \.element.day) { index, group in
                Section {
                    ForEach(group.rows) { row in
                        cell(row).id(row.id)
                    }
                } header: {
                    // The grid puts the gap of its rows above and below a heading too.
                    Text(group.day.title).flayerFont(.roomShelf).foregroundStyle(FlayerPalette.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                        .flayerLayoutProbe("home.recents.day.\(group.day.rawValue)")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, index > 0 ? Self.dayGap - Self.rowGap : 0)
                        .padding(.bottom, RoomMetrics.shelfHeadGap - Self.rowGap)
                }
            }
        }
        // `RoomRowRest` hands the focus over and brings the tile that has it into sight.
        .environment(\.roomBeam, RoomBeamContext(focus: $focused, focused: focused))
        .background(alignment: .topLeading) { if held.value != nil { RoomKeyHold(focus: $focused, id: Self.hold, isFocused: focused == Self.hold) } }
        .onChange(of: focused) { old, new in
            if new == Self.hold { return }
            held.value = nil
            if new == nil, let old = old?.base as? String { keep(old) }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
            move(press.key == .leftArrow ? .left : press.key == .rightArrow ? .right : press.key == .upArrow ? .up : .down)
        }
        .focusSection()
    }

    private func cell(_ row: RecentsRow) -> some View {
        tile(row)
            .focused($focused, equals: AnyHashable(row.id))
            .focusEffectDisabled()
            .onKeyPress(keys: [.return, .space], phases: .down) { press in
                guard !FlayerInputOwnership.composingForCurrentEvent else { return .ignored }
                if press.key == .return, press.modifiers.contains(.command) { play(row.title) } else { open(row.title) }
                return .handled
            }
            .overlay(alignment: .top) {
                FlayerFocusRing(shape: .rounded(RoomMetrics.posterRadius), isFocused: focused == AnyHashable(row.id)).frame(width: tileWidth, height: tileWidth * 9 / 16)
            }
            .modifier(RoomRowRest(id: row.id, rest: { rest(row) }, leave: { leave(row.id) }, takesFocus: restoring == row.id, taken: restored))
            .onAppear {
                built.keys.insert(row.id)
                if awaited.value == row.id { awaited.value = nil; focused = AnyHashable(row.id) }
            }
            .onDisappear { built.keys.remove(row.id) }
    }

    /// A tile lost the keyboard. When it was taken apart and is still on the page, the wall keeps the keyboard for it; otherwise the person
    /// went somewhere else.
    private func keep(_ key: String) {
        Task {
            try? await Task.sleep(for: RoomKeyHold<AnyHashable>.delay)
            if focused == nil, awaited.value == nil, !built.keys.contains(key), days.contains(where: { $0.rows.contains { $0.id == key } }) { held.value = key }
        }
    }

    private func move(_ direction: HomeLayout.Direction) -> KeyPress.Result {
        let keys = days.map { $0.rows.map(\.id) }
        // One that was asked for and is gone from the page is not a place to go on from.
        guard let from = [awaited.value, held.value, focused?.base as? String].compactMap({ $0 }).first(where: { key in keys.contains { $0.contains(key) } }) else { return .ignored }
        guard let next = Self.move(from: from, days: keys, columns: columns, direction: direction) else { return .handled }
        if built.keys.contains(next) {
            awaited.value = nil
            focused = AnyHashable(next)
        } else {
            awaited.value = next
            scroll?.scrollTo(next, .center)
        }
        return .handled
    }

    // MARK: Rules

    /// The tile an arrow goes to; nil at the ends. Left and right run through all days. Down from the last row of a day comes to the same column of the
    /// next day's first row, or to that day's last tile where the row is shorter; up is the same the other way.
    static func move(from key: String, days: [[String]], columns: Int, direction: HomeLayout.Direction) -> String? {
        guard columns > 0, let day = days.firstIndex(where: { $0.contains(key) }), let index = days[day].firstIndex(of: key) else { return nil }
        let keys = days[day]
        switch direction {
        case .left: return index > 0 ? keys[index - 1] : days[..<day].last { !$0.isEmpty }?.last
        case .right: return index + 1 < keys.count ? keys[index + 1] : days[(day + 1)...].first { !$0.isEmpty }?.first
        case .up, .down:
            if let within = HomeLayout.neighbor(of: index, count: keys.count, columns: columns, direction: direction) { return keys[within] }
            let column = index % columns
            if direction == .down { return days[(day + 1)...].first { !$0.isEmpty }.map { $0[min(column, $0.count - 1)] } }
            return days[..<day].last { !$0.isEmpty }.map { $0[min(($0.count - 1) / columns * columns + column, $0.count - 1)] }
        }
    }

    /// How the captions of a page are written.
    struct Captions: Equatable { var isCompact = false, lines = 1 }

    /// One decision for the page: every episode in its short form where a long one does not fit its tile on one line, and two lines where one with the time
    /// that is left would be cut even so: its end is that time. From `twoLinesFrom` on there are always two lines, and the long form.
    static func captions(of rows: [RecentsRow], width: CGFloat, textScale: CGFloat) -> Captions {
        guard textScale < twoLinesFrom else { return Captions(lines: 2) }
        guard width > 0 else { return Captions() }
        let font = FlayerFit.nsFont(.roomCaption, scale: textScale), room = HomeCaptionFit.room(forTileWidth: width)
        func isCut(_ captions: [String]) -> Bool { Set(captions).contains { FlayerFit.textWidth($0, font: font) > room } }
        let isCompact = isCut(rows.compactMap { row in
            let long = row.caption()
            return long == row.caption(compact: true) ? nil : long
        })
        return Captions(isCompact: isCompact, lines: isCut(rows.filter { !$0.title.isFinished && $0.title.remainingText != nil }.map { $0.caption(compact: isCompact) }) ? 2 : 1)
    }

    static let twoLinesFrom: CGFloat = 1.3
}

// MARK: - A tile

/// One film of 最近播放. A click opens its page, a double-click, the button under the pointer and ⌘Return play, Return and Space open; the context
/// menu and the menu key list the title's actions.
struct RecentsTile: View {
    let row: RecentsRow
    let compact: Bool
    let captionLines: Int
    let art: RecentsArt
    let home: FlayerHomeService
    /// Whether 加入剧集… is offered; the page knows it for all of its tiles.
    let canAddToSeries: Bool
    let perform: (HomeTitleAction, HomeTitle) -> Void
    let openDetail: (HomeTitle, _ byClick: Bool) -> Void

    @StateObject private var anchor = HomeMenuAnchor()
    @StateObject private var clicks = HomePosterClicks()

    private var title: HomeTitle { row.title }
    /// The poster the user chose is known to the model; a poster already in memory may know more.
    private var groups: [[HomeTitleAction]] { HomeArt.start(for: title, posters: home.posters).art.menuGroups(for: title, canAddToSeries: canAddToSeries) }

    var body: some View {
        // The tile owns `clicks`, so the closures take what they need and not the tile: it would keep itself and its picture.
        clicks.openDetail = { [title, openDetail] in openDetail(title, $0) }
        clicks.play = { [title, perform] in perform(.play, title) }
        return FlayerPosterTile(title: title.displayTitle, caption: row.caption(compact: compact), progress: title.isFinished ? nil : title.progress, isFinished: title.isFinished,
                                help: row.spoken, aspect: 16 / 9,
                                playOnHover: { if HomePosterClickResolver.playsFromHoverButton(clickCount: HomePosterClickResolver.clickCount(of: NSApp.currentEvent)) { clicks.resolver.playNow() } },
                                pictureContent: AnyView(RecentsPicture(title: title, art: art)), spokenValueOverride: row.spokenValue, size: .feature,
                                captionLineLimit: captionLines) {
            clicks.resolver.press(clickCount: HomePosterClickResolver.clickCount(of: NSApp.currentEvent))
        }
        .background(HomeMenuAnchorView(anchor: anchor))
        .flayerLayoutProbe("home.recents.row." + title.key)
        // One stop of the keyboard, as the stills of the home page are, also where the system's keyboard navigation does not reach buttons. The menu key
        // is only heard outside of it.
        .focusable(false)
        .focusable()
        .contextMenu { HomeTitleMenu(groups: groups) { perform($0, title) } }
        .onKeyPress(keys: [KeyEquivalent(Character(UnicodeScalar(NSMenuFunctionKey)!))]) { _ in
            anchor.popUp(actions: groups) { perform($0, title) }
            return .handled
        }
    }
}

/// The picture of a film: its still, a frame from where it was left, its poster set in 16:9, or its letter.
private struct RecentsPicture: View {
    let title: HomeTitle
    @ObservedObject var art: RecentsArt
    /// Asked once: a still that is in memory is in the first frame, and stays while the tile does.
    @StateObject private var memory: FlayerLocal<RecentsArt.Memory?>
    @StateObject private var found: FlayerLocal<RecentsArt.Found?>
    @StateObject private var inSight = FlayerLocal(false)

    private struct PictureSearch: Hashable { let isWanted: Bool, file: URL, seconds: Double?, still: RoomTileArt.Key? }

    init(title: HomeTitle, art: RecentsArt) {
        self.title = title
        self.art = art
        _memory = StateObject(wrappedValue: FlayerLocal(art.memory(of: title)))
        _found = StateObject(wrappedValue: FlayerLocal(art.found(for: title.key)))
    }

    var body: some View {
        let inMemory = memory.value.flatMap { art.isCurrent($0, for: title) ? $0 : nil }
        // One in memory that is as sharp as the tile, or that no online service gave, is the picture. A smaller one is the first frame of the stored still.
        let still = inMemory?.isFinal == true ? nil : art.still(for: title.key), isFound = inMemory == nil && still == nil
        let wanted: RoomTilePicture<DriveGeneratedTile>.Wanted = still.map { .art($0) } ?? inMemory.map { .picture($0.image) } ?? found.value?.wanted ?? .waiting
        RoomTilePicture(wanted: wanted, name: title.displayTitle, first: inMemory?.image, art: art.tiles, hasPoster: isFound && found.value?.hasPoster == true)
            // A still that may not be shown any more must not stay until the next picture is made.
            .id(art.mayShowStored)
            .onScrollVisibilityChange(threshold: 0.01) { inSight.value = $0 }
            .task(id: PictureSearch(isWanted: inSight.value && (isFound || still != nil) && art.isAnswered(title.key), file: title.resumeItem.url, seconds: title.resumeStartTime, still: still)) {
                guard inSight.value, isFound || still != nil, art.isAnswered(title.key) else { return }
                if let still {
                    // The file went away since the page asked: the page goes on without it.
                    if await art.tiles.image(still) == nil, !Task.isCancelled { art.giveUp(still, for: title.key) }
                    return
                }
                await art.search(title) { if found.value != $0 { found.value = $0 } }
            }
    }
}

// MARK: - Where the pictures come from

/// The pictures of the films on 最近播放. The stored stills of all of them are asked for at once, and again only when what is known of one of them
/// has changed; no tile runs a query. It asks for no still online: a film without a stored one shows a frame of the file, or its poster.
@MainActor
final class RecentsArt: ObservableObject {
    struct Sources {
        /// The stills in memory.
        var pictures: () -> (any RoomPictureProviding)? = { nil }
        /// The stills on this disk, by key.
        var stored: ([StoredStillQuery]) async -> StoredStills = { _ in StoredStills() }
        /// Whether what the online services gave may be shown now.
        var mayShowStored: () -> Bool = { false }
        /// The frame the film was left at, where its file is on a disk of this Mac.
        var frame: (HomeTitle) async -> NSImage? = { _ in nil }
        /// What the library knows of the poster stored under a key.
        var record: (String) async -> ArtworkRecord? = { _ in nil }
        /// The posters of a film, as they come; nil: the poster store's.
        var updates: ((HomeTitle) -> AsyncStream<PosterUpdate>)?
        /// Another number after the history was cleared.
        var generation: () -> Int = { 0 }
    }

    /// A still that was in memory when the tile was built.
    struct Memory {
        let image: NSImage, version: UInt64?, isOnline: Bool

        var isSharp: Bool { image.size.width >= CGFloat(RoomTileArt.Width.tile) }
        /// Nothing better is stored: what lies beside the file comes before what an online service gave.
        var isFinal: Bool { isSharp || !isOnline }
    }

    /// What a tile came to without a still.
    enum Found: Equatable {
        case frame(NSImage, seconds: Double), poster(RoomTileArt.Key, isUpright: Bool = true), composed(NSImage, isUpright: Bool = true), none

        var wanted: RoomTilePicture<DriveGeneratedTile>.Wanted {
            switch self {
            case .frame(let image, _), .composed(let image, _): return .picture(image)
            case .poster(let key, _): return .art(key)
            case .none: return .none
            }
        }

        /// Whether an upright poster stands at the right of the picture; a wide one fills it.
        var hasPoster: Bool {
            switch self {
            case .poster(_, let isUpright), .composed(_, let isUpright): return isUpright
            case .frame, .none: return false
            }
        }

        /// What it holds in memory. A poster that has a file is kept by `RoomTileArt`.
        fileprivate var bytes: Int {
            switch self {
            case .frame(let image, _), .composed(let image, _):
                // The bitmap's own: a representation gives its pixels at the scale of the screen.
                return image.cgImage(forProposedRect: nil, context: nil, hints: nil).map { $0.bytesPerRow * $0.height } ?? 0
            case .poster, .none: return 0
            }
        }
    }

    /// What an answer rests on: the match of the film, and what an automatic match changes alone (nil: the poster store has not looked at the film yet,
    /// or it was not matched).
    private struct Basis: Equatable { var revision: UInt64, decision: StoredMatchDecision?, isAllowed: Bool }
    private struct Answer { var files: [String: URL] = [:], keys = Set<String>() }

    let posters: FlayerPosterStore
    let tiles: RoomTileArt
    private let sources: Sources
    @Published private var answer = Answer()
    private var known: [String: Basis] = [:]
    /// The least recently found first. A tile that comes back into sight has its picture in the first frame.
    private var kept: [(key: String, found: Found, bytes: Int)] = []
    private var keptIn = 0
    private struct FramePlace: Hashable { let file: URL, seconds: Double }
    /// Files that gave no frame. The page tries them again when it is opened again.
    private var withoutFrame = Set<FramePlace>()
    /// Raised by `removeAll`: what was being looked for then is not kept.
    private var epoch = 0

    /// Changes that come together are answered together.
    static let settling: Duration = .milliseconds(500)
    /// Before a frame is taken from a file: a tile that only passes by asks for none.
    static let frameDelay: Duration = .milliseconds(250)
    /// A film whose poster takes longer shows its letter until the poster is there.
    static let patience: Duration = .milliseconds(600)
    static let keptLimit = 200
    /// A frame is about a megabyte.
    static let keptBytes = 24 << 20

    init(posters: FlayerPosterStore, sources: Sources = Sources(), tiles: RoomTileArt = .shared) {
        self.posters = posters
        self.sources = sources
        self.tiles = tiles
        keptIn = sources.generation()
    }

    nonisolated static func question(_ title: HomeTitle) -> StoredStillQuery {
        StoredStillQuery(key: title.key, memberKeys: title.memberKeys, isSeries: title.kind == .series)
    }

    // MARK: Stills

    /// `titleDetail.allowsStillLookup` changes without telling; the poster store's own permission tells.
    var mayShowStored: Bool {
        _ = posters.allowsOnlineLookup
        return sources.mayShowStored()
    }

    /// The page has its answer about the film; before that a tile looks for nothing.
    func isAnswered(_ key: String) -> Bool { answer.keys.contains(key) }

    func still(for key: String) -> RoomTileArt.Key? {
        guard mayShowStored, let file = answer.files[key] else { return nil }
        return .still(path: file.path, width: RoomTileArt.Width.tile)
    }

    func giveUp(_ still: RoomTileArt.Key, for key: String) {
        if self.still(for: key) == still { answer.files[key] = nil }
    }

    func memory(of title: HomeTitle) -> Memory? {
        guard let pictures = sources.pictures() else { return nil }
        let subject = RoomSubject(id: title.key, source: .title(title))
        let version = pictures.stillVersion(of: subject), small = HomeStillImages.of(pictures), isRefused = pictures.isRefused(subject)
        // The home page has it at the size of a card.
        let card = pictures.isWithoutStill(subject) ? nil : small.image(for: title.key, version: version, isRefused: isRefused).map {
            Memory(image: $0, version: version, isOnline: small.image(for: title.key, version: version, isRefused: true) == nil)
        }
        if let card, card.isSharp { return card }
        guard let picture = pictures.cached(subject), picture.kind == .still, !picture.isStandIn, !pictures.isGone(picture, of: subject), card.map({ CGFloat(picture.image.width) > $0.image.size.width }) ?? true else { return card }
        return Memory(image: NSImage(cgImage: picture.image, size: NSSize(width: picture.image.width, height: picture.image.height)), version: version, isOnline: picture.isOnline)
    }

    func isCurrent(_ memory: Memory, for title: HomeTitle) -> Bool {
        guard let pictures = sources.pictures() else { return false }
        let subject = RoomSubject(id: title.key, source: .title(title))
        return pictures.stillVersion(of: subject) == memory.version && !(memory.isOnline && pictures.isRefused(subject)) && !pictures.isWithoutStill(subject)
    }

    /// Asks for the stills of the page's films, and later for those of the films that were matched differently or for all when the permission has
    /// changed, until it is cancelled. That the poster store has read a row this page knows of is no change. The former answer stands until the next one
    /// is there.
    func follow(_ titles: [HomeTitle]) async {
        withoutFrame = []
        let questions = titles.map(Self.question), keys = titles.map { ($0.key, Self.lookupKeys($0)) }
        func basis() -> [String: Basis] {
            let isAllowed = mayShowStored
            return Dictionary(keys.map { ($0, Basis(revision: posters.lookupRevision(forKeys: $1), decision: StoredMatchDecision(posters.lookupFacts(forKey: $0)), isAllowed: isAllowed)) },
                              uniquingKeysWith: { first, _ in first })
        }
        /// The films that have to be asked about again.
        func changed(_ now: [String: Basis]) -> Set<String> {
            Set(now.filter { key, basis in
                guard let old = self.known[key] else { return true }
                return old.revision != basis.revision || old.isAllowed != basis.isAllowed || basis.decision != nil && basis.decision != old.decision
            }.keys)
        }
        var isFirst = true
        while !Task.isCancelled {
            let now = basis(), wanted = isFirst ? Set(now.keys) : changed(now)
            if !wanted.isEmpty {
                let stills = await sources.stored(questions.filter { wanted.contains($0.key) })
                if Task.isCancelled { return }
                // What the store knew then, else what was read now.
                if isFirst { known = [:] }
                for key in wanted {
                    known[key] = now[key]
                    if known[key]?.decision == nil { known[key]?.decision = stills.decisions[key] }
                }
                var next = isFirst ? Answer(keys: Set(now.keys)) : answer
                for key in wanted { next.files[key] = stills.files[key] }
                isFirst = false
                if answer.files != next.files || answer.keys != next.keys { answer = next }
            }
            if changed(basis()).isEmpty { await FlayerObservation.nextChange { _ = basis() } }
            try? await Task.sleep(for: Self.settling)
        }
    }

    /// Every key a decision about the title may stand under.
    private static func lookupKeys(_ title: HomeTitle) -> [String] {
        // The episodes of a series share theirs.
        Array(Set([title.key] + title.memberKeys + title.items.map(\.sourceKey) + title.onlineFoldedMemberKeys + title.aliasMemberKeys + title.absorbedFoldedKeys
            + title.memberFilms.flatMap { [$0.title.key] + $0.title.memberKeys }))
    }

    // MARK: Without a still

    func found(for key: String) -> Found? {
        if keptIn != sources.generation() { removeAll(); keptIn = sources.generation() }
        return kept.last { $0.key == key }?.found
    }

    private func keep(_ next: Found, for key: String) {
        _ = found(for: key)
        kept.removeAll { $0.key == key }
        kept.append((key, next, next.bytes))
        var bytes = kept.reduce(0) { $0 + $1.bytes }
        while kept.count > Self.keptLimit || bytes > Self.keptBytes && kept.count > 1 { bytes -= kept.removeFirst().bytes }
    }

    /// The history was cleared or switched off: no picture out of a film stays.
    func removeAll() {
        epoch += 1
        kept = []
        withoutFrame = []
    }

    /// Looks for a picture of a film in sight that has no still, until it is cancelled: a frame of the file, else the poster and every better one
    /// that follows. The poster store does what it does for the home wall, once for a title.
    func search(_ title: HomeTitle, found give: @escaping (Found) -> Void) async {
        let key = title.key, before = found(for: key), asked = epoch
        var isAnswered = false
        func settle(_ next: Found) {
            _ = found(for: key)
            guard epoch == asked else { return }
            keep(next, for: key)
            give(next)
        }
        // From the start: the frame of a large file may take as long as a poster.
        let waiting = Task { @MainActor in
            try? await Task.sleep(for: Self.patience)
            if !Task.isCancelled, !isAnswered, before == nil { settle(.none) }
        }
        defer { waiting.cancel() }
        if title.isUnfinished, let seconds = title.resumeStartTime, title.resumeItem.url.isFileURL {
            if case .frame(_, seconds)? = before { return }
            let place = FramePlace(file: title.resumeItem.url, seconds: seconds)
            if !withoutFrame.contains(place) {
                try? await Task.sleep(for: Self.frameDelay)
                if Task.isCancelled { return }
                let frame = await sources.frame(title)
                if Task.isCancelled { return }
                if let frame {
                    isAnswered = true
                    return settle(.frame(frame, seconds: seconds))
                }
                if epoch == asked { withoutFrame.insert(place) }
            }
        }
        let updates = sources.updates?(title) ?? posters.updates(for: title, pixelWidth: FlayerMetrics.posterPixelWidth)
        for await update in updates {
            let next = await picture(of: update, for: title)
            if Task.isCancelled { return }
            isAnswered = true
            if found(for: key) != next { settle(next) }
        }
    }

    private func picture(of update: PosterUpdate, for title: HomeTitle) async -> Found {
        let isUpright = update.image.size.width < update.image.size.height * RoomTileArt.wideFrom
        if let file = posters.publishedFile(for: title) {
            // One that was drawn by Flayer may hold a frame of the film, or nothing but its name.
            if update.source == .generated, let record = await sources.record(title.key), !RoomTileArt.isPicture(record) { return .none }
            return .poster(.poster(path: file.path, width: RoomTileArt.Width.tile), isUpright: isUpright)
        }
        // It has no file: it is set as it is.
        guard let poster = update.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return .none }
        let made = await Task.detached(priority: .userInitiated) { RoomTileArt.compose(poster: poster, size: RoomTileArt.size(width: RoomTileArt.Width.tile)) }.value
        return made.map { .composed(NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)), isUpright: isUpright) } ?? .none
    }
}

extension FlayerSession {
    static let recentsArtSlot = FlayerSessionSlotKey<RecentsArt>("recents.art")

    /// The pictures of 最近播放. They outlive the page, so that it has them in its first frame when it is opened again.
    var recentsArt: RecentsArt {
        if let known = slots.value(for: Self.recentsArtSlot), known.posters === home.posters { return known }
        let home = home, store = controller.library.artworkStore
        let made = RecentsArt(posters: home.posters, sources: .init(
            pictures: { [weak self] in self?.ui.stage.provider },
            stored: { [weak self] in await self?.stills.storedStills(for: $0) ?? StoredStills() },
            mayShowStored: { [weak home] in home?.titleDetail.allowsStillLookup ?? false },
            frame: { [weak home] in home?.posters.isPassive == false ? await RecentsArt.frame(of: $0) : nil },
            record: { key in await Task.detached(priority: .userInitiated) { store?.record(forKey: key) }.value },
            generation: { store?.currentGeneration ?? 0 }))
        slots.set(made, for: Self.recentsArtSlot)
        return made
    }

    /// The history was cleared or switched off: the film on the ground and every picture made for a tile go.
    func forgetPictures() {
        ui.stage.forgetLastGround()
        slots.value(for: Self.recentsArtSlot)?.removeAll()
        slots.value(for: Self.driveArtSlot)?.removeAll()
    }
}

extension RecentsArt {
    /// Only from a disk of this Mac: a file on a share is not read for a small picture. The disk is asked off the main thread.
    static func frame(of title: HomeTitle, thumbnails: FlayerThumbnailCache = .shared, isLocal: @escaping @Sendable (URL) -> Bool = RecentsArt.isOnThisMac) async -> NSImage? {
        let url = title.resumeItem.url
        guard let seconds = title.resumeStartTime, url.isFileURL,
              await StillLocalIOPool.shared.read(at: url, { isLocal(url) }) == true else { return nil }
        return await thumbnails.image(for: url, at: seconds, width: RoomTileArt.Width.tile)
    }

    nonisolated static func isOnThisMac(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true }
}
