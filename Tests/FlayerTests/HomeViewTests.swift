import AppKit
import SwiftUI
import Testing
@testable import Flayer

@Suite("Home screen layout and parts")
struct HomeViewTests {
    // MARK: Layout arithmetic

    @Test func theDefaultWindowGivesSixColumnsOfTilesWithinTheDesignRange() {
        let frame = HomeLayout.frame(windowWidth: 1180)
        #expect(frame.sidebarVisible && frame.contentWidth == 964 && frame.innerWidth == 900)
        #expect(frame.columns == 6)
        #expect(frame.tileWidth >= 132 && frame.tileWidth <= 168)
        #expect(frame.showsContinueStrip && !frame.heroStacked)
    }

    @Test func narrowWidthsHideTheSidebarDropTheStripAndStackTheHero() {
        let w700 = HomeLayout.frame(windowWidth: 700)
        #expect(!w700.sidebarVisible && w700.compactTopRow && !w700.showsContinueStrip && !w700.heroStacked && w700.columns >= 2)
        let w520 = HomeLayout.frame(windowWidth: 520)
        #expect(!w520.sidebarVisible && w520.heroStacked && w520.columns >= 2)
        // The sidebar shows from the width at which the content beside it is 760 pt.
        #expect(!HomeLayout.frame(windowWidth: 975).sidebarVisible)
        #expect(HomeLayout.frame(windowWidth: 976).sidebarVisible)
        // The strip needs a content column of 860.
        #expect(!HomeLayout.frame(windowWidth: 1075).showsContinueStrip)
        #expect(HomeLayout.frame(windowWidth: 1076).showsContinueStrip)
    }

    @Test func tilesNeverGetNarrowerThanTheMinimumOrWiderThanTheMaximumUnlessTwoColumnsForceIt() {
        for width in stride(from: 520.0, through: 3000.0, by: 37.0) {
            let frame = HomeLayout.frame(windowWidth: CGFloat(width))
            #expect(frame.columns >= 2)
            #expect(frame.tileWidth <= 168)
            if frame.columns > 2 { #expect(frame.tileWidth >= 132 - 0.001, "width \(width)") }
        }
    }

    @Test func arrowKeysMoveByTileAndByRowAndStopAtTheEdges() {
        // 7 tiles in 3 columns: rows 0-2, 3-5, 6.
        func go(_ index: Int, _ direction: HomeLayout.Direction) -> Int? { HomeLayout.neighbor(of: index, count: 7, columns: 3, direction: direction) }
        #expect(go(0, .right) == 1 && go(1, .left) == 0 && go(0, .left) == nil)
        #expect(go(1, .down) == 4 && go(4, .up) == 1 && go(1, .up) == nil)
        #expect(go(4, .down) == 6, "down from a short last row lands on the last tile")
        #expect(go(6, .down) == nil && go(6, .right) == nil && go(5, .right) == 6)
        #expect(HomeLayout.neighbor(of: 0, count: 0, columns: 3, direction: .down) == nil)
    }

    // MARK: Home control edges

    /// Read layout coordinates in a hosting view, without opening a window or waiting for a display pass.
    private struct EdgeProbe: NSViewRepresentable {
        let marker: NSView
        func makeNSView(context: Context) -> NSView { marker }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    @MainActor private func frames<V: View>(_ view: V, width: CGFloat, markers: [NSView]) -> [CGRect] {
        let root = view.frame(width: width, height: 120).flayerTextScaleRoot().flayerHostedRoot()
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(x: 0, y: 0, width: width, height: 120)
        host.layoutSubtreeIfNeeded()
        return markers.map { marker in
            #expect(marker.isDescendant(of: host))
            return marker.convert(marker.bounds, to: host)
        }
    }

    @MainActor @Test func stackedHeroButtonsWithDifferentWidthsShareTheirLeadingEdge() {
        let first = NSView(), second = NSView()
        let buttons = HomeHeroButtons {
            Color.clear.frame(width: 92, height: 40).background(EdgeProbe(marker: first))
        } second: {
            Color.clear.frame(width: 184, height: 40).background(EdgeProbe(marker: second))
        }
        let positions = frames(buttons, width: 220, markers: [first, second])
        #expect(abs(positions[0].midY - positions[1].midY) >= 40)
        #expect(abs(positions[0].minX - positions[1].minX) <= 0.5)
    }

    /// With more followed series than rows the heading itself is the way to all of them.
    @MainActor @Test func theHeadingOfTheFollowedSeriesOpensAllOfThemWhenThereAreMoreThanRows() {
        var opened = 0
        let many = HomeFollowUpdatesSection(data: FlayerRenderSurfaces.shellHomeFollowRows(count: 5), actions: .init(showAll: { opened += 1 }))
        #expect(many.header.count == FL("全部 \(5) 部"))
        many.header.more?()
        #expect(opened == 1)
        let few = HomeFollowUpdatesSection(data: FlayerRenderSurfaces.shellHomeFollowRows(count: 2))
        #expect(few.header.count == nil && few.header.more == nil)
    }

    // MARK: The film of the first screen

    @MainActor @Test func theChosenStillStaysUntilSomethingElseIsPlayed() {
        let keys = ["a", "b", "c"]
        #expect(HomeSelection.current(nil, in: keys) == "a" && HomeSelection.current(nil, in: []) == nil)
        let chosen = HomeSelection(key: "b", newest: "a")
        #expect(HomeSelection.current(chosen, in: keys) == "b")
        #expect(HomeSelection.current(chosen, in: ["b", "a", "c"]) == "b", "it was played: it leads the row and is still the current one")
        #expect(HomeSelection.current(chosen, in: ["c", "a", "b"]) == "c", "another film was played since")
        #expect(HomeSelection.current(chosen, in: ["a", "c"]) == "a", "it was watched to the end and left the row")
    }

    @MainActor @Test func theFirstScreenIsAboutTheCurrentStillOrTheFilmWatchedLast() {
        let open = HomeFixtures.title("Night Shift S02E05.mkv", position: 1500), done = HomeFixtures.title("Harbor Lights (2021).mkv", watched: true)
        #expect(HomeHero.playTitle(open) == FL("继续播放") && HomeHero.playTitle(done) == FL("重新播放"))
        let finished = HomeModel(hero: nil, continueWatching: [], wall: [done], allTitles: [done])
        #expect(HomeView.stills(finished).isEmpty && HomeView.current(finished, selection: nil) == done)
        var next = open
        next.key = "next"
        let model = HomeModel(hero: open, continueWatching: [next], wall: [next, done], allTitles: [open, next, done])
        #expect(HomeView.stills(model).map(\.key) == [open.key, "next"])
        #expect(HomeView.current(model, selection: HomeSelection(key: "next", newest: open.key))?.key == "next")
        #expect(open.metaLine.hasPrefix(open.factsLine) && !open.factsLine.contains(open.remainingText ?? "?"))
        #expect(HomeView.current(.empty, selection: nil) == nil)
    }

    @Test func theGroundGoesOutOfFocusAfterEightyPoints() {
        #expect(!HomeLayout.isSoft(offset: -20) && !HomeLayout.isSoft(offset: 80) && HomeLayout.isSoft(offset: 81))
    }

    // MARK: Title menu

    @Test func theMenuLeavesOutWhatDoesNotApply() {
        let unfinished = HomeFixtures.title("Night Shift S02E05.mkv", position: 1500)
        let finished = HomeFixtures.title("Harbor Lights (2021).mkv", watched: true)
        let all = HomeTitleAction.groups(for: unfinished, isLocked: true).flatMap { $0 }
        #expect(all == [.play, .playFromStart, .matchPoster, .chooseImage, .restoreAutomatic, .reveal, .remove])
        let plain = HomeTitleAction.groups(for: finished, isLocked: false).flatMap { $0 }
        #expect(plain == [.play, .matchPoster, .chooseImage, .reveal, .remove], "no 从头播放 without something to resume, no restore without a chosen poster")
        var remote = finished
        remote.canReveal = false
        #expect(!HomeTitleAction.groups(for: remote, isLocked: false).flatMap { $0 }.contains(.reveal))
    }

    // MARK: Open actions

    @Test func theOpenActionsHaveCardsForTheFirstThree() {
        #expect(HomeOpenAction.allCases.map(\.rawValue) == ["open", "url", "live", "nas"])
        #expect(HomeOpenAction.cards.allSatisfy { $0.card != nil } && HomeOpenAction.nas.card == nil)
        // Labels that open a panel or a sheet end with the ellipsis character, never three full stops.
        for action in HomeOpenAction.allCases { #expect(!action.title.hasSuffix("...")) }
    }

    // MARK: Hero contrast

    private func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    private typealias RGB = (r: Double, g: Double, b: Double)
    private func luminance(_ c: RGB) -> Double { 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b) }

    /// The scrim's black, as a fraction, at a position across the hero (the stops are written out here on purpose: the design-system test
    /// pins the token to the same four).
    private func scrim(_ x: Double) -> Double {
        let stops: [(Double, Double)] = [(0, 0.72), (0.45, 0.52), (0.72, 0.30), (1, 0.56)]
        for i in 1..<stops.count where x <= stops[i].0 {
            let t = (x - stops[i - 1].0) / (stops[i].0 - stops[i - 1].0)
            return stops[i - 1].1 + t * (stops[i].1 - stops[i - 1].1)
        }
        return stops.last!.1
    }

    /// What the hero looks like behind the text at `x` (0...1 across its width) for a plain poster of one colour: the graded blurred
    /// poster on black, the sharp artwork over it where it is drawn (at its opacity, faded in from clear, pulled down by the same gain
    /// when the poster is bright), then the scrim.
    private func ground(poster c: RGB, at x: Double, withArtwork: Bool) -> RGB {
        let gain = HomeBackdrop.gain(forMean: HomeBackdrop.luma(c.r, c.g, c.b))
        var g = HomeBackdrop.grade(c.r, c.g, c.b, gain: gain)
        if withArtwork {
            let share = FlayerMetrics.homeHeroArtShare
            let across = min(max((x - (1 - share)) / share / FlayerMetrics.homeHeroArtFadeEnd, 0), 1)
            let alpha = across * FlayerMetrics.homeHeroArtOpacity
            let exposure = HomeBackdrop.artExposure(forGain: gain)
            g = (g.0 * (1 - alpha) + c.r * exposure * alpha, g.1 * (1 - alpha) + c.g * exposure * alpha, g.2 * (1 - alpha) + c.b * exposure * alpha)
        }
        let keep = 1 - scrim(x)
        return (g.0 * keep, g.1 * keep, g.2 * keep)
    }

    /// White text (and white at 72 %, the meta line and the eyebrow) over a pure white poster and over a saturated bright one (pure
    /// yellow), through the whole ground: black, the graded blurred poster, the sharp artwork where it is drawn, the scrim. Checked
    /// from the left edge to 70 % of the width (where the text column ends in the default window) without the artwork, and to 90 % with
    /// it (the narrowest hero that draws it has its buttons that far right).
    @Test func heroTextKeepsFourAndAHalfToOneOverBrightPosters() {
        let posters: [(String, RGB)] = [("white", (1, 1, 1)), ("yellow", (1, 1, 0)), ("cyan", (0, 1, 1)), ("light grey", (0.9, 0.9, 0.9))]
        for (name, poster) in posters {
            for withArtwork in [false, true] {
                for x in stride(from: 0.0, through: withArtwork ? 0.9 : 0.7, by: 0.025) {
                    let bg = ground(poster: poster, at: x, withArtwork: withArtwork)
                    for alpha in [1.0, FlayerPalette.OnImage.heroTextSecondaryOpacity] {
                        let text: RGB = (alpha + (1 - alpha) * bg.r, alpha + (1 - alpha) * bg.g, alpha + (1 - alpha) * bg.b)
                        let ratio = (luminance(text) + 0.05) / (luminance(bg) + 0.05)
                        #expect(ratio >= 4.5, "\(name) art \(withArtwork) x \(x) alpha \(alpha) ratio \(ratio)")
                    }
                }
            }
        }
    }

    @Test func theBackdropIsGradedToTheTargetLuminanceWithinTheClamp() throws {
        let range = FlayerMetrics.homeBackdropGainRange
        #expect(HomeBackdrop.gain(forMean: 1) == range.lowerBound && HomeBackdrop.gain(forMean: 0.01) == range.upperBound)
        let mid = HomeBackdrop.gain(forMean: 0.19)
        #expect(abs(mid - FlayerMetrics.homeBackdropTargetLuminance / 0.19) < 1e-9 && range.contains(mid))
        // A dark poster is lifted to near the target, a white one is pulled down, a saturated colour gets more saturated.
        func prepared(_ color: NSColor) throws -> (mean: Double, gain: Double) {
            let source = NSImage(size: NSSize(width: 324, height: 486), flipped: false) { rect in color.setFill(); rect.fill(); return true }
            let result = try #require(HomeBackdrop.prepare(from: source))
            let cg = try #require(result.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            var pixel = [UInt8](repeating: 0, count: 4)
            let context = try #require(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(cg, in: CGRect(x: -5, y: -5, width: cg.width, height: cg.height))
            return (HomeBackdrop.luma(Double(pixel[0]) / 255, Double(pixel[1]) / 255, Double(pixel[2]) / 255), result.gain)
        }
        let dark = try prepared(NSColor(srgbRed: 0.10, green: 0.14, blue: 0.22, alpha: 1))
        #expect(dark.gain > 1.5 && abs(dark.mean - FlayerMetrics.homeBackdropTargetLuminance) < 0.08, "dark gain \(dark.gain) mean \(dark.mean)")
        let white = try prepared(.white)
        #expect(white.gain == range.lowerBound && abs(white.mean - 0.5) < 0.02, "white mean \(white.mean)")
        let red = try prepared(NSColor(srgbRed: 0.5, green: 0.2, blue: 0.2, alpha: 1))
        #expect(red.mean > 0.2, "graded red luma \(red.mean)")
        #expect(HomeBackdrop.artExposure(forGain: 2.2) == 1 && HomeBackdrop.artExposure(forGain: 0.5) == 0.5, "the sharp artwork is never brightened")
    }

    @Test func theHeroDrawsItsArtworkOnlyWithoutTheStripAndWideEnough() {
        #expect(HomeHeroGround.showsArtwork(heroWidth: 860, stripShown: false))
        #expect(!HomeHeroGround.showsArtwork(heroWidth: 859, stripShown: false))
        #expect(!HomeHeroGround.showsArtwork(heroWidth: 900, stripShown: true))
    }

    @Test func theStripShowsAsManyPostersAsFit() {
        #expect(HomeLayout.stripCount(contentWidth: 859) == 0)
        #expect(HomeLayout.stripCount(contentWidth: 860) == 3 && HomeLayout.stripCount(contentWidth: 999) == 3)
        #expect(HomeLayout.stripCount(contentWidth: 1000) == 4 && HomeLayout.stripCount(contentWidth: 1139) == 4)
        #expect(HomeLayout.stripCount(contentWidth: 1140) == 5 && HomeLayout.stripCount(contentWidth: 2000) == 5)
        #expect(HomeLayout.frame(windowWidth: 1076).stripCount == 3 && HomeLayout.frame(windowWidth: 1216).stripCount == 4 && HomeLayout.frame(windowWidth: 1356).stripCount == 5)
        #expect(HomeLayout.frame(windowWidth: 700).stripCount == 0)
    }

    @Test func theScrollOffsetMapsToTheScrolledFlag() {
        #expect(!HomeLayout.isScrolled(contentOffsetY: 0))
        #expect(!HomeLayout.isScrolled(contentOffsetY: 1), "exactly the threshold is not scrolled")
        #expect(HomeLayout.isScrolled(contentOffsetY: 1.5))
        #expect(!HomeLayout.isScrolled(contentOffsetY: -12), "rubber-banding above the top is not scrolled")
        #expect(!HomeLayout.isScrolled(contentOffsetY: -52, topInset: 52), "at rest under a top inset the offset starts at minus the inset")
        #expect(HomeLayout.isScrolled(contentOffsetY: -40, topInset: 52))
    }

    // MARK: Backdrop

    @Test func theBackdropIsATinyCopyWithTheSameShape() throws {
        let source = NSImage(size: NSSize(width: 324, height: 486), flipped: false) { rect in NSColor.red.setFill(); rect.fill(); return true }
        let small = try #require(HomeBackdrop.make(from: source))
        #expect(small.size.width == CGFloat(FlayerMetrics.homeBackdropPixels))
        #expect(abs(small.size.height / small.size.width - 1.5) < 0.05)
    }

    /// A poster that is half black and half white gives a backdrop with no step: neighbouring pixels differ by at most a tenth of the
    /// range, where a plain downscale (the 36-pixel stretch it replaced) puts the whole step between two pixels.
    @Test func theBackdropHasNoVisibleStepAcrossAHardEdge() throws {
        let source = NSImage(size: NSSize(width: 324, height: 486), flipped: false) { rect in
            NSColor.black.setFill(); rect.fill()
            NSColor.white.setFill(); NSRect(x: rect.midX, y: 0, width: rect.width / 2, height: rect.height).fill()
            return true
        }
        let small = try #require(HomeBackdrop.make(from: source))
        let cg = try #require(small.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(cg.width == FlayerMetrics.homeBackdropPixels)
        var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let context = try #require(CGContext(data: &bytes, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        let row = cg.height / 2
        var biggest = 0.0
        for x in 1..<cg.width {
            biggest = max(biggest, abs(Double(bytes[(row * cg.width + x) * 4]) - Double(bytes[(row * cg.width + x - 1) * 4])) / 255)
        }
        #expect(biggest < 0.12, "largest step between neighbouring pixels \(biggest)")
        #expect(biggest > 0.01, "the edge is still there, only soft")
    }

    // MARK: Match dialog model

    @MainActor private func backend(state: ArtworkCandidateState, candidates: [ArtworkSearchCandidate] = [], failed: [ArtworkService] = [],
                                    choose: Result<Void, HomeActionError> = .success(())) -> HomeMatchModel.Backend {
        HomeMatchModel.Backend(search: { _, _, _ in ArtworkCandidateSearch(state: state, candidates: candidates, failedServices: failed) },
                               poster: { _ in nil }, choose: { _ in choose }, turnOnMatching: {})
    }

    @MainActor private func candidate() -> ArtworkSearchCandidate {
        ArtworkSearchCandidate(service: .tvmaze, providerID: "1", title: "Night Shift", year: 2021, kind: .series, posterURL: URL(string: "https://example.invalid/p")!)
    }

    @MainActor @Test func theMatchModelReachesEachState() async {
        let title = HomeFixtures.title("Night Shift S02E05.mkv", position: 1500)
        let found = HomeMatchModel(title: title, backend: backend(state: .searched, candidates: [candidate()]))
        #expect(found.phase == .idle && found.titleText == title.displayTitle && found.kind == .series)
        await found.search()
        #expect(found.phase == .results && found.candidates.count == 1)
        let none = HomeMatchModel(title: title, backend: backend(state: .searched))
        await none.search()
        #expect(none.phase == .empty)
        let off = HomeMatchModel(title: title, backend: backend(state: .matchingOff))
        await off.search()
        #expect(off.phase == .matchingOff && off.candidates.isEmpty)
        let down = HomeMatchModel(title: title, backend: backend(state: .searched, failed: [.tmdb]))
        await down.search()
        #expect(down.phase == .failed)
        let history = HomeMatchModel(title: title, backend: backend(state: .historyOff))
        await history.search()
        #expect(history.phase == .historyOff && history.candidates.isEmpty)
        let nothing = HomeMatchModel(title: title, backend: backend(state: .noServices))
        await nothing.search()
        #expect(nothing.phase == .noServices)
    }

    @MainActor @Test func aSearchNeedsATitleAndAFailedChoiceSaysWhy() async {
        let title = HomeFixtures.title("Night Shift S02E05.mkv", position: 1500)
        let model = HomeMatchModel(title: title, backend: backend(state: .searched, candidates: [candidate()], choose: .failure(.noPicture)))
        model.titleText = "   "
        #expect(!model.canSearch)
        await model.search()
        #expect(model.phase == .idle)
        model.titleText = "Night Shift"
        await model.search()
        let ok = await model.choose(candidate())
        #expect(!ok && model.errorText == HomeActionError.noPicture.message && model.choosingID == nil)
    }

    // MARK: Wall grid row alignment

    @MainActor
    @Test func mixedCardsInARowAlignTheirPicturesAndTitlesAtTheTop() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-WallAlign-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let preferences = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        let home = FlayerHomeService(library: library, preferences: preferences, online: nil, builder: HomeFixtures.builder, isPassive: true)

        let titles = HomeFixtures.model([
            HomeFixtures.row(1, "Night Shift E01.mkv", daysAgo: 1, duration: 2700, position: 1200),
            HomeFixtures.row(2, "Alpine Aerial Clip.mkv", daysAgo: 2, duration: 1820, position: 640),
            HomeFixtures.row(3, "Unmatched Recording.mkv", daysAgo: 3, duration: 1560),
            HomeFixtures.row(4, "Platform Seven (2020).mkv", daysAgo: 4, duration: 7200, watched: true),
        ]).allTitles
        #expect(titles.count == 4)
        #expect(!titles[0].captionText.isEmpty && titles[1].captionText.isEmpty && titles[2].captionText.isEmpty && !titles[3].captionText.isEmpty)

        // Poster (2:3), landscape frame picture (16:9), placeholder (nil), poster (2:3).
        home.posters.seed(FlayerRenderImages.poster(seed: 1, size: NSSize(width: 324, height: 486)), forKey: titles[0].key)
        home.posters.seed(FlayerRenderImages.poster(seed: 2, size: NSSize(width: 480, height: 270), playMark: false), forKey: titles[1].key)
        home.posters.seed(FlayerRenderImages.poster(seed: 4, size: NSSize(width: 324, height: 486)), forKey: titles[3].key)

        final class Box {
            var pictures: [String: CGRect] = [:]
            var titles: [String: CGRect] = [:]
            var cells: [String: CGRect] = [:]
        }
        let box = Box()
        let grid = HomeWallGrid(titles: titles, columns: 4, tileWidth: 140, home: home, perform: { _, _ in })
            .environment(\.flayerReportPosterFrames, true)
            .onPreferenceChange(FlayerPosterPictureFrameKey.self) { box.pictures = $0 }
            .onPreferenceChange(FlayerPosterTitleFrameKey.self) { box.titles = $0 }
            .onPreferenceChange(FlayerPosterCellFrameKey.self) { box.cells = $0 }
            .padding(FlayerMetrics.homeMargin)
            .frame(width: 720, height: 420, alignment: .topLeading)
            .flayerTextScaleRoot()
            .flayerHostedRoot()

        let host = NSHostingView(rootView: AnyView(grid))
        host.frame = NSRect(x: 0, y: 0, width: 720, height: 420)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        window.contentView = nil
        window.close()

        let names = titles.map(\.displayTitle)
        for name in names {
            #expect(box.pictures[name] != nil, "missing picture frame for \(name)")
            #expect(box.titles[name] != nil, "missing title frame for \(name)")
            #expect(box.cells[name] != nil, "missing cell frame for \(name)")
        }
        let firstPic = try #require(box.pictures[names[0]])
        let firstTitle = try #require(box.titles[names[0]])
        let twoLineCell = try #require(box.cells[names[0]])
        let oneLineCell = try #require(box.cells[names[1]])
        #expect(twoLineCell.height > oneLineCell.height + 5,
                "mixed row genuinely mixes 2-line (\(twoLineCell.height)) and 1-line (\(oneLineCell.height)) tiles")

        for name in names {
            let pic = try #require(box.pictures[name])
            let titleRect = try #require(box.titles[name])
            #expect(abs(pic.minY - firstPic.minY) < 0.5,
                    "\(name) picture top \(pic.minY) != \(names[0]) \(firstPic.minY)")
            #expect(abs(pic.height - firstPic.height) < 0.5 && abs(pic.width - firstPic.width) < 0.5,
                    "\(name) picture size \(pic.size) != \(firstPic.size)")
            #expect(abs(titleRect.minY - firstTitle.minY) < 0.5,
                    "\(name) title top \(titleRect.minY) != \(names[0]) \(firstTitle.minY)")
        }
    }
}
