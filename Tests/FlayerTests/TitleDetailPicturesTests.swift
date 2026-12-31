import AppKit
import Observation
import SwiftUI
import Testing
@testable import Flayer

/// A picture that comes changes the row that shows it. The page around it, which puts the rows of the whole season together, stays as it is.
@Suite("The pictures of a title page", .serialized)
@MainActor struct TitleDetailPicturesTests {
    private static func image(_ side: Int = 4) -> NSImage { NSImage(size: NSSize(width: side, height: side)) }

    /// How often whoever read `key` was told of something new.
    @MainActor private final class Reader {
        private(set) var told = 0
        private let read: @MainActor () -> Void
        init(_ read: @escaping @MainActor () -> Void) { self.read = read; look() }
        func look() {
            withObservationTracking(read) { [weak self] in
                MainActor.assumeIsolated { self?.told += 1 }
            }
        }
    }

    @Test func onlyWhoeverAskedForAPictureIsToldThatItCame() {
        let pictures = TitleDetailPictures<String, NSImage>()
        let first = Reader { _ = pictures["one"] }, second = Reader { _ = pictures["two"] }, all = Reader { _ = pictures.held; _ = pictures.isEmpty }
        pictures["one"] = Self.image()
        #expect(first.told == 1 && second.told == 0 && all.told == 0)
        #expect(pictures["one"] != nil && pictures["two"] == nil && pictures.held.count == 1 && !pictures.isEmpty)
        // Nothing in the place of nothing is no news.
        pictures["two"] = nil
        #expect(second.told == 0)
        first.look()
        pictures.removeAll()
        #expect(first.told == 2 && second.told == 0 && pictures["one"] == nil && pictures.isEmpty)
    }

    /// Says how often the page asked for the name of a file's drive: once for each episode, every time the season's rows are put together.
    private final class CountingDrive: RemoteDriveResolving, @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0
        var names: Int { lock.withLock { asked } }
        func owns(_ url: URL) -> Bool { !url.isFileURL }
        func driveID(of url: URL) -> String? { owns(url) ? "drive" : nil }
        func displayName(of url: URL) -> String? { lock.withLock { asked += 1 }; return owns(url) ? "Drive" : nil }
        func resolve(_ source: MediaSource) async throws -> MediaSource { throw URLError(.cancelled) }
    }

    /// Answers with a series of eight episodes and three actors. The small pictures are held until the test lets them go.
    private final class Answers: ArtworkTransport, @unchecked Sendable {
        /// The stills of the episodes and the portraits of the actors.
        static let smallPictures = 11
        private let lock = NSLock()
        private var open = false, over = false, askedForBackdrop = false, askedForStill = false, sent = 0
        var pictures: Int { lock.withLock { sent } }
        /// The page asks for the stills as soon as it has the season.
        var pageHasSeason: Bool { lock.withLock { askedForStill } }
        func release() { lock.withLock { open = true } }
        /// Nothing is answered from here on: a page that is closed leaves its requests behind.
        func end() { lock.withLock { over = true } }
        /// Holds an answer until something has happened.
        private func hold(until flag: KeyPath<Answers, Bool>) async throws {
            while !lock.withLock({ over || self[keyPath: flag] }) { try await Task.sleep(for: .milliseconds(4)) }
            if lock.withLock({ over }) { throw CancellationError() }
        }
        func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
            func json(_ object: [String: Any]) -> ArtworkHTTPResponse { ArtworkHTTPResponse(status: 200, body: FakeArtworkTransport.json(object)) }
            if lock.withLock({ over }) { throw CancellationError() }
            let path = request.url.path
            if request.isImage {
                if path.hasSuffix("/wide.jpg") {
                    // The stills service asks for the same picture as `original`.
                    if path.contains("/w780/") { lock.withLock { askedForBackdrop = true } }
                    return ArtworkHTTPResponse(status: 200, body: ArtworkTestSupport.jpeg(width: 640, height: 360, seed: 3))
                }
                if path.contains("/still") { lock.withLock { askedForStill = true } }
                try await hold(until: \.open)
                lock.withLock { sent += 1 }
                return ArtworkHTTPResponse(status: 200, body: ArtworkTestSupport.jpeg(width: 300, height: 169, seed: 5))
            }
            switch path {
            case "/3/tv/71":
                return json(["id": 71, "name": "Harbour Letters", "overview": "A keeper of a lighthouse.", "backdrop_path": "/wide.jpg",
                             "seasons": [["id": 1, "season_number": 1, "episode_count": 8, "name": "Season 1"]],
                             "credits": ["cast": (1...3).map { ["id": $0, "name": "Actor \($0)", "character": "Role \($0)", "order": $0, "profile_path": "/face\($0).jpg"] as [String: Any] }, "crew": []]])
            case "/3/tv/71/season/1":
                // Six pictures are fetched at a time, and small ones that are held keep their places: the stills must not come before the page's own picture.
                try await hold(until: \.askedForBackdrop)
                return json(["id": 900, "season_number": 1, "name": "Season 1",
                             "episodes": (1...8).map { ["id": 100 + $0, "episode_number": $0, "name": "Letter \($0)", "overview": "Fog.", "still_path": "/still\($0).jpg"] as [String: Any] }])
            default: return ArtworkHTTPResponse(status: 404)
            }
        }
    }

    /// The page of the series, with everything but its small pictures. Each thing that it loads puts it together anew when it comes, also what the room
    /// does not show, so the tests begin once the last of them is there.
    private func withPage(height: CGFloat, _ body: (RoomPageStage, PlayerChromeFixture, CountingDrive, Answers) async throws -> Void) async throws {
        let chrome = try PlayerChromeFixture()
        defer { withExtendedLifetime(chrome) {} }
        let rig = try HomeLibraryRig(label: "title-pictures"); defer { rig.finish() }
        let store = try #require(rig.library.artworkStore), database = try #require(rig.library.database)
        store.saveTMDBImageConfig(base: "https://image.tmdb.org/t/p/", size: "w500")
        let key = "harbour letters|2021"
        var items: [HomeItem] = []
        for n in 1...8 {
            let url = URL(string: "https://drive.example.invalid/dav/Harbour%20Letters/Harbour.Letters.S01E0\(n).mkv")!
            try database.run("INSERT INTO media (path, title, kind, container, date_added, last_played, play_count, duration, resume_position, watched) VALUES (?, ?, 'file', 'mkv', 1, 1, 1, 1440, 0, 0)",
                             [.text(url.absoluteString), .text("Harbour.Letters.S01E0\(n)")])
            let id = database.lastInsertRowID
            var parsed = MediaTitleParser.parse(url: url)
            parsed.title = "Harbour Letters"; parsed.year = 2021; parsed.season = 1; parsed.episode = n; parsed.kind = .episode
            try store.saveIdentity(MediaIdentityRecord(mediaID: id, parsed: parsed))
            items.append(HomeItem(id: id, url: url, title: url.lastPathComponent, season: 1, episode: n, duration: 1440, resumePosition: 0, watched: false, lastPlayed: HomeFixtures.epoch))
        }
        try store.lockMatch(key: key, provider: "tmdb", providerID: "71", contentFacts: PosterContentFacts(media: .tv, genreIDs: [18]), matchedTitle: "Harbour Letters", confirmedTileWide: true)
        let title = HomeTitle(key: key, memberKeys: [key], displayTitle: "Harbour Letters", kind: .series, guess: .series, year: 2021, items: items, resumeItem: items[0],
                              lastPlayed: HomeFixtures.epoch, progress: 0, isFinished: false, isUnfinished: false, remainingSeconds: nil, caption: .year(2021), canReveal: false)
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"), mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.persistHistory = true
        prefs.keepOnlinePosterMatching()
        let answers = Answers(), drive = CountingDrive()
        defer { answers.end() }
        let online = OnlineArtworkService.fake(transport: answers, clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key), isSwitchOn: { true })
        let home = FlayerHomeService(library: rig.library, preferences: prefs, online: online, builder: HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in true }),
                                     drives: drive, isPassive: false, probeDuration: { _ in 1440 })
        defer { home.model.reader.close() }
        await home.settled()
        chrome.session.home = home
        chrome.session.ui.navigation.openTitle(key: key)
        let size = CGSize(width: 1180, height: height)
        let stage = await RoomPageStage(TitleDetailScreen(session: chrome.session, title: title, layout: HomeLayout.frame(windowWidth: size.width), height: size.height,
                                                          fixture: nil, selectPage: { _ in })
            .environment(\.roomFrame, RoomLayout.frame(windowSize: size)).environment(\.roomStage, chrome.session.ui.stage), size: size)
        defer { stage.close() }
        let room = chrome.session.ui.stage
        #expect(await stage.until {
            // The season, the search for a poster, and the page's own picture with the small graded copy of it.
            guard drive.names >= 8, answers.pageHasSeason, home.posters.isIdle, case .pictures(let own?, _) = room.subject.source else { return false }
            return HomeBackdrop.cachedResult(for: own) != nil && room.still != nil
        }, "the page has what it needs but its small pictures")
        // What is left has nothing to wait for but the main thread: the page is told of the graded copy that has just been kept, and the streams end.
        await stage.settle(60)
        try await body(stage, chrome, drive, answers)
    }

    private func looksOther(_ stage: RoomPageStage, than before: Data) -> Bool { (try? stage.picture().tiffRepresentation).map { $0 != before } ?? false }

    @Test func stillsAndPortraitsThatComeDoNotPutTheSeasonTogetherAnew() async throws {
        try await withPage(height: 1400) { stage, _, drive, answers in
            // The head of the page takes the whole window: the list and the actors are below it.
            try await stage.scroll(to: 900)
            #expect(stage.frames.keys.contains { $0.hasPrefix("detail.cast.portrait.") })
            #expect(try await stage.standsStill())
            let before = drive.names, empty = try #require(stage.picture().tiffRepresentation)
            answers.release()
            #expect(await stage.until { answers.pictures == Answers.smallPictures })
            #expect(await stage.until { looksOther(stage, than: empty) })
            #expect(try await stage.standsStill(), "the last picture is there")
            #expect(drive.names == before, "\(drive.names - before) more names for \(answers.pictures) pictures")
            #expect(looksOther(stage, than: empty), "the pictures are on the page")
        }
    }

    /// The top row gets its ground, its title and its button, and the picture behind the page goes out of focus: none of that is news for the list.
    @Test func leavingTheHeadOfThePageDoesNotPutTheSeasonTogetherAnew() async throws {
        try await withPage(height: 700) { stage, chrome, drive, _ in
            // The parts further down are built when they are first reached.
            try await stage.scroll(to: 500)
            try await stage.scroll(to: 1)
            let before = drive.names
            #expect(chrome.session.ui.stage.focus == .clear)
            try await stage.scroll(to: 500)
            #expect(chrome.session.ui.stage.focus == .soft, "the lines were crossed")
            // The words at the head ask for the one file they are about, the season for all eight.
            #expect(drive.names - before < 8, "\(drive.names - before) more names")
        }
    }

    @Test func aButtonForThePointerKeepsItsPlaceAndWorksOnlyWhileItIsShown() async throws {
        var played = 0
        for shown in [false, true] {
            let stage = await RoomPageStage(TitleDetailPointerButton(shown: shown, symbol: "play.fill", label: "Play") { played += 1 }.flayerLayoutProbe("button"), size: CGSize(width: 200, height: 100))
            defer { stage.close() }
            #expect(stage.frames["button"]?.size == CGSize(width: FlayerMetrics.iconButton, height: FlayerMetrics.iconButton), "\(shown)")
            try await stage.click("button")
            #expect(played == (shown ? 1 : 0))
        }
    }
}
