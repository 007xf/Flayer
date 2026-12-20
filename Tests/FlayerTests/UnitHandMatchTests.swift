import Foundation
import Testing
@testable import Flayer

private let anchorKey = "晴空物语|2009"
private let seasonTwo = SeriesUnitScope(anchorKey: anchorKey, season: 2)!

@MainActor
@Suite("Hand matches on units and on folded tiles", .serialized)
struct UnitHandMatchTests {
    private struct Rig {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
        let clock: FakeArtworkClock
        let transport: FakeArtworkTransport
        let resolver: ArtworkResolver
        var posterRequests: Int { transport.requests.filter(\.isImage).count }
    }

    private func rig(online: Bool = true, history: Bool = true, now: Date? = nil) async throws -> Rig {
        let root = try ArtworkTestSupport.scratchFolder("unit-hand")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        // Wall-clock aligned whole seconds so `TitleDetailCache` does not prune newly written entries and REAL timestamps round-trip cleanly.
        let clock = FakeArtworkClock(now ?? Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let transport = FakeArtworkTransport(FakeArtworkTransport.Router())
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories, clock: { clock.now() })
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let producer = ArtworkProducer(providers: service.providers(), onlineEnabled: online, sampleFrames: false)
        let resolver = ArtworkResolver(store: store, producer: producer, clock: { clock.now() })
        await resolver.setRecordsHistory(history)
        return Rig(root: root, library: library, store: store, clock: clock, transport: transport, resolver: resolver)
    }

    private func seedOnlineAnchor(in store: ArtworkStore, now: Date) throws {
        let artwork = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 3))
        try store.store(artwork, key: anchorKey, source: .online, provider: "tmdb", providerID: "100",
                        expiresAt: now.addingTimeInterval(90 * 86_400), sourceStamp: "on",
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
                        matchedTitle: "晴空物语", matchedYear: 2009)
    }

    private func finish(_ r: Rig) {
        r.store.close()
        r.library.close()
        try? FileManager.default.removeItem(at: r.root)
    }

    private func candidate(_ id: String, _ title: String, year: Int) -> ArtworkSearchCandidate {
        ArtworkSearchCandidate(service: .tmdb, providerID: id, title: title, year: year, kind: .series,
                               posterURL: URL(string: "https://image.tmdb.org/t/p/w500/p\(id).jpg")!)
    }

    private func raw(_ r: Rig, _ sql: String, _ bindings: [SQLiteValue] = []) throws -> [[String: SQLiteValue]] {
        let db = try SQLiteDatabase(path: r.library.databaseURL.path, readOnly: true)
        return try db.query(sql, bindings)
    }

    private func count(_ r: Rig, _ sql: String, _ bindings: [SQLiteValue] = []) throws -> Int {
        let db = try SQLiteDatabase(path: r.library.databaseURL.path, readOnly: true)
        return Int(try db.scalarInt(sql, bindings) ?? -1)
    }

    private func file(_ r: Rig, _ relative: String) throws -> URL {
        let url = r.root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: url)
        r.library.noteOpened(source: MediaSource(url: url))
        return url
    }

    private func items(_ r: Rig, _ urls: [URL]) -> [ArtworkItem] {
        urls.map { ArtworkItem(mediaID: r.library.item(for: $0)?.id, url: $0) }
    }

    // MARK: A unit

    @Test func matchingOneSeasonWritesALockedUnitRowAndASplitAndLeavesTheAnchorAlone() async throws {
        let r = try await rig()
        defer { finish(r) }
        try r.store.lockMatch(key: anchorKey, provider: "tmdb", providerID: "100", matchedTitle: "晴空物语", matchedYear: 2009, confirmedTileWide: true)
        let anchorBefore = try #require(r.store.record(forKey: anchorKey))
        try await r.resolver.choose(candidate("9002", "晴空物语 2", year: 2012), forUnit: seasonTwo)

        let unit = try #require(r.store.record(forKey: seasonTwo.unitKey))
        #expect(unit.userLocked && unit.provider == "tmdb" && unit.providerID == "9002" && unit.source == .online && !unit.fileName.isEmpty)
        let decision = try #require(r.store.unitDecision(anchorKey: anchorKey, season: 2))
        #expect(decision.decision == .split && decision.userLocked && decision.providerID == "9002" && decision.provider == "tmdb")
        #expect(decision.matchedTitle == "晴空物语 2" && decision.matchedYear == 2012 && decision.media == .tv)
        #expect(r.store.record(forKey: anchorKey) == anchorBefore, "the anchor's own row is untouched")
        #expect(try count(r, "SELECT COUNT(*) FROM media_identity WHERE series_key LIKE '%#s%'") == 0)
        #expect(r.posterRequests == 1)
    }

    @Test func mergingWritesALockedMergeAndDeletesTheUnitLock() async throws {
        let r = try await rig()
        defer { finish(r) }
        try await r.resolver.choose(candidate("9002", "晴空物语 2", year: 2012), forUnit: seasonTwo)
        #expect(r.store.record(forKey: seasonTwo.unitKey) != nil)
        try await r.resolver.mergeUnit(seasonTwo)
        let decision = try #require(r.store.unitDecision(anchorKey: anchorKey, season: 2))
        #expect(decision.decision == .merge && decision.userLocked && decision.providerID == nil)
        #expect(r.store.record(forKey: seasonTwo.unitKey) == nil)
        // A deliberate lock leaves an invisible marker stub (rescoped_to = ''), which never counts as a record.
        #expect(r.store.recordCount == 0)
    }

    @Test func restoringAUnitDeletesTheLockAndTheDecision() async throws {
        let r = try await rig()
        defer { finish(r) }
        try await r.resolver.choose(candidate("9002", "晴空物语 2", year: 2012), forUnit: seasonTwo)
        try await r.resolver.restoreAutomatic(forUnit: seasonTwo)
        #expect(r.store.record(forKey: seasonTwo.unitKey) == nil && r.store.unitDecision(anchorKey: anchorKey, season: 2) == nil)
        // Restoring a unit that has nothing is harmless.
        try await r.resolver.restoreAutomatic(forUnit: seasonTwo)
    }

    @Test func aUserImageOnTheUnitIsReplacedByTheMatch() async throws {
        let r = try await rig()
        defer { finish(r) }
        let image = r.root.appendingPathComponent("mine.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 4).write(to: image)
        try await r.resolver.chooseImage(at: image, forKeys: [seasonTwo.unitKey])
        #expect(r.store.record(forKey: seasonTwo.unitKey)?.source == .user)
        try await r.resolver.choose(candidate("9002", "晴空物语 2", year: 2012), forUnit: seasonTwo)
        #expect(r.store.record(forKey: seasonTwo.unitKey)?.source == .online)
    }

    @Test func withHistoryOffNothingIsWrittenAndRestoreStillWorks() async throws {
        let r = try await rig()
        defer { finish(r) }
        try await r.resolver.choose(candidate("9002", "晴空物语 2", year: 2012), forUnit: seasonTwo)
        await r.resolver.setRecordsHistory(false)
        let other = SeriesUnitScope(anchorKey: anchorKey, season: 3)!
        let requests = r.transport.count
        await #expect(throws: ArtworkChoiceError.historyOff) { try await r.resolver.choose(candidate("9003", "晴空物语 3", year: 2014), forUnit: other) }
        await #expect(throws: ArtworkChoiceError.historyOff) { try await r.resolver.mergeUnit(other) }
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 3) == nil && r.store.record(forKey: other.unitKey) == nil && r.transport.count == requests)
        try await r.resolver.restoreAutomatic(forUnit: seasonTwo)
        #expect(r.store.record(forKey: seasonTwo.unitKey) == nil && r.store.unitDecision(anchorKey: anchorKey, season: 2) == nil)
    }

    // MARK: Several keys

    @Test func aTileFoldedFromTwoKeysLocksBothWithOnePosterRequest() async throws {
        let r = try await rig()
        defer { finish(r) }
        let keys = ["零点的回响", "时轨之门0"]
        try await r.resolver.choose(candidate("555", "时轨之门", year: 2016), forKeys: keys)
        for key in keys {
            let record = try #require(r.store.record(forKey: key))
            #expect(record.userLocked && record.provider == "tmdb" && record.providerID == "555")
        }
        #expect(r.posterRequests == 1, "the picture is fetched once for all keys")
        try await r.resolver.restoreAutomatic(forKeys: keys)
        for key in keys { #expect(r.store.record(forKey: key) == nil) }
    }

    @Test func aFoldedTileTakesOneImageForEveryKey() async throws {
        let r = try await rig()
        defer { finish(r) }
        let image = r.root.appendingPathComponent("mine.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 6).write(to: image)
        try await r.resolver.chooseImage(at: image, forKeys: ["零点的回响", "时轨之门0", "时轨之门0"])
        #expect(r.store.record(forKey: "零点的回响")?.source == .user && r.store.record(forKey: "时轨之门0")?.source == .user)
        try await r.resolver.restoreAutomatic(forKeys: ["零点的回响", "时轨之门0"])
        #expect(r.store.record(forKey: "零点的回响") == nil && r.store.record(forKey: "时轨之门0") == nil)
    }

    @Test func aTileWideMatchOnASingleKeyIsMarkedAsDeliberate() async throws {
        let r = try await rig()
        defer { finish(r) }
        try await r.resolver.choose(candidate("100", "晴空物语", year: 2009), forKey: anchorKey)
        let rows = try raw(r, "SELECT rescoped_to, user_locked FROM artwork WHERE title_key = ?", [.text(anchorKey)])
        #expect(rows.count == 1)
        guard case .text(let marker)? = rows.first?["rescoped_to"] else { Issue.record("rescoped_to must be '' and not NULL"); return }
        #expect(marker.isEmpty)
        #expect(r.store.migrate070Scopes().isEmpty, "a deliberate tile-wide lock is never re-scoped")
    }

    @Test func aTileWideMatchWithHistoryOffOrMatchingOffWritesNothing() async throws {
        let off = try await rig(history: false)
        defer { finish(off) }
        await #expect(throws: ArtworkChoiceError.historyOff) { try await off.resolver.choose(candidate("1", "a", year: 2000), forKeys: ["零点的回响"]) }
        #expect(off.store.recordCount == 0)
        let none = try await rig(online: false)
        defer { finish(none) }
        await #expect(throws: ArtworkChoiceError.matchingOff) { try await none.resolver.choose(candidate("1", "a", year: 2000), forKeys: ["零点的回响"]) }
        #expect(none.store.recordCount == 0 && none.transport.count == 0)
    }

    // MARK: Keys that must not reach a file

    @Test func aUnitKeyIsNeverWrittenOntoAFile() async throws {
        let r = try await rig()
        defer { finish(r) }
        let first = try file(r, "晴空物语 (2009)/第二季/晴空物语 第二季 01.mkv")
        let second = try file(r, "晴空物语 (2009)/第二季/晴空物语 第二季 02.mkv")
        let both = items(r, [first, second])
        try await r.resolver.choose(candidate("9002", "晴空物语 2", year: 2012), forUnit: seasonTwo)
        await r.resolver.ensureIdentities(for: both, key: seasonTwo.unitKey)
        _ = await r.resolver.resolve(seriesKey: seasonTwo.unitKey, items: both)
        #expect(try count(r, "SELECT COUNT(*) FROM media_identity WHERE series_key LIKE '%#s%'") == 0)
        let keys = try raw(r, "SELECT DISTINCT series_key FROM media_identity")
        for row in keys {
            guard case .text(let key)? = row["series_key"] else { continue }
            #expect(!key.contains("#s"))
        }
        #expect(try count(r, "SELECT COUNT(*) FROM media_identity") == 2, "the identities were written, under the anchor's key")
    }

    // MARK: Ordinary shows

    @Test func aTileWideMatchOnAnOrdinaryTwoSeasonShowSplitsNothing() async throws {
        let r = try await rig()
        defer { finish(r) }
        let one = try file(r, "Kingdom Chronicle (2010)/Season 1/Kingdom Chronicle S01E01.mkv")
        let two = try file(r, "Kingdom Chronicle (2010)/Season 2/Kingdom Chronicle S02E01.mkv")
        _ = items(r, [one, two])
        let key = "kingdomchronicle|2010"
        try await r.resolver.choose(candidate("300", "Kingdom Chronicle", year: 2010), forKey: key)
        #expect(try count(r, "SELECT COUNT(*) FROM artwork WHERE title_key <> ''") == 1)
        #expect(try count(r, "SELECT COUNT(*) FROM series_unit_decision") == 0)
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try count(r, "SELECT COUNT(*) FROM series_unit_decision") == 0)
    }

    // MARK: S4 / R2 / R8 / S6 / R1

    @Test func chooseImageForAutoSplitUnitLocksDecisionAndPreventsAutoRevert() async throws {
        let r = try await rig()
        defer { finish(r) }
        let s1 = try file(r, "动漫/（2009）晴空物语/第一季/Sky Tale S1 [01].mkv")
        let s2a = try file(r, "动漫/（2009）晴空物语/第二季/Sky Tale 2 [01].mkv")
        let s2b = try file(r, "动漫/（2009）晴空物语/第二季/Sky Tale 2 [02].mkv")
        let allItems = items(r, [s1, s2a, s2b])

        // Automatic (unlocked) TMDB anchor with cached detail list that NOW includes season 2 (contrary answer!).
        try seedOnlineAnchor(in: r.store, now: r.clock.now())
        let details = TMDBTitleDetails(
            title: "晴空物语",
            originalTitle: "Sky Tale",
            releaseDate: "2009-04-05",
            seasons: [
                TMDBSeasonSummary(seasonNumber: 1, name: "Season 1", episodeCount: 26),
                TMDBSeasonSummary(seasonNumber: 2, name: "Season 2", episodeCount: 13)
            ]
        )
        let lang = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let entry = TitleDetailCache.Entry(value: details, expiresAt: r.clock.now().addingTimeInterval(86_400))
        r.store.detailCache.write(try JSONEncoder().encode(entry), key: "tv/100/\(lang)", extension: "json", generation: r.store.currentGeneration)
        let cached = try #require(r.store.detailCache.read(TMDBTitleDetails.self, key: "tv/100/\(lang)", generation: r.store.currentGeneration))
        #expect(cached.value.seasons.map(\.seasonNumber) == [1, 2])

        // Control check: without a user image, an unlocked automatic split IS reverted by the contrary TMDB season 2.
        try r.store.saveUnitDecision(
            SeriesUnitDecision(anchorKey: anchorKey, season: 2, decision: .split, provider: "tmdb", providerID: "200",
                               media: .tv, matchedTitle: "晴空物语2", matchedYear: 2013, userLocked: false,
                               decidedAt: r.clock.now()),
            persistHistory: true)
        let autoPoster = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 20))
        try r.store.store(autoPoster, key: seasonTwo.unitKey, source: .online, provider: "tmdb", providerID: "200",
                          matchedTitle: "晴空物语2", matchedYear: 2013)
        let control = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: allItems)
        #expect(control == .ran(splits: [], reverted: [seasonTwo]))
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2) == nil, "unlocked split must revert when contrary TMDB season 2 is cached")
        #expect(r.store.record(forKey: seasonTwo.unitKey) == nil)

        // Now re-seed the unlocked automatic split decision, then set a user image via `chooseImage(at:forUnit:)`.
        try r.store.saveUnitDecision(
            SeriesUnitDecision(anchorKey: anchorKey, season: 2, decision: .split, provider: "tmdb", providerID: "200",
                               media: .tv, matchedTitle: "晴空物语2", matchedYear: 2013, userLocked: false,
                               decidedAt: r.clock.now()),
            persistHistory: true)
        let imageURL = r.root.appendingPathComponent("unit-cover.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 21).write(to: imageURL)
        let stored = try await r.resolver.chooseImage(at: imageURL, forUnit: seasonTwo)
        #expect(stored.source == .user && stored.userLocked)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.userLocked == true)

        // Auto-split pass sees the same contrary TMDB season 2, but MUST NOT revert the now-locked decision or delete the user image.
        let result = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: allItems)
        #expect(result == .ran(splits: []))
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.decision == .split)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.userLocked == true)
        #expect(r.store.record(forKey: seasonTwo.unitKey)?.source == .user)
    }

    @Test func chooseAndMergeUnitLeaveNothingHalfWrittenOnDBFailure() async throws {
        let r = try await rig()
        defer { finish(r) }
        try await r.resolver.choose(candidate("9002", "晴空物语 2", year: 2012), forUnit: seasonTwo)
        let beforeArt = try #require(r.store.record(forKey: seasonTwo.unitKey))
        let beforeURL = try #require(r.store.fileURL(for: beforeArt))
        #expect(FileManager.default.fileExists(atPath: beforeURL.path))

        let db = try #require(r.library.database)
        try db.execute("""
            CREATE TRIGGER fail_res_unit_ins BEFORE INSERT ON series_unit_decision
            BEGIN SELECT RAISE(ABORT, 'forced'); END;
            CREATE TRIGGER fail_res_unit_upd BEFORE UPDATE ON series_unit_decision
            BEGIN SELECT RAISE(ABORT, 'forced'); END;
            """)
        defer { try? db.execute("DROP TRIGGER IF EXISTS fail_res_unit_ins; DROP TRIGGER IF EXISTS fail_res_unit_upd;") }

        await #expect(throws: ArtworkChoiceError.storeFailed) {
            try await r.resolver.choose(candidate("9003", "晴空物语 3", year: 2014), forUnit: seasonTwo)
        }
        #expect(r.store.record(forKey: seasonTwo.unitKey)?.providerID == "9002")
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.providerID == "9002")
        #expect(FileManager.default.fileExists(atPath: beforeURL.path))

        await #expect(throws: ArtworkChoiceError.storeFailed) {
            try await r.resolver.mergeUnit(seasonTwo)
        }
        #expect(r.store.record(forKey: seasonTwo.unitKey)?.providerID == "9002")
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.decision == .split)
        #expect(FileManager.default.fileExists(atPath: beforeURL.path))
    }

    @Test func evaluateFolderSeasonSplitsDistinguishesSkippedFromRan() async throws {
        let r = try await rig()
        defer { finish(r) }
        let s1 = try file(r, "动漫/（2009）晴空物语/第一季/Sky Tale S1 [01].mkv")
        let s2a = try file(r, "动漫/（2009）晴空物语/第二季/Sky Tale 2 [01].mkv")
        let s2b = try file(r, "动漫/（2009）晴空物语/第二季/Sky Tale 2 [02].mkv")
        let allItems = items(r, [s1, s2a, s2b])

        // 1. Unresolved anchor (no match stored yet) -> .skipped (must retry once anchor resolves!).
        let noAnchor = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: allItems)
        #expect(noAnchor == .skipped && !noAnchor.didRun)

        // Seed unlocked automatic TMDB anchor match so the pass can fetch `/3/tv/100`.
        try seedOnlineAnchor(in: r.store, now: r.clock.now())

        // 2. History off -> .skipped.
        await r.resolver.setRecordsHistory(false)
        #expect(await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: allItems) == .skipped)
        await r.resolver.setRecordsHistory(true)

        // 3. Online matching off -> .skipped.
        await r.resolver.setOnlineEnabled(false)
        #expect(await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: allItems) == .skipped)
        await r.resolver.setOnlineEnabled(true)

        // 4. No TMDB provider installed -> .skipped.
        await r.resolver.setProviders([])
        #expect(await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: allItems) == .skipped)

        // 5. Concurrent pass already running for the same anchorKey -> second caller gets .skipped.
        actor Gate {
            private var arrived = false
            private var arrivalWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Never>?
            private var released = false

            func enterAndWait() async {
                arrived = true
                arrivalWaiter?.resume()
                arrivalWaiter = nil
                if !released {
                    await withCheckedContinuation { releaseWaiter = $0 }
                }
            }

            func waitForArrival() async {
                if arrived { return }
                await withCheckedContinuation { arrivalWaiter = $0 }
            }

            func release() {
                released = true
                releaseWaiter?.resume()
                releaseWaiter = nil
            }
        }
        final class GatedTransport: ArtworkTransport, @unchecked Sendable {
            let gate: Gate
            init(gate: Gate) { self.gate = gate }
            func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
                if request.url.path == "/3/tv/100" {
                    await gate.enterAndWait()
                    let body = try JSONSerialization.data(withJSONObject: [
                        "id": 100, "name": "晴空物语", "original_name": "Sky Tale", "first_air_date": "2009-04-05",
                        "seasons": [["season_number": 1, "name": "S1", "episode_count": 26],
                                    ["season_number": 2, "name": "S2", "episode_count": 13]],
                        "credits": ["cast": [[String: Any]](), "crew": [[String: Any]]()]
                    ])
                    return ArtworkHTTPResponse(status: 200, body: body)
                }
                if request.url.path == "/3/tv/100/credits" {
                    let body = try JSONSerialization.data(withJSONObject: ["id": 100, "cast": [[String: Any]](), "crew": [[String: Any]]()])
                    return ArtworkHTTPResponse(status: 200, body: body)
                }
                return ArtworkHTTPResponse(status: 404)
            }
        }
        let gate = Gate()
        let gatedService = OnlineArtworkService.fake(transport: GatedTransport(gate: gate), clock: r.clock, keys: .fake(saved: OnlineFixtures.key))
        await r.resolver.setProviders(gatedService.providers())
        let firstTask = Task { await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: allItems) }
        await gate.waitForArrival()
        let overlapping = await r.resolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: allItems)
        #expect(overlapping == .skipped && !overlapping.didRun, "overlapping pass for the same anchor must return .skipped")
        await gate.release()
        let firstOutcome = await firstTask.value
        #expect(firstOutcome == .ran(splits: []) && firstOutcome.didRun)

        // 6. Conventional S02E01 show (no seasonFromFolder) -> .ran(splits: []) (`didRun == true`).
        let conv1 = try file(r, "Kingdom Chronicle (2010)/Season 1/Kingdom Chronicle S01E01.mkv")
        let conv2 = try file(r, "Kingdom Chronicle (2010)/Season 2/Kingdom Chronicle S02E01.mkv")
        let convResult = await r.resolver.evaluateFolderSeasonSplits(anchorKey: "kingdomchronicle|2010", items: items(r, [conv1, conv2]))
        #expect(convResult == .ran(splits: []) && convResult.didRun)
    }

    @Test func concurrentUserLockMidPassPreventsAutoRevertRace() async throws {
        let root = try ArtworkTestSupport.scratchFolder("unit-race")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories, clock: { clock.now() })
        defer { store.close() }

        func makeFile(_ rel: String) throws -> ArtworkItem {
            let url = root.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
            library.noteOpened(source: MediaSource(url: url))
            return ArtworkItem(mediaID: library.item(for: url)?.id, url: url)
        }
        let allItems = try [
            makeFile("动漫/（2009）晴空物语/第一季/Sky Tale S1 [01].mkv"),
            makeFile("动漫/（2009）晴空物语/第二季/Sky Tale 2 [01].mkv"),
            makeFile("动漫/（2009）晴空物语/第二季/Sky Tale 2 [02].mkv"),
            makeFile("动漫/（2009）晴空物语/第三季/Sky Tale 3 [01].mkv"),
            makeFile("动漫/（2009）晴空物语/第三季/Sky Tale 3 [02].mkv")
        ]
        try seedOnlineAnchor(in: store, now: clock.now())
        let t0 = clock.now()
        try store.saveUnitDecision(
            SeriesUnitDecision(anchorKey: anchorKey, season: 2, decision: .split, provider: "tmdb", providerID: "200",
                               media: .tv, matchedTitle: "晴空物语2", matchedYear: 2013, userLocked: false, decidedAt: t0),
            persistHistory: true)
        let img = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 31))
        let unitArt = try store.store(img, key: seasonTwo.unitKey, source: .online, provider: "tmdb", providerID: "200",
                                      matchedTitle: "晴空物语2", matchedYear: 2013)
        let unitArtURL = try #require(store.fileURL(for: unitArt))

        // Seed cached anchor seasons with season 2 so season 2 produces `.revertUnlockedSplit`, while season 3
        // triggers a `/3/search/tv` call during which a concurrent user action locks season 2 BEFORE the commit loop.
        let lang = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let details = TMDBTitleDetails(
            title: "晴空物语",
            originalTitle: "Sky Tale",
            releaseDate: "2009-04-05",
            seasons: [
                TMDBSeasonSummary(seasonNumber: 1, name: "S1", episodeCount: 26),
                TMDBSeasonSummary(seasonNumber: 2, name: "S2", episodeCount: 13)
            ]
        )
        let entry = TitleDetailCache.Entry(value: details, expiresAt: clock.now().addingTimeInterval(86_400))
        store.detailCache.write(try JSONEncoder().encode(entry), key: "tv/100/\(lang)", extension: "json", generation: store.currentGeneration)
        let cached = try #require(store.detailCache.read(TMDBTitleDetails.self, key: "tv/100/\(lang)", generation: store.currentGeneration))
        #expect(cached.value.seasons.map(\.seasonNumber) == [1, 2])

        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            func mark() { lock.withLock { fired = true } }
            var value: Bool { lock.withLock { fired } }
        }
        final class SearchHookTransport: ArtworkTransport, @unchecked Sendable {
            let onSearch: @Sendable () -> Void
            init(_ onSearch: @escaping @Sendable () -> Void) { self.onSearch = onSearch }
            func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
                if request.url.path == "/3/search/tv" {
                    onSearch()
                    let body = try JSONSerialization.data(withJSONObject: ["page": 1, "results": [[String: Any]]()])
                    return ArtworkHTTPResponse(status: 200, body: body)
                }
                return ArtworkHTTPResponse(status: 404)
            }
        }
        let hookRan = Flag()
        let searchTransport = SearchHookTransport {
            hookRan.mark()
            _ = try? store.saveUnitDecision(
                SeriesUnitDecision(anchorKey: anchorKey, season: 2, decision: .split, provider: "tmdb", providerID: "200",
                                   media: .tv, matchedTitle: "晴空物语2", matchedYear: 2013, userLocked: true, decidedAt: t0),
                persistHistory: true)
        }
        let raceService = OnlineArtworkService.fake(transport: searchTransport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let raceProducer = ArtworkProducer(providers: raceService.providers(), onlineEnabled: true, sampleFrames: false)
        let raceResolver = ArtworkResolver(store: store, producer: raceProducer, clock: { clock.now() })
        await raceResolver.setRecordsHistory(true)

        let outcome = await raceResolver.evaluateFolderSeasonSplits(anchorKey: anchorKey, items: allItems)
        #expect(hookRan.value, "mid-flight search hook must fire before the pass commits")
        #expect(outcome == .ran(splits: []))
        // Season 2 was locked mid-flight -> conditional delete MUST NOT remove the locked decision OR K#s2 artwork!
        #expect(store.unitDecision(anchorKey: anchorKey, season: 2)?.userLocked == true)
        #expect(store.record(forKey: seasonTwo.unitKey)?.fileName == unitArt.fileName)
        #expect(FileManager.default.fileExists(atPath: unitArtURL.path))
    }
}
