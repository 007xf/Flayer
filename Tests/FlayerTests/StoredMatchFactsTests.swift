import Foundation
import Testing
@testable import Flayer

/// The stored stills of many titles at once: the same rule as for one title, with three reads for all of them.
@MainActor @Suite("Stored match facts", .serialized)
struct StoredMatchFactsTests {
    @MainActor private final class Rig {
        let library: HomeLibraryRig, store: ArtworkStore, detail: FlayerTitleDetailService
        var matching = true, history = true
        lazy var stills = Self.service(store, history: { [unowned self] in history }, allows: { [unowned self] in matching && detail.allowsStillLookup }, reads: reads)

        /// Only what is stored: whatever else the service might ask for has no answer here.
        static func service(_ store: ArtworkStore, history: @escaping @MainActor () -> Bool = { true }, allows: (@MainActor () -> Bool)? = nil,
                            reads: (@Sendable (ArtworkStore) -> any StoredMatchReading)? = nil) -> TitleStillService {
            var inputs = TitleStillService.Inputs(store: store, client: { nil }, history: history, allows: { _ in true }, server: { _ in nil }, locate: { _, _ in .init() },
                                                  localFrame: { _ in .absent }, driveFrame: { _ in .absent }, candidates: { _ in [] })
            if let allows { inputs.allowsStored = allows }
            if let reads { inputs.matches = reads }
            return TitleStillService(inputs)
        }
        private let later = Date().addingTimeInterval(86_400)

        /// Where the batch reads the matches from.
        var reads: (@Sendable (ArtworkStore) -> any StoredMatchReading)?

        init() throws {
            library = try HomeLibraryRig(label: "stored-match")
            store = try #require(library.library.artworkStore)
            let posters = FlayerPosterStore(artworkStore: store, resolver: nil, isPassive: false)
            let online = OnlineArtworkService.fake(transport: FakeArtworkTransport(), clock: FakeArtworkClock(), keys: .fake(saved: OnlineFixtures.key), isolated: false)
            detail = FlayerTitleDetailService(reader: .init(databaseURL: library.library.databaseURL, fileExists: { _ in true }), store: store, posters: posters, online: online,
                                              allowsMatching: { true }, recordsHistory: { true }, isPassive: false)
        }
        func finish() { library.finish() }

        func online(_ key: String, _ kind: String = "film", id: String, path: String?, facts: TMDBMediaType? = nil, provider: String = "tmdb", expires: Date? = nil) throws {
            try store.saveOnlineMatch(.init(titleKey: key, kind: kind, provider: provider, providerID: id, matchedTitle: "时轨之门",
                                            contentFacts: facts.map { PosterContentFacts(media: $0, genreIDs: []) }, backdropPath: path, expiresAt: expires ?? later))
        }
        func poster(_ key: String, id: String, media: TMDBMediaType, source: ArtworkSource = .online) throws {
            try store.store(ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 3)), key: key, source: source,
                            provider: source == .online ? "tmdb" : "", providerID: source == .online ? id : "",
                            contentFacts: source == .online ? PosterContentFacts(media: media, genreIDs: []) : nil)
        }
        /// The still of a path, as a page has fetched it.
        @discardableResult func still(_ path: String) throws -> URL {
            let url = try #require(TMDBDetailImage(kind: .backdrop, path: path)?.originalStillURL)
            return try #require(store.stillCache.write(ArtworkTestSupport.flatJPEG(width: 64, height: 36), key: LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: url),
                                                       extension: "jpg", generation: store.currentGeneration))
        }
    }

    /// Every way a title comes to its match, or to none.
    private func fill(_ r: Rig) throws -> [StoredStillQuery] {
        try r.online("film", id: "71", path: "/film.jpg")
        try r.online("series", "series", id: "80", path: "/series.jpg")
        // The match is known under a folded key only.
        try r.online("member", id: "72", path: "/member.jpg")
        // A stored match, and then one the user chose: another, or the same. In this order, because nothing is stored for a key that is locked.
        try r.online("locked", id: "74", path: "/wrong.jpg")
        try r.store.lockMatch(key: "locked", provider: "tmdb", providerID: "73")
        try r.online("locked-still", id: "75", path: "/right.jpg")
        try r.store.lockMatch(key: "locked-still", provider: "tmdb", providerID: "75")
        try #require(r.store.onlineMatch(forKey: "locked", kind: "film")?.providerID == "74" && r.store.onlineMatch(forKey: "locked-still", kind: "film")?.backdropPath == "/right.jpg")
        // The poster was matched as a series, the still is stored under the other kind.
        try r.poster("crossed", id: "76", media: .tv)
        try r.online("crossed", "film", id: "76", path: "/crossed.jpg", facts: .tv)
        try r.online("crossed", "series", id: "76", path: nil)
        // The same number of the other kind is another work.
        try r.poster("other-kind", id: "77", media: .movie)
        try r.online("other-kind", "series", id: "77", path: "/other.jpg")
        // A split season with a poster the user chose, one with none, and one that was merged again.
        for (anchor, kind) in [("split", SeriesUnitDecisionKind.split), ("bare", .split), ("merged", .merge)] {
            try r.store.saveUnitDecision(SeriesUnitDecision(anchorKey: anchor, season: 2, decision: kind, provider: "tmdb", providerID: "81", media: .tv,
                                                            matchedTitle: "晴空物语", matchedYear: 2013, userLocked: false, decidedAt: Date()))
            try r.online(SeriesUnitScope.unitKey(anchorKey: anchor, season: 2), "series", id: kind == .split ? "81" : "82", path: "/unit.jpg")
        }
        try r.store.setUserImage(ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 4)), key: "split#s2")
        // The row waits to be matched again.
        try r.store.lockMatch(key: "pending", provider: "tmdb", providerID: "78")
        try r.library.library.database?.run("UPDATE artwork SET source_stamp = ?, rescoped_to = 'pending#s2' WHERE title_key = 'pending'", [.text(ArtworkStore.pendingRescopeStamp)])
        #expect(r.store.record(forKey: "pending")?.isPendingRescope == true)
        try r.online("pending", "series", id: "79", path: "/pending.jpg")
        // Two folded keys with different matches.
        try r.poster("left", id: "90", media: .movie); try r.poster("right", id: "91", media: .movie)
        try r.poster("sidecar", id: "", media: .movie, source: .sidecar)
        try r.online("sidecar", id: "92", path: "/sidecar.jpg")
        try r.online("expired", id: "93", path: "/expired.jpg", expires: Date().addingTimeInterval(-60))
        try r.online("elsewhere", id: "94", path: "/elsewhere.jpg", provider: "other")
        return [("film", [], false), ("series", [], true), ("folded", ["member"], false), ("locked", [], false), ("locked-still", [], false), ("crossed", [], true),
                ("crossed", [], false), ("other-kind", [], false), ("split#s2", [], true), ("bare#s2", [], true), ("merged#s2", [], true), ("pending", [], true), ("both", ["left", "right"], false),
                ("sidecar", [], false), ("expired", [], false), ("elsewhere", [], false), ("network-1", [], false), ("unknown", [], true)]
            .map { StoredStillQuery(key: $0.0, memberKeys: $0.1, isSeries: $0.2) }
    }

    @Test func manyTitlesAtOnceComeToTheSameMatchesAsEachAlone() throws {
        let r = try Rig(); defer { r.finish() }
        let queries = try fill(r), facts = StoredMatchFacts(for: queries, from: r.store)
        var matched: [String: String] = [:], paths: [String: URL] = [:]
        for query in queries where !HomeModelBuilder.isNetworkKey(query.key) {
            let media: TMDBMediaType = query.isSeries ? .tv : .movie
            let one = r.detail.storedStillMatch(key: query.key, members: query.memberKeys, media: media, partID: nil), many = facts.still(key: query.key, members: query.memberKeys, media: media, partID: nil)
            #expect(one?.0 == many?.match.media && one?.1 == many?.match.id && one?.2 == many?.backdrop, "\(query): \(String(describing: one)) \(String(describing: many))")
            matched[query.key] = many?.match.id
            paths[query.key] = many?.backdrop?.originalStillURL
        }
        // And both of them to the right one: these are the answers the title page gave before.
        #expect(matched == ["film": "71", "series": "80", "folded": "72", "locked": "73", "locked-still": "75", "crossed": "76", "other-kind": "77", "split#s2": "81", "bare#s2": "81",
                            "merged#s2": "82", "pending": "79", "sidecar": "92"])
        #expect(paths["locked"] == nil && paths["other-kind"] == nil, "a still of another match is not this film's")
        #expect(paths["locked-still"]?.path.hasSuffix("/right.jpg") == true, "that of the chosen match is")
        #expect(paths["crossed"]?.path.hasSuffix("/crossed.jpg") == true && paths["split#s2"]?.path.hasSuffix("/unit.jpg") == true)
    }

    @Test func theFilesOnTheDiskAreAnsweredTogetherAndNothingElse() async throws {
        let r = try Rig(); defer { r.finish() }
        let queries = try fill(r)
        let film = try r.still("/film.jpg"), unit = try r.still("/unit.jpg")
        try r.still("/wrong.jpg"); try r.still("/expired.jpg")
        let answer = await r.stills.storedStills(for: queries), files = answer.files
        #expect(files["film"]?.standardizedFileURL == film.standardizedFileURL && files["split#s2"]?.standardizedFileURL == unit.standardizedFileURL)
        #expect(Set(files.keys) == ["film", "split#s2", "bare#s2", "merged#s2"], "\(files)")
        // What the page compares with what the poster store learns later: only what makes a match.
        #expect(Set(answer.decisions.keys) == ["locked", "locked-still", "crossed", "other-kind", "split#s2"], "\(answer.decisions)")
        #expect(answer.decisions["locked"]?.isUserDecision == true && answer.decisions["crossed"]?.isUserDecision == false && answer.decisions["crossed"]?.provider == "tmdb")
    }

    @Test func nothingIsAnsweredWithoutThePermissionOrTheHistoryAndAfterAClear() async throws {
        let r = try Rig(); defer { r.finish() }
        let queries = try fill(r)
        try r.still("/film.jpg")
        r.matching = false
        #expect(await r.stills.storedStills(for: queries).files.isEmpty)
        r.matching = true; r.history = false
        #expect(await r.stills.storedStills(for: queries).files.isEmpty)
        r.history = true
        #expect(await r.stills.storedStills(for: queries).files.count == 1)
        #expect(await Rig.service(r.store).storedStills(for: queries).files.isEmpty, "refused until it is wired")
    }

    /// Holds the last of the three reads, with its rows in hand, until it is let go.
    private final class Holding: StoredMatchReading, @unchecked Sendable {
        let store: ArtworkStore
        private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
        private var holding = false, cancelled = false
        init(_ store: ArtworkStore) { self.store = store }
        var isHolding: Bool { lock.withLock { holding } }
        var wasCancelled: Bool { lock.withLock { cancelled } }
        func letGo() { gate.signal() }
        func records(forKeys keys: [String]) -> [String: ArtworkRecord] {
            let read = store.records(forKeys: keys)
            lock.withLock { holding = true }
            if gate.wait(timeout: .now() + 5) == .timedOut { Issue.record("the read was not let go in time") }
            lock.withLock { holding = false; cancelled = Task.isCancelled }
            return read
        }
        func onlineMatches(forKeys keys: [String]) -> [OnlineMatchCacheRecord] { store.onlineMatches(forKeys: keys) }
        func unitDecisions(forAnchorKeys keys: [String]) -> [SeriesUnitDecision] { store.unitDecisions(forAnchorKeys: keys) }
    }

    @Test func whatHappensDuringTheReadDecidesWhetherItIsAnswered() async throws {
        for event in ["nothing", "permission", "clear", "cancel"] {
            let r = try Rig(); defer { r.finish() }
            let queries = try fill(r), reads = Holding(r.store)
            try r.still("/film.jpg")
            r.reads = { _ in reads }
            let stills = r.stills, question = Task { await stills.storedStills(for: queries) }
            for _ in 0..<500 where !reads.isHolding { try await Task.sleep(for: .milliseconds(10)) }
            try #require(reads.isHolding)
            switch event {
            case "permission": r.matching = false
            case "clear": #expect(r.library.library.clearHistory().didCommit)
            case "cancel": question.cancel()
            default: break
            }
            reads.letGo()
            let answer = await question.value
            #expect(answer.files.isEmpty == (event != "nothing") && answer.decisions.isEmpty == (event != "nothing"), "\(event)")
            #expect(reads.wasCancelled == (event == "cancel"), "\(event): who waited is gone, and the read knows")
        }
    }

    /// A match that was stored without a path: the title page takes the backdrop of the details it has read once, expired or not, in the language of the interface.
    @Test func aMatchWithoutAPathHasTheStillOfItsCachedDetails() async throws {
        let r = try Rig(); defer { r.finish() }
        let language = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue), foreign = language == "ja" ? "de" : "ja"
        func details(_ key: String, _ path: String, expires: TimeInterval) throws {
            var value = TMDBTitleDetails()
            value.backdrop = TMDBDetailImage(kind: .backdrop, path: path)
            let data = try JSONEncoder().encode(TitleDetailCache.Entry(value: value, expiresAt: Date().addingTimeInterval(expires)))
            try #require(r.store.detailCache.write(data, key: key, extension: "json", generation: r.store.currentGeneration) != nil)
            try r.still(path)
        }
        for (key, id) in [("fresh", "101"), ("expired", "102"), ("foreign", "103"), ("none", "104")] { try r.online(key, id: id, path: nil) }
        try r.online("own", id: "105", path: "/own.jpg")
        try r.still("/own.jpg")
        try details("movie/101/\(language)", "/fresh.jpg", expires: 60)
        try details("movie/102/\(language)", "/old.jpg", expires: -60)
        try details("movie/103/\(foreign)", "/foreign.jpg", expires: 60)
        try details("movie/105/\(language)", "/not-asked.jpg", expires: 60)
        let queries = ["fresh", "expired", "foreign", "none", "own"].map { StoredStillQuery(key: $0, memberKeys: [], isSeries: false) }
        let files = await r.stills.storedStills(for: queries).files
        #expect(Set(files.keys) == ["fresh", "expired", "own"], "\(files.keys)")
        #expect(files["own"]?.standardizedFileURL == (try r.still("/own.jpg")).standardizedFileURL)
        #expect(files["fresh"]?.standardizedFileURL == (try r.still("/fresh.jpg")).standardizedFileURL)
    }

    /// Notes how many keys each of the three reads is asked for. It does not see statements: the store takes 500 keys with one.
    private final class Counting: StoredMatchReading, @unchecked Sendable {
        let store: ArtworkStore
        var asked: [Int] = []
        init(_ store: ArtworkStore) { self.store = store }
        func records(forKeys keys: [String]) -> [String: ArtworkRecord] { asked.append(keys.count); return store.records(forKeys: keys) }
        func onlineMatches(forKeys keys: [String]) -> [OnlineMatchCacheRecord] { asked.append(keys.count); return store.onlineMatches(forKeys: keys) }
        func unitDecisions(forAnchorKeys keys: [String]) -> [SeriesUnitDecision] { asked.append(keys.count); return store.unitDecisions(forAnchorKeys: keys) }
    }

    @Test func aHundredAndTwentyTitlesAskEachOfTheThreeReadsOnce() throws {
        let r = try Rig(); defer { r.finish() }
        let queries = (0..<120).map { StoredStillQuery(key: $0 % 4 == 0 ? "show\($0)#s2" : "title\($0)", memberKeys: ["a\($0)", "b\($0)"], isSeries: $0 % 4 == 0) }
        for index in stride(from: 1, to: 120, by: 2) { try r.online("title\(index)", id: "\(1000 + index)", path: "/s\(index).jpg") }
        let reads = Counting(r.store), facts = StoredMatchFacts(for: queries, from: reads)
        #expect(queries.compactMap { facts.still(key: $0.key, members: $0.memberKeys, media: $0.isSeries ? .tv : .movie, partID: nil)?.backdrop }.count == 60)
        #expect(reads.asked == [360, 30, 360] && reads.asked.allSatisfy { $0 <= 500 }, "\(reads.asked)")
    }

    @Test func theMatchesOfManyKeysAreThoseOfEachKey() throws {
        let r = try Rig(); defer { r.finish() }
        // More than two statements take.
        let keys = (0..<1203).map { "title-\($0)" }
        for index in stride(from: 0, to: 1203, by: 100) { try r.online(keys[index], id: "\(index + 1)", path: "/s\(index).jpg") }
        try r.online(keys[0], "series", id: "7", path: nil)
        try r.online(keys[1], id: "8", path: nil, expires: Date().addingTimeInterval(-1))
        try r.library.library.database?.run("""
            INSERT INTO online_match_cache (title_key, kind, provider, provider_id, matched_title, is_miss, fetched_at, expires_at) VALUES (?, 'config', 'tmdb', '1', '', 0, 0, 99999999999)
            """, [.text(keys[2])])
        let found = r.store.onlineMatches(forKeys: keys + keys + [""])
        #expect(found.count == 14 && Set(found.map(\.titleKey)) == Set(stride(from: 0, to: 1203, by: 100).map { keys[$0] }))
        for record in found { #expect(r.store.onlineMatch(forKey: record.titleKey, kind: record.kind) == record) }
        #expect(r.store.onlineMatches(forKeys: []).isEmpty)
    }
}
