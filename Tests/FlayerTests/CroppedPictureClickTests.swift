import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// A picture that fills and is cropped is larger than what is seen of it. `clipped()` and `clipShape(_:)` cut only the drawing: the
/// part outside the frame kept taking clicks, so a banner with a poster made the header and the notice above it dead (the cinema
/// page of 0.8.0 build 13). Every click here is a mouse-down and a mouse-up through a window, with a press time in between.
@Suite("Cropped pictures take no clicks outside their frame", .serialized)
@MainActor struct CroppedPictureClickTests {
    enum Picture: CaseIterable, CustomTestStringConvertible {
        case none, portrait, landscape

        var testDescription: String { "\(self)" }

        var image: NSImage? {
            switch self {
            case .none: nil
            case .portrait: Self.make(200, 300)
            case .landscape: Self.make(320, 180)
            }
        }

        static func make(_ width: CGFloat, _ height: CGFloat) -> NSImage {
            NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
                NSColor(red: 0.9, green: 0.7, blue: 0.4, alpha: 1).setFill()
                rect.fill()
                return true
            }
        }
    }

    /// A window far outside the screens: SwiftUI answers a posted click only in a window that has been ordered in. On the main actor, as a
    /// nested type does not take that over: the waiting loop laid the window out on another thread, and AppKit stopped the process at times.
    @MainActor private final class Stage {
        let window: NSWindow
        let host: NSHostingView<AnyView>
        private(set) var frames: [String: CGRect] = [:]

        init(size: CGSize, _ view: some View) {
            _ = NSApplication.shared
            window = FlayerWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            host = NSHostingView(rootView: AnyView(EmptyView()))
            host.frame = NSRect(origin: .zero, size: size)
            host.rootView = AnyView(view
                .environment(\.flayerLayoutProbe) { [weak self] key, rect in self?.frames[key] = rect }
                .frame(width: size.width, height: size.height).coordinateSpace(name: "flayerLayoutProbe")
                .environment(\.flayerTextScale, 1)
                .environment(\.flayerAccessibility, .init(reduceMotion: true, reduceTransparency: false, increaseContrast: false)))
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderBack(nil)
            host.layoutSubtreeIfNeeded()
        }

        func close() { window.orderOut(nil); window.contentView = nil; window.close() }

        /// Presses at a point given from the top left corner, holds the button as a hand does, and lets go.
        func click(_ point: CGPoint) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: point.x, y: host.bounds.height - point.y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                    clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
                window.sendEvent(event)
                if type == .leftMouseDown { try await Task.sleep(for: .milliseconds(40)) }
            }
            for _ in 0..<2 {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
                host.layoutSubtreeIfNeeded()
            }
        }

        /// The brightest channel of the pixel at a point given from the top left corner.
        func brightness(at point: CGPoint) throws -> CGFloat {
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / host.bounds.width
            let color = try #require(rep.colorAt(x: Int(point.x * scale), y: Int(point.y * scale))?.usingColorSpace(.deviceRGB))
            return max(color.redComponent, color.greenComponent, color.blueComponent)
        }

        /// The brightest channel of a picture that fills a page of this size, at a point given from the top left corner.
        static func brightness(of image: CGImage, at point: CGPoint, in size: CGSize) throws -> CGFloat {
            let rep = NSBitmapImageRep(cgImage: image)
            let color = try #require(rep.colorAt(x: Int(point.x / size.width * CGFloat(rep.pixelsWide)), y: Int(point.y / size.height * CGFloat(rep.pixelsHigh))))
            return max(color.redComponent, color.greenComponent, color.blueComponent)
        }

        /// Waits until the picture is drawn at a point that is black without it: a picture that never arrived would prove nothing.
        func waitForPicture(at point: CGPoint, over dark: CGFloat = 0.02) async throws -> Bool {
            try await eventually(.seconds(5)) { try brightness(at: point) > dark }
        }

        /// True as soon as the condition holds; false when it does not within the limit.
        func eventually(_ limit: Duration = .seconds(2), _ condition: () throws -> Bool) async throws -> Bool {
            let end = ContinuousClock.now + limit
            while try !condition() {
                guard ContinuousClock.now < end else { return false }
                try await Task.sleep(for: .milliseconds(10))
            }
            return true
        }
    }

    // MARK: The pages

    private func cinemaTitle(_ name: String) -> CinemaTitle {
        CinemaTitle(id: name, title: name, year: 2024, category: .movie,
                    entries: [CinemaEntry(id: name, sourceID: "s1", title: name, category: .movie)])
    }

    @Test("The cinema's header and notice answer clicks whatever picture the banner has", arguments: Picture.allCases, [false, true])
    func cinemaHeader(picture: Picture, scanning: Bool) async throws {
        for windowWidth in [CGFloat(1400), 900] {
            let layout = HomeLayout.frame(windowWidth: windowWidth)
            let item = cinemaTitle("晴空物语") // l10n-ignore
            var input = CinemaPageInput(hasLoadedOnce: true, lastNotice: FL("已添加到影院"),
                                        sources: [CinemaSource(kind: .localFolder, name: "A", path: "/a")], allTitles: [item], filteredTitles: [item],
                                        hero: [CinemaHeroItem(title: item)],
                                        shelves: [CinemaShelf(id: "movies", title: FL("电影"), titles: [item], kind: .movies)], scanningCount: scanning ? 1 : 0)
            input.isNarrow = windowWidth < 1000
            let data = CinemaPageData.make(input)
            var fixture = CinemaPageFixture(data: data)
            fixture.images[item.id] = picture.image
            var clicked: [String] = [], header: [String: CGRect] = [:]
            var actions = CinemaPageActions()
            actions.noticeAction = { _ in clicked.append("notice") }
            actions.setMode = { clicked.append($0.rawValue) }
            actions.toggleFullBrowse = { clicked.append("browse") }
            actions.manageSources = { clicked.append("sources") }
            actions.stopScan = { clicked.append("stop") }
            let size = CGSize(width: layout.contentWidth, height: 760)
            let stage = Stage(size: size, CinemaPageBody(
                data: data, layout: layout, draft: .constant(""), searchExpanded: Binding(get: { false }, set: { if $0 { clicked.append("search") } }), artwork: CinemaPageLive.artwork(of: fixture),
                actions: actions, headerMeasurement: { header[$0] = $1 })
                // Tinted system glass empties the whole picture of `cacheDisplay`; the stand-in does not.
                .environment(\.flayerSnapshot, FlayerSnapshotContext(standInGlass: true)))
            defer { stage.close() }
            let notice = try #require(stage.frames["flayer.notice.\(FL("知道了"))"])
            // The pictures of this page are its posters; the film's own picture is the ground of the window.
            let poster = try #require(stage.frames["cinema.shelf.movies." + item.id])
            if picture != .none {
                #expect(try await stage.waitForPicture(at: CGPoint(x: poster.midX, y: poster.minY + 40)), "\(windowWidth): the poster is on screen")
            }

            try await stage.click(CGPoint(x: notice.midX, y: notice.midY))
            var expected = ["notice"]
            #expect(header["more"] != nil && (header["searchIcon"] != nil) == input.isNarrow)
            if let search = header["searchIcon"] {
                try await stage.click(CGPoint(x: search.midX, y: search.midY))
                expected.append("search")
            }
            // What stood beside it is in the menu now, which blocks while it is open: its entries are run as it runs them.
            let entries = CinemaControls.menu(data, stopsScan: false, actions: actions).flatMap { $0 }
            for title in [FL("海报墙"), FL("全屏浏览"), FL("管理来源")] {
                let entry = try #require(entries.first { $0.title == title })
                entry.run?()
            }
            expected += [CinemaDisplayMode.posterWall.rawValue, "browse", "sources"]
            if scanning {
                let stop = try #require(header["stop"])
                try await stage.click(CGPoint(x: stop.maxX - 12, y: stop.midY))
                expected.append("stop")
            }
            #expect(try await stage.eventually { clicked == expected }, "window width \(windowWidth): \(clicked)")
        }
    }

    /// The cards stand in the order of `HomeView`: a failed open, the update notice, a finished download, then the banner.
    @Test("The notices above the home banner answer clicks whatever picture the banner has", arguments: Picture.allCases, [false, true])
    func homeNotices(picture: Picture, stacked: Bool) async throws {
        let fixture = try PlayerChromeFixture()
        defer { withExtendedLifetime(fixture) {} }
        let session = fixture.session
        var clicked: [String] = []
        let arrival = HandoffArrival(id: UUID(), name: "时轨之门", place: .local, folderName: "fixture", // l10n-ignore
                                     url: URL(fileURLWithPath: "/fixture/one"), size: 10, date: .distantPast)
        let title = try homeTitle()
        var other = title
        other.key = "other"
        let size = CGSize(width: stacked ? 520 : 1000, height: 900)
        let stage = Stage(size: size, VStack(alignment: .leading, spacing: FlayerMetrics.homeBlockGap) {
            ErrorCard(error: FlayerError(category: .network, message: "fixture"), session: session)
            HomeView.updateNotice(FlayerUpdateNotice(release: FlayerRenderSurfaces.fixtureRelease), open: { clicked.append("release") }, later: { clicked.append("later") })
            HandoffCloudCandidateNotice(prompt: HandoffCandidatePrompt(requestID: UUID(), resourceTitle: "晴空物语", candidates: [arrival]), // l10n-ignore
                                        actions: .init(reject: { clicked.append("reject") })).body
            HomeHero(title: title, home: session.home, perform: { action, _ in clicked.append("hero." + action.rawValue) }, openDetail: { _ in clicked.append("hero.page") })
                .flayerLayoutProbe("hero")
            HomeStills(titles: [title, other], currentKey: title.key, home: session.home, pictures: PictureShelf(picture.image),
                       choose: { clicked.append("choose." + $0.key) }, perform: { clicked.append($0.rawValue + "." + $1.key) }, openDetail: { _ in })
            Spacer(minLength: 0)
        })
        defer { stage.close() }
        #expect(stage.frames["hero"] != nil)
        let still = try #require(stage.frames["home.strip.poster." + title.key])
        if picture != .none {
            #expect(try await stage.waitForPicture(at: CGPoint(x: still.midX, y: still.minY + 40), over: 0.5), "the still is on screen")
        }
        for button in [FL("稍后"), FL("不是")] {
            let frame = try #require(stage.frames["flayer.notice.\(button)"])
            try await stage.click(CGPoint(x: frame.midX, y: frame.midY))
        }
        #expect(try await stage.eventually { clicked == ["later", "reject"] }, "\(clicked)")
        // The buttons of the hero right above the stills, and each still up to its edge, answer for themselves.
        clicked = []
        for id in ["home.hero.play", "home.hero.detail"] {
            let frame = try #require(stage.frames[id])
            try await stage.click(CGPoint(x: frame.midX, y: frame.maxY - 3))
        }
        let next = try #require(stage.frames["home.strip.poster." + other.key])
        try await stage.click(CGPoint(x: still.maxX - 4, y: still.midY))
        try await stage.click(CGPoint(x: next.minX + 4, y: next.midY))
        #expect(try await stage.eventually { clicked == ["hero.play", "hero.page", "play." + title.key, "choose." + other.key] }, "\(clicked)")
        session.report(FlayerError(category: .network, message: "fixture"))
        let close = try #require(stage.frames["flayer.pill.label.\(FL("关闭", context: "close"))"])
        try await stage.click(CGPoint(x: close.midX, y: close.midY))
        #expect(try await stage.eventually { session.ui.lastError == nil }, "the error card's 关闭") // l10n-ignore
    }

    /// Hands every film the same picture, as the ground's own source would.
    private final class PictureShelf: RoomPictureProviding {
        let image: NSImage?
        init(_ image: NSImage?) { self.image = image }
        func cached(_ subject: RoomSubject) -> RoomStagePicture? { RoomStagePicture(image).map { RoomStagePicture($0.image) } }
        func updates(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> { AsyncStream { $0.yield(self.cached(subject)); $0.finish() } }
    }

    private func homeTitle() throws -> HomeTitle {
        let entry = CinemaEntry(id: "e", sourceID: "s1", title: "星环战记", category: .movie, // l10n-ignore
                                stableURL: URL(fileURLWithPath: "/fixture/one.mkv", isDirectory: false))
        return try #require(CinemaTitle(id: "t", title: "星环战记", year: 2024, category: .movie, entries: [entry]).asHomeTitle()) // l10n-ignore
    }

    private func detailFixture(_ image: NSImage?) -> TitleDetailFixture {
        TitleDetailFixture(local: TitleDetailLocal(titleKey: "k", displayTitle: "星环战记", kind: .film, files: []), backdrop: image) // l10n-ignore
    }

    @Test("The error card above a title page's card answers clicks", arguments: Picture.allCases)
    func titlePage(picture: Picture) async throws {
        let fixture = try PlayerChromeFixture()
        defer { withExtendedLifetime(fixture) {} }
        let session = fixture.session
        session.report(FlayerError(category: .network, message: "fixture"))
        #expect(session.openFailure != nil)
        let layout = HomeLayout.frame(windowWidth: 1400)
        let size = CGSize(width: layout.contentWidth, height: 820)
        // The title's picture is the ground of the whole window now: the page hands it to the stage, which lies under everything.
        let ground = session.ui.stage
        ground.makesInPlace = true
        ground.setGeometry(RoomGeometry(size: size, contentX: 0))
        let title = try homeTitle()
        let stage = Stage(size: size, ZStack {
            RoomGroundView(stage: ground).flayerLayoutProbe("ground")
            TitleDetailScreen(session: session, title: title, layout: layout, height: size.height,
                              fixture: detailFixture(picture.image), selectPage: { _ in })
        }.environment(\.roomStage, ground))
        defer { stage.close() }
        let close = try #require(stage.frames["flayer.pill.label.\(FL("关闭", context: "close"))"])
        if picture != .none {
            #expect(try await stage.eventually(.seconds(5)) { ground.ground != nil && ground.knownPicture(for: ground.subject.id) != nil },
                    "the stage has the title's picture")
            #expect(ground.knownPicture(for: ground.subject.id)?.kind == (picture == .landscape ? .still : .poster))
            // The picture lies behind the error card and all over the page. What is under a scroll view is missing from the picture a hosting
            // view gives of itself, so the ground's own view is drawn once more, by itself and in the same size.
            #expect(stage.frames["ground"] == CGRect(origin: .zero, size: size))
            let renderer = ImageRenderer(content: RoomGroundView(stage: ground).frame(width: size.width, height: size.height))
            let drawn = try #require(renderer.cgImage)
            #expect(try Stage.brightness(of: drawn, at: CGPoint(x: size.width * 0.8, y: close.maxY + 90), in: size) > 0.3, "the ground has the title's picture")
        }
        try await stage.click(CGPoint(x: close.midX, y: close.midY))
        #expect(try await stage.eventually { session.ui.lastError == nil })
    }

    @Test("The notice above a 影视 title's card answers clicks", arguments: Picture.allCases) // l10n-ignore
    func vodPage(picture: Picture) async throws {
        var data = VodDetailData(title: VodTitle(id: "k", titleKey: "k", title: "星环战记", year: 2024, offers: [])) // l10n-ignore
        data.origin = VodRememberedOrigin(sourceID: UUID(), sourceName: "fixture")
        var clicked: [String] = []
        var actions = VodDetailActions()
        actions.searchAgain = { clicked.append("search") }
        actions.manageSources = { clicked.append("sources") }
        let size = CGSize(width: 1100, height: 820)
        // The title's poster is the ground of the whole window: the page hands it to the stage, which lies under everything. The stage is a
        // session's, as only that one knows where pictures come from.
        let fixture = try PlayerChromeFixture()
        defer { withExtendedLifetime(fixture) {} }
        let ground = fixture.session.ui.stage
        ground.makesInPlace = true
        ground.setGeometry(RoomGeometry(size: size, contentX: 0))
        let stage = Stage(size: size, ZStack {
            RoomGroundView(stage: ground).flayerLayoutProbe("ground")
            VodDetailBody(data: data, poster: picture.image, actions: actions)
        }.environment(\.roomStage, ground))
        defer { stage.close() }
        let again = try #require(stage.frames["flayer.notice.\(FL("重新搜索"))"]), sources = try #require(stage.frames["flayer.notice.\(FL("管理源"))"])
        if picture != .none {
            #expect(try await stage.eventually(.seconds(5)) { ground.ground != nil && ground.knownPicture(for: ground.subject.id) != nil },
                    "the stage has the title's picture")
            #expect(stage.frames["ground"] == CGRect(origin: .zero, size: size))
            let renderer = ImageRenderer(content: RoomGroundView(stage: ground).frame(width: size.width, height: size.height))
            let drawn = try #require(renderer.cgImage)
            #expect(try Stage.brightness(of: drawn, at: CGPoint(x: size.width * 0.8, y: again.maxY + 90), in: size) > 0.3, "the ground has the title's picture")
        }
        for frame in [again, sources] { try await stage.click(CGPoint(x: frame.midX, y: frame.midY)) }
        #expect(try await stage.eventually { clicked == ["search", "sources"] }, "\(clicked)")
    }

    /// Posters of the 接着看 strip and scenes of the scene browser: a picture of another shape must not answer for the one before it.
    @Test("A click on a small picture belongs to that picture, not to its neighbour", arguments: Picture.allCases)
    func neighbours(picture: Picture) async throws {
        var clicked: [String] = []
        let scene = picture.image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        func poster(_ name: String) -> some View {
            Button { clicked.append(name) } label: {
                HomePosterFace(image: picture.image, width: FlayerMetrics.homeHeroNextPoster, progress: nil, finished: false, shadow: nil)
            }
            .buttonStyle(FlayerPressStyle()).flayerLayoutProbe(name)
        }
        func thumbnail(_ name: String) -> some View {
            Button { clicked.append(name) } label: { SceneThumbnail(image: scene) }
                .buttonStyle(FlayerPressStyle()).frame(width: FlayerMetrics.sceneThumbMinWidth).flayerLayoutProbe(name)
        }
        let names = ["first poster", "second poster", "upper scene", "lower scene"]
        let stage = Stage(size: CGSize(width: 700, height: 700), VStack(spacing: 80) {
            HStack(spacing: FlayerMetrics.homeHeroNextGap) { poster(names[0]); poster(names[1]) }
            VStack(spacing: FlayerSpace.control) { thumbnail(names[2]); thumbnail(names[3]) }
        })
        defer { stage.close() }
        for name in names {
            let frame = try #require(stage.frames[name])
            // The side that faces the neighbour; never the middle, where a scene without a picture has the system's spinner.
            let point = switch name {
            case names[0]: CGPoint(x: frame.maxX - 6, y: frame.midY)
            case names[1]: CGPoint(x: frame.minX + 6, y: frame.midY)
            case names[2]: CGPoint(x: frame.minX + 30, y: frame.maxY - 6)
            default: CGPoint(x: frame.minX + 30, y: frame.minY + 6)
            }
            try await stage.click(point)
        }
        #expect(try await stage.eventually { clicked == names }, "\(clicked)")
    }

    // MARK: The pictures themselves

    /// The view stands in the middle of a surface that counts clicks. A click beside the view reaches the surface; one on it does not.
    /// `column` is where across the view the clicks above, on and below it go.
    private func expectBounds(_ name: String, size: CGSize, column: CGFloat = 0.5, _ view: some View) async throws {
        var outside = 0
        let window = CGSize(width: max(900, size.width + 300), height: 900)
        let frame = CGRect(x: (window.width - size.width) / 2, y: (window.height - size.height) / 2, width: size.width, height: size.height)
        let stage = Stage(size: window, ZStack {
            Button { outside += 1 } label: { Color.clear.contentShape(Rectangle()) }.buttonStyle(.plain)
            view.frame(width: size.width, height: size.height)
        })
        defer { stage.close() }
        let x = frame.minX + frame.width * column
        try await stage.click(CGPoint(x: x, y: frame.midY))
        #expect(outside == 0, "\(name): a click on the picture stays with it")
        for distance in [CGFloat(4), 40, 120] {
            for point in [CGPoint(x: x, y: frame.minY - distance), CGPoint(x: x, y: frame.maxY + distance),
                          CGPoint(x: frame.minX - distance, y: frame.midY), CGPoint(x: frame.maxX + distance, y: frame.midY)] {
                let before = outside
                try await stage.click(point)
                #expect(try await stage.eventually(.milliseconds(500)) { outside == before + 1 }, "\(name): a click \(Int(distance)) pt outside, at \(point), was taken")
            }
        }
    }

    @Test("Banner grounds and poster faces take clicks only inside their frame", arguments: [Picture.portrait, .landscape])
    func bounds(picture: Picture) async throws {
        let image = try #require(picture.image)
        let art = HomeArt(image: image, backdrop: image)
        let banner = CGSize(width: 640, height: FlayerMetrics.homeHeroHeight)
        try await expectBounds("banner", size: banner, HomeHeroGround(art: art, stripShown: false))
        // From 860 pt on the poster itself stands in the right part, cut at its top edge: its rest hangs far below the banner.
        let wide = CGSize(width: 1000, height: FlayerMetrics.homeHeroHeight)
        #expect(HomeHeroGround.showsArtwork(heroWidth: wide.width, stripShown: false))
        try await expectBounds("wide banner", size: wide, column: 0.8, HomeHeroGround(art: art, stripShown: false))
        try await expectBounds("stacked banner", size: CGSize(width: 420, height: 300), HomeHeroGround(art: art, stripShown: false, stacked: true))
        try await expectBounds("影视 title card", size: banner, VodDetailGround(backdrop: image)) // l10n-ignore
        let model = TitleDetailModel(title: try homeTitle(), home: nil, fixture: detailFixture(image))
        #expect(model.graded != nil)
        try await expectBounds("title card", size: banner, TitleDetailGround(model: model, compact: false))
        let width = FlayerMetrics.homeHeroPoster
        try await expectBounds("poster face", size: CGSize(width: width, height: width / FlayerMetrics.posterAspect),
                               HomePosterFace(image: image, width: width, progress: nil, finished: false, shadow: nil))
        try await expectBounds("wall tile", size: CGSize(width: 150, height: 270), FlayerPosterTile(title: "A", caption: nil, image: image) {})
        let scene = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #expect(scene != nil)
        try await expectBounds("scene thumbnail", size: CGSize(width: FlayerMetrics.sceneThumbMinWidth, height: FlayerMetrics.sceneThumbHeight), SceneThumbnail(image: scene))
    }
}
