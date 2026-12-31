import SwiftUI

private struct HomeStripRestoreReceiptKey: EnvironmentKey {
    static let defaultValue: (@MainActor (String) -> Void)? = nil
}

extension EnvironmentValues {
    /// Observes a mounted strip button consuming a pending restore key; not a native keyboard-focus report.
    var homeStripRestoreReceipt: (@MainActor (String) -> Void)? {
        get { self[HomeStripRestoreReceiptKey.self] }
        set { self[HomeStripRestoreReceiptKey.self] = newValue }
    }
}

extension HomeTitle {
    /// What the hero says under the title: `metaLine` without the time left, which stands beside the progress line.
    var factsLine: String {
        if isCollection, let target = collectionTargetPartTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
            return FL("合集 · \(verbatim: target)")
        }
        return captionText
    }
}

/// The film the home page is about, in words: the one chosen in 继续观看, or with nothing left to finish the one watched last. The
/// picture is the window's ground, so a right click on the words offers what a poster offers.
struct HomeHero: View {
    let title: HomeTitle
    let home: FlayerHomeService
    let perform: (HomeTitleAction, HomeTitle) -> Void
    let openDetail: (HomeTitle) -> Void
    /// The page this hero's button opened was just left by going back: the button takes keyboard focus once.
    var restoresFocus = false
    @FocusState private var isDetailFocused: Bool

    /// 继续播放 while there is something to resume, 重新播放 for a film watched to the end.
    static func playTitle(_ title: HomeTitle) -> String {
        title.isUnfinished ? FL("继续播放") : title.isFinished ? FL("重新播放") : FL("播放")
    }

    var body: some View {
        RoomHero(title: title.displayTitle, meta: title.factsLine, progress: title.isUnfinished ? title.progress : nil,
                 remaining: title.remainingText) {
            FlayerPillButton(title: Self.playTitle(title), symbol: "play.fill", style: .prominent, size: .hero) { perform(.play, title) }
                .roomKeyStop { perform(.play, title) }
                .flayerLayoutProbe("home.hero.play")
            if title.isUnfinished {
                FlayerPillButton(title: FL("从头播放"), size: .hero) { perform(.playFromStart, title) }
                    .roomKeyStop { perform(.playFromStart, title) }
                    .flayerLayoutProbe("home.hero.fromStart")
            }
            FlayerIconButton(symbol: "info", label: FL("查看详情"), size: RoomMetrics.heroButton) { openDetail(title) }
                .help(FL("查看详情"))
                .roomKeyStop(.circle) { openDetail(title) }
                .focused($isDetailFocused)
                .task { if restoresFocus { isDetailFocused = true } }
                .flayerLayoutProbe("home.hero.detail")
        }
        .contentShape(Rectangle())
        .contextMenu {
            HomeStillMenu(groups: HomeArt.start(for: title, posters: home.posters).art.menuGroups(for: title, home: home),
                          openDetail: { openDetail(title) }) { perform($0, title) }
        }
    }
}

/// The title menu with the way to the title's page first: the click on a still, which opens the page on the wall, chooses here.
private struct HomeStillMenu: View {
    let groups: [[HomeTitleAction]]
    let openDetail: () -> Void
    let perform: (HomeTitleAction) -> Void

    var body: some View {
        Button(FL("查看详情"), action: openDetail)
        Divider()
        HomeTitleMenu(groups: groups, perform: perform)
    }
}

/// 继续观看: every unfinished film as a still, the one played last first. The current one is the film on the ground.
struct HomeStills: View {
    let titles: [HomeTitle]
    let currentKey: String?
    let home: FlayerHomeService
    /// Where the stills come from: the same place the ground's picture does.
    var pictures: (any RoomPictureProviding)?
    let choose: (HomeTitle) -> Void
    let perform: (HomeTitleAction, HomeTitle) -> Void
    let openDetail: (HomeTitle) -> Void
    /// The page of this title was just left by going back: its still takes keyboard focus once.
    var restoreFocusKey: String?

    @FocusState private var focusedStripKey: String?
    @StateObject private var pendingStripFocus = FlayerLocal<String?>(nil)
    @Environment(\.roomFrame) private var frame

    var body: some View {
        RoomShelf(title: FL("继续观看"), items: titles, itemWidth: frame?.stillWidth ?? RoomMetrics.stillWidth, revealing: focusedStripKey) { title in
            HomeStripPoster(title: title, isCurrent: title.key == currentKey, home: home, pictures: pictures, choose: choose, perform: perform,
                            openDetail: openDetail, selection: $focusedStripKey, pendingFocus: pendingStripFocus)
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
            guard let next = RoomKeys.next(in: titles.map(\.key), from: focusedStripKey, step: press.key == .leftArrow ? -1 : 1) else { return .ignored }
            focusedStripKey = next
            return .handled
        }
        .task(id: restoreFocusKey) {
            pendingStripFocus.value = restoreFocusKey.flatMap { key in titles.contains { $0.key == key } ? key : nil }
        }
    }
}

/// The stills of 继续观看 at the size they are drawn at. The ground's own are about 13 MB each, so a row of films must not hold them.
/// There is one for every source of pictures, and it lives as long: a page that is opened again has its row in the first frame.
@MainActor
final class HomeStillImages {
    private static let all = NSMapTable<AnyObject, HomeStillImages>.weakToStrongObjects()

    static func of(_ pictures: any RoomPictureProviding) -> HomeStillImages {
        if let known = all.object(forKey: pictures) { return known }
        let made = HomeStillImages()
        all.setObject(made, forKey: pictures)
        return made
    }

    private struct Entry {
        let key: String, image: NSImage, pixelWidth: Int, version: UInt64?, isOnline: Bool
        /// The bitmap it was made from, while that is in memory.
        weak var source: CGImage?
    }

    /// About half a megabyte each.
    static let limit = 24
    /// The least recently used first.
    private var entries: [Entry] = []
    /// Raised by `removeAll`: what was being made then is not kept.
    private var epoch = 0

    /// `version`: the film's match now (`stillVersion`). A picture that was made for another one is not the film's. `isRefused`: one that came
    /// from an online service may not be shown.
    func image(for key: String, version: UInt64? = nil, isRefused: Bool = false) -> NSImage? {
        entries.first { $0.key == key && $0.version == version && !(isRefused && $0.isOnline) }?.image
    }

    func image(of picture: CGImage, for key: String, version: UInt64? = nil, isOnline: Bool = false, pixelWidth: Int, inPlace: Bool = false) async -> NSImage? {
        if let index = entries.firstIndex(where: { $0.key == key }), entries[index].source === picture, entries[index].pixelWidth == pixelWidth,
           entries[index].version == version {
            let entry = entries.remove(at: index)
            entries.append(entry)
            return entry.image
        }
        let asked = epoch
        let made = inPlace ? Self.scaled(picture, pixelWidth: pixelWidth)
            : await Task.detached(priority: .userInitiated) { Self.scaled(picture, pixelWidth: pixelWidth) }.value
        guard let made else { return nil }
        let image = NSImage(cgImage: made, size: NSSize(width: made.width, height: made.height))
        guard epoch == asked else { return image }
        entries.removeAll { $0.key == key }
        entries.append(Entry(key: key, image: image, pixelWidth: pixelWidth, version: version, isOnline: isOnline, source: picture))
        if entries.count > Self.limit { entries.removeFirst() }
        return image
    }

    /// The film has no still (any more).
    func remove(_ key: String) { entries.removeAll { $0.key == key } }

    /// The play history was cleared.
    func removeAll() { entries = []; epoch += 1 }

    /// The middle of the picture in 16:9, which is what a card shows of it, `pixelWidth` wide; a picture that is smaller keeps its size.
    nonisolated static func scaled(_ picture: CGImage, pixelWidth: Int) -> CGImage? {
        let whole = CGSize(width: picture.width, height: picture.height), box = CGSize(width: Double(pixelWidth), height: Double(pixelWidth) * 9 / 16)
        let fill = max(box.width / whole.width, box.height / whole.height), scale = min(fill, 1)
        let size = CGSize(width: (box.width / max(fill, 1)).rounded(), height: (box.height / max(fill, 1)).rounded())
        guard let context = CGContext(data: nil, width: max(Int(size.width), 1), height: max(Int(size.height), 1), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.interpolationQuality = .high
        let drawn = CGSize(width: whole.width * scale, height: whole.height * scale)
        context.draw(picture, in: CGRect(x: (size.width - drawn.width) / 2, y: (size.height - drawn.height) / 2, width: drawn.width, height: drawn.height))
        return context.makeImage()
    }
}

/// The still of one film, as the ground will show it. A film without one keeps its poster, cropped.
@MainActor
private final class HomeStillPicture: ObservableObject {
    @Published private var shown: (image: NSImage, version: UInt64?, isOnline: Bool)?

    func image(version: UInt64?, isRefused: Bool) -> NSImage? { shown.flatMap { $0.version == version && !(isRefused && $0.isOnline) ? $0.image : nil } }

    func follow(_ title: HomeTitle, pictures: any RoomPictureProviding, pixelWidth: Int, inPlace: Bool, animation: Animation?) async {
        let subject = RoomSubject(id: title.key, source: .title(title)), small = HomeStillImages.of(pictures)
        func take(_ picture: RoomStagePicture?, animation: Animation?) async {
            // The poster is on the card already; a wide cover is no still.
            guard let picture, picture.kind == .still, !picture.isStandIn,
                  let next = await small.image(of: picture.image, for: title.key, version: picture.version, isOnline: picture.isOnline,
                                               pixelWidth: pixelWidth, inPlace: inPlace),
                  !Task.isCancelled, next !== shown?.image || picture.version != shown?.version else { return }
            withAnimation(animation) { shown = (next, picture.version, picture.isOnline) }
        }
        await take(pictures.cached(subject), animation: nil)
        for await picture in pictures.stills(for: subject) {
            if Task.isCancelled { return }
            if picture == nil {
                small.remove(title.key)
                withAnimation(animation) { shown = nil }
            }
            await take(picture, animation: animation)
        }
    }
}

/// One still of 继续观看. What a click and the keys do is `HomePosterRule` on `.still`.
struct HomeStripPoster: View {
    let title: HomeTitle
    let isCurrent: Bool
    let home: FlayerHomeService
    var pictures: (any RoomPictureProviding)?
    let choose: (HomeTitle) -> Void
    let perform: (HomeTitleAction, HomeTitle) -> Void
    let openDetail: (HomeTitle) -> Void

    let selection: FocusState<String?>.Binding
    @ObservedObject var pendingFocus: FlayerLocal<String?>
    @Environment(\.homeStripRestoreReceipt) private var restoreReceipt
    @Environment(\.roomFrame) private var frame
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot
    @StateObject private var clicks = HomeStillClicks()
    @StateObject private var anchor = HomeMenuAnchor()
    @StateObject private var picture = HomeStillPicture()
    /// Some of it is in the row's visible part. The others ask for no picture: each would bring a large one into memory.
    @StateObject private var inSight = FlayerLocal(false)

    private struct Follow: Hashable { let key: String, pixelWidth: Int, inSight: Bool }

    /// Which gesture a key on a still is. What it does is `HomePosterRule`.
    static func gesture(for key: KeyEquivalent, modifiers: EventModifiers) -> HomePosterRule.Gesture? {
        switch key {
        case .return: return modifiers.contains(.command) ? .commandReturn : .returnKey
        case .space: return .spaceKey
        default: return nil
        }
    }

    /// The drawn caption is short (what is left to watch); read out, it says first which season and episode that is.
    static func spokenCaption(_ title: HomeTitle) -> String {
        [title.captionText, title.remainingText ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var body: some View {
        // The card owns `clicks`, so the closures take what they need and not the card: it would keep itself and its picture.
        clicks.perform = { [title, choose, perform, openDetail] outcome in
            switch outcome {
            case .choose: choose(title)
            case .play: perform(.play, title)
            case .openDetail: openDetail(title)
            }
        }
        let resolver = clicks.resolver
        let width = frame?.stillWidth ?? RoomMetrics.stillWidth, follow = Follow(key: title.key, pixelWidth: Int(width * 2), inSight: inSight.value)
        // Read here, so that a card lets go of the still as soon as the film is matched differently or the online services may not be asked any
        // more, also one that is out of sight and listens to nobody.
        let subject = RoomSubject(id: title.key, source: .title(title))
        let version = pictures?.stillVersion(of: subject), isRefused = pictures?.isRefused(subject) ?? false
        let still = picture.image(version: version, isRefused: isRefused)
            ?? pictures.flatMap { HomeStillImages.of($0).image(for: title.key, version: version, isRefused: isRefused) }
        return HomeArtLoader(title: title, home: home) { art in
            RoomStillCard(title: title.displayTitle, caption: title.remainingText ?? title.captionText, spokenCaption: Self.spokenCaption(title), image: still ?? art.image,
                          progress: title.progress, isCurrent: isCurrent, play: { perform(.play, title) }, openDetail: { openDetail(title) }) {
                resolver.press(clickCount: HomePosterClickResolver.clickCount(of: NSApp.currentEvent), isCurrent: isCurrent)
            }
            .focusable(false)
            .focusable()
            .focused(selection, equals: title.key)
            .focusEffectDisabled()
            .flayerLayoutProbe("home.strip.poster." + title.key)
            .background(HomeMenuAnchorView(anchor: anchor))
            .onChange(of: pendingFocus.value, initial: true) { _, key in
                guard key == title.key else { return }
                selection.wrappedValue = title.key
                pendingFocus.value = nil
                restoreReceipt?(title.key)
            }
            .onKeyPress(keys: [.return, .space], phases: .down) { press in
                guard let gesture = Self.gesture(for: press.key, modifiers: press.modifiers) else { return .ignored }
                resolver.key(gesture, isCurrent: isCurrent)
                return .handled
            }
            .onKeyPress(keys: [KeyEquivalent(Character(UnicodeScalar(NSMenuFunctionKey)!))]) { _ in
                let detail = [HomeMenuAnchor.MenuItem(title: FL("查看详情"), run: { openDetail(title) })]
                anchor.popUp(sections: [detail] + art.menuGroups(for: title, home: home).map { group in
                    group.map { action in HomeMenuAnchor.MenuItem(title: action.title, run: { perform(action, title) }) }
                })
                return .handled
            }
            .overlay(alignment: .top) {
                FlayerFocusRing(shape: .rounded(RoomMetrics.stillRadius), isFocused: selection.wrappedValue == title.key)
                    .frame(width: width, height: (width * 9 / 16).rounded())
            }
            .contextMenu {
                HomeStillMenu(groups: art.menuGroups(for: title, home: home), openDetail: { openDetail(title) }) { perform($0, title) }
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { inSight.value = $0 }
        .task(id: follow) {
            guard follow.inSight, let pictures else { return }
            await picture.follow(title, pictures: pictures, pixelWidth: follow.pixelWidth, inPlace: snapshot != nil,
                                 animation: FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion))
        }
    }
}

/// What a still does now, updated on every body pass, behind one resolver that lives as long as the still: it keeps what the first click
/// of a double-click did.
@MainActor
private final class HomeStillClicks: ObservableObject {
    var perform: (HomePosterRule.Outcome) -> Void = { _ in }
    private(set) lazy var resolver = HomeStillClickResolver { [unowned self] in self.perform($0) }
}

/// The hero's two buttons: side by side, each at its own width, when both fit unscaled; otherwise one under the other, the primary
/// first, both as wide as the wider of the two (P2, G2c). A button is never cut.
struct HomeHeroButtons<First: View, Second: View>: View {
    @ViewBuilder var first: First
    @ViewBuilder var second: Second

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.control) {
                first.fixedSize(horizontal: true, vertical: false)
                second.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                first.frame(maxWidth: .infinity, alignment: .leading)
                second.frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// The hero's ground, back to front: black; the poster's blurred copy (graded in saturation and exposure, so that it carries the
/// poster's colour whatever the poster's brightness); on a hero at least 860 pt wide without the 接着看 strip, the poster itself in
/// the right 46 %, fading in from clear at its left edge to opaque at 60 % of its width so that it never shows an edge; and the scrim.
/// The pictures take no clicks: cropping cuts only what is drawn, and a poster across a wide hero reaches far over the controls above it.
/// A click on the hero itself still ends at the black ground.
struct HomeHeroGround: View {
    let art: HomeArt
    /// The 接着看 strip is drawn in the hero (it takes the right part).
    let stripShown: Bool
    /// The hero is stacked: its ground is the blurred poster alone, softened and dimmed (`homeHeroStackedBlur`, `homeHeroStackedDim`).
    var stacked = false
    @Environment(\.flayerReduceMotion) private var reduceMotion

    /// The sharp artwork is drawn only without the strip and when the hero is wide enough for it to sit beside the text.
    static func showsArtwork(heroWidth: CGFloat, stripShown: Bool) -> Bool {
        !stripShown && heroWidth >= FlayerMetrics.homeHeroArtMinWidth
    }

    /// The fade of the artwork's left edge: clear at its left edge, opaque from 60 % of its width.
    static let artworkFade = LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: FlayerMetrics.homeHeroArtFadeEnd)],
                                            startPoint: .leading, endPoint: .trailing)

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                FlayerPalette.OnImage.heroBase
                if let backdrop = art.backdrop {
                    Image(nsImage: backdrop)
                        .resizable().interpolation(.high).aspectRatio(contentMode: .fill).allowsHitTesting(false)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .blur(radius: stacked ? FlayerMetrics.homeHeroStackedBlur : 0)
                        .clipped()
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                    if stacked { Color.black.opacity(FlayerMetrics.homeHeroStackedDim) }
                }
                if let image = art.image, Self.showsArtwork(heroWidth: proxy.size.width, stripShown: stripShown) {
                    let width = proxy.size.width * FlayerMetrics.homeHeroArtShare
                    Image(nsImage: image)
                        .resizable().interpolation(.high).aspectRatio(contentMode: .fill).allowsHitTesting(false)
                        .frame(width: width, height: proxy.size.height, alignment: .top)
                        .clipped()
                        .colorMultiply(Color(white: HomeBackdrop.artExposure(forGain: art.exposure)))
                        .mask(Self.artworkFade)
                        .opacity(FlayerMetrics.homeHeroArtOpacity)
                        .offset(x: proxy.size.width - width)
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                }
                FlayerPalette.OnImage.heroScrim
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .clipped()
    }
}

/// A poster on imagery: cropped to 2:3, rounded, with a hairline, an optional shadow and an inset progress bar.
struct HomePosterFace: View {
    @Environment(\.flayerReduceMotion) private var reduceMotion
    let image: NSImage?
    let width: CGFloat
    let progress: Double?
    let finished: Bool
    let shadow: FlayerShadow?

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous) }

    var body: some View {
        ZStack {
            Rectangle().fill(FlayerPalette.OnImage.secondaryFill)
                .overlay {
                    if image == nil { Image(systemName: "film").font(.flayerGlyph(FlayerMetrics.posterPlaceholderGlyph)).foregroundStyle(FlayerPalette.OnImage.textSecondary) }
                }
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .frame(width: width, height: width / FlayerMetrics.posterAspect)
        .overlay { FlayerPosterProgress(progress: finished ? nil : progress) }
        .clipShape(shape)
        // The ground grows with a picture of another shape: only what is seen takes clicks.
        .contentShape(shape)
        .overlay(shape.strokeBorder(FlayerPalette.OnImage.secondaryStroke, lineWidth: FlayerMetrics.outlineWidth))
        .flayerShadow(shadow ?? FlayerShadow(opacity: 0, radius: 0, y: 0))
    }
}

/// The standalone hero/detail progress bar: white over a translucent track.
struct HomeProgressBar: View {
    let progress: Double
    let width: CGFloat?

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Rectangle().fill(FlayerPalette.OnImage.progressTrack)
                Rectangle().fill(FlayerPalette.OnImage.text).frame(width: proxy.size.width * min(max(progress, 0), 1))
            }
            .clipShape(RoundedRectangle(cornerRadius: FlayerMetrics.homeHeroBarHeight / 2, style: .continuous))
        }
        .frame(width: width, height: FlayerMetrics.homeHeroBarHeight)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .accessibilityHidden(true)
    }
}
