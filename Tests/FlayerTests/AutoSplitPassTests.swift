import Foundation
import Testing
@testable import Flayer

/// A scripted TMDB: search answers by query text, TV details by id, a poster for every image request. It is only a fake
/// transport behind the real client and queue; nothing leaves the process.
private final class SplitScriptTransport: ArtworkTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [ArtworkHTTPRequest] = []
    private var shows: [String: [[String: Any]]] = [:]
    private var details: [Int: [String: Any]] = [:]
    private var offline = false

    var requests: [ArtworkHTTPRequest] { lock.withLock { log } }
    var count: Int { requests.count }
    var apiRequests: [ArtworkHTTPRequest] { requests.filter { !$0.isImage } }
    var imageRequests: Int { requests.filter(\.isImage).count }
    /// The text of every `/3/search/tv` request, in order.
    var searchTexts: [String] {
        requests.filter { $0.url.path == "/3/search/tv" }.compactMap {
            URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "query" }?.value
        }
    }
    var searchRequests: Int { requests.filter { $0.url.path.hasPrefix("/3/search/") }.count }

    func answer(search text: String, with rows: [[String: Any]]) { lock.withLock { shows[text] = rows } }
    func answer(show id: Int, _ payload: [String: Any]) { lock.withLock { details[id] = payload } }
    func setOffline(_ value: Bool) { lock.withLock { offline = value } }

    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        let (shows, details, offline): ([String: [[String: Any]]], [Int: [String: Any]], Bool) = lock.withLock {
            log.append(request)
            return (self.shows, self.details, self.offline)
        }
        if offline { throw URLError(.notConnectedToInternet) }
        if request.isImage { return ArtworkHTTPResponse(status: 200, body: ArtworkTestSupport.jpeg(width: 500, height: 750, seed: 9)) }
        let path = request.url.path
        let json = { (object: Any) in ArtworkHTTPResponse(status: 200, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data()) }
        if path == "/3/configuration" {
            return json(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w92", "w500", "original"]]])
        }
        if path == "/3/search/tv" {
            let text = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "query" }?.value ?? ""
            return json(["page": 1, "results": shows[text] ?? []])
        }
        if path.hasPrefix("/3/search/") { return json(["page": 1, "results": [[String: Any]]()]) }
        let parts = path.split(separator: "/").map(String.init)
        if parts.count >= 3, parts[1] == "tv", let id = Int(parts[2]) {
            if parts.count == 4, parts[3] == "credits" { return json(["id": id, "cast": [[String: Any]](), "crew": [[String: Any]]()]) }
            if parts.count == 3, let payload = details[id] { return json(payload) }
        }
        return ArtworkHTTPResponse(status: 404)
    }
}

private let anchorKey = "晴空物语|2009"
private let seasonTwo = SeriesUnitScope(anchorKey: anchorKey, season: 2)!

@MainActor
@Suite("The automatic folder-season pass end to end", .serialized)
struct AutoSplitPassTests {
    private struct Rig {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
        let transport: SplitScriptTransport
        let clock: FakeArtworkClock
        let resolver: ArtworkResolver
    }

    private func rig(online: Bool = true, history: Bool = true) async throws -> Rig {
        let root = try ArtworkTestSupport.scratchFolder("auto-split")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        // Near the real date: the detail cache prunes files older than its age limit against this clock. Whole seconds, so
        // a Date stored as a REAL column reads back equal (a Date from `Date()` can lose its last bit on the way).
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let transport = SplitScriptTransport()
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories, clock: { clock.now() })
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let producer = ArtworkProducer(providers: service.providers(), onlineEnabled: online, sampleFrames: false)
        let resolver = ArtworkResolver(store: store, producer: producer, clock: { clock.now() })
        await resolver.setRecordsHistory(history)
        return Rig(root: root, library: library, store: store, transport: transport, clock: clock, resolver: resolver)
    }

    private func finish(_ r: Rig) {
        r.store.close()
        r.library.close()
        try? FileManager.default.removeItem(at: r.root)
    }

    // MARK: Shapes

    private func tvPayload(id: Int, name: String, original: String, date: String, poster: String? = "/sky.jpg", seasons: [(Int, Int)]) -> [String: Any] {
        var payload: [String: Any] = [
            "id": id, "name": name, "original_name": original, "original_language": "ja", "overview": "A harbour tale.",
            "first_air_date": date, "genres": [["id": 16, "name": "Animation"]],
            "seasons": seasons.map { ["season_number": $0.0, "name": "Season \($0.0)", "episode_count": $0.1, "overview": "x"] as [String: Any] },
            "credits": ["cast": [[String: Any]](), "crew": [[String: Any]]()]
        ]
        if let poster { payload["poster_path"] = poster }
        return payload
    }

    /// The anchor answers with a season list of its own; the stand-alone 2013 entry has 13 episodes.
    private func scriptF1(_ r: Rig, anchorSeasons: [(Int, Int)] = [(1, 26)]) {
        r.transport.answer(show: 100, tvPayload(id: 100, name: "晴空物语", original: "Sky Tale", date: "2009-04-05", seasons: anchorSeasons))
        r.transport.answer(show: 200, tvPayload(id: 200, name: "晴空物语2", original: "Sky Tale 2", date: "2013-04-02", poster: "/sky2.jpg", seasons: [(1, 13)]))
        r.transport.answer(search: "晴空物语 2", with: [
            OnlineFixtures.tmdbShow(id: 201, name: "晴空物语 第二季", original: "Sky Tale 2nd Season", date: "2013-04-01", poster: "/s2.jpg"),
            OnlineFixtures.tmdbShow(id: 200, name: "晴空物语2", original: "Sky Tale 2", date: "2013-04-02", poster: "/sky2.jpg")
        ])
    }

    private func seedAnchor(_ r: Rig, provider: String = "tmdb", id: String = "100") throws {
        let artwork = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 3))
        try r.store.store(artwork, key: anchorKey, source: .online, provider: provider, providerID: id,
                          expiresAt: r.clock.now().addingTimeInterval(90 * 86_400), sourceStamp: "on",
                          contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "晴空物语", matchedYear: 2009)
    }

    @discardableResult
    private func addFile(_ r: Rig, _ relative: String, played: Bool) throws -> ArtworkItem {
        let url = r.root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: url)
        let database = try #require(r.library.database)
        let stamp = HomeFixtures.epoch.timeIntervalSince1970
        try database.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, date_modified, last_played, play_count, duration, resume_position, watched)
            VALUES (?, ?, 'file', 'mkv', 1, ?, ?, ?, ?, 3000, 0, 0)
            """, [.text(url.standardizedFileURL.path), .text((url.lastPathComponent as NSString).deletingPathExtension), .real(stamp), .real(stamp),
                  played ? .real(stamp) : .null, .integer(played ? 1 : 0)])
        return ArtworkItem(mediaID: database.lastInsertRowID, url: url, libraryTitle: (url.lastPathComponent as NSString).deletingPathExtension)
    }

    private static let f1Root = "动漫/（2009）晴空物语"

    /// F1 as it is on the owner's disk: `第一季` holds `Sky Tale S1 [01]…[26]`, `第二季` holds `Sky Tale 2 [01]…[13]`; only
    /// the first file of each folder was ever played, every other file is an unplayed library row.
    @discardableResult
    private func seedF1(_ r: Rig, season1: ClosedRange<Int> = 1...26, season2: ClosedRange<Int> = 1...13, season2Prefix: String = "Sky Tale 2") throws -> [ArtworkItem] {
        var played: [ArtworkItem] = []
        for n in season1 {
            let item = try addFile(r, "\(Self.f1Root)/第一季/" + String(format: "Sky Tale S1 [%02d][Ma10p_2160p][x265_flac_ass].mkv", n), played: n == season1.lowerBound)
            if n == season1.lowerBound { played.append(item) }
        }
        for n in season2 {
            let item = try addFile(r, "\(Self.f1Root)/第二季/" + String(format: "\(season2Prefix) [%02d][Ma10p_2160p][x265_flac_ass].mkv", n), played: n == season2.lowerBound)
            if n == season2.lowerBound { played.append(item) }
        }
        return played
    }

    private func decisionRows(_ r: Rig) -> Int { r.store.unitDecisionCount }

    // MARK: 1. The split

    @Test func f1SplitsWhenAnchorLacksSeason2AndA2013EntryWith13EpisodesExists() async throws {
        let r = try await rig()
        defer { finish(r) }
        let played = try seedF1(r)
        try seedAnchor(r)
        scriptF1(r)

        let result = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)

        let decision = try #require(r.store.unitDecision(anchorKey: anchorKey, season: 2))
        #expect(result == .ran(splits: [decision]))
        #expect(decision.decision == .split && !decision.userLocked && decision.provider == "tmdb" && decision.providerID == "200")
        #expect(decision.matchedTitle == "晴空物语2" && decision.matchedYear == 2013 && decision.media == .tv)
        // The poster is the stand-alone entry's, stored under the unit key without a lock and without a cache row.
        let unit = try #require(r.store.record(forKey: seasonTwo.unitKey))
        #expect(unit.source == .online && unit.providerID == "200" && !unit.userLocked && !unit.fileName.isEmpty)
        #expect(r.store.onlineMatch(forKey: seasonTwo.unitKey, kind: "series") == nil)
        #expect(r.store.record(forKey: anchorKey)?.providerID == "100", "the anchor's own row is untouched")
        // Only the title with its number, then ids the answers returned.
        #expect(r.transport.searchTexts == ["晴空物语 2"])
        let paths = Set(r.transport.apiRequests.map(\.url.path))
        #expect(paths.isSubset(of: ["/3/search/tv", "/3/tv/100", "/3/tv/200", "/3/tv/100/credits", "/3/tv/200/credits"]), "\(paths)")
        for request in r.transport.apiRequests {
            let text = request.url.absoluteString.removingPercentEncoding ?? request.url.absoluteString
            for forbidden in ["Ma10p", "x265", "mkv", "第二季", "第一季", "动漫", "2009", "[", "Sky Tale S1", "library"] {
                #expect(!text.contains(forbidden), "request carried \(forbidden): \(text)")
            }
        }
        #expect(r.transport.imageRequests == 1)
        #expect(await r.resolver.statistics.httpRequests == r.transport.count, "every request is counted")
        // The unit's other 12 files are library rows nobody played: the pass saw them through the database.
        let folder = try #require(played.last?.url.deletingLastPathComponent())
        #expect(r.store.libraryMediaURLs(inParentFolders: [folder]).count == 13)
    }

    @Test func noSplitWhenAnchorHasSeason2() async throws {
        let r = try await rig()
        defer { finish(r) }
        let played = try seedF1(r)
        try seedAnchor(r)
        scriptF1(r, anchorSeasons: [(1, 26), (2, 13)])
        let result = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)
        #expect(result.didRun && result.splits.isEmpty && decisionRows(r) == 0)
        #expect(r.transport.searchRequests == 0, "the anchor's own season 2 wins even though a separate entry exists")
        #expect(r.store.record(forKey: seasonTwo.unitKey) == nil)
    }

    @Test func noSplitForBangumiAnchor() async throws {
        let r = try await rig()
        defer { finish(r) }
        let played = try seedF1(r)
        try seedAnchor(r, provider: "bangumi", id: "9001")
        scriptF1(r)
        let result = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)
        #expect(result == .ran(splits: []) && result.didRun && decisionRows(r) == 0 && r.transport.count == 0)
    }

    @Test func noSplitOffline() async throws {
        let r = try await rig()
        defer { finish(r) }
        let played = try seedF1(r)
        try seedAnchor(r)
        scriptF1(r)
        r.transport.setOffline(true)
        let offlineResult = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)
        #expect(offlineResult == .incomplete(splits: [], reverted: []) && !offlineResult.didRun)
        #expect(decisionRows(r) == 0 && r.store.record(forKey: seasonTwo.unitKey) == nil)
        // Switched off (the privacy switch): not a single request.
        r.transport.setOffline(false)
        let before = r.transport.count
        await r.resolver.setOnlineEnabled(false)
        #expect(await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played) == .skipped)
        #expect(r.transport.count == before && decisionRows(r) == 0)
    }

    @Test func noSplitWhenEpisodesDoNotRestart() async throws {
        let r = try await rig()
        defer { finish(r) }
        let played = try seedF1(r, season2: 14...26)
        try seedAnchor(r)
        scriptF1(r)
        let result = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)
        #expect(result == .ran(splits: []) && result.didRun && decisionRows(r) == 0)
        #expect(r.transport.count == 0, "the local signal fails first: nothing is asked")
    }

    @Test func noSplitWhenSeasonComesFromS02E01InFileName() async throws {
        let r = try await rig()
        defer { finish(r) }
        var played: [ArtworkItem] = []
        for n in 1...13 {
            let item = try addFile(r, "\(Self.f1Root)/第二季/" + String(format: "Sky Tale S02E%02d.mkv", n), played: n == 1)
            if n == 1 { played.append(item) }
        }
        try seedAnchor(r)
        scriptF1(r)
        let result = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)
        #expect(result == .ran(splits: []) && result.didRun)
        #expect(r.transport.count == 0 && decisionRows(r) == 0)
    }

    @Test func conventionalLibraryMakesNoExtraRequestAndModelUnchanged() async throws {
        let r = try await rig()
        defer { finish(r) }
        var played: [ArtworkItem] = []
        for season in 1...2 {
            for n in 1...3 {
                let item = try addFile(r, "Show (2011)/Season \(season)/" + String(format: "Show S%02dE%02d.mkv", season, n), played: n == 1)
                if n == 1 { played.append(item) }
            }
        }
        let key = MediaTitleParser.parse(url: played[0].url).titleKey
        let artwork = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 4))
        try r.store.store(artwork, key: key, source: .online, provider: "tmdb", providerID: "300", expiresAt: r.clock.now().addingTimeInterval(90 * 86_400),
                          contentFacts: PosterContentFacts(media: .tv, genreIDs: []), matchedTitle: "Show", matchedYear: 2011)
        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
        let before = builder.build(rows: HomeLibraryReader(databaseURL: r.library.databaseURL).rows())
        let result = await r.resolver.evaluateFolderSeasonSplits(anchorKey: key, items: played)
        let after = builder.build(rows: HomeLibraryReader(databaseURL: r.library.databaseURL).rows())
        #expect(result == .ran(splits: []) && result.didRun && r.transport.count == 0 && decisionRows(r) == 0)
        #expect(before == after)
        #expect(!before.allTitles.isEmpty && before.allTitles.allSatisfy { !$0.isSplitUnit })
    }

    // MARK: Sticky and locked

    @Test func decisionIsStickyAcrossExpiredCacheAndOffline() async throws {
        let r = try await rig()
        defer { finish(r) }
        let played = try seedF1(r)
        try seedAnchor(r)
        scriptF1(r)
        _ = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)
        let first = try #require(r.store.unitDecision(anchorKey: anchorKey, season: 2))

        r.clock.advance(days: 40)                      // every cache entry and match is past its lifetime
        r.transport.setOffline(true)
        let before = r.transport.count
        let offlineResult = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)
        #expect(offlineResult == .ran(splits: []) && offlineResult.didRun)
        #expect(r.transport.count == before, "an existing row is never asked again")
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2) == first)

        r.store.clearCache()
        _ = r.store.clearOnlineArtwork()
        _ = r.store.purgeExpired()
        r.store.trimCache()
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2) == first, "the cache-clearing actions do not touch it")
        #expect(await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played) == .skipped)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2) == first)
    }

    @Test func lockedMergeIsNeverOverriddenAndRestoreLetsThePassDecideAgain() async throws {
        let r = try await rig()
        defer { finish(r) }
        let played = try seedF1(r)
        try seedAnchor(r)
        scriptF1(r)
        try await r.resolver.mergeUnit(seasonTwo)
        let mergeCheck = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)
        #expect(mergeCheck == .ran(splits: []) && mergeCheck.didRun)
        let merge = try #require(r.store.unitDecision(anchorKey: anchorKey, season: 2))
        #expect(merge.decision == .merge && merge.userLocked)
        #expect(r.transport.count == 0, "a locked row wins before anything is asked")

        try await r.resolver.restoreAutomatic(forUnit: seasonTwo)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2) == nil)
        let result = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)
        #expect(result.didRun && result.splits.count == 1 && result.splits.first?.providerID == "200")
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.decision == .split)
    }

    @Test func aFreshContraryAnswerRevertsOnlyAnUnlockedSplit() async throws {
        let r = try await rig()
        defer { finish(r) }
        let played = try seedF1(r)
        try seedAnchor(r)
        scriptF1(r)
        _ = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.decision == .split)
        // The anchor's season list is now cached and contains season 2: a positive contrary answer.
        let language = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let cache = r.store.detailCache
        let details = TMDBTitleDetails(title: "晴空物语", originalTitle: "Sky Tale", releaseDate: "2009-04-05",
                                       seasons: [TMDBSeasonSummary(seasonNumber: 1, episodeCount: 26), TMDBSeasonSummary(seasonNumber: 2, episodeCount: 13)])
        let entry = TitleDetailCache.Entry(value: details, expiresAt: r.clock.now().addingTimeInterval(86_400))
        cache.write(try JSONEncoder().encode(entry), key: "tv/100/\(language)", extension: "json", generation: r.store.currentGeneration)
        let revertResult = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)
        #expect(revertResult == .ran(splits: [], reverted: [seasonTwo]) && revertResult.didRun)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2) == nil, "the unlocked split was reverted")
        #expect(r.store.record(forKey: seasonTwo.unitKey) == nil, "and so was its unlocked poster")
    }

    // MARK: 10. A unit key never searches by name

    @Test func unitPosterResolvesById() async throws {
        let r = try await rig()
        defer { finish(r) }
        let played = try seedF1(r)
        try seedAnchor(r)
        scriptF1(r)
        let decision = SeriesUnitDecision(anchorKey: anchorKey, season: 2, decision: .split, provider: "tmdb", providerID: "200", media: .tv,
                                          matchedTitle: "晴空物语2", matchedYear: 2013, userLocked: false, decidedAt: r.clock.now())
        try r.store.saveUnitDecision(decision)

        // Offline-first run: a generated poster, no request at all.
        let first = await r.resolver.resolve(seriesKey: seasonTwo.unitKey, items: [played[1]], onlineAllowed: false)
        #expect(r.transport.count == 0)
        #expect(first.record?.source == .generated)
        // The online run replaces it with the entry's own poster, found by id.
        let second = await r.resolver.resolve(seriesKey: seasonTwo.unitKey, items: [played[1]])
        #expect(r.transport.searchRequests == 0, "no name search for a unit key")
        let unit = try #require(r.store.record(forKey: seasonTwo.unitKey))
        #expect(second.record?.providerID == "200" && unit.providerID == "200" && unit.source == .online && !unit.userLocked)
        #expect(r.transport.apiRequests.map(\.url.path).allSatisfy { $0.hasPrefix("/3/tv/200") })
        // Neither the cache nor the anchor's row nor any file got the unit key.
        #expect(r.store.onlineMatch(forKey: seasonTwo.unitKey, kind: "series") == nil && r.store.onlineMatch(forKey: seasonTwo.unitKey, kind: "film") == nil)
        #expect(r.store.record(forKey: anchorKey)?.providerID == "100")
        // A reused poster asks nothing.
        let requests = r.transport.count
        let third = await r.resolver.resolve(seriesKey: seasonTwo.unitKey, items: [played[1]])
        #expect(third.reusedExisting && r.transport.count == requests)

        // A unit key without any decision is never searched either.
        let seasonThree = SeriesUnitScope(anchorKey: anchorKey, season: 3)!
        let none = await r.resolver.resolve(seriesKey: seasonThree.unitKey, items: [played[1]])
        #expect(r.transport.searchRequests == 0 && r.transport.count == requests)
        #expect(none.record?.source != .online)
        #expect(r.store.onlineMatch(forKey: seasonThree.unitKey, kind: "series") == nil)
    }

    // MARK: 11. History off

    @Test func historyOffWritesNothing() async throws {
        let r = try await rig(history: false)
        defer { finish(r) }
        let played = try seedF1(r)
        try seedAnchor(r)
        scriptF1(r)
        #expect(await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played) == .skipped)
        #expect(r.transport.count == 0 && decisionRows(r) == 0 && r.store.record(forKey: seasonTwo.unitKey) == nil)
    }

    // MARK: Library rows

    @Test func libraryRowsOfAFolderAreDirectChildrenOnlyAndEscaped() async throws {
        let r = try await rig()
        defer { finish(r) }
        try addFile(r, "50%_Show/Season 2/a.mkv", played: false)
        try addFile(r, "50%_Show/Season 2/deeper/b.mkv", played: false)
        try addFile(r, "50xxShow/Season 2/c.mkv", played: false)
        try addFile(r, "50%_Show/Season 20/d.mkv", played: false)
        let folder = r.root.appendingPathComponent("50%_Show/Season 2", isDirectory: true)
        let found = r.store.libraryMediaURLs(inParentFolders: [folder, folder])
        #expect(found.map(\.lastPathComponent) == ["a.mkv"])
        #expect(r.store.libraryMediaURLs(inParentFolders: []).isEmpty)
    }

    // MARK: 12. The detail page

    private final class Seen { var calls: [(String, [ArtworkItem])] = [] }
    private final class Counter { var calls = 0 }

    @Test func detailTriggerPassesDiscoveredFiles() async throws {
        let r = try await rig()
        defer { finish(r) }
        let played = try seedF1(r)
        try seedAnchor(r)
        scriptF1(r)
        let rows = HomeLibraryReader(databaseURL: r.library.databaseURL).rows()
        let model = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }).build(rows: rows)
        let title = try #require(model.allTitles.first { $0.key == anchorKey })
        #expect(title.items.count == played.count)

        let service = FlayerTitleDetailService(
            reader: .init(databaseURL: r.library.databaseURL, fileExists: { _ in true }),
            discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), store: r.store,
            posters: FlayerPosterStore(artworkStore: r.store, resolver: nil, isPassive: true), online: nil,
            allowsMatching: { true }, recordsHistory: { true }, isPassive: false, now: { [clock = r.clock] in clock.now() })
        let seen = Seen()
        let resolver = r.resolver
        service.evaluateAutoSplits = { key, items in
            seen.calls.append((key, items))
            return await resolver.evaluateFolderSeasonSplits(anchorKey: key, items: items)
        }
        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()

        let call = try #require(seen.calls.first)
        #expect(seen.calls.count == 1 && call.0 == anchorKey)
        let inSeasonTwo = call.1.filter { $0.url.deletingLastPathComponent().lastPathComponent == "第二季" }
        #expect(inSeasonTwo.count == 13, "the pass sees every file of the unit, not only the played one")
        #expect(call.1.count == 39)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.providerID == "200")

        // The same page opened again with the same files asks nothing more; a restore lets it ask again.
        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()
        #expect(seen.calls.count == 1)
        service.invalidate(keys: [anchorKey])
        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()
        #expect(seen.calls.count == 2)
    }

    @Test func detailTriggerStaysSilentForUnitsHistoryOffAndPassive() async throws {
        let r = try await rig()
        defer { finish(r) }
        try seedF1(r)
        let rows = HomeLibraryReader(databaseURL: r.library.databaseURL).rows()
        let model = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }).build(rows: rows)
        let title = try #require(model.allTitles.first { $0.key == anchorKey })
        let counter = Counter()
        func service(passive: Bool, history: Bool) -> FlayerTitleDetailService {
            let service = FlayerTitleDetailService(
                reader: .init(databaseURL: r.library.databaseURL, fileExists: { _ in true }),
                discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), store: r.store,
                posters: FlayerPosterStore(artworkStore: r.store, resolver: nil, isPassive: true), online: nil,
                allowsMatching: { true }, recordsHistory: { history }, isPassive: passive, now: { [clock = r.clock] in clock.now() })
            service.evaluateAutoSplits = { _, _ in counter.calls += 1; return .ran(splits: []) }
            return service
        }
        let passive = service(passive: true, history: true)
        for await _ in passive.localDetailsUpdates(for: title) {}
        await passive.waitForAutoSplits()
        let off = service(passive: false, history: false)
        for await _ in off.localDetailsUpdates(for: title) {}
        await off.waitForAutoSplits()
        var unit = title
        unit.key = seasonTwo.unitKey
        let live = service(passive: false, history: true)
        for await _ in live.localDetailsUpdates(for: unit) {}
        await live.waitForAutoSplits()
        #expect(counter.calls == 0)
    }

    @Test func openAnchorDetailModelReloadsAfterDiscoveryAutoSplitWithOnlyOnePlayedRowPerFolder() async throws {
        let root = try ArtworkTestSupport.scratchFolder("auto-split-u2")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let transport = SplitScriptTransport()
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let online = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"))
        preferences.value.persistHistory = true
        preferences.value.onlinePosterMatching = true
        let home = FlayerHomeService(library: library, preferences: preferences, online: online,
                                     builder: HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }),
                                     discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 60), isPassive: false)
        defer {
            home.model.reader.close()
            store.close()
            library.close()
            try? FileManager.default.removeItem(at: root)
        }
        home.applyPreferences()
        await home.settled()

        // U2 precondition: ONLY 1 played DB row per folder (2 rows total in `media`); the remaining 25 + 12 files live on disk only.
        let database = try #require(library.database)
        let stamp = HomeFixtures.epoch.timeIntervalSince1970
        func writeDiskFile(_ relative: String, insertPlayedRow: Bool) throws {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
            guard insertPlayedRow else { return }
            try database.run("""
                INSERT INTO media (path, title, kind, container, file_size, date_added, date_modified, last_played, play_count, duration, resume_position, watched)
                VALUES (?, ?, 'file', 'mkv', 1, ?, ?, ?, 1, 1440, 0, 0)
                """, [.text(url.standardizedFileURL.path), .text((url.lastPathComponent as NSString).deletingPathExtension),
                      .real(stamp), .real(stamp), .real(stamp)])
        }
        for n in 1...26 {
            try writeDiskFile("\(Self.f1Root)/第一季/" + String(format: "Sky Tale S1 [%02d][Ma10p_2160p][x265_flac_ass].mkv", n), insertPlayedRow: n == 1)
        }
        for n in 1...13 {
            try writeDiskFile("\(Self.f1Root)/第二季/" + String(format: "Sky Tale 2 [%02d][Ma10p_2160p][x265_flac_ass].mkv", n), insertPlayedRow: n == 1)
        }
        #expect(try database.scalarInt("SELECT COUNT(*) FROM media") == 2, "only 1 played row per folder, no other DB rows")

        // Seed anchor TMDB match and script TMDB responses (anchor has only S1; sequel 200 has S1 with 13 episodes).
        let anchorArtwork = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 3))
        try store.store(anchorArtwork, key: anchorKey, source: .online, provider: "tmdb", providerID: "100",
                        expiresAt: Date().addingTimeInterval(90 * 86_400), sourceStamp: "on",
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "晴空物语", matchedYear: 2009)
        transport.answer(show: 100, tvPayload(id: 100, name: "晴空物语", original: "Sky Tale", date: "2009-04-05", seasons: [(1, 26)]))
        transport.answer(show: 200, tvPayload(id: 200, name: "晴空物语2", original: "Sky Tale 2", date: "2013-04-02", poster: "/sky2.jpg", seasons: [(1, 13)]))
        transport.answer(search: "晴空物语 2", with: [
            OnlineFixtures.tmdbShow(id: 201, name: "晴空物语 第二季", original: "Sky Tale 2nd Season", date: "2013-04-01", poster: "/s2.jpg"),
            OnlineFixtures.tmdbShow(id: 200, name: "晴空物语2", original: "Sky Tale 2", date: "2013-04-02", poster: "/sky2.jpg")
        ])

        let rows = HomeLibraryReader(databaseURL: library.databaseURL).rows()
        let wall = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }).build(rows: rows)
        let anchor = try #require(wall.allTitles.first { $0.key == anchorKey })
        #expect(anchor.items.count == 2)

        // Open K's detail page model and drive reload through the single `TitleDetailScreen.loadKey` trigger (N13).
        let loadKeyBefore = TitleDetailScreen.loadKey(for: anchor, posters: home.posters, preferences: home.preferences.value)
        let model = TitleDetailModel(title: anchor, home: home)
        await model.run()
        await home.titleDetail.waitForAutoSplits()

        // Split persisted from discovery's 13 season-2 files, bumping `decisions[K]` so `TitleDetailScreen.loadKey` changes.
        let decision = try #require(store.unitDecision(anchorKey: anchorKey, season: 2))
        #expect(decision.isSplit && decision.providerID == "200" && !decision.userLocked)
        let loadKeyAfter = TitleDetailScreen.loadKey(for: anchor, posters: home.posters, preferences: home.preferences.value)
        #expect(loadKeyAfter != loadKeyBefore && loadKeyAfter.decision > loadKeyBefore.decision)

        // SwiftUI's `.task(id: loadKey)` restarts `model.run()` once: model reloads without duplicating the split pass.
        let searchRequestsAfterSplit = transport.searchRequests
        let anchorTVRequestsAfterSplit = transport.apiRequests.filter { $0.url.path == "/3/tv/100" }.count
        await model.run()
        await home.titleDetail.waitForAutoSplits()
        await model.localReloadTask?.value
        #expect(transport.searchRequests == searchRequestsAfterSplit, "reload must not run a duplicate auto-split search")
        #expect(transport.apiRequests.filter { $0.url.path == "/3/tv/100" }.count == anchorTVRequestsAfterSplit, "reload reuses cached anchor details")
        #expect(model.local.seasons.map(\.id) == [.numbered(1), .related(key: seasonTwo.unitKey)])
        #expect(!model.local.seasons.contains { $0.id == .numbered(2) })
        #expect(model.local.files.count == 26 && model.local.files.allSatisfy { $0.season == 1 })
        let related = try #require(model.local.relatedGroup(forSplitSeason: 2))
        #expect(related.key == seasonTwo.unitKey && related.episodes.count == 13 && related.episodes.allSatisfy { $0.season == 1 })
        #expect(related.displayTitle(parentTitle: model.local.displayTitle) == "晴空物语2" && related.matchedYear == 2013)
        #expect(try database.scalarInt("SELECT COUNT(*) FROM media") == 2)
        model.stop()
        await home.posters.waitForAutoSplits()
        await home.titleDetail.waitForAutoSplits()
    }

    @Test func detailTriggerRetriesAfterSkippedPassAndCleansUpCompletedTasks() async throws {
        let r = try await rig()
        defer { finish(r) }
        try seedF1(r)
        let rows = HomeLibraryReader(databaseURL: r.library.databaseURL).rows()
        let model = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }).build(rows: rows)
        let title = try #require(model.allTitles.first { $0.key == anchorKey })

        let service = FlayerTitleDetailService(
            reader: .init(databaseURL: r.library.databaseURL, fileExists: { _ in true }),
            discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), store: r.store,
            posters: FlayerPosterStore(artworkStore: r.store, resolver: nil, isPassive: true), online: nil,
            allowsMatching: { true }, recordsHistory: { true }, isPassive: false, now: { [clock = r.clock] in clock.now() })
        let counter = Counter()
        service.evaluateAutoSplits = { _, _ in
            counter.calls += 1
            return counter.calls == 1 ? .skipped : .ran(splits: [])
        }

        // First open: pass reports `.skipped`, so the signature is NOT recorded and the task cleans up on completion.
        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()
        #expect(counter.calls == 1)
        #expect(service.activeAutoSplitTaskCountForTesting == 0, "completed task must be removed from autoSplitTasks (R5)")

        // Second open with the exact same unchanged files: retries because the first pass was `.skipped` (R1).
        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()
        #expect(counter.calls == 2)
        #expect(service.activeAutoSplitTaskCountForTesting == 0)

        // Third open with unchanged files after `.ran`: signature is now recorded, so no redundant pass runs.
        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()
        #expect(counter.calls == 2)
    }

    @Test func detailAutoSplitWaitsOnlyForSameKeyPosterPassNotUnrelatedWallKeys() async throws {
        // N7: opening detail for `晴空物语|2009` must NOT wait for an unrelated wall tile's blocked poster auto-split pass.
        final class SelectiveGateTransport: ArtworkTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var blockedArrived = false
            private var gateOpen = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            var blockedKeyEntered: Bool { lock.withLock { blockedArrived } }

            func openGate() {
                let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
                    gateOpen = true
                    let list = waiters
                    waiters.removeAll()
                    return list
                }
                pending.forEach { $0.resume() }
            }

            func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
                if request.isImage {
                    return ArtworkHTTPResponse(status: 200, body: ArtworkTestSupport.jpeg(width: 500, height: 750, seed: 9))
                }
                func json(_ obj: Any) -> ArtworkHTTPResponse {
                    ArtworkHTTPResponse(status: 200, body: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data())
                }
                let path = request.url.path
                if path == "/3/tv/999" {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let shouldResume: Bool = lock.withLock {
                            blockedArrived = true
                            if gateOpen { return true }
                            waiters.append(cont)
                            return false
                        }
                        if shouldResume { cont.resume() }
                    }
                    return json([
                        "id": 999, "name": "雾港的回声", "original_name": "Harbor Echo", "original_language": "ja",
                        "first_air_date": "2011-01-01", "genres": [["id": 16, "name": "Animation"]],
                        "seasons": [
                            ["season_number": 1, "name": "S1", "episode_count": 12, "overview": ""],
                            ["season_number": 2, "name": "S2", "episode_count": 12, "overview": ""]
                        ],
                        "credits": ["cast": [[String: Any]](), "crew": [[String: Any]]()]
                    ])
                }
                if path == "/3/tv/100" {
                    return json([
                        "id": 100, "name": "晴空物语", "original_name": "Sky Tale", "original_language": "ja",
                        "first_air_date": "2009-04-05", "genres": [["id": 16, "name": "Animation"]], "poster_path": "/sky.jpg",
                        "seasons": [["season_number": 1, "name": "Season 1", "episode_count": 26, "overview": ""]],
                        "credits": ["cast": [[String: Any]](), "crew": [[String: Any]]()]
                    ])
                }
                if path == "/3/tv/200" {
                    return json([
                        "id": 200, "name": "晴空物语2", "original_name": "Sky Tale 2", "original_language": "ja",
                        "first_air_date": "2013-04-02", "genres": [["id": 16, "name": "Animation"]], "poster_path": "/sky2.jpg",
                        "seasons": [["season_number": 1, "name": "Season 1", "episode_count": 13, "overview": ""]],
                        "credits": ["cast": [[String: Any]](), "crew": [[String: Any]]()]
                    ])
                }
                if path == "/3/search/tv" {
                    let text = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "query" }?.value ?? ""
                    if text == "晴空物语 2" || text == "Sky Tale 2" {
                        return json(["page": 1, "results": [
                            OnlineFixtures.tmdbShow(id: 200, name: "晴空物语2", original: "Sky Tale 2", date: "2013-04-02", poster: "/sky2.jpg")
                        ]])
                    }
                    return json(["page": 1, "results": [[String: Any]]()])
                }
                return ArtworkHTTPResponse(status: 404)
            }
        }

        let root = try ArtworkTestSupport.scratchFolder("n7-per-key-wait")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let store = try #require(library.artworkStore)
        let transport = SelectiveGateTransport()
        defer { transport.openGate() }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let online = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let producer = ArtworkProducer(providers: online.providers(), onlineEnabled: true, sampleFrames: false)
        let resolver = ArtworkResolver(store: store, producer: producer, clock: { clock.now() })
        await resolver.setRecordsHistory(true)
        let posters = FlayerPosterStore(artworkStore: store, resolver: resolver, isPassive: false)
        posters.onlineActive = true

        // Seed unrelated wall tile `雾港的回声|2011` (TMDB 999) + target detail tile `晴空物语|2009` (TMDB 100).
        let img = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 3))
        let otherKey = "雾港的回声|2011"
        try store.store(img, key: otherKey, source: .online, provider: "tmdb", providerID: "999",
                        expiresAt: clock.now().addingTimeInterval(90 * 86_400), sourceStamp: "on",
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "雾港的回声", matchedYear: 2011)
        try store.store(img, key: anchorKey, source: .online, provider: "tmdb", providerID: "100",
                        expiresAt: clock.now().addingTimeInterval(90 * 86_400), sourceStamp: "on",
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "晴空物语", matchedYear: 2009)

        let database = try #require(library.database)
        let stamp = HomeFixtures.epoch.timeIntervalSince1970
        func seed(_ rel: String, played: Bool) throws {
            let url = root.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
            try database.run("""
                INSERT INTO media (path, title, kind, container, file_size, date_added, date_modified, last_played, play_count, duration, resume_position, watched)
                VALUES (?, ?, 'file', 'mkv', 1, ?, ?, ?, ?, 1440, 0, 0)
                """, [.text(url.standardizedFileURL.path), .text((url.lastPathComponent as NSString).deletingPathExtension),
                      .real(stamp), .real(stamp), played ? .real(stamp) : .null, .integer(played ? 1 : 0)])
        }
        try seed("动漫/（2011）雾港的回声/第一季/Harbor Echo S1 [01].mkv", played: true)
        try seed("动漫/（2011）雾港的回声/第二季/Harbor Echo 2 [01].mkv", played: true)
        try seed("动漫/（2011）雾港的回声/第二季/Harbor Echo 2 [02].mkv", played: true)
        for n in 1...26 { try seed("\(Self.f1Root)/第一季/" + String(format: "Sky Tale S1 [%02d].mkv", n), played: n == 1) }
        for n in 1...13 { try seed("\(Self.f1Root)/第二季/" + String(format: "Sky Tale 2 [%02d].mkv", n), played: n == 1) }

        let wall = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
            .build(rows: HomeLibraryReader(databaseURL: library.databaseURL).rows())
        let otherTile = try #require(wall.allTitles.first { $0.key == otherKey })
        let anchorTile = try #require(wall.allTitles.first { $0.key == anchorKey })

        // Start poster store's auto-split pass on `otherTile` and confirm it is blocked on `/3/tv/999`.
        let otherCollector = UpdateCollector(posters, otherTile)
        try #require(await wait { otherCollector.updates.count >= 1 })
        try #require(await wait { transport.blockedKeyEntered })

        // Now open detail for `anchorTile` while `otherTile`'s poster pass is STILL blocked: detail MUST complete without waiting on `otherTile`.
        let detailService = FlayerTitleDetailService(
            reader: .init(databaseURL: library.databaseURL, fileExists: { _ in true }),
            discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), store: store,
            posters: posters, online: nil,
            allowsMatching: { true }, recordsHistory: { true }, isPassive: false, now: { clock.now() })
        detailService.evaluateAutoSplits = { key, items in
            await resolver.evaluateFolderSeasonSplits(anchorKey: key, items: items)
        }
        for await _ in detailService.localDetailsUpdates(for: anchorTile) {}
        // D1: bound the wait on the split decision BEFORE opening the gate so a regression fails cleanly instead of hanging.
        try #require(await wait { store.unitDecision(anchorKey: anchorKey, season: 2)?.providerID == "200" },
                     "N7: detail pass for anchorKey must finish immediately while unrelated wall key is blocked")

        transport.openGate()
        await detailService.waitForAutoSplits()
        await posters.waitForAutoSplits()
        await otherCollector.finish()
    }

    @Test func detailTriggerQueuesLatestNewerFileSetWhileSameKeyPassIsInFlight() async throws {
        // N15 + D2: while an auto-split pass for key K is already in flight on `FlayerTitleDetailService`, newer file sets
        // arriving for K are retained (latest wins) and evaluated immediately once the running pass ends.
        final class SyncGate: @unchecked Sendable {
            private let lock = NSLock()
            private var _entered = false
            private var open = false
            private var waiters: [CheckedContinuation<Void, Never>] = []

            var entered: Bool { lock.withLock { _entered } }

            func enterAndWait() async {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let shouldResume: Bool = lock.withLock {
                        _entered = true
                        if open { return true }
                        waiters.append(cont)
                        return false
                    }
                    if shouldResume { cont.resume() }
                }
            }

            func release() {
                let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
                    open = true
                    let list = waiters
                    waiters.removeAll()
                    return list
                }
                pending.forEach { $0.resume() }
            }
        }

        let r = try await rig()
        defer { finish(r) }
        try seedF1(r)
        let rows = HomeLibraryReader(databaseURL: r.library.databaseURL).rows()
        let title = try #require(HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }).build(rows: rows).allTitles.first { $0.key == anchorKey })

        let service = FlayerTitleDetailService(
            reader: .init(databaseURL: r.library.databaseURL, fileExists: { _ in true }),
            discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), store: r.store,
            posters: FlayerPosterStore(artworkStore: r.store, resolver: nil, isPassive: true), online: nil,
            allowsMatching: { true }, recordsHistory: { true }, isPassive: false, now: { [clock = r.clock] in clock.now() })

        let gate = SyncGate()
        defer { gate.release() }
        var observedFileCounts: [Int] = []
        service.evaluateAutoSplits = { _, items in
            observedFileCounts.append(items.count)
            if observedFileCounts.count == 1 {
                await gate.enterAndWait()
            }
            return .ran(splits: [])
        }

        // First open (39 files -> set A): starts pass 1 and blocks on gate (bounded wait, D2).
        for await _ in service.localDetailsUpdates(for: title) {}
        try #require(await wait { gate.entered })
        #expect(observedFileCounts == [39])

        // While pass 1 is blocked, add episode 14 (set B = 40 files) then episode 15 (set C = 41 files).
        let s2Dir = r.root.appendingPathComponent("\(Self.f1Root)/第二季", isDirectory: true)
        try Data([1]).write(to: s2Dir.appendingPathComponent("Sky Tale 2 [14][Ma10p_2160p][x265_flac_ass].mkv"))
        for await _ in service.localDetailsUpdates(for: title) {}
        try Data([1]).write(to: s2Dir.appendingPathComponent("Sky Tale 2 [15][Ma10p_2160p][x265_flac_ass].mkv"))
        for await _ in service.localDetailsUpdates(for: title) {}
        #expect(observedFileCounts == [39], "newer file sets must wait until the in-flight pass ends")

        // Releasing pass 1 must immediately run ONLY the latest pending file set (41 files, coalescing 40).
        gate.release()
        try #require(await wait { observedFileCounts == [39, 41] })
        await service.waitForAutoSplits()
        #expect(observedFileCounts == [39, 41], "N15: latest newer file set must run right after the in-flight pass finishes")
        #expect(service.activeAutoSplitTaskCountForTesting == 0)
    }

    @Test func userImageOnAutomaticAnchorPreventsAutomaticSplitEvenWithCacheRowPresent() async throws {
        // A7: an anchor matched automatically on TMDB (with a live `online_match_cache` row) that is then given
        // a user image is user-locked and must never be split automatically by either the resolver or poster store;
        // any pre-existing unit decision row stays honoured.
        let r = try await rig()
        defer { finish(r) }
        let played = try seedF1(r)
        try seedAnchor(r)
        scriptF1(r)
        try r.store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: anchorKey, kind: "series", provider: "tmdb", providerID: "100",
            matchedTitle: "晴空物语", matchedYear: 2009,
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            isMiss: false, fetchedAt: r.clock.now(), expiresAt: r.clock.now().addingTimeInterval(30 * 86_400)
        ))
        // Pre-existing decision on season 3 must stay untouched.
        let existingSeason3 = SeriesUnitDecision(anchorKey: anchorKey, season: 3, decision: .split, provider: "tmdb", providerID: "300",
                                                 media: .tv, matchedTitle: "晴空物语3", matchedYear: 2015, userLocked: false, decidedAt: r.clock.now())
        try r.store.saveUnitDecision(existingSeason3, persistHistory: true)

        let img = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, seed: 22))
        let userRec = try r.store.setUserImage(img, key: anchorKey)
        #expect(userRec.source == .user && userRec.userLocked && userRec.provider.isEmpty)
        #expect(r.store.onlineMatch(forKey: anchorKey, kind: "series")?.providerID == "100")

        // 1. Direct resolver call: returns .ran(splits: []), makes zero requests, writes no season-2 split, preserves season 3.
        let direct = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)
        #expect(direct == .ran(splits: []) && direct.didRun)
        #expect(r.transport.count == 0)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2) == nil)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 3) == existingSeason3)

        // 2. Poster store pre-check: skips the user-locked anchor without invoking the resolver.
        let posters = FlayerPosterStore(artworkStore: r.store, resolver: r.resolver, isPassive: false, clock: { [clock = r.clock] in clock.now() })
        posters.onlineActive = true
        let wall = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
            .build(rows: HomeLibraryReader(databaseURL: r.library.databaseURL).rows())
        let anchorTile = try #require(wall.allTitles.first { $0.key == anchorKey })
        let collector = UpdateCollector(posters, anchorTile)
        try #require(await wait { collector.updates.count >= 1 })
        try #require(await wait { posters.isIdle })
        await posters.waitForAutoSplits()
        await collector.finish()
        #expect(posters.autoSplitPassesStarted == 0, "A7: poster store pre-check must reject user-locked anchor")
        #expect(r.transport.count == 0 && r.store.unitDecision(anchorKey: anchorKey, season: 2) == nil)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 3) == existingSeason3)
    }

    @Test func budgetExhaustionCountsAsRanAndRecordsChecked() async throws {
        // C1(a): hitting the 8-request page budget with valid answers is NOT a fetch failure; the pass returns `.ran`
        // (`didRun == true`) and marks the key + file set checked so subsequent opens send zero requests.
        let r = try await rig()
        defer { finish(r) }
        var played: [ArtworkItem] = []
        let s1 = try addFile(r, "\(Self.f1Root)/第一季/Sky Tale S1 [01].mkv", played: true)
        played.append(s1)
        // Seed 9 folder-labelled seasons (2..10), each with 2 numbered episodes and no search hits -> exceeds 8-request budget.
        let folderLabels = ["第二季", "第三季", "第四季", "第五季", "第六季", "第七季", "第八季", "第九季", "第十季"]
        for (offset, label) in folderLabels.enumerated() {
            let sNum = offset + 2
            let ep1 = try addFile(r, "\(Self.f1Root)/\(label)/Sky Tale \(sNum) [01].mkv", played: true)
            _ = try addFile(r, "\(Self.f1Root)/\(label)/Sky Tale \(sNum) [02].mkv", played: false)
            played.append(ep1)
        }
        try seedAnchor(r)
        r.transport.answer(show: 100, tvPayload(id: 100, name: "晴空物语", original: "Sky Tale", date: "2009-04-05", seasons: [(1, 26)]))

        let outcome = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: played)
        #expect(outcome == .ran(splits: []) && outcome.didRun, "C1(a): budget exhaustion with healthy answers counts as .ran")
        #expect(await r.resolver.statistics.networkRequests == SeriesUnitResolver.maxRequestsPerPageOpen,
                "pass must actually exhaust the 8-request page budget")
        #expect(r.transport.searchRequests == 5,
                "3 anchor-detail requests + 5 searches exhaust the 8-request page budget before all 9 seasons are queried")

        // On FlayerTitleDetailService: once budget exhaustion returns .ran, reopening with the same files sends zero extra requests.
        let rows = HomeLibraryReader(databaseURL: r.library.databaseURL).rows()
        let title = try #require(HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }).build(rows: rows).allTitles.first { $0.key == anchorKey })
        let service = FlayerTitleDetailService(
            reader: .init(databaseURL: r.library.databaseURL, fileExists: { _ in true }),
            discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), store: r.store,
            posters: FlayerPosterStore(artworkStore: r.store, resolver: nil, isPassive: true), online: nil,
            allowsMatching: { true }, recordsHistory: { true }, isPassive: false, now: { [clock = r.clock] in clock.now() })
        var evalCalls = 0
        service.evaluateAutoSplits = { key, items in
            evalCalls += 1
            return await r.resolver.evaluateFolderSeasonSplits(anchorKey: key, items: items)
        }
        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()
        #expect(evalCalls == 1)
        let requestsAfterFirstOpen = r.transport.count

        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()
        #expect(evalCalls == 1 && r.transport.count == requestsAfterFirstOpen,
                "C1(a): budget-capped pass recorded checked so second open performs zero calls")
    }

    @Test func detailTriggerBacksOffIncompletePassForTenMinutesOrOnlineConfigChange() async throws {
        // C1(b): on `FlayerTitleDetailService`, an `.incomplete` pass backs off for 10 minutes on the fake clock
        // and clears immediately when `onlineConfigurationChanged()` fires.
        let r = try await rig()
        defer { finish(r) }
        try seedF1(r)
        let rows = HomeLibraryReader(databaseURL: r.library.databaseURL).rows()
        let title = try #require(HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }).build(rows: rows).allTitles.first { $0.key == anchorKey })
        let service = FlayerTitleDetailService(
            reader: .init(databaseURL: r.library.databaseURL, fileExists: { _ in true }),
            discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), store: r.store,
            posters: FlayerPosterStore(artworkStore: r.store, resolver: nil, isPassive: true), online: nil,
            allowsMatching: { true }, recordsHistory: { true }, isPassive: false, now: { [clock = r.clock] in clock.now() })
        var calls = 0
        service.evaluateAutoSplits = { _, _ in
            calls += 1
            return calls <= 2 ? .incomplete() : .ran(splits: [])
        }

        // First open -> .incomplete (calls = 1).
        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()
        #expect(calls == 1)

        // Immediate retry and retry at 9m 59s -> backed off (calls stays 1).
        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()
        #expect(calls == 1)
        r.clock.advance(seconds: 9 * 60 + 59)
        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()
        #expect(calls == 1)

        // At 10m 00s -> retries (calls = 2, returns .incomplete again).
        r.clock.advance(seconds: 1)
        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()
        #expect(calls == 2)

        // Online configuration change clears backoff immediately even at +30s (calls = 3, returns .ran).
        r.clock.advance(seconds: 30)
        service.onlineConfigurationChanged()
        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()
        #expect(calls == 3)

        // After .ran, same file set is checked and does not rerun even after another 20 minutes.
        r.clock.advance(seconds: 20 * 60)
        for await _ in service.localDetailsUpdates(for: title) {}
        await service.waitForAutoSplits()
        #expect(calls == 3)
    }
}
