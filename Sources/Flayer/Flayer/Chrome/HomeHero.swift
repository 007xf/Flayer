import SwiftUI

/// The 继续观看 banner: the most recent unfinished title with its poster, the time left and two buttons, and (in a wide content
/// column) the next unfinished titles as a strip of small posters. Dark-locked like everything on imagery: the poster is the
/// ground, blurred and darkened, under a left-to-right scrim, so that its text reads over any poster.
struct HomeHero: View {
    let title: HomeTitle
    let art: HomeArt
    let continueWatching: [HomeTitle]
    let showsStrip: Bool
    /// How many posters the strip shows when it is shown (`HomeLayout.stripCount`).
    var stripCount = FlayerMetrics.homeHeroNextCount
    let stacked: Bool
    let home: FlayerHomeService
    let perform: (HomeTitleAction, HomeTitle) -> Void
    /// The hero's poster opens the title's page on a click and plays on a double-click.
    var openDetail: (HomeTitle, _ byClick: Bool) -> Void = { _, _ in }
    /// The page of this title was just left by going back: the poster takes keyboard focus once (set only when the wall has no tile for it).
    var restoreFocusKey: String?

    @StateObject private var clicks = HomePosterClicks()
    @FocusState private var posterFocused: Bool

    var body: some View {
        clicks.openDetail = { openDetail(title, $0) }
        clicks.play = { perform(.play, title) }
        return Group {
            if stacked {
                VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                    poster(width: FlayerMetrics.homeHeroPosterStacked)
                    texts
                }
                .padding(FlayerMetrics.homeHeroPadding - FlayerSpace.sm)
                .frame(maxWidth: .infinity, minHeight: FlayerMetrics.homeHeroHeight, alignment: .leading)
            } else {
                HStack(spacing: FlayerMetrics.homeHeroGap) {
                    poster(width: FlayerMetrics.homeHeroPoster)
                    texts
                    if showsStrip && !continueWatching.isEmpty { strip }
                }
                .padding(.horizontal, FlayerMetrics.homeHeroPadding)
                .frame(maxWidth: .infinity)
                .frame(height: FlayerMetrics.homeHeroHeight)
            }
        }
        .background(HomeHeroGround(art: art, stripShown: !stacked && showsStrip && !continueWatching.isEmpty, stacked: stacked))
        .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.hero, style: .continuous))
        .flayerFamilyRoot(.onVideo)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(FL("继续观看") + ", " + title.displayTitle + (title.metaLine.isEmpty ? "" : ", " + title.metaLine))
    }

    // MARK: Pieces

    private func poster(width: CGFloat) -> some View {
        Button { clicks.resolver.press(clickCount: HomePosterClickResolver.clickCount(of: NSApp.currentEvent)) } label: {
            HomePosterFace(image: art.image, width: width, progress: nil, finished: false, shadow: .heroPoster)
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.sm))).focusEffectDisabled()
        .focused($posterFocused)
        .task { if let key = restoreFocusKey, key == title.key { posterFocused = true } }
        .onKeyPress(keys: [.return], phases: .down) { press in
            if press.modifiers.contains(.command) { clicks.resolver.playNow() } else { clicks.resolver.openNow() }
            return .handled
        }
        .accessibilityLabel(title.displayTitle)
        .accessibilityActions { Button(FL("继续播放")) { clicks.resolver.playNow() } }
        .contextMenu {
            HomeTitleMenu(groups: art.menuGroups(for: title, home: home)) { perform($0, title) }
        }
    }

    private var texts: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.gap) {
            Text(FL("继续观看")).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.OnImage.textSecondary)
            Text(title.displayTitle).flayerFont(.heroTitle).foregroundStyle(FlayerPalette.OnImage.text).lineLimit(stacked ? 2 : 1)
                .help(title.displayTitle)
            if !title.metaLine.isEmpty {
                Text(title.metaLine).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.OnImage.textSecondary).lineLimit(1)
            }
            HomeProgressBar(progress: title.progress, width: stacked ? nil : FlayerMetrics.homeHeroBarWidth)
                .padding(.top, FlayerSpace.gap).padding(.bottom, FlayerSpace.control)
            HomeHeroButtons {
                FlayerCapsuleButton(title: FL("继续播放"), symbol: "play.fill", style: .onImagePrimary) { perform(.play, title) }
            } second: {
                FlayerCapsuleButton(title: FL("从头播放"), style: .onImageSecondary) { perform(.playFromStart, title) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 接着看: the other unfinished titles as posters with their progress bars; a click opens the page, as on the wall.
    private var strip: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            Text(FL("接着看")).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.OnImage.textSecondary)
            HStack(spacing: FlayerMetrics.homeHeroNextGap) {
                ForEach(continueWatching.prefix(stripCount)) { next in
                    HomeStripPoster(title: next, home: home, perform: perform, openDetail: openDetail)
                }
            }
        }
        .fixedSize()
    }
}

/// One poster of the 接着看 strip. It follows the wall tile's click rule (`HomePosterRule`): a click opens the title's page and arms
/// the double-click, a double-click and ⌘Return play, Return opens. Every title in the strip has a page.
struct HomeStripPoster: View {
    let title: HomeTitle
    let home: FlayerHomeService
    let perform: (HomeTitleAction, HomeTitle) -> Void
    let openDetail: (HomeTitle, _ byClick: Bool) -> Void

    @StateObject private var clicks = HomePosterClicks()

    /// Return opens the page, ⌘Return plays (the wall tile's keys, `HomePosterRule`).
    static func pressReturn(command: Bool, on resolver: HomePosterClickResolver) {
        if HomePosterRule.outcome(on: .stripPoster, command ? .commandReturn : .returnKey) == .play { resolver.playNow() } else { resolver.openNow() }
    }

    var body: some View {
        clicks.openDetail = { openDetail(title, $0) }
        clicks.play = { perform(.play, title) }
        return HomeArtLoader(title: title, home: home) { art in
            Button { clicks.resolver.press(clickCount: HomePosterClickResolver.clickCount(of: NSApp.currentEvent)) } label: {
                VStack(alignment: .center, spacing: FlayerSpace.xs) {
                    HomePosterFace(image: art.image, width: FlayerMetrics.homeHeroNextPoster, progress: title.progress, finished: false, shadow: nil)
                    // The strip's posters have no tile caption of their own: a generated poster carries no text, so the
                    // title goes under it, one line, in the hero's secondary white.
                    Text(title.displayTitle).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.OnImage.textSecondary)
                        .lineLimit(1).truncationMode(.tail).multilineTextAlignment(.center)
                        .frame(width: FlayerMetrics.homeHeroNextPoster, alignment: .center)
                }
            }
            .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.sm))).focusEffectDisabled()
            .help(title.displayTitle)
            .onKeyPress(keys: [.return], phases: .down) { press in
                Self.pressReturn(command: press.modifiers.contains(.command), on: clicks.resolver)
                return .handled
            }
            .accessibilityLabel(title.displayTitle)
            .accessibilityValue(FlayerPosterTile.spokenValue(caption: title.captionText, progress: title.progress, isFinished: false))
            .accessibilityActions { Button(FL("继续播放")) { clicks.resolver.playNow() } }
            .contextMenu {
                HomeTitleMenu(groups: art.menuGroups(for: title, home: home)) { perform($0, title) }
            }
        }
    }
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
                        .resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .blur(radius: stacked ? FlayerMetrics.homeHeroStackedBlur : 0)
                        .clipped()
                        .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
                    if stacked { Color.black.opacity(FlayerMetrics.homeHeroStackedDim) }
                }
                if let image = art.image, Self.showsArtwork(heroWidth: proxy.size.width, stripShown: stripShown) {
                    let width = proxy.size.width * FlayerMetrics.homeHeroArtShare
                    Image(nsImage: image)
                        .resizable().interpolation(.high).aspectRatio(contentMode: .fill)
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

/// A poster on imagery: cropped to 2:3, rounded, with a hairline, an optional shadow and the progress bar on its bottom edge.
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
                .overlay(Image(systemName: "film").font(.flayerGlyph(FlayerMetrics.posterPlaceholderGlyph)).foregroundStyle(FlayerPalette.OnImage.textSecondary))
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .frame(width: width, height: width / FlayerMetrics.posterAspect)
        .clipShape(shape)
        .overlay(alignment: .bottom) {
            if let progress, progress > 0, !finished {
                HomeProgressBar(progress: progress, width: nil, track: FlayerPalette.OnVideo.posterProgressTrack, fill: FlayerPalette.OnVideo.played,
                                height: FlayerMetrics.posterProgressHeight, rounded: false)
            }
        }
        .overlay(shape.strokeBorder(FlayerPalette.OnImage.secondaryStroke, lineWidth: FlayerMetrics.outlineWidth))
        .flayerShadow(shadow ?? FlayerShadow(opacity: 0, radius: 0, y: 0))
    }
}

/// A thin progress bar: white over a translucent track by default (the hero), or the colours of a poster's bottom edge.
struct HomeProgressBar: View {
    let progress: Double
    let width: CGFloat?
    var track: Color = FlayerPalette.OnImage.progressTrack
    var fill: Color = FlayerPalette.OnImage.text
    var height: CGFloat = FlayerMetrics.homeHeroBarHeight
    var rounded = true

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Rectangle().fill(track)
                Rectangle().fill(fill).frame(width: proxy.size.width * min(max(progress, 0), 1))
            }
            .clipShape(RoundedRectangle(cornerRadius: rounded ? height / 2 : 0, style: .continuous))
        }
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .accessibilityHidden(true)
    }
}
