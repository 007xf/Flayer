import AppKit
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
            #expect(Rule.outcome(on: .heroPoster, gesture) == .openDetail)
        }
        for gesture: Rule.Gesture in [.doubleClick, .hoverPlayButton, .commandReturn] {
            #expect(Rule.outcome(on: .wallTile, gesture) == .play)
            #expect(Rule.outcome(on: .heroPoster, gesture) == .play)
        }
        for gesture: Rule.Gesture in [.click, .doubleClick, .returnKey, .commandReturn] { #expect(Rule.outcome(on: .stripPoster, gesture) == .play) }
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
        #expect(TitleDetailLayout.textColumnEnd(compact: false, cardWidth: 1008) == CGFloat(878))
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
}
