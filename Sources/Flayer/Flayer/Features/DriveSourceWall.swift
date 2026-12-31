import SwiftUI

/// The sources of the drive browser (网盘, shares, volumes, media servers): one wall of wide pictures in the order of the catalogue. The picture is put
/// together from the films the library has from there; a source it knows nothing of has its name's colour and first letter. The arrow keys move between
/// the tiles, Return and Space open one.
struct DriveSourceWall: View {
    struct Source: Identifiable {
        let item: DriveSourceItem
        /// What this one is: 网盘, SMB 共享, 网络卷, Jellyfin, …
        let kind: String
        let picture: NASBrowserState.SourcePicture?
        let open: () -> Void
        var manage: (() -> Void)?
        var disconnect: (() -> Void)?

        var id: String { item.id }
        var fact: String { kind + " · " + item.statusText }
    }

    let sources: [Source]
    let columns: Int
    let tileWidth: CGFloat
    let gap: CGFloat
    /// The source that is given the keyboard once, where somebody comes back out of it by key.
    var arriving: String?
    /// Not when the person was faster.
    var mayTake: () -> Bool = { true }
    var taken: () -> Void = {}

    @FocusState private var focused: String?
    /// The tile a key asked for: a lazy grid has no view to take the focus for a tile it has not built yet.
    @StateObject private var pending = FlayerLocal<String?>(nil)
    @StateObject private var geometry = HomeWallGeometry()
    @Environment(\.homeWallScroll) private var scroll
    @Environment(\.flayerTextScale) private var textScale

    static let rowGap = FlayerSpace.xl

    /// One decision for the wall: where kind and state of one do not fit its tile, every tile says the state alone. It is the part that says what to do;
    /// the kind is in the tooltip and is spoken.
    static func saysStateAlone(_ facts: [String], width: CGFloat, textScale: CGFloat) -> Bool {
        guard textScale < DriveSourceTile.twoLinesFrom, width > 0 else { return false }
        let font = FlayerFit.nsFont(.roomCaption, scale: textScale), room = HomeCaptionFit.room(forTileWidth: width)
        return facts.contains { FlayerFit.textWidth($0, font: font) > room }
    }

    /// The colour of each source's blank: its name's, or the next one that no source before it has. In the order of the catalogue, whether the source has
    /// a picture or not, so that a colour does not change when a picture comes.
    static func seeds(_ names: [String]) -> [String] {
        var used = Set<Int>()
        return names.map { name in
            if used.count == GeneratedPosterRenderer.paletteCount { used = [] }
            var seed = name, tries = 0
            while !used.insert(GeneratedPosterRenderer.style(forSeed: seed).palette).inserted, tries < 200 { tries += 1; seed = "\(name)#\(tries)" }
            return seed
        }
    }

    var body: some View {
        let isShort = Self.saysStateAlone(sources.filter { !$0.hasFailed }.map(\.fact), width: tileWidth, textScale: textScale)
        let seeds = Dictionary(zip(sources.map(\.id), Self.seeds(sources.map(\.item.title))), uniquingKeysWith: { first, _ in first })
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(tileWidth), spacing: gap, alignment: .top), count: max(columns, 1)), alignment: .leading, spacing: Self.rowGap) {
            ForEach(sources) { source in
                DriveSourceTile(source: source, seed: seeds[source.id] ?? source.item.title, saysStateAlone: isShort)
                    .id(source.id)
                    .flayerLayoutProbe("drive.source." + source.id)
                    // One stop of the keyboard, as the rooms of the live page are.
                    .focusable(false)
                    .focusable()
                    .focused($focused, equals: source.id)
                    .focusEffectDisabled()
                    .onKeyPress(keys: [.return, .space], phases: .down) { press in
                        guard !press.modifiers.contains(.command) else { return .ignored }
                        source.open()
                        return .handled
                    }
                    .overlay(alignment: .top) {
                        FlayerFocusRing(shape: .rounded(RoomMetrics.posterRadius), isFocused: focused == source.id).frame(width: tileWidth, height: tileWidth * 9 / 16)
                    }
                    .onAppear { if pending.value == source.id { focused = source.id; pending.value = nil } }
            }
        }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(HomeWallGeometry.space)) }, action: { geometry.frame = $0 })
        .focusSection()
        .onChange(of: focused) { _, id in
            if id == pending.value { pending.value = nil; return }
            guard let id else { return }
            reveal(id)
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { move($0.key) }
        .task(id: arriving) { await arrive() }
    }

    private func reveal(_ id: String) {
        guard let index = sources.firstIndex(where: { $0.id == id }), let scroll,
              let anchor = HomeLayout.revealAnchor(forIndex: index, count: sources.count, columns: columns, gridTop: geometry.frame.minY,
                                                   gridHeight: geometry.frame.height, viewportHeight: scroll.viewportHeight, gap: Self.rowGap) else { return }
        scroll.scrollTo(id, anchor)
    }

    private func move(_ key: KeyEquivalent) -> KeyPress.Result {
        guard let from = focused, sources.contains(where: { $0.id == from }) else { return .ignored }
        let direction: HomeLayout.Direction = key == .leftArrow ? .left : key == .rightArrow ? .right : key == .upArrow ? .up : .down
        guard let step = HomeLayout.keyStep(keys: sources.map(\.id), from: from, columns: columns, direction: direction, gridTop: geometry.frame.minY,
                                            gridHeight: geometry.frame.height, viewportHeight: scroll?.viewportHeight ?? 0, gap: Self.rowGap) else { return .handled }
        pending.value = step.key
        if let anchor = step.anchor { scroll?.scrollTo(step.key, anchor) }
        focused = step.key
        return .handled
    }

    /// Asked again until the tile has had the keyboard: the page that left may still hold it while it fades.
    private func arrive() async {
        guard let id = arriving else { return }
        for attempt in 0..<DriveArrival.tries where !Task.isCancelled {
            guard focused == nil, mayTake() else { break }
            if attempt == 0 { pending.value = id; reveal(id) }
            focused = id
            try? await Task.sleep(for: DriveArrival.pause)
        }
        guard !Task.isCancelled else { return }
        pending.value = nil
        taken()
    }
}

/// How long something is offered the keyboard when a level of the sources comes in.
enum DriveArrival {
    static let tries = 8
    static var pause: Duration { .milliseconds(80) }
}

private struct DriveSourceTile: View {
    let source: DriveSourceWall.Source
    let seed: String
    let saysStateAlone: Bool
    @Environment(\.flayerTextScale) private var textScale

    /// From here on a caption may take two lines.
    static let twoLinesFrom: CGFloat = 1.3

    /// The best first; a file that cannot be read leaves the next.
    private var pictures: [RoomTileArt.Key] {
        if case .films(let answer)? = source.picture { return answer.pictures(width: RoomTileArt.Width.source) }
        return []
    }
    private var isCollage: Bool { if case .collage? = pictures.first { return true } else { return false } }

    var body: some View {
        let item = source.item, status = item.statusText, hasFailed = source.hasFailed, pictures = pictures
        let wanted: RoomTilePicture<DriveGeneratedTile>.Wanted = source.picture == nil ? .waiting : pictures.first.map { .art($0) } ?? .none
        // What is wrong needs its two lines; the kind of source stays in the tooltip and in what is spoken.
        FlayerPosterTile(title: item.title, caption: hasFailed || saysStateAlone ? status : source.fact, help: [item.title, source.kind, status].joined(separator: "\n"), aspect: 16 / 9,
                         pictureContent: AnyView(picture(wanted, next: Array(pictures.dropFirst()))), captionIsWarning: hasFailed,
                         spokenValueOverride: source.kind + ", " + status, size: .feature, captionLineLimit: hasFailed || textScale >= Self.twoLinesFrom ? 2 : 1, action: source.open)
            .contextMenu {
                if let disconnect = source.disconnect { Button(FL("断开"), action: disconnect) }
                if let manage = source.manage { Button(FL("在设置中管理…"), action: manage) }
            }
    }

    /// The sign stands where the one of a folder does: at the upper left on a collage, whose lower corner often holds the title of a poster.
    private func picture(_ wanted: RoomTilePicture<DriveGeneratedTile>.Wanted, next: [RoomTileArt.Key]) -> some View {
        RoomTilePicture(wanted: wanted, next: next, seed: seed) {
            DriveGeneratedTile(seed: seed, label: DriveGeneratedLabel.text(title: source.item.title, episode: nil), ghost: true)
        }
        .overlay(alignment: isCollage ? .topLeading : .bottomLeading) { sign }
    }

    @ViewBuilder private var sign: some View {
        switch source.item.status {
        case .starting: DriveSourceSign { DriveSourceSpinner() }
        case .attention: DriveSourceSign { Image(systemName: "exclamationmark.triangle.fill").font(.flayerGlyph(12, weight: .semibold)).foregroundStyle(FlayerPalette.warning) }
        case .browsable, .needsConnect: EmptyView()
        }
    }
}

/// The system's own small spinner takes the grey of a control, which cannot be seen on a picture.
private struct DriveSourceSpinner: View {
    @StateObject private var turning = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var turns: Bool { !reduceMotion && !FlayerSnapshotMode.isActive }

    var body: some View {
        Circle().trim(from: 0, to: 0.72).stroke(Color.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .frame(width: 12, height: 12)
            .rotationEffect(.degrees(turning.value ? 360 : 0))
            .onAppear { if turns { turn() } }
            .onChange(of: turns) { _, now in
                withTransaction(Transaction(animation: nil)) { turning.value = false }
                if now { turn() }
            }
    }

    private func turn() { withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { turning.value = true } }
}

/// A sign on a source's picture, on the ground of the folder's sign.
private struct DriveSourceSign<Sign: View>: View {
    @ViewBuilder let sign: () -> Sign
    @Environment(\.flayerReduceTransparency) private var reduceTransparency

    var body: some View {
        sign()
            .frame(width: 24, height: 24)
            .background(Circle().fill(reduceTransparency ? Color.black.opacity(0.80) : RoomPalette.markOnPicture))
            .flayerPosterCornerPadding(FlayerSpace.sm)
            .accessibilityHidden(true)
    }
}

extension DriveSourceWall.Source {
    var hasFailed: Bool { if case .attention = item.status { return true } else { return false } }
}

extension DriveSourceItem {
    /// What this one is; the headings over a group would name several. `server`: the product of a media server.
    func kindText(server: MediaServerKind?) -> String {
        switch kind {
        case .drive: return FL("网盘", context: "source")
        case .share: return FL("SMB 共享", context: "source")
        case .volume: return FL("网络卷", context: "source")
        case .server: return server?.displayName ?? FL("媒体服务器")
        }
    }

    /// The status in words: 可以浏览, 正在启动…, 点按以连接, or what the provider says is wrong.
    var statusText: String {
        switch status {
        case .browsable: return FL("可以浏览")
        case .starting: return FL("正在启动…")
        case .attention(let text): return text
        case .needsConnect: return FL("点按以连接")
        }
    }
}

extension NASBrowserState {
    /// Where the films of each source are to be found. A share is known by its folder (`DriveShareFolders`), also when it is not mounted. The library
    /// knows nothing of a media server's films.
    func artPlaces(_ items: [DriveSourceItem]) -> [DriveArtPlace] {
        items.map { item in
            switch item.place {
            case .drive(let id): return DriveArtPlace(id: item.id, driveID: id)
            case .volume(let url): return DriveArtPlace(id: item.id, root: url)
            case .share(let id): return DriveArtPlace(id: item.id, root: shareRoots[id])
            case .server: return DriveArtPlace(id: item.id)
            }
        }
    }
}
