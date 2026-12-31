import AppKit
import Combine
import Testing
@testable import Flayer

private func file(_ id: Int64, season: Int? = nil, episode: Int? = nil, end: Int? = nil, duration: Double = 2700, resume: Double = 0, watched: Bool = false,
                  special: Bool = false, name: String? = nil) -> TitleDetailFile {
    TitleDetailFile(id: id, url: URL(fileURLWithPath: "/Volumes/Shelf/Show/\(name ?? "f\(id).mkv")"), title: "Show", season: season, episode: episode, episodeEnd: end,
                    isSpecial: special, duration: duration, resumePosition: resume, watched: watched,
                    technical: .init(container: "mkv", videoCodec: "HEVC", audioCodec: "AAC", resolution: .init(width: 1920, height: 1080), audioTrackCount: 2, subtitleTrackCount: 0))
}

private func series(_ files: [TitleDetailFile], preferred: Int64? = nil) -> TitleDetailLocal {
    TitleDetailLocal(titleKey: "show", displayTitle: "Show", year: 2019, kind: .series, files: files, preferredFileID: preferred)
}

@Suite("Title detail navigation")
struct TitleDetailNavigationTests {
    private let urls: Set<URL> = [URL(fileURLWithPath: "/a.mkv"), URL(fileURLWithPath: "/b.mkv")]

    @Test func openingAndLeavingAPageReturnsToItsOrigin() {
        var nav = HomeNavigation()
        nav.select(.recents)
        nav.openTitle(key: "k")
        #expect(nav.route == .title(key: "k", from: .recents) && nav.route.page == .recents)
        let wentBack = nav.back()
        #expect(wentBack && nav.route == .recents && nav.pendingRestore == "k")
        let restore = nav.takeRestore()
        #expect(restore == "k" && nav.pendingRestore == nil)
        let again = nav.back()
        #expect(!again)
        nav.openTitle(key: "k")
        nav.select(.home)
        #expect(nav.route == .home && nav.pendingRestore == nil)
    }

    @Test func aTakenRestoreIsNotRunAgainUntilTheNextWayBack() {
        var nav = HomeNavigation()
        nav.openTitle(key: "k")
        _ = nav.back()
        #expect(nav.pendingRestore == "k")
        #expect(nav.takeRestore() == "k")
        // A later rebuild of the home column (after playback, a resize) finds nothing to restore.
        #expect(nav.pendingRestore == nil && nav.takeRestore() == nil)
        nav.mediaChanged(url: URL(fileURLWithPath: "/a.mkv"), hasMedia: true)
        nav.mediaChanged(url: nil, hasMedia: false)
        #expect(nav.pendingRestore == nil)
        nav.openTitle(key: "j")
        _ = nav.back()
        #expect(nav.pendingRestore == "j")
    }

    @Test func playbackStartedFromThePageReturnsToThePage() {
        var nav = HomeNavigation()
        nav.openTitle(key: "k")
        nav.playbackStartedFromDetail(key: "k", urls: urls)
        nav.mediaChanged(url: nil, hasMedia: true)
        nav.mediaChanged(url: URL(fileURLWithPath: "/a.mkv"), hasMedia: true)
        nav.mediaChanged(url: URL(fileURLWithPath: "/b.mkv"), hasMedia: true)   // auto-advance inside the title
        #expect(nav.route == .title(key: "k", from: .home))
        nav.mediaChanged(url: nil, hasMedia: false)
        #expect(nav.route == .title(key: "k", from: .home) && nav.origin == nil)
    }

    @Test func somethingUnrelatedOpenedInBetweenReturnsToHome() {
        var nav = HomeNavigation()
        nav.select(.recents)
        nav.openTitle(key: "k")
        nav.playbackStartedFromDetail(key: "k", urls: urls)
        nav.mediaChanged(url: URL(fileURLWithPath: "/other.mkv"), hasMedia: true)
        #expect(nav.route == .recents && nav.origin == nil)
        nav.mediaChanged(url: nil, hasMedia: false)
        #expect(nav.route == .recents)
    }

    @Test func mediaOpenedWhileAPageIsShownWithoutItsOriginFallsBack() {
        var nav = HomeNavigation()
        nav.openTitle(key: "k")
        nav.mediaChanged(url: URL(fileURLWithPath: "/dropped.mkv"), hasMedia: true)
        #expect(nav.route == .home)
    }

    @Test func playingFromTheWallLeavesTheRouteAlone() {
        var nav = HomeNavigation()
        nav.mediaChanged(url: URL(fileURLWithPath: "/a.mkv"), hasMedia: true)
        nav.mediaChanged(url: nil, hasMedia: false)
        #expect(nav.route == .home)
    }
}

@Suite("Poster click rule")
@MainActor
struct PosterClickRuleTests {
    @Test func theRuleTable() {
        typealias Rule = HomePosterRule
        for gesture: Rule.Gesture in [.click, .returnKey, .spaceKey] {
            #expect(Rule.outcome(on: .wallTile, gesture) == .openDetail)
        }
        for gesture: Rule.Gesture in [.doubleClick, .hoverPlayButton, .commandReturn] {
            #expect(Rule.outcome(on: .wallTile, gesture) == .play)
            #expect(Rule.outcome(on: .still(isCurrent: true), gesture) == .play)
            #expect(Rule.outcome(on: .still(isCurrent: false), gesture) == .play)
        }
        // 继续观看: a click or Return on another still puts its film on the ground, on the current one it plays; Space opens the page.
        for gesture: Rule.Gesture in [.click, .returnKey] {
            #expect(Rule.outcome(on: .still(isCurrent: false), gesture) == .choose)
            #expect(Rule.outcome(on: .still(isCurrent: true), gesture) == .play)
        }
        #expect(Rule.outcome(on: .still(isCurrent: true), .spaceKey) == .openDetail)
        #expect(Rule.outcome(on: .still(isCurrent: false), .spaceKey) == .openDetail)
    }

    @Test func aStillChoosesThenPlaysAndADoubleClickPlaysOnce() {
        var got: [HomePosterRule.Outcome] = []
        let resolver = HomeStillClickResolver { got.append($0) }
        resolver.press(clickCount: 1, isCurrent: false)
        resolver.press(clickCount: 1, isCurrent: true)
        #expect(got == [.choose, .play], "two single clicks: choose, then play")
        got = []
        resolver.press(clickCount: 1, isCurrent: false)
        resolver.press(clickCount: 2, isCurrent: true)
        resolver.press(clickCount: 3, isCurrent: true)
        #expect(got == [.choose, .play], "a double-click on another film: its first click has made it the current one")
        got = []
        resolver.press(clickCount: 1, isCurrent: true)
        resolver.press(clickCount: 2, isCurrent: true)
        #expect(got == [.play], "a double-click on the current film does not start it twice")
        got = []
        resolver.press(clickCount: 0, isCurrent: true)
        resolver.press(clickCount: 0, isCurrent: true)
        resolver.press(clickCount: 0, isCurrent: false)
        #expect(got == [.play, .play, .choose], "VoiceOver presses are single clicks, each of its own")
    }

    @MainActor private final class Rig {
        var opened: [Bool] = [], played = 0
        lazy var resolver = HomePosterClickResolver(openDetail: { [unowned self] in self.opened.append($0) }, play: { [unowned self] in self.played += 1 })
    }

    @Test func aSingleClickOpensAtOnceAndArms() {
        let rig = Rig()
        rig.resolver.press(clickCount: 1)
        #expect(rig.opened == [true] && rig.played == 0)
    }

    @Test func aPressThatIsNotAMouseClickOpensWithoutArming() {
        let rig = Rig()
        rig.resolver.press(clickCount: 0)
        rig.resolver.openNow()
        #expect(rig.opened == [false, false] && rig.played == 0)
    }

    @Test func aDoubleClickOnTheTileItselfPlays() {
        let rig = Rig()
        rig.resolver.press(clickCount: 2)
        rig.resolver.press(clickCount: 3)
        #expect(rig.played == 2 && rig.opened.isEmpty)
    }

    @Test func theHoverButtonPlaysOnceForADoubleClick() {
        #expect(HomePosterClickResolver.playsFromHoverButton(clickCount: 0))
        #expect(HomePosterClickResolver.playsFromHoverButton(clickCount: 1))
        #expect(!HomePosterClickResolver.playsFromHoverButton(clickCount: 2))
        #expect(!HomePosterClickResolver.playsFromHoverButton(clickCount: 3))
    }

    @Test func playNowPlaysAtOnceAndNeverOpens() {
        let rig = Rig()
        rig.resolver.playNow()
        #expect(rig.played == 1 && rig.opened.isEmpty)
    }
}

private func homeTitle(_ key: String = "k") -> HomeTitle {
    let item = HomeItem(id: 1, url: URL(fileURLWithPath: "/fixture/\(key).mkv"), title: key, season: nil, episode: nil, duration: 5400,
                        resumePosition: 0, watched: false, lastPlayed: Date(timeIntervalSince1970: 0))
    return HomeTitle(key: key, memberKeys: [key], displayTitle: key, kind: .film, guess: .film, year: 2021, items: [item], resumeItem: item,
                     lastPlayed: Date(timeIntervalSince1970: 0), progress: 0, isFinished: false, isUnfinished: true, remainingSeconds: nil,
                     caption: .year(2021), canReveal: true)
}

@Suite("Poster double-click arming")
struct PosterDoubleClickArmingTests {
    @Test func aClickOpenedPageIsArmedAndTheSecondClickPlaysOnceAndReturnsToThePage() {
        var nav = HomeNavigation()
        let title = homeTitle()
        nav.openTitleByClick(title)
        #expect(nav.route == .title(key: "k", from: .home) && nav.armedDoubleClick == title)
        #expect(nav.playForSecondClick(clickCount: 2) == title)
        #expect(nav.armedDoubleClick == nil)
        #expect(nav.playForSecondClick(clickCount: 2) == nil, "spent")
        // Playback started this way counts as started from the page.
        #expect(nav.origin == PlaybackOrigin(key: "k", urls: [URL(fileURLWithPath: "/fixture/k.mkv")]))
        nav.mediaChanged(url: URL(fileURLWithPath: "/fixture/k.mkv"), hasMedia: true)
        nav.mediaChanged(url: nil, hasMedia: false)
        #expect(nav.route == .title(key: "k", from: .home), "after playback the app is back on the title page")
    }

    @Test func aPageOpenedByAnythingButAClickIsNeverArmed() {
        var nav = HomeNavigation()
        nav.openTitle(key: "k")
        #expect(nav.armedDoubleClick == nil && nav.playForSecondClick(clickCount: 2) == nil)
    }

    @Test func aSecondClickWithCountOneDisarms() {
        var nav = HomeNavigation()
        nav.openTitleByClick(homeTitle())
        #expect(nav.playForSecondClick(clickCount: 1) == nil && nav.armedDoubleClick == nil)
        #expect(nav.playForSecondClick(clickCount: 2) == nil)
    }

    @Test func leavingTheTitleDisarms() {
        var nav = HomeNavigation()
        nav.openTitleByClick(homeTitle())
        _ = nav.back()
        #expect(nav.armedDoubleClick == nil)
        nav.openTitleByClick(homeTitle())
        nav.select(.recents)
        #expect(nav.armedDoubleClick == nil)
        nav.openTitleByClick(homeTitle("a"))
        nav.openTitle(key: "b")   // another title replaces it by another way
        #expect(nav.playForSecondClick(clickCount: 2) == nil)
    }

    @Test func aRouteThatIsNotTheArmedTitleDoesNotPlay() {
        var nav = HomeNavigation()
        nav.openTitleByClick(homeTitle("a"))
        nav.select(.home)
        nav.openTitleByClick(homeTitle("a"))
        #expect(nav.playForSecondClick(clickCount: 2)?.key == "a")
    }

    @Test func mediaStartingDisarms() {
        var nav = HomeNavigation()
        nav.openTitleByClick(homeTitle())
        nav.mediaChanged(url: nil, hasMedia: true)
        #expect(nav.armedDoubleClick == nil)
    }
}

@Suite("Poster double-click in the player window", .serialized)
@MainActor
struct PosterDoubleClickWindowTests {
    private func makeController() throws -> (FlayerWindowController, PlaybackCoordinator, URL) {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-poster-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
            playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
            library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        return (FlayerWindowController(session: FlayerSession(controller: c)), c, folder)
    }

    private func mouse(_ window: NSWindow, count: Int, type: NSEvent.EventType = .leftMouseDown) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                        context: nil, eventNumber: 0, clickCount: count, pressure: 1))
    }

    private func key(_ window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                      context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
    }

    /// A window whose page of title "k" was just opened by a click; `opened` collects what the session was asked to open.
    private final class Opened { var requests: [FlayerOpenRequest] = [] }

    private func armed(_ controller: FlayerWindowController) -> Opened {
        let opened = Opened()
        controller.session.home.opener = { opened.requests.append($0) }
        // The library of this window is empty. A page whose title it does not have is closed as soon as it has been read.
        controller.session.ui.navigation.openStandaloneTitle(homeTitle())
        controller.session.ui.navigation.openTitleByClick(homeTitle())
        return opened
    }

    @Test func aMouseUpIsNeverConsumed() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let opened = armed(controller)
        #expect(!controller.handleMouseDown(try mouse(window, count: 2, type: .leftMouseUp)))
        #expect(opened.requests.isEmpty)
        await c.shutdown(); c.library.close()
    }

    @Test func theSecondClickPlaysTheTitleAndReturnsToThePage() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let opened = armed(controller)
        #expect(controller.handleMouseDown(try mouse(window, count: 2)))
        #expect(opened.requests.count == 1 && { if case .url(let url)? = opened.requests.first?.source { return url == URL(fileURLWithPath: "/fixture/k.mkv") } else { return false } }())
        #expect(controller.session.ui.navigation.armedDoubleClick == nil)
        #expect(!controller.handleMouseDown(try mouse(window, count: 2)), "a third click is not consumed")
        #expect(opened.requests.count == 1)
        let nav = controller.session.ui.navigation
        #expect(nav.origin?.key == "k")
        var after = nav
        after.mediaChanged(url: URL(fileURLWithPath: "/fixture/k.mkv"), hasMedia: true)
        after.mediaChanged(url: nil, hasMedia: false)
        #expect(after.route == .title(key: "k", from: .home))
        await c.shutdown(); c.library.close()
    }

    @Test func theSecondClickWidensTheReturnOriginToTheWholePage() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        _ = armed(controller)
        let extra = URL(fileURLWithPath: "/fixture/k-unplayed.mkv")
        controller.titleFilesOverride = { _ in [URL(fileURLWithPath: "/fixture/k.mkv"), extra] }
        #expect(controller.handleMouseDown(try mouse(window, count: 2)))
        #expect(controller.session.ui.navigation.origin?.urls.contains(extra) == false, "before the page's list is read")
        await controller.originWidening?.value
        #expect(controller.session.ui.navigation.origin?.urls.contains(extra) == true)
        // However late the library is read, the page stays.
        for _ in 0..<300 where !controller.session.home.model.hasLoaded { try await Task.sleep(for: .milliseconds(10)) }
        #expect(controller.session.home.model.hasLoaded)
        try await Task.sleep(for: .milliseconds(100))
        var after = controller.session.ui.navigation
        after.mediaChanged(url: URL(fileURLWithPath: "/fixture/k.mkv"), hasMedia: true)
        after.mediaChanged(url: extra, hasMedia: true)   // auto-advance to a file the wall never listed
        after.mediaChanged(url: nil, hasMedia: false)
        #expect(after.route == .title(key: "k", from: .home), "the page, not home")
        await c.shutdown(); c.library.close()
    }

    @Test func widenOriginIgnoresAnotherTitleAndNoOrigin() {
        var nav = HomeNavigation()
        nav.widenOrigin(key: "k", urls: [URL(fileURLWithPath: "/a")])
        #expect(nav.origin == nil)
        nav.playbackStartedFromDetail(key: "k", urls: [URL(fileURLWithPath: "/b")])
        nav.widenOrigin(key: "other", urls: [URL(fileURLWithPath: "/a")])
        #expect(nav.origin?.urls == [URL(fileURLWithPath: "/b")])
        nav.widenOrigin(key: "k", urls: [URL(fileURLWithPath: "/a")])
        #expect(nav.origin?.urls == [URL(fileURLWithPath: "/a"), URL(fileURLWithPath: "/b")])
    }

    @Test func aSecondClickWithCountOneIsNotConsumedAndDisarms() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let opened = armed(controller)
        #expect(!controller.handleMouseDown(try mouse(window, count: 1)))
        #expect(!controller.handleMouseDown(try mouse(window, count: 2)))
        #expect(opened.requests.isEmpty)
        await c.shutdown(); c.library.close()
    }

    @Test func aRightClickDisarms() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let opened = armed(controller)
        #expect(!controller.handleMouseDown(try mouse(window, count: 1, type: .rightMouseDown)))
        #expect(!controller.handleMouseDown(try mouse(window, count: 2)))
        #expect(opened.requests.isEmpty)
        await c.shutdown(); c.library.close()
    }

    @Test func aKeyDownDisarms() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let opened = armed(controller)
        _ = controller.handleMonitored(try key(window), in: window)
        #expect(controller.session.ui.navigation.armedDoubleClick == nil)
        #expect(!controller.handleMouseDown(try mouse(window, count: 2)))
        #expect(opened.requests.isEmpty)
        await c.shutdown(); c.library.close()
    }

    @Test func aRouteChangeDisarms() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let opened = armed(controller)
        _ = controller.session.ui.navigation.back()
        #expect(!controller.handleMouseDown(try mouse(window, count: 2)))
        #expect(opened.requests.isEmpty)
        await c.shutdown(); c.library.close()
    }

    @Test func anOverlayDisarms() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let opened = armed(controller)
        controller.session.ui.overlay = .subtitleBrowser
        #expect(controller.session.ui.navigation.armedDoubleClick == nil)
        controller.session.ui.overlay = .none
        #expect(!controller.handleMouseDown(try mouse(window, count: 2)))
        #expect(opened.requests.isEmpty)
        await c.shutdown(); c.library.close()
    }

    @Test func aMediaStartDisarms() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let opened = armed(controller)
        controller.session.ui.navigation.mediaChanged(url: URL(fileURLWithPath: "/fixture/k.mkv"), hasMedia: true)
        #expect(!controller.handleMouseDown(try mouse(window, count: 2)))
        #expect(opened.requests.isEmpty)
        await c.shutdown(); c.library.close()
    }

    @Test func aPageOpenedWithoutAClickIsNeverPlayedByADoubleClick() async throws {
        let (controller, c, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = try #require(controller.window)
        let opened = Opened()
        controller.session.home.opener = { opened.requests.append($0) }
        controller.session.ui.navigation.openTitle(key: "k")
        #expect(!controller.handleMouseDown(try mouse(window, count: 2)))
        #expect(opened.requests.isEmpty)
        await c.shutdown(); c.library.close()
    }
}

@Suite("Title detail back keys")
struct TitleDetailBackKeyTests {
    private let route = HomeRoute.title(key: "k", from: .home)

    @Test func escapeAndCommandBracketGoBackOnlyFromAPageWithoutMedia() {
        let idle = FlayerKeyContext()
        #expect(FlayerKeyRouting.goesBackFromTitlePage(keyCode: 53, flags: [], route: route, hasMedia: false, context: idle))
        #expect(FlayerKeyRouting.goesBackFromTitlePage(keyCode: 33, flags: .command, route: route, hasMedia: false, context: idle))
        #expect(!FlayerKeyRouting.goesBackFromTitlePage(keyCode: 33, flags: [], route: route, hasMedia: false, context: idle))
        #expect(!FlayerKeyRouting.goesBackFromTitlePage(keyCode: 53, flags: [], route: .home, hasMedia: false, context: idle))
        #expect(!FlayerKeyRouting.goesBackFromTitlePage(keyCode: 33, flags: .command, route: route, hasMedia: true, context: idle))
        #expect(!FlayerKeyRouting.goesBackFromTitlePage(keyCode: 53, flags: [], route: route, hasMedia: false, context: FlayerKeyContext(textEditing: true)))
        #expect(!FlayerKeyRouting.goesBackFromTitlePage(keyCode: 53, flags: [], route: route, hasMedia: false, context: FlayerKeyContext(overlayActive: true)))
        // A focused control (the primary button) does not stop Escape.
        #expect(FlayerKeyRouting.goesBackFromTitlePage(keyCode: 53, flags: [], route: route, hasMedia: false, context: FlayerKeyContext(controlFocused: true)))
    }

    @Test func swipeRightAndMouseButtonFourGoBack() {
        #expect(FlayerKeyRouting.goesBackFromPointer(swipeDeltaX: -1, otherButton: nil))
        #expect(!FlayerKeyRouting.goesBackFromPointer(swipeDeltaX: 1, otherButton: nil))
        #expect(FlayerKeyRouting.goesBackFromPointer(swipeDeltaX: nil, otherButton: 3))
        #expect(!FlayerKeyRouting.goesBackFromPointer(swipeDeltaX: nil, otherButton: 2))
    }

    @Test func listKeysMoveAndClamp() {
        typealias Keys = TitleDetailListKeys
        #expect(Keys.move(from: 3, count: 10, key: .down, page: 4) == 4 && Keys.move(from: 0, count: 10, key: .up, page: 4) == nil)
        #expect(Keys.move(from: 3, count: 10, key: .home, page: 4) == 0 && Keys.move(from: 3, count: 10, key: .end, page: 4) == 9)
        #expect(Keys.move(from: 8, count: 10, key: .pageDown, page: 4) == 9 && Keys.move(from: 2, count: 10, key: .pageUp, page: 4) == 0)
        #expect(Keys.move(from: 0, count: 0, key: .down, page: 4) == nil)
    }
}

@Suite("Title detail page model")
struct TitleDetailPageModelTests {
    @Test func theEyebrowLeavesOutWhatIsUnknown() {
        let film = TitleDetailLocal(titleKey: "f", displayTitle: "Film", year: 2021, kind: .film, files: [file(1, duration: 7680)])
        var tmdb = TMDBTitleDetails()
        tmdb.releaseDate = "2021-09-17"
        tmdb.runtimeMinutes = 128
        #expect(TitleDetailCard.eyebrow(local: film, tmdb: tmdb) == FL("电影") + " · 2021 · " + FL("2 小时 8 分钟"))
        #expect(TitleDetailCard.eyebrow(local: film, tmdb: nil) == FL("电影") + " · 2021 · " + FL("2 小时 8 分钟"))
        let bare = TitleDetailLocal(titleKey: "f", displayTitle: "Film", kind: .film, files: [file(1, duration: 0)])
        #expect(TitleDetailCard.eyebrow(local: bare, tmdb: nil) == FL("电影"))
        let local = series([file(1, season: 1, episode: 1), file(2, season: 1, episode: 2)])
        #expect(TitleDetailCard.eyebrow(local: local, tmdb: nil) == FL("剧集") + " · 2019 · " + FL("2 集") + " · " + FL("共 \(FL("1 小时 30 分钟"))"))
        var show = TMDBTitleDetails()
        show.runtimeMinutes = 45
        show.seasons = [TMDBSeasonSummary(seasonNumber: 0, episodeCount: 1), TMDBSeasonSummary(seasonNumber: 1, episodeCount: 10), TMDBSeasonSummary(seasonNumber: 2, episodeCount: 8)]
        #expect(TitleDetailCard.eyebrow(local: local, tmdb: show) == FL("剧集") + " · 2019 · " + FL("2 季") + " · " + FL("每集约 \(FL("45 分钟"))"))
    }

    @Test func theMetaLineIsTMDBOrTheLocalFacts() {
        let local = TitleDetailLocal(titleKey: "f", displayTitle: "Film", kind: .film, files: [file(1)])
        var tmdb = TMDBTitleDetails()
        tmdb.genres = (1...5).map { TMDBGenre(id: $0, name: "G\($0)") }
        tmdb.directors = [TMDBPerson(id: 1, name: "Ada", profile: nil)]
        #expect(TitleDetailCard.metaLine(local: local, tmdb: tmdb) == "G1 · G2 · G3 · " + FL("导演 \(verbatim: "Ada")"))
        let facts = TitleDetailCard.metaLine(local: local, tmdb: nil)
        #expect(facts.hasPrefix("1920 × 1080 · HEVC · AAC · ") && facts.contains("/Volumes/Shelf/Show"))
        #expect(TitleDetailCard.metaLine(local: local, tmdb: TMDBTitleDetails()) == facts)
    }

    @Test func theOverviewAreaFollowsTheState() {
        typealias Card = TitleDetailCard
        var ready = TMDBTitleDetails()
        ready.overview = "  text  "
        #expect(Card.overviewArea(.loading) == .skeleton)
        #expect(Card.overviewArea(.ready(ready, freshness: .fresh)) == .overview("text"))
        #expect(Card.overviewArea(.ready(TMDBTitleDetails(), freshness: .fresh)) == .none)
        #expect(Card.overviewArea(.none(.noMatch)) == .hint(.init(text: TitleDetailText.noMatch, offersMatch: true)))
        #expect(Card.overviewArea(.none(.matchingOff)) == .hint(.init(text: TitleDetailText.matchingOff)))
        #expect(Card.overviewArea(.unavailable) == .hint(.init(text: TitleDetailText.unavailable)))
        #expect(Card.overviewArea(.none(.historyOff)) == .hint(.init(text: FL("记录播放历史已关闭"))))
        #expect(Card.freshnessChip(.ready(ready, freshness: .stale)) == TitleDetailText.stale)
        #expect(Card.freshnessChip(.ready(ready, freshness: .refreshing)) == TitleDetailText.refreshing)
        #expect(Card.freshnessChip(.ready(ready, freshness: .fresh)) == nil)
    }

    @Test func theButtonsFollowTheResumableFileAndAMissingFile() {
        let resumable = TitleDetailLocal(titleKey: "f", displayTitle: "Film", kind: .film, files: [file(1, resume: 1000)])
        let fresh = TitleDetailLocal(titleKey: "f", displayTitle: "Film", kind: .film, files: [file(1)])
        #expect(TitleDetailCard.primary(local: resumable, missing: []) == .init(title: TitleDetailText.resume, symbol: "play.fill", isEnabled: true, showsFromStart: true, fileIsMissing: false))
        #expect(TitleDetailCard.primary(local: fresh, missing: []).title == FL("播放") && !TitleDetailCard.primary(local: fresh, missing: []).showsFromStart)
        let gone = TitleDetailCard.primary(local: resumable, missing: [1])
        #expect(!gone.isEnabled && gone.fileIsMissing)
        #expect(TitleDetailCard.resume(local: fresh) == nil)
        #expect(TitleDetailCard.resume(local: resumable)?.fraction == 1000.0 / 2700.0)
    }

    @Test func castIsLimitedToTwelveAndHiddenWhenEmpty() {
        var tmdb = TMDBTitleDetails()
        tmdb.cast = (0..<20).map { TMDBCastMember(id: $0, name: "P\($0)", character: $0 == 0 ? "" : "R", profile: nil) }
        let items = TitleDetailCast.items(tmdb)
        #expect(items.count == 12 && items[0].role == nil && items[1].role == FL("饰 \(verbatim: "R")") && items[0].initial == "P")
        #expect(TitleDetailCast.items(nil).isEmpty && TitleDetailCast.items(TMDBTitleDetails()).isEmpty)
    }

    @Test func nextUpIsEmphasisedAndRowsJoinTMDBByEpisodeNumber() {
        let local = series([file(1, season: 1, episode: 1, watched: true), file(2, season: 1, episode: 2, resume: 900), file(3, season: 1, episode: 3, end: 4, duration: 5400),
                            file(4, season: 1, episode: 6), file(5, season: 0, episode: 1, special: true)], preferred: 2)
        #expect(local.nextUp?.id == 2)
        let group = local.seasons.first { $0.id == .numbered(1) }!
        let season = TMDBSeasonDetails(seasonNumber: 1, episodes: [
            TMDBEpisodeDetails(number: 2, name: "Two", overview: "About two", airDate: "2019-03-04", runtimeMinutes: 44, still: nil),
            TMDBEpisodeDetails(number: 3, name: "Three", overview: nil, airDate: nil, runtimeMinutes: 40, still: nil),
            TMDBEpisodeDetails(number: 4, name: "Four", overview: nil, airDate: nil, runtimeMinutes: 40, still: nil),
        ])
        let rows = TitleDetailEpisodes.rows(group: group, local: local, season: season, tmdbReady: true, missing: [], locale: Locale(identifier: "en_US"))
        #expect(rows.map(\.id) == [1, 2, 3, 4])
        #expect(rows.map(\.isNextUp) == [false, true, false, false])
        #expect(rows[0].status == .watched && rows[0].caption.hasPrefix("/Volumes") == false)
        #expect(rows[1].title == TitleDetailText.episode(2) + " · Two" && rows[1].overview == .text("About two"))
        #expect(rows[1].status == .remaining(HomeRules.remainingText(seconds: 1800)!) && rows[1].progress == 900.0 / 2700.0)
        #expect(rows[2].title == FL("第 \(3)–\(4) 集") + " · Three / Four" && rows[2].caption.contains(FL("一个文件")) && rows[2].overview == .placeholder)
        // Episode 6 has no TMDB entry: it stays local (file name and badges, no placeholder invented).
        #expect(rows[3].caption == "f4.mkv" && !rows[3].badges.isEmpty && rows[3].overview == .placeholder)
        #expect(rows[1].accessibilityLabel.hasPrefix(TitleDetailText.nextUp))
        let noSeason = TitleDetailEpisodes.rows(group: group, local: local, season: nil, tmdbReady: false, missing: [], locale: Locale(identifier: "en_US"))
        #expect(noSeason.allSatisfy { $0.overview == .none && $0.caption.hasSuffix(".mkv") })
    }

    /// Regression: file names without a season (`[Group][Title][01]`, how most anime releases are named) formed the unnumbered group,
    /// which never asked TMDB for a season, so those titles had no episode names, overviews or stills although TMDB has them.
    @Test func unnumberedEpisodeNumbersMapToSeasonOneThenOnAcrossTheSeasons() throws {
        let seasons = [TMDBSeasonSummary(seasonNumber: 0, episodeCount: 3), TMDBSeasonSummary(seasonNumber: 1, episodeCount: 12),
                       TMDBSeasonSummary(seasonNumber: 2, episodeCount: 12)]
        #expect(TitleDetailEpisodes.tmdbPosition(ofUnnumbered: 1, seasons: seasons)! == (1, 1))
        #expect(TitleDetailEpisodes.tmdbPosition(ofUnnumbered: 12, seasons: seasons)! == (1, 12))
        #expect(TitleDetailEpisodes.tmdbPosition(ofUnnumbered: 13, seasons: seasons)! == (2, 1), "absolute numbering goes on in season 2")
        #expect(TitleDetailEpisodes.tmdbPosition(ofUnnumbered: 25, seasons: seasons) == nil, "beyond the last season")
        #expect(TitleDetailEpisodes.tmdbPosition(ofUnnumbered: 0, seasons: seasons) == nil)
        #expect(TitleDetailEpisodes.tmdbPosition(ofUnnumbered: 5, seasons: []) == nil, "a film has no seasons")
        #expect(TitleDetailEpisodes.tmdbPosition(ofUnnumbered: 40, seasons: [TMDBSeasonSummary(seasonNumber: 1)])! == (1, 40), "no count: season 1 takes it")
        #expect(TitleDetailEpisodes.tmdbPosition(ofUnnumbered: 3, seasons: [TMDBSeasonSummary(seasonNumber: 2, episodeCount: 4)])! == (2, 3),
                "the first regular season, whatever its number")

        let local = series([file(1, episode: 1, watched: true), file(2, episode: 2), file(3, episode: 13)])
        let group = local.seasons.first { $0.id == .unnumbered }!
        #expect(TitleDetailEpisodes.tmdbSeasons(forUnnumbered: group, seasons: seasons) == [1, 2])
        let still = try #require(TMDBDetailImage(kind: .still, path: "/still1.jpg"))
        let one = TMDBSeasonDetails(seasonNumber: 1, episodes: [TMDBEpisodeDetails(number: 1, name: "Talk", overview: "About one", airDate: "2009-10-02",
                                                                                  runtimeMinutes: 24, still: still)])
        let rows = TitleDetailEpisodes.rows(group: group, local: local, season: nil, tmdbReady: true, missing: [], unnumberedSeasons: [1: one],
                                            tmdbSeasons: seasons, locale: Locale(identifier: "en_US"))
        #expect(rows[0].title == TitleDetailText.episode(1) + " · Talk" && rows[0].overview == .text("About one") && rows[0].still == still)
        #expect(rows[1].title == TitleDetailText.episode(2) && rows[1].overview == .placeholder, "season 1 is there but has no entry for it")
        #expect(rows[2].title == TitleDetailText.episode(13) && rows[2].overview == .none, "season 2 has not arrived yet")
        // Without TMDB's season list (no match, or a drive page) the group stays local as before.
        let plain = TitleDetailEpisodes.rows(group: group, local: local, season: nil, tmdbReady: true, missing: [], unnumberedSeasons: [1: one],
                                             locale: Locale(identifier: "en_US"))
        #expect(plain.allSatisfy { $0.still == nil && $0.overview == .none && $0.caption.hasSuffix(".mkv") })
    }

    @Test func missingFilesAreNotPlayableAndSaySo() {
        let local = series([file(1, season: 1, episode: 1)])
        let row = TitleDetailEpisodes.rows(group: local.seasons[0], local: local, season: nil, tmdbReady: false, missing: [1]).first!
        #expect(row.isMissing && !row.canReveal && row.accessibilityValue == FL("找不到文件"))
        let files = TitleDetailFiles.rows(local: local, missing: [1])
        #expect(files[0].isMissing && !files[0].canReveal)
        #expect(TitleDetailFiles.missingLine(folder: "/x") == FL("找不到文件") + " · " + FL("原位置 \(verbatim: "/x")"))
    }

    @Test func seasonPickerOrderInitialSelectionAndSingleGroup() {
        let local = series([file(1, season: 0, episode: 1, special: true), file(2, season: 1, episode: 1, watched: true), file(3, season: 2, episode: 1), file(4, name: "x.mkv")], preferred: 3)
        #expect(TitleDetailEpisodes.options(local).map(\.id) == [.specials, .numbered(1), .numbered(2), .unnumbered])
        #expect(TitleDetailEpisodes.initialSeason(local) == .numbered(2))
        let one = series([file(1, season: 1, episode: 1)])
        #expect(TitleDetailEpisodes.options(one).isEmpty && TitleDetailEpisodes.initialSeason(one) == .numbered(1))
    }

    @Test func fileBadgesTellUnknownFromNone() {
        let unknown = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/a.mkv"), title: "a", technical: .init(audioTrackCount: nil, subtitleTrackCount: nil))
        #expect(TitleDetailFormat.badges(unknown) == [FL("音轨数未知"), FL("字幕数未知")])
        #expect(TitleDetailFormat.badges(file(1)).suffix(2) == [FL("\(2) 条音轨"), FL("无字幕")])
    }

    @Test func homeRowsShowDriveTitleAndNameNeverHostAndHideUnknownTrackCounts() throws {
        struct FakeDrives: RemoteDriveResolving {
            let ownedHost: String
            let driveName: String
            func owns(_ url: URL) -> Bool { url.host == ownedHost }
            func driveID(of url: URL) -> String? { owns(url) ? "drive-1" : nil }
            func displayName(of url: URL) -> String? { owns(url) ? driveName : nil }
            func resolve(_ source: MediaSource) async throws -> MediaSource { source }
        }
        let drives = FakeDrives(ownedHost: "127.0.0.1", driveName: "演示网盘")
        var components = URLComponents()
        components.scheme = "http"; components.host = "127.0.0.1"; components.port = 18686
        components.path = "/动漫/（2007）晴空物语/【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】.mkv"
        let epURL = try #require(components.url)
        let webURL = try #require(URL(string: "https://media.example.org/watch/123"))

        // Shared helper: drive-owned URL -> drive name; web link -> host; file URL -> nil (callers keep local folder text).
        let localFileURL = URL(fileURLWithPath: "/tmp/Movies/a.mkv")
        #expect(drives.sourceLabel(for: epURL) == "演示网盘")
        #expect(drives.sourceLabel(for: webURL) == "media.example.org")
        #expect(drives.sourceLabel(for: localFileURL) == nil)
        #expect(TitleDetailFormat.secondaryLocation(of: localFileURL, drives: drives) == TitleDetailFormat.folder(of: localFileURL))

        // defaultVolumeName: startup volume, /Volumes/X, and a path that only contains "Volumes" deeper down.
        let startupVolume = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName
        #expect(TitleDetailFormat.defaultVolumeName(of: localFileURL) == startupVolume)
        #expect(TitleDetailFormat.defaultVolumeName(of: URL(fileURLWithPath: "/Volumes/Archive/Show/ep1.mkv")) == "Archive")
        #expect(TitleDetailFormat.defaultVolumeName(of: URL(fileURLWithPath: "/private/fixture/Volumes/Fake/ep1.mkv")) == startupVolume)

        // Home file row with title and empty title (decoded last path component), unknown tracks hidden, zero shown.
        let titled = TitleDetailFile(id: 1, url: epURL, title: "晴空剧场版",
                                     technical: .init(container: "mkv", audioTrackCount: nil, subtitleTrackCount: 0))
        let untitled = TitleDetailFile(id: 2, url: epURL, title: "",
                                       technical: .init(container: "mkv", audioTrackCount: 2, subtitleTrackCount: nil))
        let filmLocal = TitleDetailLocal(titleKey: "film", displayTitle: "晴空剧场版", kind: .film, files: [titled, untitled])
        let fileRows = TitleDetailFiles.rows(local: filmLocal, missing: [], drives: drives)
        #expect(fileRows[0].name == "晴空剧场版" && !fileRows[0].name.contains("127.0.0.1"))
        #expect(fileRows[0].folder == "演示网盘")
        #expect(fileRows[0].badges == ["MKV", FL("无字幕")], "unknown audio count is hidden, zero subtitle count still shows")
        #expect(fileRows[1].name == "【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】.mkv")
        #expect(fileRows[1].folder == "演示网盘")
        #expect(fileRows[1].badges == ["MKV", FL("\(2) 条音轨")], "unknown subtitle count is hidden, known audio count still shows")

        // Home episode row: shows episodeTitle, drive name in secondary slot/caption, never host, unknown counts hidden.
        let ep = TitleDetailFile(id: 10, url: epURL, title: "【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】",
                                 season: 1, episode: 1, episodeTitle: "起跑的少女",
                                 technical: .init(container: "mkv", audioTrackCount: nil, subtitleTrackCount: nil))
        let seriesLocal = TitleDetailLocal(titleKey: "晴空物语|2007", displayTitle: "晴空物语", year: 2007, kind: .series, files: [ep])
        let epRows = TitleDetailEpisodes.rows(group: seriesLocal.seasons[0], local: seriesLocal, season: nil, tmdbReady: false, missing: [], drives: drives)
        #expect(epRows[0].title == TitleDetailText.episode(1) + " · 起跑的少女")
        #expect(!epRows[0].caption.contains("127.0.0.1"))
        #expect(epRows[0].caption.contains("演示网盘"))
        #expect(epRows[0].folder == "演示网盘")
        #expect(epRows[0].badges == ["MKV"], "unknown audio and subtitle counts are hidden on Home episode rows")
    }

    @Test func detailsRowsAreOnlyThoseTMDBGave() {
        let local = TitleDetailLocal(titleKey: "f", displayTitle: "Film", kind: .film, files: [file(1)])
        #expect(TitleDetailInfo.rows(local: local, tmdb: nil).isEmpty)
        var tmdb = TMDBTitleDetails()
        tmdb.title = "Film"
        tmdb.originalTitle = "Film"
        tmdb.runtimeMinutes = 90
        #expect(TitleDetailInfo.rows(local: local, tmdb: tmdb).map(\.label) == [FL("片长")])
        tmdb.originalTitle = "Original"
        tmdb.releaseDate = "2020-09-17"
        #expect(TitleDetailInfo.rows(local: local, tmdb: tmdb).map(\.label) == [FL("原名"), FL("上映日期"), FL("片长")])
    }

    @Test func layoutBreakpointsAndStickyPlay() {
        #expect(TitleDetailLayout.isCompact(innerWidth: 699) && !TitleDetailLayout.isCompact(innerWidth: 700))
        #expect(TitleDetailLayout.sectionWidth(innerWidth: 1600) == 1100 && TitleDetailLayout.sectionWidth(innerWidth: 900) == 900)
        #expect(TitleDetailLayout.showsStickyPlay(buttonsBottom: 40) && !TitleDetailLayout.showsStickyPlay(buttonsBottom: 400))
        #expect(TitleDetailLayout.detailColumns(innerWidth: 699) == 2 && TitleDetailLayout.detailColumns(innerWidth: 1008) == 3)
        #expect(!TitleDetailLayout.castOverflows(count: 3, itemWidth: 88, available: 1008) && TitleDetailLayout.castOverflows(count: 12, itemWidth: 88, available: 1008))
        #expect(TitleDetailLayout.textColumnEnd(compact: false, cardWidth: 1008) == CGFloat(758))
    }

    // MARK: Contrast

    private func luminance(_ c: (Double, Double, Double)) -> Double {
        func lin(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(c.0) + 0.7152 * lin(c.1) + 0.0722 * lin(c.2)
    }

    /// Secondary text (white at 72 %) and white text over a pure white, yellow, cyan and light grey picture, through the grading of the blurred copy,
    /// the sharp backdrop wherever the mask lets it show (it may sit under the text column: the worst case is the brightest picture at full
    /// exposure) and the detail scrim, from the card's left edge to the end of the text column, wide and compact.
    @Test func cardTextKeepsFourAndAHalfToOneOverBrightPictures() {
        let pictures: [(String, (Double, Double, Double))] = [("white", (1, 1, 1)), ("yellow", (1, 1, 0)), ("cyan", (0, 1, 1)), ("grey", (0.9, 0.9, 0.9))]
        for compact in [false, true] {
            for width in [1008.0, 908.0, 576.0, 1400.0] {
                let stops = TitleDetailLayout.scrimStops(compact: compact, cardWidth: width)
                let mask = TitleDetailLayout.artMaskStops(compact: compact, cardWidth: width)
                let drawsArt = TitleDetailLayout.showsSharpArt(compact: compact, cardWidth: width)
                let end = Double(TitleDetailLayout.textColumnEnd(compact: compact, cardWidth: width) / width)
                for (name, c) in pictures {
                    let gain = HomeBackdrop.gain(forMean: HomeBackdrop.luma(c.0, c.1, c.2))
                    let g = HomeBackdrop.grade(c.0, c.1, c.2, gain: gain)
                    let exposure = HomeBackdrop.artExposure(forGain: gain)
                    let sharp = (min(c.0 * exposure, 1), min(c.1 * exposure, 1), min(c.2 * exposure, 1))
                    for x in stride(from: 0.0, through: end, by: 0.02) {
                        let alpha = !drawsArt || x <= mask.clearUntil ? 0 : min((x - mask.clearUntil) / max(mask.opaqueFrom - mask.clearUntil, 1e-9), 1)
                        let keep = 1 - TitleDetailLayout.scrimOpacity(at: x, in: stops)
                        let ground = (sharp.0 * alpha + g.0 * (1 - alpha), sharp.1 * alpha + g.1 * (1 - alpha), sharp.2 * alpha + g.2 * (1 - alpha))
                        let bg = (ground.0 * keep, ground.1 * keep, ground.2 * keep)
                        for textAlpha in [1.0, FlayerPalette.OnImage.heroTextSecondaryOpacity] {
                            let text = (textAlpha + (1 - textAlpha) * bg.0, textAlpha + (1 - textAlpha) * bg.1, textAlpha + (1 - textAlpha) * bg.2)
                            let ratio = (luminance(text) + 0.05) / (luminance(bg) + 0.05)
                            #expect(ratio >= 4.5, "\(name) compact \(compact) width \(width) x \(x) art \(alpha) text \(textAlpha) ratio \(ratio)")
                        }
                    }
                }
            }
        }
    }

    @Test func theSharpBackdropShowsOnlyWhereThereIsRoomForIt() {
        for width in [908.0, 1008.0, 1400.0] as [CGFloat] {
            let mask = TitleDetailLayout.artMaskStops(compact: false, cardWidth: width)
            #expect(mask.clearUntil == FlayerMetrics.detailArtClearFraction)
            #expect(abs((mask.opaqueFrom - mask.clearUntil) * Double(width) - Double(FlayerMetrics.detailArtFadeLength)) < 0.001)
            // The picture shows across the right part of the card, not a strip at its edge.
            #expect(TitleDetailLayout.showsSharpArt(compact: false, cardWidth: width))
            #expect(width * CGFloat(1 - mask.clearUntil) >= 3 * FlayerMetrics.detailArtFadeLength)
        }
        #expect(!TitleDetailLayout.showsSharpArt(compact: false, cardWidth: 200))
        #expect(!TitleDetailLayout.showsSharpArt(compact: false, cardWidth: 0))
    }

    /// 接着看 and the text of the selected (next-up) row sit on `selectedFill` over the page ground: the pairs the row uses, in all four appearances.
    @Test func nextUpRowTextKeepsFourAndAHalfToOneOnTheSelectedFill() {
        typealias C = FlayerContrastTests
        for (label, name) in C.appearances {
            let page = C.resolve(FlayerPalette.Surface.nsBackground, name)
            let fill = C.resolve(FlayerPalette.Surface.selectedFill, name).over(page)
            for (token, color) in [("text", FlayerPalette.Surface.nsText), ("textSecondary", FlayerPalette.Surface.nsTextSecondary), ("textTertiary", FlayerPalette.Surface.nsTextTertiary)] {
                let ratio = C.ratio(C.resolve(color, name).over(fill), fill)
                #expect(ratio >= 4.5, "\(label): \(token) on the selected fill is \(ratio)")
            }
            // The marker is not text: it only needs the 3:1 of an icon.
            let marker = C.ratio(C.resolve(FlayerPalette.Surface.nsAccent, name), fill)
            #expect(marker >= 2.9, "\(label): the accent marker on the selected fill is \(marker)")
        }
    }

    @Test func theRowMenuListsWhatTheRowCanDo() {
        typealias M = TitleDetailRowMenu
        #expect(M.entries(isMissing: true, offersFromStart: true, canReveal: true).isEmpty)
        #expect(M.entries(isMissing: false, offersFromStart: false, canReveal: false) == [.play])
        #expect(M.entries(isMissing: false, offersFromStart: true, canReveal: true) == [.play, .playFromStart, .reveal])
        #expect(M.title(of: .playFromStart) == TitleDetailText.playFromStart)
    }

    @Test func mergedEpisodeRowShowsAlsoOnTextAndAlternatePlayMenuItems() throws {
        struct FakeDrives: RemoteDriveResolving {
            func owns(_ url: URL) -> Bool { url.host == "127.0.0.1" }
            func driveID(of url: URL) -> String? { owns(url) ? "d1" : nil }
            func displayName(of url: URL) -> String? { owns(url) ? "演示云盘" : nil }
            func resolve(_ source: MediaSource) async throws -> MediaSource { source }
        }
        let drives = FakeDrives()
        let localURL = URL(fileURLWithPath: "/Volumes/Archive/Show/Starlight S01E01.mkv")
        let driveURL = try #require(URL(string: "http://127.0.0.1:18688/Show/Starlight%20S01E01.mkv"))
        let localEp = TitleDetailFile(id: 1, url: localURL, title: "Starlight S01E01", season: 1, episode: 1,
                                      technical: .init(container: "mkv", resolution: .init(width: 1920, height: 1080)))
        let driveEp = TitleDetailFile(id: 2, url: driveURL, title: "Starlight S01E01", season: 1, episode: 1)

        // Local primary -> secondary text names the drive ("also on 演示云盘").
        let localPrimary = TitleDetailLocal(titleKey: "starlight", displayTitle: "Starlight", kind: .series,
                                            files: [localEp, driveEp], fileExists: { $0 == localURL })
        let rows = TitleDetailEpisodes.rows(group: localPrimary.seasons[0], local: localPrimary, season: nil,
                                            tmdbReady: false, missing: [], drives: drives)
        #expect(rows.count == 1)
        #expect(rows[0].caption.contains(FL("另存于 \(verbatim: "演示云盘")")))
        #expect(rows[0].alternates == [.init(url: driveURL, label: "演示云盘")])
        #expect(rows[0].canRemoveFromRecent)

        let menu = TitleDetailRowMenu.entries(
            isMissing: false, offersFromStart: false, canReveal: rows[0].canReveal,
            marking: .init(isWatched: rows[0].isWatched, includesCopyName: false),
            alternates: rows[0].alternates, canRemoveFromRecent: rows[0].canRemoveFromRecent
        )
        #expect(menu == [.play, .playAlternate(url: driveURL, label: "演示云盘"), .reveal, .markWatched, .removeFromRecent])
        #expect(TitleDetailRowMenu.title(of: .playAlternate(url: driveURL, label: "演示云盘")) == FL("从 \(verbatim: "演示云盘") 播放"))

        // With TMDB metadata, secondary text still includes "also on 演示云盘".
        let season = TMDBSeasonDetails(seasonNumber: 1, episodes: [
            TMDBEpisodeDetails(number: 1, name: "First Light", overview: "Pilot", airDate: "2020-01-01", runtimeMinutes: 24, still: nil)
        ])
        let tmdbRows = TitleDetailEpisodes.rows(group: localPrimary.seasons[0], local: localPrimary, season: season,
                                                tmdbReady: true, missing: [], locale: Locale(identifier: "en_US"), drives: drives)
        #expect(tmdbRows[0].caption.contains(FL("另存于 \(verbatim: "演示云盘")")))

        // Drive primary (local missing) -> secondary text names the local volume ("Archive").
        let drivePrimary = TitleDetailLocal(titleKey: "starlight", displayTitle: "Starlight", kind: .series,
                                            files: [localEp, driveEp], fileExists: { _ in false })
        let driveRows = TitleDetailEpisodes.rows(group: drivePrimary.seasons[0], local: drivePrimary, season: nil,
                                                 tmdbReady: false, missing: [], drives: drives)
        #expect(driveRows[0].caption.contains(FL("另存于 \(verbatim: "Archive")")))
        #expect(driveRows[0].alternates == [.init(url: localURL, label: "Archive")])
    }

    @Test @MainActor func seriesSourcesDetailFixtureUsesInjectedDrivesForAllSixRows() throws {
        let item = HomeItem(id: 502, url: URL(fileURLWithPath: "/fixture/Night Ward.S01E02.1080p.mkv"), title: "Night Ward",
                            season: 1, episode: 2, duration: 2700, resumePosition: 1500, watched: false, lastPlayed: Date(timeIntervalSince1970: 1_799_000_502))
        let title = HomeTitle(key: "night-ward", memberKeys: ["night-ward"], displayTitle: "Night Ward", kind: .series, guess: .series, year: 2019,
                              items: [item], resumeItem: item, lastPlayed: item.lastPlayed, progress: 1500.0 / 2700.0,
                              isFinished: false, isUnfinished: true, remainingSeconds: 1200, caption: .year(2019), canReveal: true)
        let fixture = FlayerRenderDetail.fixture(.seriesSources, title: title)
        let model = TitleDetailModel(title: title, home: nil, fixture: fixture)
        let group = try #require(model.local.seasons.first)
        #expect(model.local.seasons.count == 1)
        let rows = TitleDetailEpisodes.rows(group: group, local: model.local, season: nil, tmdbReady: false, missing: [], drives: model.drives)
        #expect(rows.count == 6)

        // Row 1: watched local file, 2 audio / 3 subtitles
        #expect(rows[0].status == .watched)
        #expect(rows[0].badges.contains(FL("\(2) 条音轨")) && rows[0].badges.contains(FL("\(3) 条字幕")))
        // Row 2: resumable local primary + alternate on Archive Drive
        #expect(rows[1].isNextUp && rows[1].isResumable)
        #expect(rows[1].caption.contains(FL("另存于 \(verbatim: "Archive Drive")")))
        // Row 3: drive file only (Archive Drive), played, 1 audio / 0 subtitles
        #expect(rows[2].caption == "Night Ward S01E03 · Archive Drive")
        #expect(rows[2].badges.contains(FL("\(1) 条音轨")) && rows[2].badges.contains(FL("无字幕")))
        // Row 4: drive file only (Archive Drive), listed never played (ephemeral id, no track counts)
        #expect(rows[3].id < 0 && rows[3].caption == "Night Ward S01E04 · Archive Drive")
        #expect(rows[3].badges == ["MKV"])
        // Row 5: local file, listed never played (ephemeral id, no track counts)
        #expect(rows[4].id < 0 && rows[4].badges == ["MKV"])
        // Row 6: watched local primary + alternate on Cloud Box
        #expect(rows[5].status == .watched)
        #expect(rows[5].caption.contains(FL("另存于 \(verbatim: "Cloud Box")")))
        #expect(rows[5].badges.contains(FL("\(1) 条音轨")) && rows[5].badges.contains(FL("无字幕")))
    }

    // MARK: - Specials & Season 0 matching

    private func parsedLocalFile(id: Int64, path: String, duration: Double = 0, watched: Bool = false) -> TitleDetailFile {
        let url = URL(fileURLWithPath: path)
        let parsed = MediaTitleParser.parse(url: url, maxYear: 2027)
        let ext = url.pathExtension.lowercased()
        return TitleDetailFile(
            id: id,
            url: url,
            title: url.deletingPathExtension().lastPathComponent,
            season: parsed.season,
            seasonEnd: parsed.seasonEnd,
            episode: parsed.episode,
            episodeEnd: parsed.episodeEnd,
            episodeTitle: parsed.episodeTitle,
            isSpecial: parsed.kind == .special,
            fractionalEpisode: parsed.fractionalEpisode,
            specialTag: parsed.specialTag,
            duration: duration,
            watched: watched,
            technical: .init(container: ext.isEmpty ? nil : ext)
        )
    }

    @Test func seriesXEndToEndSpecialsMatchFortyFourTMDBEntriesAndLeaveUnnamedOVAUnmatched() throws {
        let base = "/private/fixture/动漫/（2006）星环战记/S01"
        var allFiles: [TitleDetailFile] = (1...25).map { ep in
            parsedLocalFile(
                id: Int64(ep),
                path: String(format: "%@/【S01】【%02d】【起点%02d】【HEVC 3840×2160P FLAC】.mkv", base, ep, ep),
                watched: ep == 1
            )
        }
        let f85 = parsedLocalFile(id: 101, path: "\(base)/【S01】【08.5】【面具 の 轨迹】【HEVC 3840×2160P FLAC】.mkv")
        let f175 = parsedLocalFile(id: 102, path: "\(base)/【S01】【17.5】【面具 の 真相】【HEVC 3840×2160P FLAC】.mkv")
        let fOVAEmpty = parsedLocalFile(id: 103, path: "\(base)/【S01】【OVA】【】【HEVC 3840×2160P FLAC】.mkv")
        let fOVATitled = parsedLocalFile(id: 104, path: "\(base)/【S01】【OVA】【星之梦境】【HEVC 3840×2160P FLAC】星之梦境.mkv")
        allFiles.append(contentsOf: [f85, f175, fOVAEmpty, fOVATitled])

        let local = TitleDetailLocal(titleKey: "星环战记|2006", displayTitle: "星环战记", year: 2006, kind: .series,
                                     files: allFiles, fileExists: { _ in true })
        // Season 1 holds strictly episodes 1...25, and nextUp skips specials.
        let s1 = try #require(local.seasons.first { $0.id == .numbered(1) })
        #expect(s1.episodes.map(\.episode) == Array(1...25))
        #expect(local.nextUp?.id == 2 && local.nextUp?.season == 1)

        let specialsGroup = try #require(local.seasons.first { $0.id == .specials })
        #expect(specialsGroup.episodes.count == 4)

        let still1 = try #require(TMDBDetailImage(kind: .still, path: "/s0e01.jpg"))
        let still3 = try #require(TMDBDetailImage(kind: .still, path: "/s0e03.jpg"))
        let still7 = try #require(TMDBDetailImage(kind: .still, path: "/s0e07.jpg"))
        let still32 = try #require(TMDBDetailImage(kind: .still, path: "/s0e32.jpg"))
        var tmdbEpisodes: [TMDBEpisodeDetails] = []
        for n in 1...44 {
            switch n {
            case 1:
                tmdbEpisodes.append(.init(number: 1, name: "8.5 面具之轨迹", overview: "前半总集回顾", airDate: "2006-12-08", runtimeMinutes: 24, still: still1))
            case 3:
                tmdbEpisodes.append(.init(number: 3, name: "17.5 面具之真相", overview: "中段总集回顾", airDate: "2007-02-16", runtimeMinutes: 24, still: still3))
            case 7:
                tmdbEpisodes.append(.init(number: 7, name: "广播剧：Stage 8.75 泳池", overview: "泳池广播剧", airDate: "2007-03-01", runtimeMinutes: 6, still: still7))
            case 32:
                tmdbEpisodes.append(.init(number: 32, name: "星之梦境", overview: "梦境特别篇剧情", airDate: "2008-04-25", runtimeMinutes: 25, still: still32))
            default:
                tmdbEpisodes.append(.init(number: n, name: "花絮短片 \(n)", overview: "短片 \(n)", airDate: "2007-05-01", runtimeMinutes: 5, still: nil))
            }
        }
        let season0 = TMDBSeasonDetails(seasonNumber: 0, episodes: tmdbEpisodes)
        let summaries = [
            TMDBSeasonSummary(seasonNumber: 0, episodeCount: 44),
            TMDBSeasonSummary(seasonNumber: 1, episodeCount: 25),
        ]

        let rows = FlayerL10n.$override.withValue(.zhHans) {
            TitleDetailEpisodes.rows(
                group: specialsGroup, local: local, season: season0, tmdbReady: true, missing: [],
                tmdbSeasons: summaries, tmdbTitles: ["星环战记"], locale: Locale(identifier: "zh_CN")
            )
        }
        #expect(rows.count == 4)

        let row85 = try #require(rows.first { $0.id == 101 })
        #expect(row85.title == "第 8.5 集 · 面具之轨迹")
        #expect(row85.still == still1 && row85.overview == .text("前半总集回顾"))
        #expect(row85.caption.contains("24 分钟") && row85.caption.contains("2006") && row85.badges.isEmpty)

        let row175 = try #require(rows.first { $0.id == 102 })
        #expect(row175.title == "第 17.5 集 · 面具之真相")
        #expect(row175.still == still3 && row175.overview == .text("中段总集回顾") && row175.badges.isEmpty)

        let rowDream = try #require(rows.first { $0.id == 104 })
        #expect(rowDream.title == "星之梦境")
        #expect(rowDream.still == still32 && rowDream.overview == .text("梦境特别篇剧情") && rowDream.badges.isEmpty)
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(TitleDetailEpisodes.playLabel(for: rowDream) == "播放 星之梦境")
        }

        let rowOVA = try #require(rows.first { $0.id == 103 })
        #expect(rowOVA.title == "OVA" && !rowOVA.title.contains("【"))
        #expect(rowOVA.caption == "【S01】【OVA】【】【HEVC 3840×2160P FLAC】.mkv")
        #expect(rowOVA.badges == ["MKV"] && rowOVA.overview == .none && rowOVA.still == nil)
    }

    @Test func seriesYSoleUnnamedOVAMatchesViaTierFour() throws {
        let base = "/private/fixture/动漫/（2007）晴空物语"
        var files: [TitleDetailFile] = (1...24).map { ep in
            parsedLocalFile(id: Int64(ep), path: String(format: "%@/【S01】【%02d】【第%02d章】【HEVC 3840×2160 FLAC】.mkv", base, ep, ep))
        }
        let ova = parsedLocalFile(id: 201, path: "\(base)/【S01】【OVA】【】【HEVC 3840×2160 FLAC】.mkv")
        files.append(ova)

        let local = TitleDetailLocal(titleKey: "晴空物语|2007", displayTitle: "晴空物语", year: 2007, kind: .series,
                                     files: files, fileExists: { _ in true })
        let specials = try #require(local.seasons.first { $0.id == .specials })
        let still = try #require(TMDBDetailImage(kind: .still, path: "/y_ova.jpg"))
        let season0 = TMDBSeasonDetails(seasonNumber: 0, episodes: [
            .init(number: 1, name: "晴空物语 OVA", overview: "夏日特别篇", airDate: "2008-09-26", runtimeMinutes: 42, still: still),
        ])
        let rows = FlayerL10n.$override.withValue(.zhHans) {
            TitleDetailEpisodes.rows(
                group: specials, local: local, season: season0, tmdbReady: true, missing: [],
                tmdbSeasons: [TMDBSeasonSummary(seasonNumber: 0, episodeCount: 1)],
                tmdbTitles: ["晴空物语"], locale: Locale(identifier: "zh_CN")
            )
        }
        #expect(rows.count == 1)
        #expect(rows[0].title == "晴空物语 OVA")
        #expect(rows[0].still == still && rows[0].overview == .text("夏日特别篇") && rows[0].badges.isEmpty)
        #expect(rows[0].caption.contains("42 分钟") && rows[0].caption.contains("2008"))
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(TitleDetailEpisodes.playLabel(for: rows[0]) == "播放 晴空物语 OVA")
        }
    }

    @Test func specialMatcherAntiFalseMatchGuardsAndCustomTierExtensibility() {
        func specialFile(_ id: Int64, ep: Int? = nil, end: Int? = nil, frac: String? = nil, title: String? = nil, tag: String? = nil) -> TitleDetailFile {
            TitleDetailFile(id: id, url: URL(fileURLWithPath: "/private/fixture/Show/s\(id).mkv"), title: "s\(id)",
                            season: 0, episode: ep, episodeEnd: end, episodeTitle: title, isSpecial: true,
                            fractionalEpisode: frac, specialTag: tag)
        }
        func ep(_ n: Int, _ name: String) -> TMDBEpisodeDetails {
            TMDBEpisodeDetails(number: n, name: name, overview: nil, airDate: nil, runtimeMinutes: nil, still: nil)
        }

        // Tier 1: exact wins over range; two identical unmerged files tie and claim nothing.
        let t1Range = TitleDetailSpecialMatcher.match(
            files: [specialFile(1, ep: 1), specialFile(2, ep: 1, end: 2)],
            episodes: [ep(1, "SP 1")], expectedSeasonCount: 1, seriesTitles: ["Show"]
        )
        #expect(t1Range[1]?.number == 1 && t1Range[2] == nil)

        let t1Tie = TitleDetailSpecialMatcher.match(
            files: [specialFile(1, ep: 1), specialFile(2, ep: 1)],
            episodes: [ep(1, "SP 1")], expectedSeasonCount: 1, seriesTitles: ["Show"]
        )
        #expect(t1Tie.isEmpty)

        // Tier 2 boundaries: 8.5 never matches 8.75, 18.5, 85, 8, v1.8.5, 2006.8.5, 8.5.1, 2.0, 08.05.
        let nonMatchingNames = [
            "广播剧：Stage 8.75 泳池", "18.5 特别篇", "第 85 话", "第 8 话",
            "v1.8.5 修订", "2006.8.5 广播", "8.5.1 补丁", "2.0 音轨版", "08.05 访谈",
        ]
        let boundaryEpisodes = nonMatchingNames.enumerated().map { ep($0.offset + 1, $0.element) }
        let boundaryMatch = TitleDetailSpecialMatcher.match(
            files: [specialFile(10, frac: "8.5")],
            episodes: boundaryEpisodes, expectedSeasonCount: boundaryEpisodes.count, seriesTitles: ["Show"]
        )
        #expect(boundaryMatch.isEmpty, "strict numeric boundaries reject every near-miss")

        // Full-width decimal token matches 8.5.
        let fullWidthMatch = TitleDetailSpecialMatcher.match(
            files: [specialFile(10, frac: "8.5")],
            episodes: [ep(1, "８．５ 面具之轨迹")], expectedSeasonCount: 1, seriesTitles: ["Show"]
        )
        #expect(fullWidthMatch[10]?.number == 1)

        // Tier 2 many-to-one tie vs title-disambiguated winner.
        let t2Tie = TitleDetailSpecialMatcher.match(
            files: [specialFile(1, frac: "8.5"), specialFile(2, frac: "8.5")],
            episodes: [ep(1, "8.5 面具之轨迹")], expectedSeasonCount: 1, seriesTitles: ["Show"]
        )
        #expect(t2Tie.isEmpty)

        let t2Win = TitleDetailSpecialMatcher.match(
            files: [specialFile(1, frac: "8.5"), specialFile(2, frac: "8.5", title: "面具 の 轨迹")],
            episodes: [ep(1, "8.5 面具之轨迹")], expectedSeasonCount: 1, seriesTitles: ["Show"]
        )
        #expect(t2Win[2]?.number == 1 && t2Win[1] == nil)

        // Tier 2 one-to-many ambiguity vs disambiguation by episodeTitle.
        let two85 = [ep(1, "8.5 第一章回忆"), ep(2, "8.5 第二章回忆")]
        let t2Ambig = TitleDetailSpecialMatcher.match(
            files: [specialFile(1, frac: "8.5")], episodes: two85, expectedSeasonCount: 2, seriesTitles: ["Show"]
        )
        #expect(t2Ambig.isEmpty)
        let t2Disambig = TitleDetailSpecialMatcher.match(
            files: [specialFile(1, frac: "8.5", title: "第一章回忆")], episodes: two85, expectedSeasonCount: 2, seriesTitles: ["Show"]
        )
        #expect(t2Disambig[1]?.number == 1)

        // Fractional file with title must NOT match a different fractional episode via Tier 3.
        let t3CrossFrac = TitleDetailSpecialMatcher.match(
            files: [specialFile(1, frac: "8.5", title: "泳池派对")],
            episodes: [ep(7, "8.75 泳池派对")], expectedSeasonCount: 1, seriesTitles: ["Show"]
        )
        #expect(t3CrossFrac.isEmpty)

        // Tier 3 guards: bare generic tags, installment markers, digits, short titles, Traditional/Simplified, の↔之.
        for generic in ["OVA", "SP", "特别篇", "Recap", "123", "星", "abc"] {
            let m = TitleDetailSpecialMatcher.match(
                files: [specialFile(1, title: generic)],
                episodes: [ep(1, generic), ep(2, "其他")], expectedSeasonCount: 2, seriesTitles: ["Show"]
            )
            #expect(m.isEmpty, "generic/short title '\(generic)' must never match in Tier 3")
        }
        #expect(TitleDetailSpecialMatcher.match(
            files: [specialFile(1, title: "星之梦境 上")],
            episodes: [ep(1, "星之梦境 下")], expectedSeasonCount: 2, seriesTitles: ["Show"]
        ).isEmpty)
        #expect(TitleDetailSpecialMatcher.match(
            files: [specialFile(1, title: "星之梦境 前篇")],
            episodes: [ep(1, "星之梦境 后篇")], expectedSeasonCount: 2, seriesTitles: ["Show"]
        ).isEmpty)
        #expect(TitleDetailSpecialMatcher.match(
            files: [specialFile(1, title: "OVA 1")],
            episodes: [ep(1, "OVA 2")], expectedSeasonCount: 2, seriesTitles: ["Show"]
        ).isEmpty)
        #expect(TitleDetailSpecialMatcher.match(
            files: [specialFile(1, title: "Star Dream Part 1")],
            episodes: [ep(1, "Star Dream Part 2")], expectedSeasonCount: 2, seriesTitles: ["Show"]
        ).isEmpty)
        #expect(TitleDetailSpecialMatcher.match(
            files: [specialFile(1, title: "Star Dream I")],
            episodes: [ep(1, "Star Dream II")], expectedSeasonCount: 2, seriesTitles: ["Show"]
        ).isEmpty)

        // Traditional/Simplified, Hanzi-bounded の↔之, prefix stripping, and segment match all succeed.
        #expect(TitleDetailSpecialMatcher.match(
            files: [specialFile(1, title: "星之夢境"), specialFile(2, title: "面具 の 轨迹")],
            episodes: [ep(10, "星环战记 OVA：星之梦境"), ep(11, "特典：面具之轨迹")],
            expectedSeasonCount: 2, seriesTitles: ["星环战记"]
        ).mapValues(\.number) == [1: 10, 2: 11])

        // Tier 3 tie leaves both unmatched.
        #expect(TitleDetailSpecialMatcher.match(
            files: [specialFile(1, title: "星之梦境"), specialFile(2, title: "星之梦境")],
            episodes: [ep(1, "星之梦境")], expectedSeasonCount: 1, seriesTitles: ["Show"]
        ).isEmpty)

        // Real Tier 3 conflict (A exact on X and fuzzy on Y; B fuzzy on X only): A strictly wins X, B stays unmatched.
        let strictWinnerOnly = TitleDetailSpecialMatcher.match(
            files: [specialFile(1, title: "星环战记梦境篇"), specialFile(2, title: "星环战记梦境章")],
            episodes: [ep(1, "星环战记梦境篇"), ep(2, "星环战记梦影篇")],
            expectedSeasonCount: 2, seriesTitles: ["Show"]
        )
        #expect(strictWinnerOnly.mapValues(\.number) == [1: 1])

        // Real Tier 3 conflict exercising `allowsReassignment`:
        // File 1 is exact (1.0) on Ep #1; File 2 is segment-exact (0.95) on Ep #1 and fuzzy (6/7 ≈ 0.857) on Ep #2.
        // Pass 1: both prefer Ep #1 (0.95 - 0.857 >= 0.05), File 1 strictly wins Ep #1 (1.0 - 0.95 >= 0.05).
        // Pass 2 (only when allowsReassignment == true): File 2 reassigns to its remaining unclaimed Ep #2.
        let conflictFiles = [specialFile(1, title: "总章：星环战记梦境篇"), specialFile(2, title: "星环战记梦境篇")]
        let conflictEpisodes = [ep(1, "总章：星环战记梦境篇"), ep(2, "星环战记梦影篇")]
        let reassign = TitleDetailSpecialMatcher.match(
            files: conflictFiles,
            episodes: conflictEpisodes,
            expectedSeasonCount: 2, seriesTitles: ["Show"]
        )
        #expect(reassign.mapValues(\.number) == [1: 1, 2: 2])

        var noReassignTier = TitleDetailSpecialMatcher.episodeTitleTier
        noReassignTier.rule.allowsReassignment = false
        let withoutReassign = TitleDetailSpecialMatcher.match(
            files: conflictFiles,
            episodes: conflictEpisodes,
            expectedSeasonCount: 2, seriesTitles: ["Show"],
            tiers: [noReassignTier]
        )
        #expect(withoutReassign.mapValues(\.number) == [1: 1], "disabling allowsReassignment leaves the displaced file unmatched")

        // Tier 4 guards.
        #expect(TitleDetailSpecialMatcher.match(
            files: [specialFile(1, tag: "OVA"), specialFile(2, tag: "OVA")],
            episodes: [ep(1, "晴空物语 OVA")], expectedSeasonCount: 1, seriesTitles: ["晴空物语"]
        ).isEmpty, "2 unnamed OVAs vs 1 TMDB special -> neither matches")
        #expect(TitleDetailSpecialMatcher.match(
            files: [specialFile(1, title: "幕后花絮")],
            episodes: [ep(1, "晴空物语 OVA")], expectedSeasonCount: 1, seriesTitles: ["晴空物语"]
        ).isEmpty, "named special with non-matching title never force-matches in Tier 4")
        #expect(TitleDetailSpecialMatcher.match(
            files: [specialFile(1, frac: "8.5")],
            episodes: [ep(1, "晴空物语 OVA")], expectedSeasonCount: 1, seriesTitles: ["晴空物语"]
        ).isEmpty, "fractional file never force-matches unrelated sole special")
        #expect(TitleDetailSpecialMatcher.match(
            files: [specialFile(1, ep: 2)],
            episodes: [ep(1, "晴空物语 OVA")], expectedSeasonCount: 1, seriesTitles: ["晴空物语"]
        ).isEmpty, "explicit S00E02 never force-matches #1 in Tier 4")
        #expect(TitleDetailSpecialMatcher.match(
            files: [specialFile(1, tag: "OVA")],
            episodes: [ep(1, "晴空物语 OVA")], expectedSeasonCount: 2, seriesTitles: ["晴空物语"]
        ).isEmpty, "expectedSeasonCount > 1 blocks Tier 4")

        // Extensibility: a 5th custom candidate-edge tier appends cleanly without mutating the matcher engine.
        let customTier = TitleDetailSpecialMatcher.Tier(
            rule: .init(perFileMargin: 0.1, perEpisodeMargin: 0.1),
            candidates: { context, state in
                guard let f = state.remainingFiles(from: context.files).first(where: { $0.id == 99 }),
                      let e = state.unclaimedEpisodes(from: context.episodes).first(where: { $0.number == 7 }) else { return [] }
                return [.init(fileID: f.id, episodeNumber: e.number, score: 1.0)]
            }
        )
        let extended = TitleDetailSpecialMatcher.match(
            files: [specialFile(99, tag: "OVA"), specialFile(100, tag: "OVA")],
            episodes: [ep(7, "Extra A"), ep(8, "Extra B")],
            expectedSeasonCount: 2, seriesTitles: ["Show"],
            tiers: TitleDetailSpecialMatcher.defaultTiers + [customTier]
        )
        #expect(extended.mapValues(\.number) == [99: 7])
    }

    @Test func unmatchedSpecialFormattingLocalizationAndNoVerbatimCaptionDuplication() throws {
        let driveURL = try #require(URL(string: "http://127.0.0.1:18688/Show/dream.mkv"))
        struct FakeDrives: RemoteDriveResolving {
            func owns(_ url: URL) -> Bool { url.host == "127.0.0.1" }
            func driveID(of url: URL) -> String? { owns(url) ? "d1" : nil }
            func displayName(of url: URL) -> String? { owns(url) ? "演示网盘" : nil }
            func resolve(_ source: MediaSource) async throws -> MediaSource { source }
        }
        let files = [
            TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/private/fixture/Show/【S01】【08.5】【面具 の 轨迹】.mkv"),
                            title: "【S01】【08.5】【面具 の 轨迹】", season: 0, episodeTitle: "面具 の 轨迹",
                            isSpecial: true, fractionalEpisode: "8.5", technical: .init(container: "mkv")),
            TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/private/fixture/Show/09.5.mkv"),
                            title: "09.5", season: 0, isSpecial: true, fractionalEpisode: "9.5", technical: .init(container: "mkv")),
            TitleDetailFile(id: 3, url: driveURL, title: "星之梦境", season: 0, episodeTitle: "星之梦境",
                            isSpecial: true, specialTag: "OVA", technical: .init(container: "mkv")),
            TitleDetailFile(id: 4, url: URL(fileURLWithPath: "/private/fixture/Show/【S01】【OVA】【】.mkv"),
                            title: "【S01】【OVA】【】", season: 0, isSpecial: true, specialTag: "OVA", technical: .init(container: "mkv")),
            TitleDetailFile(id: 5, url: URL(fileURLWithPath: "/private/fixture/Show/Specials/a1b2c3d4e5f6.mkv"),
                            title: "a1b2c3d4e5f6", season: 0, isSpecial: true, technical: .init(container: "mkv")),
        ]
        let local = TitleDetailLocal(titleKey: "show", displayTitle: "Show", kind: .series, files: files, fileExists: { _ in true })
        let group = try #require(local.seasons.first { $0.id == .specials })

        FlayerL10n.$override.withValue(.zhHans) {
            let rows = TitleDetailEpisodes.rows(group: group, local: local, season: nil, tmdbReady: false, missing: [], drives: FakeDrives())
            #expect(rows.first { $0.id == 1 }?.title == "第 8.5 集 · 面具 の 轨迹")
            #expect(rows.first { $0.id == 2 }?.title == "第 9.5 集")
            let dreamRow = rows.first { $0.id == 3 }
            #expect(dreamRow?.title == "星之梦境")
            #expect(dreamRow?.caption == "演示网盘", "omits displayFileName when verbatim equal to row.title")
            #expect(rows.first { $0.id == 4 }?.title == "OVA")
            #expect(rows.first { $0.id == 4 }?.caption == "【S01】【OVA】【】.mkv")
            #expect(rows.first { $0.id == 5 }?.title == "特别篇")
            #expect(rows.allSatisfy { $0.overview == .none })
        }
        FlayerL10n.$override.withValue(.en) {
            let rows = TitleDetailEpisodes.rows(group: group, local: local, season: nil, tmdbReady: false, missing: [], drives: FakeDrives())
            #expect(rows.first { $0.id == 1 }?.title == "Episode 8.5 · 面具 の 轨迹")
            #expect(rows.first { $0.id == 2 }?.title == "Episode 9.5")
            #expect(rows.first { $0.id == 5 }?.title == "Specials")
        }
    }

    @Test func specialMatcherPropertyInvariants() {
        struct SeededPRNG {
            var state: UInt64
            mutating func next() -> UInt64 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return state
            }
            mutating func int(in range: Range<Int>) -> Int {
                range.lowerBound + Int(next() % UInt64(range.count))
            }
            mutating func shuffle<T>(_ array: [T]) -> [T] {
                var copy = array
                guard copy.count > 1 else { return copy }
                for i in stride(from: copy.count - 1, through: 1, by: -1) {
                    let j = int(in: 0..<(i + 1))
                    copy.swapAt(i, j)
                }
                return copy
            }
        }

        let defaultSeed: UInt64 = 0x5EED_0061
        let seed = ProcessInfo.processInfo.environment["FLAYER_SPECIAL_MATCHER_SEED"].flatMap(UInt64.init) ?? defaultSeed
        var rng = SeededPRNG(state: seed)

        let titlePool = ["星之梦境", "面具之轨迹", "面具 の 轨迹", "面具之真相", "夏日泳池", "星之夢境", "幕后花絮", "Dream Epilogue", "Behind the Scenes", "OVA", "SP", "A"]
        let fracPool = ["0.5", "4.5", "8.5", "8.75", "12.5", "17.5", "18.5"]

        for trial in 0..<200 {
            let fileCount = rng.int(in: 0..<21)
            let epCount = rng.int(in: 0..<31)

            var files: [TitleDetailFile] = []
            for i in 0..<fileCount {
                let kind = rng.int(in: 0..<5)
                let epNum: Int? = kind == 0 ? rng.int(in: 1..<15) : nil
                let frac: String? = kind == 1 ? fracPool[rng.int(in: 0..<fracPool.count)] : nil
                let title: String? = (kind == 2 || (kind == 1 && rng.int(in: 0..<2) == 0)) ? titlePool[rng.int(in: 0..<titlePool.count)] : nil
                let tag: String? = kind == 3 ? "OVA" : nil
                files.append(TitleDetailFile(
                    id: Int64(i + 1),
                    url: URL(fileURLWithPath: "/private/fixture/Show/f\(i + 1).mkv"),
                    title: "f\(i + 1)",
                    season: 0,
                    episode: epNum,
                    episodeTitle: title,
                    isSpecial: true,
                    fractionalEpisode: frac,
                    specialTag: tag
                ))
            }

            var episodes: [TMDBEpisodeDetails] = []
            for n in 1..<(epCount + 1) {
                let style = rng.int(in: 0..<4)
                let name: String
                switch style {
                case 0: name = "\(fracPool[rng.int(in: 0..<fracPool.count)]) \(titlePool[rng.int(in: 0..<titlePool.count)])"
                case 1: name = "星环战记 OVA：\(titlePool[rng.int(in: 0..<titlePool.count)])"
                case 2: name = titlePool[rng.int(in: 0..<titlePool.count)]
                default: name = "Stage \(fracPool[rng.int(in: 0..<fracPool.count)]) 特典 \(n)"
                }
                episodes.append(TMDBEpisodeDetails(number: n, name: name, overview: nil, airDate: nil, runtimeMinutes: nil, still: nil))
            }

            let expected = epCount > 0 ? epCount : nil
            let result = TitleDetailSpecialMatcher.match(files: files, episodes: episodes, expectedSeasonCount: expected, seriesTitles: ["星环战记"])
            let mapNumbers = result.mapValues(\.number)

            // 1. 1-to-1 injection: no TMDB episode number assigned to two distinct files.
            #expect(Set(mapNumbers.values).count == mapNumbers.count, "seed \(seed) trial \(trial): 1-to-1 violated")

            // 2. Permutation invariance: shuffling files and episodes gives the exact same assignment map.
            let shuffledResult = TitleDetailSpecialMatcher.match(
                files: rng.shuffle(files),
                episodes: rng.shuffle(episodes),
                expectedSeasonCount: expected,
                seriesTitles: ["星环战记"]
            ).mapValues(\.number)
            #expect(shuffledResult == mapNumbers, "seed \(seed) trial \(trial): permutation invariance violated")

            // 3. Boundary soundness: a Tier 2 match never pairs a.b with c.d where canonical(a.b) != canonical(c.d).
            let tier2Only = TitleDetailSpecialMatcher.match(
                files: files, episodes: episodes, expectedSeasonCount: expected, seriesTitles: ["星环战记"],
                tiers: [TitleDetailSpecialMatcher.fractionalNumberTier]
            )
            let filesByID = Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) })
            for (fileID, matchedEp) in tier2Only {
                let frac = filesByID[fileID]?.fractionalEpisode
                let epTokens = matchedEp.name.map(TitleDetailSpecialMatcher.extractFractionalTokens(from:)) ?? []
                #expect(frac != nil && epTokens.contains(frac!), "seed \(seed) trial \(trial): Tier 2 boundary violated")
            }
            for (fileID, matchedEp) in result {
                if let frac = filesByID[fileID]?.fractionalEpisode {
                    let epTokens = matchedEp.name.map(TitleDetailSpecialMatcher.extractFractionalTokens(from:)) ?? []
                    #expect(epTokens.isEmpty || epTokens.contains(frac), "seed \(seed) trial \(trial): fractional cross-match violated")
                }
            }
        }

        // 4. Drive isolation: local.isDrive == true never runs special matching.
        let driveLocal = TitleDetailLocal(
            titleKey: "drive:1", displayTitle: "晴空物语", year: 2007, kind: .series,
            files: [TitleDetailFile(id: -1, url: URL(string: "https://drive.example/dav/ova.mkv")!, title: "【S01】【OVA】【】.mkv",
                                    season: 0, isSpecial: false)],
            isDrive: true
        )
        let driveGroup = TitleDetailSeason(id: .specials, episodes: driveLocal.files)
        let soleSeason0 = TMDBSeasonDetails(seasonNumber: 0, episodes: [.init(number: 1, name: "晴空物语 OVA", overview: "x", airDate: nil, runtimeMinutes: 24, still: nil)])
        let driveRows = TitleDetailEpisodes.rows(group: driveGroup, local: driveLocal, season: soleSeason0, tmdbReady: true, missing: [])
        #expect(driveRows.count == 1 && driveRows[0].title == "【S01】【OVA】【】.mkv" && driveRows[0].overview == .none)
    }

    @Test @MainActor func seasonZeroLoadsLazilyOnSelectionAndSkipsEagerStillPrefetch() async throws {
        actor RecordingTransport: ArtworkTransport {
            let responses: [String: ArtworkHTTPResponse]
            private(set) var paths: [String] = []
            private(set) var imagePaths: [String] = []
            init(_ responses: [String: ArtworkHTTPResponse]) { self.responses = responses }
            func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
                paths.append(request.url.path)
                if request.isImage { imagePaths.append(request.url.path) }
                return responses[request.url.path] ?? ArtworkHTTPResponse(status: 404)
            }
        }

        let rig = try HomeLibraryRig(label: "lazy-season-zero")
        defer { rig.finish() }
        let s01Dir = rig.root.appendingPathComponent("动漫/（2006）星环战记/S01", isDirectory: true)
        try FileManager.default.createDirectory(at: s01Dir, withIntermediateDirectories: true)
        let ep1Name = "【S01】【01】【起点】【HEVC 3840×2160P FLAC】.mkv"
        let r85Name = "【S01】【08.5】【面具 の 轨迹】【HEVC 3840×2160P FLAC】.mkv"
        try Data([0x00]).write(to: s01Dir.appendingPathComponent(ep1Name))
        try Data([0x00]).write(to: s01Dir.appendingPathComponent(r85Name))

        _ = try rig.insert(ep1Name, daysAgo: 1, duration: 1_440, position: 300, folder: s01Dir.path)
        _ = try rig.insert(r85Name, daysAgo: 2, duration: 1_440, folder: s01Dir.path)

        let artworkStore = try #require(rig.library.artworkStore)
        let sampleArtwork = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450))
        try artworkStore.store(sampleArtwork, key: "星环战记|2006", source: .online, provider: "tmdb", providerID: "1234",
                               contentFacts: PosterContentFacts(media: .tv, genreIDs: []))

        let season0Episodes: [[String: Any]] = (1...12).map { n in
            ["episode_number": n, "name": n == 1 ? "8.5 面具之轨迹" : "短片 \(n)", "overview": "简介", "air_date": "2006-12-08", "runtime": 24, "still_path": "/s0_\(n).jpg"]
        }
        let responses: [String: ArtworkHTTPResponse] = [
            "/3/tv/1234": ArtworkHTTPResponse(status: 200, body: FakeArtworkTransport.json([
                "id": 1234, "name": "星环战记", "original_language": "ja", "first_air_date": "2006-10-05",
                "seasons": [["season_number": 0, "episode_count": 12], ["season_number": 1, "episode_count": 25]]
            ])),
            "/3/tv/1234/credits": ArtworkHTTPResponse(status: 200, body: FakeArtworkTransport.json(["cast": [], "crew": []])),
            "/3/tv/1234/season/1": ArtworkHTTPResponse(status: 200, body: FakeArtworkTransport.json([
                "season_number": 1, "episodes": [["episode_number": 1, "name": "起点", "overview": "第一集", "still_path": "/s1_1.jpg"]]
            ])),
            "/3/tv/1234/season/0": ArtworkHTTPResponse(status: 200, body: FakeArtworkTransport.json([
                "season_number": 0, "episodes": season0Episodes
            ])),
        ]
        let transport = RecordingTransport(responses)
        let online = OnlineArtworkService(transport: transport, clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key),
                                          isSwitchOn: { true }, isolated: false, minimumInterval: 0)
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        OnlinePosterConsentFixture.accept(prefs)
        prefs.value.persistHistory = true

        let home = FlayerHomeService(
            library: rig.library, preferences: prefs, online: online,
            builder: HomeModelBuilder(fileExists: { FileManager.default.fileExists(atPath: $0.path) }, acceptsRemote: { _ in false }),
            isPassive: false
        )
        await home.model.refreshAndWait()
        let title = try #require(home.model.model.allTitles.first)

        struct SeasonWaitTimeoutError: Error {}

        func waitForSeason(_ number: Int, on model: TitleDetailModel, timeout: Duration = .seconds(5)) async throws {
            if model.completedSeasonLoads.contains(number) { return }
            var cancellable: AnyCancellable?
            var timeoutTask: Task<Void, Never>?
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                var resumed = false
                cancellable = model.$completedSeasonLoads.sink { loaded in
                    guard !resumed, loaded.contains(number) else { return }
                    resumed = true
                    timeoutTask?.cancel()
                    continuation.resume()
                }
                timeoutTask = Task { @MainActor in
                    try? await Task.sleep(for: timeout)
                    guard !resumed else { return }
                    resumed = true
                    cancellable?.cancel()
                    continuation.resume(throwing: SeasonWaitTimeoutError())
                }
            }
            _ = cancellable
            timeoutTask?.cancel()
        }

        // 1. Opening on Season 1 fetches Season 1 (and prefetches its still), NOT Season 0.
        let model = TitleDetailModel(title: title, home: home)
        await model.run()
        try await waitForSeason(1, on: model)
        #expect(model.selectedSeason == .numbered(1))
        #expect(model.seasonData[1] != nil)
        #expect(model.seasonData[0] == nil)
        #expect(model.requestedImageEntries.contains { $0.path == "/s1_1.jpg" }, "Season 1 still prefetch remains active")
        #expect(!model.requestedSeasonNumbers.contains(0), "Season 0 must stay lazy until selected")
        let pathsBefore = await transport.paths
        #expect(!pathsBefore.contains("/3/tv/1234/season/0"), "Season 0 must stay lazy until selected")

        // 2. Selecting `.specials` fetches Season 0 lazily and does NOT eagerly prefetch its 12 stills.
        model.select(season: .specials)
        try await waitForSeason(0, on: model)
        #expect(model.seasonData[0]?.episodes.count == 12)
        #expect(!model.requestedImageEntries.contains { $0.path.hasPrefix("/s0_") },
                "Season 0 must not eagerly prefetch all episode stills")
        let imagePathsAfterSpecials = await transport.imagePaths
        #expect(!imagePathsAfterSpecials.contains { $0.contains("/s0_") })
        model.stop()

        // 3. When `.specials` is the initially selected group (specials-only series), Season 0 loads automatically.
        let rigOnly = try HomeLibraryRig(label: "initial-season-zero")
        defer { rigOnly.finish() }
        let onlyDir = rigOnly.root.appendingPathComponent("动漫/（2006）星环战记/S01", isDirectory: true)
        try FileManager.default.createDirectory(at: onlyDir, withIntermediateDirectories: true)
        try Data([0x00]).write(to: onlyDir.appendingPathComponent(r85Name))
        _ = try rigOnly.insert(r85Name, daysAgo: 1, duration: 1_440, position: 300, folder: onlyDir.path)
        let storeOnly = try #require(rigOnly.library.artworkStore)
        try storeOnly.store(sampleArtwork, key: "星环战记|2006", source: .online, provider: "tmdb", providerID: "1234",
                            contentFacts: PosterContentFacts(media: .tv, genreIDs: []))

        let transportOnly = RecordingTransport(responses)
        let onlineOnly = OnlineArtworkService(transport: transportOnly, clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key),
                                              isSwitchOn: { true }, isolated: false, minimumInterval: 0)
        let prefsOnly = FlayerPreferencesStore(fileURL: rigOnly.root.appendingPathComponent("prefs.json"))
        OnlinePosterConsentFixture.accept(prefsOnly)
        prefsOnly.value.persistHistory = true
        let homeOnly = FlayerHomeService(
            library: rigOnly.library, preferences: prefsOnly, online: onlineOnly,
            builder: HomeModelBuilder(fileExists: { FileManager.default.fileExists(atPath: $0.path) }, acceptsRemote: { _ in false }),
            isPassive: false
        )
        await homeOnly.model.refreshAndWait()
        let onlyTitle = try #require(homeOnly.model.model.allTitles.first)
        let onlyModel = TitleDetailModel(title: onlyTitle, home: homeOnly)
        await onlyModel.run()
        try await waitForSeason(0, on: onlyModel)
        #expect(onlyModel.selectedSeason == .specials)
        #expect(onlyModel.seasonData[0]?.episodes.count == 12)
        #expect(onlyModel.requestedImageEntries.isEmpty, "initial Season 0 load also skips eager still prefetch")
        #expect(await transportOnly.imagePaths.isEmpty)
        onlyModel.stop()

        // 4. When TMDB is ready and reports no Season 0, selecting `.specials` skips `/season/0`.
        let rigNoS0 = try HomeLibraryRig(label: "no-season-zero")
        defer { rigNoS0.finish() }
        let noS0Dir = rigNoS0.root.appendingPathComponent("动漫/（2006）星环战记/S01", isDirectory: true)
        try FileManager.default.createDirectory(at: noS0Dir, withIntermediateDirectories: true)
        try Data([0x00]).write(to: noS0Dir.appendingPathComponent(ep1Name))
        try Data([0x00]).write(to: noS0Dir.appendingPathComponent(r85Name))
        _ = try rigNoS0.insert(ep1Name, daysAgo: 1, duration: 1_440, position: 300, folder: noS0Dir.path)
        _ = try rigNoS0.insert(r85Name, daysAgo: 2, duration: 1_440, folder: noS0Dir.path)
        let storeNoS0 = try #require(rigNoS0.library.artworkStore)
        try storeNoS0.store(sampleArtwork, key: "星环战记|2006", source: .online, provider: "tmdb", providerID: "1234",
                            contentFacts: PosterContentFacts(media: .tv, genreIDs: []))
        var noS0Responses = responses
        noS0Responses["/3/tv/1234"] = ArtworkHTTPResponse(status: 200, body: FakeArtworkTransport.json([
            "id": 1234, "name": "星环战记", "original_language": "ja", "first_air_date": "2006-10-05",
            "seasons": [["season_number": 1, "episode_count": 25]]
        ]))
        let transportNoS0 = RecordingTransport(noS0Responses)
        let onlineNoS0 = OnlineArtworkService(transport: transportNoS0, clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key),
                                              isSwitchOn: { true }, isolated: false, minimumInterval: 0)
        let prefsNoS0 = FlayerPreferencesStore(fileURL: rigNoS0.root.appendingPathComponent("prefs.json"))
        OnlinePosterConsentFixture.accept(prefsNoS0)
        prefsNoS0.value.persistHistory = true
        let homeNoS0 = FlayerHomeService(
            library: rigNoS0.library, preferences: prefsNoS0, online: onlineNoS0,
            builder: HomeModelBuilder(fileExists: { FileManager.default.fileExists(atPath: $0.path) }, acceptsRemote: { _ in false }),
            isPassive: false
        )
        await homeNoS0.model.refreshAndWait()
        let noS0Title = try #require(homeNoS0.model.model.allTitles.first)
        let noS0Model = TitleDetailModel(title: noS0Title, home: homeNoS0)
        await noS0Model.run()
        try await waitForSeason(1, on: noS0Model)
        noS0Model.select(season: .specials)
        #expect(!noS0Model.requestedSeasonNumbers.contains(0), "skips /season/0 synchronously when TMDB reports no Season 0")
        #expect(await !transportNoS0.paths.contains("/3/tv/1234/season/0"))
        noS0Model.stop()
    }

    @Test @MainActor func specialMatchesMemoizeAcrossReadsAndInvalidateWhenInputsChange() throws {
        let base = "/private/fixture/动漫/（2006）星环战记/S01"
        let r85 = parsedLocalFile(id: 101, path: "\(base)/【S01】【08.5】【面具 の 轨迹】【HEVC 3840×2160P FLAC】.mkv")
        let dream = parsedLocalFile(id: 102, path: "\(base)/【S01】【OVA】【星之梦境】【HEVC 3840×2160P FLAC】星之梦境.mkv")
        let local = TitleDetailLocal(
            titleKey: "星环战记|2006", displayTitle: "星环战记", year: 2006, kind: .series,
            files: [r85, dream], fileExists: { _ in true }
        )
        let specials = try #require(local.seasons.first { $0.id == .specials })
        let season0 = TMDBSeasonDetails(seasonNumber: 0, episodes: [
            .init(number: 1, name: "8.5 面具之轨迹", overview: "前半总集", airDate: nil, runtimeMinutes: 24, still: nil),
            .init(number: 32, name: "星之梦境", overview: "梦境特别篇", airDate: nil, runtimeMinutes: 25, still: nil),
        ])
        let tmdbDetails = TMDBTitleDetails(
            title: "星环战记",
            originalTitle: "星環戦記",
            originalLanguage: "ja",
            seasons: [TMDBSeasonSummary(seasonNumber: 0, episodeCount: 44)]
        )
        let homeTitle = HomeFixtures.title("【S01】【08.5】【面具 の 轨迹】【HEVC】.mkv")
        let fixture = TitleDetailFixture(
            local: local,
            enrichment: .ready(tmdbDetails, freshness: .fresh),
            seasons: [0: season0],
            selectedSeason: .specials
        )
        let model = TitleDetailModel(title: homeTitle, home: nil, fixture: fixture)

        // First call computes; repeated reads with the same specials group hit the cache.
        let first = model.specialMatches(for: specials)
        #expect(first.mapValues(\.number) == [101: 1, 102: 32])
        #expect(model.specialMatchComputations == 1)

        let second = model.specialMatches(for: specials)
        #expect(second == first)
        #expect(model.specialMatchComputations == 1, "repeated reads reuse memoized matches")

        // Changing watch/resume state on the same files keeps the cache valid.
        let watchedCopy = TitleDetailFile(
            id: r85.id, url: r85.url, title: r85.title, season: r85.season, episode: r85.episode,
            episodeTitle: r85.episodeTitle, isSpecial: r85.isSpecial, fractionalEpisode: r85.fractionalEpisode,
            specialTag: r85.specialTag, duration: r85.duration, resumePosition: 120, watched: true
        )
        let sameIdentityGroup = TitleDetailSeason(id: .specials, episodes: [watchedCopy, dream])
        #expect(model.specialMatches(for: sameIdentityGroup) == first)
        #expect(model.specialMatchComputations == 1)

        // Adding or changing a special file invalidates the cache and recomputes once.
        let r175 = parsedLocalFile(id: 103, path: "\(base)/【S01】【17.5】【面具 の 真相】【HEVC 3840×2160P FLAC】.mkv")
        let extendedGroup = TitleDetailSeason(id: .specials, episodes: [r85, dream, r175])
        _ = model.specialMatches(for: extendedGroup)
        #expect(model.specialMatchComputations == 2)
        _ = model.specialMatches(for: extendedGroup)
        #expect(model.specialMatchComputations == 2, "subsequent read of the updated group hits the refreshed cache")

        // Non-specials group never populates or increments the matcher.
        let s1Group = TitleDetailSeason(id: .numbered(1), episodes: [])
        #expect(model.specialMatches(for: s1Group).isEmpty)
        #expect(model.specialMatchComputations == 2)
    }

    @Test func stripLeadingFractionalHandlesPrefixesUnitsAndShowsLabelOnlyWhenEmpty() throws {
        let cases: [(fractional: String, input: String, expected: String)] = [
            ("8.5", "8.5 面具之轨迹", "面具之轨迹"),
            ("8.5", "08.5：面具之轨迹", "面具之轨迹"),
            ("8.5", "８．５ 面具之轨迹", "面具之轨迹"),
            ("8.5", "第 8.5 集", ""),
            ("8.5", "第8.5话 面具之轨迹", "面具之轨迹"),
            ("8.5", "第 8.5 話：面具之轨迹", "面具之轨迹"),
            ("8.5", "第8.5回面具之轨迹", "面具之轨迹"),
            ("8.5", "Episode 8.5", ""),
            ("8.5", "Episode 8.5: Mask Trails", "Mask Trails"),
            ("8.5", "EP 8.5 - Recap", "Recap"),
            ("8.5", "EP. 8.5 Recap", "Recap"),
            ("8.5", "E8.5: Recap", "Recap"),
            ("8.5", "E08.5", ""),
            ("8.5", "8.75 泳池", "8.75 泳池"),
            ("8.5", "面具之轨迹 (8.5)", "面具之轨迹 (8.5)"),
            ("8.5", "Episode 8.5.1 Patch", "Episode 8.5.1 Patch"),
        ]
        for c in cases {
            #expect(
                TitleDetailSpecialMatcher.stripLeadingFractional(c.fractional, from: c.input) == c.expected,
                "stripLeadingFractional(\(c.fractional), from: \(c.input))"
            )
        }

        // End-to-end through TitleDetailEpisodes.rows():
        // - `第 8.5 集` / `Episode 8.5` strip to empty and display the label only (no `第 8.5 集 · 第 8.5 集`).
        // - `第8.5话 面具之轨迹` strips the prefix+unit and displays `第 8.5 集 · 面具之轨迹`.
        let files = [
            TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/private/fixture/Show/08.5.mkv"),
                            title: "08.5", season: 0, episodeTitle: "本地副标题", isSpecial: true, fractionalEpisode: "8.5"),
            TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/private/fixture/Show/12.5.mkv"),
                            title: "12.5", season: 0, isSpecial: true, fractionalEpisode: "12.5"),
            TitleDetailFile(id: 3, url: URL(fileURLWithPath: "/private/fixture/Show/17.5.mkv"),
                            title: "17.5", season: 0, isSpecial: true, fractionalEpisode: "17.5"),
        ]
        let local = TitleDetailLocal(titleKey: "show", displayTitle: "Show", kind: .series, files: files, fileExists: { _ in true })
        let specials = try #require(local.seasons.first { $0.id == .specials })
        let season0 = TMDBSeasonDetails(seasonNumber: 0, episodes: [
            .init(number: 1, name: "第 8.5 集", overview: "总集篇一", airDate: nil, runtimeMinutes: 24, still: nil),
            .init(number: 2, name: "Episode 12.5", overview: "Recap 2", airDate: nil, runtimeMinutes: 24, still: nil),
            .init(number: 3, name: "第17.5话 面具之真相", overview: "总集篇三", airDate: nil, runtimeMinutes: 24, still: nil),
        ])
        FlayerL10n.$override.withValue(.zhHans) {
            let rows = TitleDetailEpisodes.rows(group: specials, local: local, season: season0, tmdbReady: true, missing: [])
            #expect(rows.first { $0.id == 1 }?.title == "第 8.5 集", "empty stripped remote shows label only")
            #expect(rows.first { $0.id == 2 }?.title == "第 12.5 集", "Episode 12.5 strips to empty and shows label only")
            #expect(rows.first { $0.id == 3 }?.title == "第 17.5 集 · 面具之真相")
        }
        FlayerL10n.$override.withValue(.en) {
            let rows = TitleDetailEpisodes.rows(group: specials, local: local, season: season0, tmdbReady: true, missing: [])
            #expect(rows.first { $0.id == 1 }?.title == "Episode 8.5")
            #expect(rows.first { $0.id == 2 }?.title == "Episode 12.5")
            #expect(rows.first { $0.id == 3 }?.title == "Episode 17.5 · 面具之真相")
        }
    }

    @Test func specialsRowsWithTMDBReadyAndNilSeasonStayLocalWithoutPlaceholders() throws {
        let files = [
            TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/private/fixture/Show/Specials/Show S00E01.mkv"),
                            title: "Show S00E01", season: 0, episode: 1, isSpecial: true, technical: .init(container: "mkv")),
            TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/private/fixture/Show/S01/【S01】【08.5】【面具 の 轨迹】.mkv"),
                            title: "08.5", season: 0, episodeTitle: "面具 の 轨迹", isSpecial: true, fractionalEpisode: "8.5", technical: .init(container: "mkv")),
            TitleDetailFile(id: 3, url: URL(fileURLWithPath: "/private/fixture/Show/S01/【S01】【OVA】【星之梦境】.mkv"),
                            title: "OVA Dream", season: 0, episodeTitle: "星之梦境", isSpecial: true, specialTag: "OVA", technical: .init(container: "mkv")),
            TitleDetailFile(id: 4, url: URL(fileURLWithPath: "/private/fixture/Show/S01/【S01】【OVA】【】.mkv"),
                            title: "OVA Empty", season: 0, isSpecial: true, specialTag: "OVA", technical: .init(container: "mkv")),
        ]
        let local = TitleDetailLocal(titleKey: "show", displayTitle: "Show", kind: .series, files: files, fileExists: { _ in true })
        let specials = try #require(local.seasons.first { $0.id == .specials })

        FlayerL10n.$override.withValue(.zhHans) {
            let rows = TitleDetailEpisodes.rows(group: specials, local: local, season: nil, tmdbReady: true, missing: [])
            #expect(rows.count == 4)
            #expect(rows.first { $0.id == 1 }?.title == "第 1 集")
            #expect(rows.first { $0.id == 2 }?.title == "第 8.5 集 · 面具 の 轨迹")
            #expect(rows.first { $0.id == 3 }?.title == "星之梦境")
            #expect(rows.first { $0.id == 4 }?.title == "OVA")
            #expect(rows.allSatisfy { $0.overview == .none && $0.still == nil && $0.badges == ["MKV"] },
                    "tmdbReady with nil season must not emit overview placeholders or stills")
        }
    }

    @Test func specialsTierOneExplicitAndRangeRowsThroughTitleDetailEpisodes() throws {
        let still1 = try #require(TMDBDetailImage(kind: .still, path: "/sp1.jpg"))
        let still3 = try #require(TMDBDetailImage(kind: .still, path: "/sp3.jpg"))
        let files = [
            TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/private/fixture/Show/Specials/Show S00E01-E02.mkv"),
                            title: "S00E01-E02", season: 0, episode: 1, episodeEnd: 2, isSpecial: true,
                            duration: 2_880, technical: .init(container: "mkv")),
            TitleDetailFile(id: 2, url: URL(fileURLWithPath: "/private/fixture/Show/Specials/Show S00E03.mkv"),
                            title: "S00E03", season: 0, episode: 3, isSpecial: true,
                            duration: 1_500, technical: .init(container: "mkv")),
            TitleDetailFile(id: 3, url: URL(fileURLWithPath: "/private/fixture/Show/Specials/Show S00E04.mkv"),
                            title: "S00E04", season: 0, episode: 4, isSpecial: true, technical: .init(container: "mkv")),
            TitleDetailFile(id: 4, url: URL(fileURLWithPath: "/private/fixture/Show/Specials/Show S00E99.mkv"),
                            title: "S00E99", season: 0, episode: 99, isSpecial: true, technical: .init(container: "mkv")),
        ]
        let local = TitleDetailLocal(titleKey: "show", displayTitle: "Show", kind: .series, files: files, fileExists: { _ in true })
        let specials = try #require(local.seasons.first { $0.id == .specials })
        let season0 = TMDBSeasonDetails(seasonNumber: 0, episodes: [
            .init(number: 1, name: "前篇", overview: "双集前篇简介", airDate: "2007-01-01", runtimeMinutes: 24, still: still1),
            .init(number: 2, name: "后篇", overview: "双集后篇简介", airDate: "2007-01-02", runtimeMinutes: 24, still: nil),
            .init(number: 3, name: "星夜特典", overview: "第三特典简介", airDate: "2007-02-01", runtimeMinutes: 28, still: still3),
            .init(number: 4, name: "无简介特典", overview: nil, airDate: "2007-03-01", runtimeMinutes: 15, still: nil),
        ])

        try FlayerL10n.$override.withValue(.zhHans) {
            let rows = TitleDetailEpisodes.rows(group: specials, local: local, season: season0, tmdbReady: true, missing: [],
                                                locale: Locale(identifier: "zh_CN"))
            let rangeRow = try #require(rows.first { $0.id == 1 })
            #expect(rangeRow.title == "第 1–2 集 · 前篇 / 后篇")
            #expect(rangeRow.still == still1 && rangeRow.overview == .text("双集前篇简介"))
            #expect(rangeRow.caption.contains("一个文件") && rangeRow.badges.isEmpty)

            let singleRow = try #require(rows.first { $0.id == 2 })
            #expect(singleRow.title == "第 3 集 · 星夜特典")
            #expect(singleRow.still == still3 && singleRow.overview == .text("第三特典简介"))
            #expect(singleRow.caption.contains("28 分钟") && singleRow.caption.contains("2007"))
            #expect(singleRow.badges.isEmpty)

            let emptyOverviewRow = try #require(rows.first { $0.id == 3 })
            #expect(emptyOverviewRow.title == "第 4 集 · 无简介特典")
            #expect(emptyOverviewRow.overview == .placeholder)

            let unmatchedExplicitRow = try #require(rows.first { $0.id == 4 })
            #expect(unmatchedExplicitRow.title == "第 99 集")
            #expect(unmatchedExplicitRow.still == nil && unmatchedExplicitRow.overview == .placeholder)
            #expect(unmatchedExplicitRow.badges == ["MKV"])
        }
    }
}
