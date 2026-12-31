import AppKit
import SwiftUI
import Testing
import WebKit
@testable import Flayer

/// 直播 as a page of the main window: where its entrances lead, what its field says and shows, and its two lists.
@Suite(.serialized) @MainActor
struct LivePageTests {
    private static let bilibili = "https://live.bilibili.com/21452505"

    private func withSession(_ body: (FlayerSession, MediaLibrary) async throws -> Void) async throws {
        let rig = try HomeLibraryRig(label: "live-page"); defer { rig.finish() }
        let defaults = FlayerInMemoryDefaults()
        let playlist = PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
        let session = FlayerSession(controller: PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                                                    playlist: playlist, library: rig.library, commandDefaults: defaults))
        let store = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        store.attach(to: session)
        try await FlayerPreferencesStore.$scopedStore.withValue(store) { try await body(session, rig.library) }
    }

    private func watch(_ library: MediaLibrary, _ url: String, _ title: String, hoursAgo: Double) throws {
        let address = try #require(URL(string: url))
        library.noteOpened(source: MediaSource(url: address, kind: .url, title: title))
        let id = try #require(library.item(for: address)?.id)
        try library.database?.run("UPDATE media SET last_played = ? WHERE id = ?", [.real(Date().timeIntervalSince1970 - hoursAgo * 3600), .integer(id)])
        library.refreshAll()
    }

    /// Stands in for every platform when a room is opened: no site is asked, and the open ends at once.
    private struct NoSite: LiveSiteAdapter {
        let platform = FlayerLivePlatformInfo(id: "bilibili", displayName: "Fixture", brandColorHex: 0)
        func match(_ url: URL) -> FlayerLivePlatformMatch? { .init(platform: platform, roomID: "1", normalizedURL: url) }
        func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
            var error = NativeLiveError(.liveNoPlayableStream, "fixture")
            error.rateLimited = true
            throw error
        }
        func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] { [] }
    }

    private func askNoSite(_ session: FlayerSession) {
        session.controller.liveResolver = NativeLiveResolver(registry: LiveSiteRegistry(adapters: [NoSite()]), session: .init(store: LiveSessionStore()), capabilities: .init())
    }

    private func openedAddress(_ session: FlayerSession) -> String? {
        if case .url(let url)? = session.controller.lastOpenRequest?.source { return url.absoluteString }
        return nil
    }

    /// The web window without a site behind it and out of sight; `loaded` gets every page it would fetch.
    private func withBrowser(_ session: FlayerSession, _ run: (@escaping () -> [String]) async throws -> Void) async throws {
        let before = LiveBrowserWindowController.shared
        let browser = LiveBrowserWindowController.makeForSnapshot(session: session)
        var loaded: [String] = []
        browser.loadPage = { loaded.append($1.absoluteString) }
        browser.window?.alphaValue = 0
        LiveBrowserWindowController.shared = browser
        defer { browser.close(); LiveBrowserWindowController.shared = before }
        try await run { loaded }
    }

    /// What the field says at its right, and the short form of an address, as they stand on the page.
    private func shown(_ kind: String, on stage: RoomPageStage) -> [String] {
        stage.frames.keys.filter { $0.hasPrefix("live.field.\(kind).") }.map { String($0.dropFirst("live.field.\(kind).".count)) }
    }

    private func page(_ session: FlayerSession, size: CGSize = CGSize(width: 1180, height: 760), opened: ((String) -> Void)? = nil) async -> RoomPageStage {
        await RoomPageStage(LivePage(session: session, height: size.height, openPlatform: opened).environment(\.roomFrame, RoomLayout.frame(windowSize: size, sidebarHidden: true)),
                            size: size)
    }

    // MARK: Entrances

    @Test func withoutMediaTheEntrancesLeadToThePageAndOverAFilmToTheDialog() async throws {
        try await withSession { session, _ in
            session.ui.overlay = .palette
            session.presentLive(prefill: Self.bilibili)
            #expect(session.ui.navigation.route == .live && session.ui.overlay == .none && session.ui.liveAddress == Self.bilibili)
            #expect(session.ui.liveFieldWantsFocus)
            session.ui.navigation.select(.home)
            HomeOpenAction.live.run(session: session)
            #expect(session.ui.navigation.route == .live, "the sidebar's row")

            session.ui.navigation.select(.recents)
            session.model.media = FlayerMediaInfo(title: "a", engine: .mpv, renderer: "Fixture")
            session.model.phase = .paused
            session.presentLive(prefill: Self.bilibili)
            #expect(session.ui.overlay == .live && session.ui.pendingURLText == Self.bilibili)
            #expect(session.ui.navigation.route == .recents, "the film is not left")
            session.model.phase = .idle
        }
    }

    @Test func theSidebarMarksTheRowAndTheRouteMapsBothWays() {
        #expect(HomeOpenAction.live.page == .live && HomeSidebar.entry(of: .live) == .page(.live))
        #expect(HomeRoute.root(of: .live) == .live && HomeRoute.live.page == .live && HomeRoute.live.titleKey == nil)
        #expect(HomeTopRow.pageMenuItems(page: .live).map(\.0) == [.home, .recents, .live])
        #expect(TitleDetailBackLabel.labels(from: .live).title == FL("直播"))
    }

    @Test func whatCannotBeOpenedSaysWhyAndIsNotAccepted() async throws {
        try await withSession { session, _ in
            let messages = session.ui.options.osdMessages
            defer { session.ui.options.osdMessages = messages }
            session.ui.options.osdMessages = true
            var accepted = 0
            session.openLiveText("只是几个字") { accepted += 1 }  // l10n-ignore
            #expect(session.ui.osd?.text == FL("请输入完整的网址") && accepted == 0)
            session.ui.osd = nil
            session.openLiveText("http://127.0.0.1/room") { accepted += 1 }
            #expect(session.ui.osd != nil && accepted == 0 && !session.hasMedia)
        }
    }

    // MARK: Rules

    @Test func theFieldSaysWhichPlatformAnAddressBelongsTo() {
        let detect: (URL) -> FlayerLivePlatformMatch? = { LiveSiteRegistry.standard.detect($0) }
        let name = LiveSiteRegistry.standard.detect(URL(string: Self.bilibili)!)!.platform.displayName
        #expect(LiveFieldNote.of("", detect: detect) == .none && LiveFieldNote.of(" \n", detect: detect) == .none)
        #expect(LiveFieldNote.of(Self.bilibili, detect: detect) == .platform(name))
        #expect(LiveFieldNote.of("来看 \(Self.bilibili) 吧", detect: detect) == .platform(name), "a shared sentence")  // l10n-ignore
        #expect(LiveFieldNote.of("https://example.com/watch/88", detect: detect) == .unknown)
        #expect(LiveFieldNote.of("abc", detect: detect) == .noAddress)
        let note = LiveFieldNote.platform(name)
        #expect(note.text(width: 1000) { CGFloat($0.count) } == FL("\(name) · 按回车播放"))
        #expect(note.text(width: 6) { CGFloat($0.count) } == name)
    }

    @Test func theFieldSaysWhatReturnWillReallyDo() async throws {
        let detect: (URL) -> FlayerLivePlatformMatch? = { LiveSiteRegistry.standard.detect($0) }
        #expect(LiveFieldNote.of("http://192.168.1.20/room", detect: detect) == .refused(.privateHostNotAllowed))
        #expect(LiveFieldNote.of("https://me:secret@example.com/room", detect: detect) == .refused(.credentialsNotAllowed))
        #expect(LiveFieldNote.refused(.privateHostNotAllowed).texts.first == LiveResolverError.privateHostNotAllowed.localizedDescription, "the words of the message on Return")
        let rig = try HandoffEntryPointTests.Rig(), session = rig.session
        func note(_ text: String) -> LiveFieldNote { LiveFieldNote.of(text, detect: detect, handoff: { session.handoffSplit(of: $0) }) }
        #expect(note(HandoffEntryPointTests.link) == .handoff, "not the tracker's address inside it")
        #expect(note(rig.text(.share)) == .handoff && note("magnet:?dn=nothing") == .invalidMagnet)
        #expect(note(Self.bilibili) == LiveFieldNote.of(Self.bilibili, detect: detect))
        #expect(await rig.handedOff().isEmpty, "asking hands nothing off")
        await rig.finish()
        // Without the application that takes them, a share link is a page like any other, for the note and for Return.
        let without = try HandoffEntryPointTests.Rig(cloud: false), other = without.session
        #expect(LiveFieldNote.of(without.text(.share), detect: detect, handoff: { other.handoffSplit(of: $0) }) == .unknown)
        #expect(!other.takeHandoffText(without.text(.share)))
        await without.finish()
    }

    /// In a narrow window the field is about 330 wide.
    @Test func theShortWordsFitANarrowFieldInEveryLanguage() {
        let room = 330 * RoomMetrics.liveNoteShare, font = FlayerFit.nsFont(.roomCaption, scale: 1)
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                for note in [LiveFieldNote.refused(.privateHostNotAllowed), .refused(.credentialsNotAllowed), .handoff, .invalidMagnet] {
                    let text = note.texts.last ?? "", width = FlayerFit.textWidth(text, font: font)
                    #expect(width <= room, "\(language.rawValue): \(text) is \(width)")
                }
            }
        }
    }

    /// While a film plays, the dialog says what the page's field would say, not that it will try the page.
    @Test func theDialogSaysTheSameAsTheFieldOfThePage() async throws {
        let rig = try HandoffEntryPointTests.Rig(), session = rig.session
        let texts = [("http://192.168.1.20/room", LiveFieldNote.refused(.privateHostNotAllowed)), ("https://me:secret@example.com/room", .refused(.credentialsNotAllowed)),
                     (HandoffEntryPointTests.link, .handoff), (rig.text(.share), .handoff), ("magnet:?dn=nothing", .invalidMagnet), ("abc", .noAddress)]
        for (text, note) in texts {
            session.ui.pendingURLText = text
            let stage = await RoomPageStage(LiveOpenSheet(session: session), size: CGSize(width: 560, height: 480))
            let said = stage.frames.keys.filter { $0.hasPrefix("live.dialog.note.") }
            #expect(said == ["live.dialog.note." + (note.texts.first ?? "")], "\(text): \(said)")
            stage.close()
        }
        #expect(await rig.handedOff().isEmpty, "typing hands nothing off")
        await rig.finish()
    }

    @Test func aLongAddressLosesItsQueryFirstAndThenItsMiddleButNeverTheRoom() {
        func shown(_ text: String, _ room: String?, _ limit: Int) -> String { LiveAddressText.shown(text, room: room) { $0.count <= limit } }
        let long = Self.bilibili + "?live_from=85001&spm_id_from=333.1007"
        #expect(shown(long, "21452505", 200) == long, "what fits is left alone")
        #expect(shown(long, "21452505", 40) == Self.bilibili)
        let cut = shown(long, "21452505", 24)
        #expect(cut.count == 24 && cut.hasPrefix("https://live") && cut.hasSuffix("…/21452505"))
        #expect(shown(long, "21452505", 3).hasSuffix("21452505"), "the room stays when nothing else fits")
        // The room stands behind the question mark: it is kept, and what comes after it goes.
        let watch = "https://www.youtube.com/watch?v=abcdefghijk&feature=share&pp=1234567890"
        #expect(shown(watch, "abcdefghijk", 50) == "https://www.youtube.com/watch?v=abcdefghijk")
        #expect(shown(watch, "abcdefghijk", 20).hasSuffix("=abcdefghijk"))
        // An address of no known platform keeps the last part of its path.
        #expect(shown("https://example.com/some/long/way/to/room88?a=1", nil, 20).hasSuffix("…/room88"))
        // What is no address is not cut at a question mark: nothing in it can go.
        let magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=a+long+name"
        #expect(shown(magnet, nil, 20) == magnet, "its question mark is no query")
        // The field cuts nothing else either: only what it takes for a page is shown short.
        #expect(!LiveFieldNote.refused(.privateHostNotAllowed).isPage && !LiveFieldNote.invalidMagnet.isPage)
        let words = "what is this? some words #tag and more of them"
        #expect(shown(words, nil, 20) == words)
        #expect(!LiveFieldNote.handoff.isPage && !LiveFieldNote.noAddress.isPage && LiveFieldNote.unknown.isPage)
    }

    @Test func aPasteIsShownShortAndTypingShowsAllOfIt() {
        #expect(!LiveAddressField.isEditing(from: "", to: Self.bilibili))
        #expect(LiveAddressField.isEditing(from: Self.bilibili, to: Self.bilibili + "6") && LiveAddressField.isEditing(from: "ab", to: "a"))
        #expect(LiveAddressField.isEditing(from: Self.bilibili, to: "https://live.bilibili.com/"), "a word that is deleted")
        #expect(!LiveAddressField.isEditing(from: "a", to: ""))
    }

    @Test func aRoomSaysOnWhichDayItWasWatched() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Singapore"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 12, hour: 1)))
        func day(_ hours: Double) -> String { LiveWatchedDay.text(now.addingTimeInterval(-hours * 3600), now: now, calendar: calendar, locale: Locale(identifier: "en")) }
        #expect(day(0.5) == FL("今天") && day(-5) == FL("今天"))
        #expect(day(2) == FL("昨天"), "an hour before midnight")
        #expect(day(24 * 3) == "Monday" && day(24 * 7) == "Mar 5" && day(24 * 100) == "Dec 2, 2025")
        #expect(LiveWatchedDay.text(nil) == "")
    }

    @Test func thePlatformsGoDownTheFirstColumnAndThenDownTheSecond() {
        #expect(LiveSection.columns([1, 2, 3, 4, 5], count: 2) == [[1, 2, 3], [4, 5]] && LiveSection.columns([1, 2, 3], count: 1) == [[1, 2, 3]])
        #expect(LiveSection.columns([Int](), count: 2) == [[]] && LiveSection.columns([1], count: 2) == [[1]])
        #expect(LiveSection.shown(.recent, hasRooms: false) == .platforms && LiveSection.shown(.recent, hasRooms: true) == .recent)
    }

    // MARK: On screen

    @Test func theRoomsStandNewestFirstAndAnotherWordShowsThePlatforms() async throws {
        try await withSession { session, library in
            try watch(library, "https://www.huya.com/660000", "Older", hoursAgo: 30)
            try watch(library, Self.bilibili, "Newer", hoursAgo: 1)
            var opened: [String] = []
            let stage = await page(session) { opened.append($0) }; defer { stage.close() }
            #expect(await stage.until { stage.frames["live.room.1"] != nil })
            let newer = try #require(stage.frames["live.room.name.Newer"]), older = try #require(stage.frames["live.room.name.Older"])
            #expect(newer.minY == older.minY && newer.minX < older.minX, "side by side, the last one first")
            let first = try #require(stage.frames["live.room.0"]), second = try #require(stage.frames["live.room.1"])
            let frame = RoomLayout.frame(windowSize: CGSize(width: 1180, height: 760), sidebarHidden: true), wall = frame.stillWall()
            #expect(first.width == wall.width && second.minY == first.minY && second.minX == first.maxX + frame.pictureGap, "\(first) \(second)")
            #expect(HomeView.liveRooms(from: library.recentItems, detector: session.liveDetector, limit: 24).map(\.0.title) == ["Newer", "Older"])
            _ = try stage.picture()

            // At once: the words stand where they stay from the first frame, so a quick click is not lost.
            try await stage.click("roomWords.\(FL("全部平台"))")
            // A button in a scroll view answers a moment after the click.
            #expect(await stage.until { session.ui.liveSection == .platforms && stage.frames["live.platform.bilibili"] != nil })
            try await stage.click("live.platform.bilibili")
            #expect(await stage.until { !opened.isEmpty })
            #expect(opened == ["bilibili"])
        }
    }

    @Test(arguments: ["Newer", "Older"]) func aTileOpensItsOwnRoom(title: String) async throws {
        let addresses = ["Newer": Self.bilibili, "Older": "https://www.huya.com/660000"]
        try await withSession { session, library in
            askNoSite(session)
            for (name, hours) in [("Older", 30.0), ("Newer", 1)] { try watch(library, try #require(addresses[name]), name, hoursAgo: hours) }
            let stage = await page(session); defer { stage.close() }
            #expect(await stage.until { stage.frames["live.room.name." + title] != nil })
            #expect(session.controller.lastOpenRequest == nil)
            try await stage.click("live.room.name." + title)
            #expect(await stage.until { session.controller.lastOpenRequest != nil })
            #expect(openedAddress(session) == addresses[title])
            await session.controller.shutdown()
        }
    }

    @Test func returnPlaysTheAddressInASharedSentence() async throws {
        try await withSession { session, _ in
            askNoSite(session)
            session.presentLive(prefill: "来看 \(Self.bilibili) 吧")  // l10n-ignore
            let stage = await page(session); defer { stage.close() }
            #expect(await stage.until { !session.ui.liveFieldWantsFocus && stage.window.firstResponder is NSTextView })
            try await stage.press("\r", code: 36)
            #expect(await stage.until { session.controller.lastOpenRequest != nil })
            #expect(openedAddress(session) == Self.bilibili)
            await session.controller.shutdown()
        }
    }

    @Test(arguments: [HandoffEntryPointTests.Kind.magnet, .share]) func returnHandsOffWhatTheNoteSaysItWill(kind: HandoffEntryPointTests.Kind) async throws {
        let rig = try HandoffEntryPointTests.Rig()
        try await FlayerPreferencesStore.$scopedStore.withValue(rig.store) {
            rig.session.presentLive(prefill: rig.text(kind))
            let stage = await page(rig.session); defer { stage.close() }
            #expect(await stage.until { !rig.session.ui.liveFieldWantsFocus && stage.window.firstResponder is NSTextView })
            #expect(shown("note", on: stage).contains(FL("按回车转交给其他应用")) && Set(shown("note", on: stage)).isSubset(of: LiveFieldNote.handoff.texts))
            #expect(shown("short", on: stage).isEmpty)
            try await stage.press("\r", code: 36)
            #expect(await rig.handedOff().map(\.key) == [kind == .magnet ? "btih:" + HandoffEntryPointTests.hash : "share:a1b2c3d4e5f6"])
            #expect(rig.playerRequests == 0)
        }
        await rig.finish()
    }

    @Test func theCompassTakesTheAddressAlongAndAPlatformOpensItsOwnPage() async throws {
        try await withSession { session, _ in
            try await withBrowser(session) { loaded in
                let stage = await page(session); defer { stage.close() }
                try await stage.click("live.browse")
                #expect(LiveBrowserWindowController.shared?.window?.isVisible == true && loaded().isEmpty, "without an address the start page")
                session.ui.liveAddress = "来看 \(Self.bilibili) 吧"  // l10n-ignore
                await stage.settle()
                try await stage.click("live.browse")
                #expect(loaded() == [Self.bilibili])
                try await stage.click("live.platform.douyu")
                #expect(await stage.until { loaded().count == 2 })
                #expect(loaded().last == LiveBrowserWindowController.homepages["douyu"])
            }
        }
    }

    @Test func withoutAHistoryThePageIsThePlatformsOfTheWebWindow() async throws {
        try await withSession { session, _ in
            let stage = await page(session); defer { stage.close() }
            let offered = LiveBrowserWindowController.browsable(session.liveDetector.supportedPlatforms).map(\.id)
            #expect(!offered.isEmpty)
            for id in offered { #expect(stage.frames["live.platform.\(id)"] != nil, "\(id)") }
            #expect(stage.frames["roomWords.\(FL("常用"))"] == nil && stage.frames["roomWords.\(FL("全部平台"))"] != nil)
            #expect(stage.frames["live.note"] != nil, "the sentence about the browser's login state")
        }
    }

    @Test(arguments: [CGFloat(1180), 700]) func theNoteComesIntoTheFieldAndNothingBelowMoves(width: CGFloat) async throws {
        try await withSession { session, library in
            try watch(library, Self.bilibili, "Room", hoursAgo: 1)
            let name = try #require(URL(string: Self.bilibili).flatMap(session.liveDetector.detect)?.platform.displayName)
            let cases: [(text: String, note: LiveFieldNote)] = [
                (Self.bilibili + "?live_from=85001&spm_id_from=333.1007.top_right_bar_window_history.content.click&visit_id=1", .platform(name)),
                ("https://example.com/watch/88", .unknown), ("http://192.168.1.20/room", .refused(.privateHostNotAllowed)),
                (HandoffEntryPointTests.link, .handoff), ("abc", .noAddress)]
            for (text, expected) in cases {
                // A page of its own for each text: the places of the one before must not answer for it.
                session.ui.liveAddress = ""
                let stage = await page(session, size: CGSize(width: width, height: 720)); defer { stage.close() }
                #expect(await stage.until { stage.frames["live.room.0"] != nil })
                let field = try #require(stage.frames["live.field"]), words = try #require(stage.frames["roomWords.\(FL("常用"))"]), room = try #require(stage.frames["live.room.0"])
                #expect(shown("note", on: stage).isEmpty && stage.frames["live.field.clear"] == nil)
                session.ui.liveAddress = text
                await stage.settle()
                let said = try #require(shown("note", on: stage).first, "\(text)")
                #expect(expected.texts.contains(said) && shown("note", on: stage).count == 1, "\(text): \(said)")
                let note = try #require(stage.frames["live.field.note." + said]), clear = try #require(stage.frames["live.field.clear"])
                #expect(note.width >= FlayerFit.textWidth(said, font: FlayerFit.nsFont(.roomCaption, scale: 1)), "\(said) is cut")
                #expect(field.contains(note) && note.maxX <= clear.minX && clear.maxX <= field.maxX, "\(text): \(note) in \(field)")
                #expect(stage.frames["live.field"] == field && stage.frames["roomWords.\(FL("常用"))"] == words && stage.frames["live.room.0"] == room, "\(text)")
                try await stage.click("live.field.clear")
                #expect(await stage.until { session.ui.liveAddress.isEmpty })
            }
        }
    }

    @Test func aLongAddressIsShownShortAndTheTextStaysWhole() async throws {
        try await withSession { session, _ in
            let stage = await page(session, size: CGSize(width: 700, height: 720)); defer { stage.close() }
            let long = Self.bilibili + "?live_from=85001&spm_id_from=333.1007.top_right_bar_window_history.content.click&visit_id=1"
            session.ui.liveAddress = long
            #expect(await stage.until { !shown("short", on: stage).isEmpty })
            let short = try #require(shown("short", on: stage).last)
            #expect(short.hasSuffix("/21452505") && !short.contains("?") && short.count <= Self.bilibili.count, "\(short)")
            #expect(session.ui.liveAddress == long)
        }
    }

    @Test func anAddressThatIsBeingEditedStaysWholeUntilTheFieldIsLeft() async throws {
        try await withSession { session, _ in
            let long = "https://example.com/some/long/way/through/many/folders/that/go/on/and/on/to/room88"
            session.presentLive(prefill: long)
            let stage = await page(session, size: CGSize(width: 700, height: 720)); defer { stage.close() }
            #expect(await stage.until { !session.ui.liveFieldWantsFocus && stage.window.firstResponder is NSTextView && !shown("short", on: stage).isEmpty })
            let editor = try #require(stage.window.firstResponder as? NSTextView)
            stage.forget()
            editor.moveToEndOfDocument(nil)
            editor.deleteWordBackward(nil)
            #expect(await stage.until { session.ui.liveAddress.count < long.count - 1 })
            editor.insertText("another-room", replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(await stage.until { session.ui.liveAddress.hasSuffix("another-room") })
            #expect(shown("short", on: stage).isEmpty, "the letters being changed are in sight")
            stage.window.makeFirstResponder(nil)
            #expect(await stage.until { shown("short", on: stage).contains { $0.hasSuffix("another-room") } })
        }
    }

    @Test func theFieldTakesTheKeyboardOnceAndReturnSpeaksForAnEmptyAddress() async throws {
        try await withSession { session, _ in
            let messages = session.ui.options.osdMessages
            defer { session.ui.options.osdMessages = messages }
            session.ui.options.osdMessages = true
            session.presentLive(prefill: "abc")
            let stage = await page(session); defer { stage.close() }
            #expect(await stage.until { !session.ui.liveFieldWantsFocus && stage.window.firstResponder is NSTextView })
            try await stage.press("\r", code: 36)
            #expect(session.ui.osd?.text == FL("请输入完整的网址"))
        }
    }

    // MARK: The window's top row

    /// The whole way: the page tells the window's one top row about its field.
    @Test(arguments: [CGFloat(1180), 700]) func theWindowsTopRowHoldsTheAddressField(width: CGFloat) async throws {
        try await withSession { session, library in
            let prefs = FlayerPreferencesStore.shared, size = CGSize(width: width, height: 760)
            session.home = FlayerHomeService(library: library, preferences: prefs, online: nil, builder: HomeFixtures.builder, isPassive: true)
            session.attachedPreferences = prefs
            await session.home.model.refreshAndWait()
            let frame = RoomLayout.frame(windowSize: size)
            let stage = await RoomPageStage(HomeView(session: session).environment(\.roomFrame, frame).environment(\.roomStage, session.ui.stage), size: size)
            defer { stage.close() }
            #expect(await stage.until { stage.frames["home.top.commands"] != nil && stage.frames["live.field"] == nil })
            stage.forget()
            session.presentLive(prefill: Self.bilibili)
            #expect(await stage.until { stage.frames["live.field"] != nil && stage.frames["live.note"] != nil && !session.ui.liveFieldWantsFocus })
            #expect(stage.frames["home.top.field"] == nil && stage.frames["home.top.searchIcon"] == nil)
            let field = try #require(stage.frames["live.field"]), browse = try #require(stage.frames["live.browse"])
            #expect(field.height == RoomMetrics.topBarHeight && field.midY == browse.midY && field.maxY < RoomMetrics.pageTop, "\(field) \(browse)")
            #expect(field.width >= FlayerMetrics.homeCompactSearchMin && field.maxX < browse.minX && browse.maxX < width)
            #expect((stage.window.firstResponder as? NSTextView)?.string == Self.bilibili, "it is typed into there")
        }
    }

    @Test(arguments: [false, true]) func thePagesFieldStandsInThePlaceOfTheSearchField(compact: Bool) async throws {
        let size = CGSize(width: compact ? 700 : 964, height: 80)
        let row = HomeTopRow(compact: compact, scrolled: false, page: .live, selectPage: { _ in }, openSearch: {}, openPalette: {}, openAction: { _ in },
                             trailing: AnyView(Color.clear.frame(width: 44, height: 44)), field: AnyView(Color.clear.frame(height: 44).flayerLayoutProbe("own")))
        let stage = await RoomPageStage(row, size: size); defer { stage.close() }
        let own = try #require(stage.frames["own"]), commands = try #require(stage.frames["home.top.commands"])
        #expect(stage.frames["home.top.field"] == nil && stage.frames["home.top.searchIcon"] == nil)
        #expect(own.width >= FlayerMetrics.homeCompactSearchMin && own.maxX < commands.minX && commands.maxX <= size.width)
    }
}
