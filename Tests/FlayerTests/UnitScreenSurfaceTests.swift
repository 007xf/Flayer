import Foundation
import Testing
@testable import Flayer

private let anchorKey = "晴空物语|2009"
private let unitKey = "晴空物语|2009#s2"
private let seasonTwo = SeriesUnitScope(anchorKey: anchorKey, season: 2)!

/// A real library file in a scratch folder with a home service on top of it, shared by the screen-surface and counter-example suites
/// of the 0.7.0 season units. The shapes are the facts file's F1: `（2009）晴空物语/第一季/Sky Tale S1 [01]…` (26 files) and
/// `…/第二季/Sky Tale 2 [01]…` (13 files); only the first file of each folder was played.
@MainActor
struct UnitSurfaceRig {
    let root: URL
    let library: MediaLibrary
    let store: ArtworkStore
    let preferences: FlayerPreferencesStore
    let home: FlayerHomeService
    let transport: FakeArtworkTransport

    static let f1Root = "动漫/（2009）晴空物语"

    /// `online` installs the fake TMDB service and turns matching on (`匹配…` needs it); without it nothing can be asked.
    static func make(online: Bool = false, history: Bool = true) async throws -> UnitSurfaceRig {
        let root = try ArtworkTestSupport.scratchFolder("unit-surface")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let transport = FakeArtworkTransport(FakeArtworkTransport.Router())
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: (Date().timeIntervalSince1970).rounded(.down)))
        let service: OnlineArtworkService? = online
            ? OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
            : nil
        let preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"))
        preferences.value.persistHistory = history
        preferences.value.onlinePosterMatching = online
        let home = FlayerHomeService(library: library, preferences: preferences, online: service,
                                     builder: HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }),
                                     discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), isPassive: false)
        home.applyPreferences()
        await home.settled()
        return UnitSurfaceRig(root: root, library: library, store: store, preferences: preferences, home: home, transport: transport)
    }

    func finish() {
        home.model.reader.close()
        store.close()
        library.close()
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    func addFile(_ relative: String, played: Bool, identity: Bool = false) throws -> Int64 {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: url)
        let database = try #require(library.database)
        let stamp = HomeFixtures.epoch.timeIntervalSince1970
        try database.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, date_modified, last_played, play_count, duration, resume_position, watched)
            VALUES (?, ?, 'file', 'mkv', 1, ?, ?, ?, ?, 1440, 0, 0)
            """, [.text(url.standardizedFileURL.path), .text((url.lastPathComponent as NSString).deletingPathExtension), .real(stamp), .real(stamp),
                  played ? .real(stamp) : .null, .integer(played ? 1 : 0)])
        let id = database.lastInsertRowID
        if identity { try store.saveIdentity(MediaIdentityRecord(mediaID: id, parsed: MediaTitleParser.parse(url: url))) }
        return id
    }

    func s1(_ n: Int) -> String { "\(Self.f1Root)/第一季/" + String(format: "Sky Tale S1 [%02d][Ma10p_2160p][x265_flac_ass].mkv", n) }
    func s2(_ n: Int) -> String { "\(Self.f1Root)/第二季/" + String(format: "Sky Tale 2 [%02d][Ma10p_2160p][x265_flac_ass].mkv", n) }

    func seedF1(season1: ClosedRange<Int> = 1...26, season2: ClosedRange<Int> = 1...13) throws {
        for n in season1 { try addFile(s1(n), played: n == season1.lowerBound) }
        for n in season2 { try addFile(s2(n), played: n == season2.lowerBound) }
    }

    func decide(locked: Bool = false, kind: SeriesUnitDecisionKind = .split) throws {
        try store.saveUnitDecision(SeriesUnitDecision(
            anchorKey: anchorKey, season: 2, decision: kind,
            provider: kind == .split ? "tmdb" : nil, providerID: kind == .split ? "200" : nil, media: kind == .split ? .tv : nil,
            matchedTitle: kind == .split ? "晴空物语2" : nil, matchedYear: kind == .split ? 2013 : nil,
            userLocked: locked, decidedAt: Date(timeIntervalSince1970: 1_800_000_000)), persistHistory: true)
    }

    /// `legacyLock` writes the lock the way 0.6.2 did (no tile-wide marker), which the scope migration may re-scope.
    func storePoster(key: String, id: String, title: String, year: Int, locked: Bool = false, legacyLock: Bool = false) throws {
        let artwork = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 6))
        if locked { try store.lockMatch(key: key, provider: "tmdb", providerID: id, matchedTitle: title, matchedYear: year, confirmedTileWide: !legacyLock) }
        try store.store(artwork, key: key, source: .online, provider: "tmdb", providerID: id,
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: title, matchedYear: year)
    }

    func titles() -> HomeModel {
        HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
            .build(rows: HomeLibraryReader(databaseURL: library.databaseURL).rows())
    }

    func title(_ key: String) throws -> HomeTitle { try #require(titles().allTitles.first { $0.key == key }) }

    /// A page model that has finished its first load (database read, folder discovery and unit resolution).
    func page(_ key: String) async throws -> TitleDetailModel {
        let model = TitleDetailModel(title: try title(key), home: home)
        await model.run()
        await model.localReloadTask?.value
        await model.unitResolutionTask?.value
        return model
    }

    func candidate(_ id: String, _ title: String, year: Int) -> ArtworkSearchCandidate {
        ArtworkSearchCandidate(service: .tmdb, providerID: id, title: title, year: year, kind: .series,
                               posterURL: URL(string: "https://image.tmdb.org/t/p/w500/p\(id).jpg")!,
                               contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]))
    }

    func count(_ sql: String, _ bindings: [SQLiteValue] = []) throws -> Int {
        let db = try SQLiteDatabase(path: library.databaseURL.path, readOnly: true)
        return Int(try db.scalarInt(sql, bindings) ?? -1)
    }
}

/// What the screen asks of the model and service layer for the season units (070 brief, "What the screen will call"): no view is built
/// here, only the answers a view reads.
@MainActor
@Suite("Screen surface of the season units", .serialized)
struct UnitScreenSurfaceTests {
    // MARK: Units of a key

    @Test func hasMultipleUnitsForF1AndNotForOneSeason() async throws {
        // F1 before any decision: two folder seasons.
        let f1 = try await UnitSurfaceRig.make()
        defer { f1.finish() }
        try f1.seedF1()
        let predecessor = try await f1.page(anchorKey)
        #expect(predecessor.local.unitSeasons == [1, 2] && predecessor.local.hasMultipleUnits)

        // After the split the second folder is a related group of the predecessor, still a unit of the key.
        try f1.decide()
        let split = try await f1.page(anchorKey)
        #expect(split.local.seasons.map(\.id).contains(.numbered(2)) == false)
        #expect(split.local.unitSeasons == [1, 2] && split.local.hasMultipleUnits)
        // And the unit's own page offers the unit-scoped match too.
        let unit = try await f1.page(unitKey)
        #expect(unit.local.unitSeasons == [1, 2] && unit.local.hasMultipleUnits)

        // One season: one unit.
        let single = try await UnitSurfaceRig.make()
        defer { single.finish() }
        for n in 1...3 { try single.addFile("Mist Harbor (2012)/第一季/Mist Harbor - 0\(n).mkv", played: n == 1) }
        let one = try await single.page(single.titles().allTitles.first.map(\.key) ?? "")
        #expect(one.local.unitSeasons == [1] && !one.local.hasMultipleUnits)

        // A conventional layout: the season is written in the file names, so season 2 is not a unit.
        let conventional = try await UnitSurfaceRig.make()
        defer { conventional.finish() }
        try conventional.addFile("Kingdom Chronicle (2010)/Season 1/Kingdom Chronicle S01E01.mkv", played: true)
        try conventional.addFile("Kingdom Chronicle (2010)/Season 1/Kingdom Chronicle S01E02.mkv", played: false)
        try conventional.addFile("Kingdom Chronicle (2010)/Season 2/Kingdom Chronicle S02E01.mkv", played: false)
        let plain = try await conventional.page(conventional.titles().allTitles.first.map(\.key) ?? "")
        #expect(plain.local.seasons.map(\.id) == [.numbered(1), .numbered(2)])
        #expect(plain.local.unitSeasons == [1] && !plain.local.hasMultipleUnits, "a season written in the file names is no unit")
        plain.select(season: .numbered(2))
        #expect(plain.selectedUnitScope == nil && plain.unitMatchContext() == nil && !plain.isSelectedUnitLocked)
    }

    // MARK: The selected unit

    @Test func selectedUnitScopeForFolderSeason2_RelatedSplitGroup_UnitPage_AndNilForSeason1SpecialsFilms() async throws {
        let r = try await UnitSurfaceRig.make()
        defer { r.finish() }
        try r.seedF1()
        try r.addFile("\(UnitSurfaceRig.f1Root)/特典/Sky Tale OVA 01.mkv", played: false)
        let model = try await r.page(anchorKey)

        // Not split yet: folder season 2 of a key with two units is a unit; season 1, specials, unnumbered and films are not.
        model.select(season: .numbered(2))
        #expect(model.selectedUnitScope == seasonTwo)
        model.select(season: .numbered(1))
        #expect(model.selectedUnitScope == nil)
        if let specials = model.local.seasons.first(where: { $0.id == .specials }) {
            #expect(!specials.episodes.isEmpty)
            model.select(season: .specials)
            #expect(model.selectedUnitScope == nil)
        }
        model.selectedSeason = .unnumbered
        #expect(model.selectedUnitScope == nil)
        model.selectedSeason = .films
        #expect(model.selectedUnitScope == nil)
        model.selectedSeason = nil
        #expect(model.selectedUnitScope == nil)

        // Split: the related group is the unit, and its header data comes from the unit (h).
        try r.decide()
        try r.storePoster(key: unitKey, id: "200", title: "晴空物语2", year: 2013)
        let split = try await r.page(anchorKey)
        split.select(season: .related(key: unitKey))
        #expect(split.selectedUnitScope == seasonTwo)
        let group = try #require(split.local.relatedGroup(forSplitSeason: 2))
        #expect(group.displayTitle(parentTitle: split.local.displayTitle) == "晴空物语2" && group.matchedYear == 2013)
        #expect(group.episodes.count == 13 && group.posterFile != nil && group.tmdbSeriesID == "200")
        split.select(season: .numbered(1))
        #expect(split.selectedUnitScope == nil, "season 1 of the predecessor is not the unit")

        // The unit's own page is the unit whatever is selected.
        let unitPage = try await r.page(unitKey)
        #expect(unitPage.selectedUnitScope == seasonTwo)
        unitPage.select(season: .numbered(1))
        #expect(unitPage.selectedUnitScope == seasonTwo)
    }

    @Test func isSelectedUnitLockedAfterSeasonScopedMatchAndFalseAfterRestore() async throws {
        let r = try await UnitSurfaceRig.make(online: true)
        defer { r.finish() }
        try r.seedF1()
        let model = try await r.page(anchorKey)
        model.select(season: .numbered(2))
        #expect(model.selectedUnitScope == seasonTwo && !model.isSelectedUnitLocked)

        let matched = await model.matchSelectedUnit(r.candidate("9002", "晴空物语2", year: 2013))
        #expect(matched == .success(.split(unitKey: unitKey)))
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.userLocked == true)
        #expect(r.store.record(forKey: unitKey)?.userLocked == true)
        #expect(model.selectedSeason == .related(key: unitKey), "the unit moved to a related group and is selected there")
        #expect(model.selectedUnitScope == seasonTwo && model.isSelectedUnitLocked)
        #expect(model.local.relatedGroup(forSplitSeason: 2)?.isUserLocked == true)

        let restored = await model.restoreSelectedUnit()
        #expect(restored == .success(.mergedIntoAnchor(anchorKey: anchorKey, season: 2)))
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2) == nil && r.store.record(forKey: unitKey) == nil)
        #expect(model.local.relatedSeries.isEmpty)
        #expect(model.selectedSeason == .numbered(2), "back in the predecessor's season list")
        #expect(model.selectedUnitScope == seasonTwo && !model.isSelectedUnitLocked)
    }

    @Test func aLockedMergeDecisionAlsoCountsAsLocked() async throws {
        let r = try await UnitSurfaceRig.make()
        defer { r.finish() }
        try r.seedF1()
        try r.decide(locked: true, kind: .merge)
        let model = try await r.page(anchorKey)
        model.select(season: .numbered(2))
        #expect(model.local.seasons.map(\.id) == [.numbered(1), .numbered(2)], "a merge keeps season 2 in the predecessor")
        #expect(model.selectedUnitScope == seasonTwo && model.isSelectedUnitLocked)
    }

    // MARK: The match dialog's data

    @Test func unitMatchContextSeedsMatchedTitleWhenSplit_AltTitleWhenDiffers_ElseAnchorTitleN() async throws {
        // Not split, the unit's files carry their own alternate title ("Sky Tale 2") that unit 1's ("Sky Tale") lacks.
        let r = try await UnitSurfaceRig.make()
        defer { r.finish() }
        try r.seedF1()
        let model = try await r.page(anchorKey)
        model.select(season: .numbered(2))
        let alt = try #require(model.unitMatchContext())
        #expect(alt.scope == seasonTwo && alt.season == 2 && alt.folderName == "第二季" && alt.fileCount == 13)
        #expect(alt.initialQuery == "Sky Tale 2", "the unit's alternate title differs from unit 1's")
        #expect(alt.anchorCandidate?.kind == .series)

        // Split with a stored matched title: that title wins, on the predecessor's related group and on the unit's own page.
        try r.decide()
        let split = try await r.page(anchorKey)
        split.select(season: .related(key: unitKey))
        let related = try #require(split.unitMatchContext())
        #expect(related.initialQuery == "晴空物语2" && related.folderName == "第二季" && related.fileCount == 13 && related.season == 2)
        let unitPage = try await r.page(unitKey)
        let own = try #require(unitPage.unitMatchContext())
        #expect(own.initialQuery == "晴空物语2" && own.scope == seasonTwo && own.fileCount == 13 && own.folderName == "第二季")

        // No alternate title that differs: "<anchor title> <N>".
        let plain = try await UnitSurfaceRig.make()
        defer { plain.finish() }
        for n in 1...3 { try plain.addFile("Mist Harbor (2012)/第一季/Mist Harbor - 0\(n).mkv", played: n == 1) }
        for n in 1...3 { try plain.addFile("Mist Harbor (2012)/第二季/Mist Harbor - 0\(n).mkv", played: n == 1) }
        let key = try #require(plain.titles().allTitles.first?.key)
        let mist = try await plain.page(key)
        mist.select(season: .numbered(2))
        #expect(mist.local.hasMultipleUnits)
        let seeded = try #require(mist.unitMatchContext())
        #expect(seeded.initialQuery == "\(mist.local.displayTitle) 2" && seeded.fileCount == 3 && seeded.folderName == "第二季")
    }

    @Test func anchorCandidateAlwaysPresentEvenWhenKRowPendingRescope() async throws {
        let r = try await UnitSurfaceRig.make()
        defer { r.finish() }
        // F2: the one locked row of the shared key names the second work; both folders identified.
        for (path, season, alt) in [(r.s1(1), 1, "Sky Tale"), (r.s2(1), 2, "Sky Tale 2")] {
            let id = try r.addFile(path, played: true)
            var record = MediaIdentityRecord(mediaID: id, parsed: MediaTitleParser.parse(url: r.root.appendingPathComponent(path)))
            record.season = season
            record.alternateTitle = alt
            record.seriesKey = anchorKey
            try r.store.saveIdentity(record)
        }
        try r.storePoster(key: anchorKey, id: "200", title: "晴空物语2", year: 2013, locked: true, legacyLock: true)
        #expect(r.store.migrate070Scopes(persistHistory: true).map(\.unitKey) == [unitKey])
        #expect(r.store.record(forKey: anchorKey)?.isPendingRescope == true, "K's row is hidden until K re-resolves")
        #expect(r.store.onlineMatch(forKey: anchorKey, kind: "series") == nil)

        let model = try await r.page(anchorKey)
        // The migration wrote a locked split: season 2 is the predecessor's related group now.
        model.select(season: .related(key: unitKey))
        #expect(model.selectedUnitScope == seasonTwo && model.isSelectedUnitLocked)
        let context = try #require(model.unitMatchContext(), "the dialog's seed exists")
        let anchor = try #require(context.anchorCandidate, "the anchor's own entry is always in the list")
        #expect(anchor.kind == .series && anchor.title == model.local.displayTitle && anchor.year == 2009)
        #expect(anchor.providerID.isEmpty, "no answer for the anchor is known yet, and the pending row's id (the unit's entry) is not used")
        #expect(anchor.providerID != "200")

        // Once K has a row again the candidate carries its id, title, year and the local poster file.
        try r.storePoster(key: anchorKey, id: "100", title: "晴空物语", year: 2009)
        let known = r.home.anchorCandidate(for: seasonTwo)
        #expect(known.providerID == "100" && known.service == .tmdb && known.title == "晴空物语" && known.year == 2009)
        #expect(known.posterURL.isFileURL && FileManager.default.fileExists(atPath: known.posterURL.path))
    }

    @Test func chooseAnchorCandidateFromUnitPageWritesLockedMergeAndReturnsNavigation() async throws {
        let r = try await UnitSurfaceRig.make()
        defer { r.finish() }
        try r.seedF1()
        try r.decide()
        try r.storePoster(key: unitKey, id: "200", title: "晴空物语2", year: 2013, locked: true)
        let unitPage = try await r.page(unitKey)
        let context = try #require(unitPage.unitMatchContext())
        let anchor = try #require(context.anchorCandidate)
        #expect(!anchor.title.isEmpty && anchor.kind == .series)

        // The anchor row is picked on the unit's own page: no id is needed, the flag says it.
        let outcome = await unitPage.matchSelectedUnit(anchor, isAnchorCandidate: true)
        #expect(outcome == .success(.mergedIntoAnchor(anchorKey: anchorKey, season: 2)))
        let decision = try #require(r.store.unitDecision(anchorKey: anchorKey, season: 2))
        #expect(decision.decision == .merge && decision.userLocked && decision.providerID == nil)
        #expect(r.store.record(forKey: unitKey) == nil, "the unit's own lock is gone")

        // The anchor's page shows season 2 again, where the view selects it.
        let anchorPage = try await r.page(anchorKey)
        #expect(anchorPage.seasonID(forFolderSeason: 2) == .numbered(2))
        #expect(anchorPage.local.relatedSeries.isEmpty && anchorPage.local.seasons.map(\.id).contains(.numbered(2)))
        #expect(r.titles().allTitles.contains { $0.key == unitKey } == false, "the unit has no tile of its own after a merge")
    }

    @Test func chooseOnTheServiceMergesWhenTheIdEqualsTheAnchorsAndSplitsOtherwise() async throws {
        let r = try await UnitSurfaceRig.make(online: true)
        defer { r.finish() }
        try r.seedF1()
        try r.storePoster(key: anchorKey, id: "100", title: "晴空物语", year: 2009)
        // The anchor's own id, though not flagged: a merge.
        let merged = await r.home.choose(r.candidate("100", "晴空物语", year: 2009), forUnit: seasonTwo)
        #expect(merged == .success(.mergedIntoAnchor(anchorKey: anchorKey, season: 2)))
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.decision == .merge)
        // Another entry: a locked split with its own row; the anchor stays as it was.
        let split = await r.home.choose(r.candidate("9002", "晴空物语2", year: 2013), forUnit: seasonTwo)
        #expect(split == .success(.split(unitKey: unitKey)))
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.decision == .split)
        #expect(r.store.record(forKey: unitKey)?.providerID == "9002" && r.store.record(forKey: anchorKey)?.providerID == "100")
        // Restore: both are deleted, the result is a navigation hint.
        let restored = await r.home.restoreAutomaticUnit(seasonTwo)
        #expect(restored == .success(.mergedIntoAnchor(anchorKey: anchorKey, season: 2)))
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2) == nil && r.store.record(forKey: unitKey) == nil)
    }

    @Test func withHistoryOffTheUnitActionsWriteNothing() async throws {
        let r = try await UnitSurfaceRig.make(online: true, history: false)
        defer { r.finish() }
        try r.seedF1()
        let merged = await r.home.choose(r.candidate("9002", "晴空物语2", year: 2013), forUnit: seasonTwo, isAnchorCandidate: true)
        #expect(merged == .failure(.historyOff))
        let split = await r.home.choose(r.candidate("9002", "晴空物语2", year: 2013), forUnit: seasonTwo)
        #expect(split == .failure(.historyOff))
        #expect(r.store.unitDecisionCount == 0 && r.store.record(forKey: unitKey) == nil)
    }

    // MARK: Home

    @Test func homeTileIsUserLockedForHandMatchNotOnlyUserImage() async throws {
        let r = try await UnitSurfaceRig.make()
        defer { r.finish() }
        try r.addFile("Kingdom Chronicle (2010)/Kingdom Chronicle S01E01.mkv", played: true, identity: true)
        try r.addFile("Harbor Echo (2014)/Harbor Echo S01E01.mkv", played: true, identity: true)
        try r.addFile("灯塔的约定 (2016)/灯塔的约定 S01E01.mkv", played: true, identity: true)
        try r.addFile("归航 (2018)/归航 S01E01.mkv", played: true, identity: true)
        let keys = Dictionary(uniqueKeysWithValues: r.titles().allTitles.map { ($0.displayTitle, $0.key) })
        #expect(keys.count == 4)
        let kingdom = try #require(keys["Kingdom Chronicle"])
        let harbor = try #require(keys["Harbor Echo"])
        let lighthouse = try #require(keys["灯塔的约定"])
        let homeward = try #require(keys["归航"])

        // Hand match: a locked online row.
        try r.storePoster(key: kingdom, id: "300", title: "Kingdom Chronicle", year: 2010, locked: true)
        // User image: a locked row from a chosen file.
        let image = r.root.appendingPathComponent("mine.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 3).write(to: image)
        _ = try r.store.setUserImage(try ArtworkImageNormalizer.normalize(fileAt: image), key: harbor)
        // Automatic online row: not locked.
        try r.storePoster(key: lighthouse, id: "301", title: "灯塔的约定", year: 2016)
        // No row at all.
        let titles = r.titles().allTitles
        func locked(_ key: String) -> Bool? { titles.first { $0.key == key }?.isUserLocked }
        #expect(locked(kingdom) == true, "a hand match is locked, not only a user image")
        #expect(locked(harbor) == true)
        #expect(locked(lighthouse) == false)
        #expect(locked(homeward) == false)

        // A split unit is locked by its locked decision alone, or by its locked row.
        try r.seedF1()
        try r.decide(locked: true)
        #expect(try r.title(unitKey).isUserLocked)
        try r.store.removeUnitDecision(anchorKey: anchorKey, season: 2)
        try r.decide(locked: false)
        #expect(try r.title(unitKey).isUserLocked == false)
        try r.storePoster(key: unitKey, id: "200", title: "晴空物语2", year: 2013, locked: true)
        #expect(try r.title(unitKey).isUserLocked)
    }

    // MARK: R4, T2, S2

    private final class ThreadSafeCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    @Test func repeatedUnitSurfaceReadsPerformZeroAdditionalMediaTitleParserCalls() async throws {
        let r = try await UnitSurfaceRig.make()
        defer { r.finish() }
        try r.seedF1()
        let model = try await r.page(anchorKey)
        model.select(season: .numbered(2))

        let rootPrefix = r.root.standardizedFileURL.path
        let repeatedParses = ThreadSafeCounter()
        TitleDetailLocal.withUnitParseObserverForTesting({ url in
            if url.standardizedFileURL.path.hasPrefix(rootPrefix) { repeatedParses.increment() }
        }) {
            for _ in 0..<25 {
                #expect(model.local.unitSeasons == [1, 2])
                #expect(model.local.hasMultipleUnits)
                #expect(model.local.folderSeasonFiles(season: 2).count == 13)
                #expect(model.selectedUnitScope == seasonTwo)
                #expect(!model.isSelectedUnitLocked)
            }
            // Main-actor `replacing(...)` over the same file URLs also reuses cached folder-season facts without re-parsing.
            let rebuilt = model.local.replacing(files: model.local.files, fileExists: { _ in true })
            #expect(rebuilt.unitSeasons == [1, 2] && rebuilt.hasMultipleUnits && rebuilt.folderSeasonFiles(season: 2).count == 13)
        }
        #expect(repeatedParses.value == 0, "repeated reads of unit surface properties must perform zero additional unit-season cache parses")

        // Positive control: constructing a brand-new TitleDetailLocal parses each season>=2 file URL once into the unit-season cache.
        let initParses = ThreadSafeCounter()
        TitleDetailLocal.withUnitParseObserverForTesting({ url in
            if url.standardizedFileURL.path.hasPrefix(rootPrefix) { initParses.increment() }
        }) {
            let fresh = TitleDetailLocal(titleKey: anchorKey, displayTitle: "晴空物语", year: 2009, kind: .series,
                                         files: model.local.files, fileExists: { _ in true })
            #expect(fresh.unitSeasons == [1, 2] && fresh.hasMultipleUnits && fresh.folderSeasonFiles(season: 2).count == 13)
        }
        #expect(initParses.value == 13, "fresh init parses each season>=2 file URL once into the unit-season cache")
    }

    @Test func unitActionsAndMigrationInvalidatePublishedPostersAndDetailCache() async throws {
        let root = try ArtworkTestSupport.scratchFolder("unit-invalidation")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let listCalls = ThreadSafeCounter()
        let discoverer = TitleDetailFolderDiscoverer(listLocalFolder: { folder in
            listCalls.increment()
            return TitleDetailFolderDiscoverer.defaultListLocalFolder(folder)
        }, cacheLifetime: 60)
        let transport = FakeArtworkTransport(FakeArtworkTransport.Router())
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let online = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"))
        preferences.value.persistHistory = true
        preferences.value.onlinePosterMatching = true
        let home = FlayerHomeService(library: library, preferences: preferences, online: online,
                                     builder: HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }),
                                     discoverer: discoverer, isPassive: false)
        defer {
            home.model.reader.close()
            store.close()
            library.close()
            try? FileManager.default.removeItem(at: root)
        }
        home.applyPreferences()
        await home.settled()

        let rig = UnitSurfaceRig(root: root, library: library, store: store, preferences: preferences, home: home, transport: transport)
        try rig.seedF1()
        try rig.decide()
        try rig.storePoster(key: anchorKey, id: "100", title: "晴空物语", year: 2009)
        try rig.storePoster(key: unitKey, id: "200", title: "晴空物语2", year: 2013)

        let anchorTitle = try rig.title(anchorKey)
        let unitTitle = try rig.title(unitKey)

        func publishBoth() async throws {
            for target in [anchorTitle, unitTitle] {
                let collector = UpdateCollector(home.posters, target, width: 200)
                try #require(await wait { !collector.updates.isEmpty })
                await collector.finish()
            }
            try #require(await wait { home.posters.isIdle })
            await home.posters.waitForAutoSplits()
            #expect(home.posters.publishedFile(for: anchorTitle) != nil)
            #expect(home.posters.publishedFile(for: unitTitle) != nil)
        }

        func warmDiscoveryCache() async -> Int {
            _ = await home.titleDetail.localDetailsWithDiscovery(for: anchorTitle)
            await home.titleDetail.waitForAutoSplits()
            let afterWarm = listCalls.value
            #expect(afterWarm > 0, "first discovery must list folders")
            _ = await home.titleDetail.localDetailsWithDiscovery(for: anchorTitle)
            await home.titleDetail.waitForAutoSplits()
            #expect(listCalls.value == afterWarm, "discovery cache must be warm before invalidation")
            return afterWarm
        }

        func assertBothInvalidated(decisionsBefore: (Int, Int), listCallsBefore: Int) async {
            #expect((home.posters.decisions[anchorKey] ?? 0) > decisionsBefore.0)
            #expect((home.posters.decisions[unitKey] ?? 0) > decisionsBefore.1)
            #expect(home.posters.publishedFile(for: anchorTitle) == nil)
            #expect(home.posters.publishedFile(for: unitTitle) == nil)
            _ = await home.titleDetail.localDetailsWithDiscovery(for: anchorTitle)
            await home.titleDetail.waitForAutoSplits()
            #expect(listCalls.value > listCallsBefore, "detail discovery cache must be cleared after invalidation")
        }

        // 1. choose(forUnit:)
        try await publishBoth()
        var warmCalls = await warmDiscoveryCache()
        var decBefore = (home.posters.decisions[anchorKey] ?? 0, home.posters.decisions[unitKey] ?? 0)
        #expect(await home.choose(rig.candidate("9002", "晴空物语2", year: 2013), forUnit: seasonTwo) == .success(.split(unitKey: unitKey)))
        await assertBothInvalidated(decisionsBefore: decBefore, listCallsBefore: warmCalls)

        // 2. restoreAutomaticUnit
        try await publishBoth()
        warmCalls = await warmDiscoveryCache()
        decBefore = (home.posters.decisions[anchorKey] ?? 0, home.posters.decisions[unitKey] ?? 0)
        #expect(await home.restoreAutomaticUnit(seasonTwo) == .success(.mergedIntoAnchor(anchorKey: anchorKey, season: 2)))
        await assertBothInvalidated(decisionsBefore: decBefore, listCallsBefore: warmCalls)

        // 3. mergeUnitIntoAnchor
        #expect(await home.choose(rig.candidate("9002", "晴空物语2", year: 2013), forUnit: seasonTwo) == .success(.split(unitKey: unitKey)))
        try await publishBoth()
        warmCalls = await warmDiscoveryCache()
        decBefore = (home.posters.decisions[anchorKey] ?? 0, home.posters.decisions[unitKey] ?? 0)
        #expect(await home.mergeUnitIntoAnchor(seasonTwo) == .success(.mergedIntoAnchor(anchorKey: anchorKey, season: 2)))
        await assertBothInvalidated(decisionsBefore: decBefore, listCallsBefore: warmCalls)

        // 4. Migration (`FlayerHomeService.start()` -> `migrate070Scopes` -> `invalidate(afterRescoping:)`)
        let migRoot = try ArtworkTestSupport.scratchFolder("unit-invalidation-mig")
        let migLibrary = MediaLibrary(databaseURL: migRoot.appendingPathComponent("library.sqlite"))
        let migStore = try #require(migLibrary.artworkStore)
        let migListCalls = ThreadSafeCounter()
        let migDiscoverer = TitleDetailFolderDiscoverer(listLocalFolder: { folder in
            migListCalls.increment()
            return TitleDetailFolderDiscoverer.defaultListLocalFolder(folder)
        }, cacheLifetime: 60)
        let migPrefs = FlayerPreferencesStore(fileURL: migRoot.appendingPathComponent("prefs.json"))
        migPrefs.value.persistHistory = true
        migPrefs.value.onlinePosterMatching = false
        let migHome = FlayerHomeService(library: migLibrary, preferences: migPrefs, online: nil,
                                        builder: HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }),
                                        discoverer: migDiscoverer, isPassive: false)
        defer {
            migHome.model.reader.close()
            migStore.close()
            migLibrary.close()
            try? FileManager.default.removeItem(at: migRoot)
        }
        let migRig = UnitSurfaceRig(root: migRoot, library: migLibrary, store: migStore, preferences: migPrefs,
                                    home: migHome, transport: FakeArtworkTransport())
        for (path, season, alt) in [(migRig.s1(1), 1, "Sky Tale"), (migRig.s2(1), 2, "Sky Tale 2")] {
            let id = try migRig.addFile(path, played: true)
            var record = MediaIdentityRecord(mediaID: id, parsed: MediaTitleParser.parse(url: migRoot.appendingPathComponent(path)))
            record.season = season
            record.alternateTitle = alt
            record.seriesKey = anchorKey
            try migStore.saveIdentity(record)
        }
        try migRig.storePoster(key: anchorKey, id: "200", title: "晴空物语2", year: 2013, locked: true, legacyLock: true)
        let migAnchor = try migRig.title(anchorKey)
        let migCollector = UpdateCollector(migHome.posters, migAnchor, width: 200)
        try #require(await wait { !migCollector.updates.isEmpty })
        await migCollector.finish()
        try #require(await wait { migHome.posters.isIdle })
        #expect(migHome.posters.publishedFile(for: migAnchor) != nil)
        _ = await migHome.titleDetail.localDetailsWithDiscovery(for: migAnchor)
        let migWarmCalls = migListCalls.value
        #expect(migWarmCalls > 0)
        _ = await migHome.titleDetail.localDetailsWithDiscovery(for: migAnchor)
        #expect(migListCalls.value == migWarmCalls)
        let migDecBefore = (migHome.posters.decisions[anchorKey] ?? 0, migHome.posters.decisions[unitKey] ?? 0)

        migHome.start()
        await migHome.settled()
        #expect((migHome.posters.decisions[anchorKey] ?? 0) > migDecBefore.0)
        #expect((migHome.posters.decisions[unitKey] ?? 0) > migDecBefore.1)
        #expect(migHome.posters.publishedFile(for: migAnchor) == nil)
        _ = await migHome.titleDetail.localDetailsWithDiscovery(for: migAnchor)
        #expect(migListCalls.value > migWarmCalls, "migration must invalidate detail discovery cache")
        await home.posters.waitForAutoSplits()
        await home.titleDetail.waitForAutoSplits()
    }

    @Test func mergeBackFromUnitPageByOrdinaryCandidateWhenAnchorPendingAndCacheGone() async throws {
        let r = try await UnitSurfaceRig.make(online: true)
        defer { r.finish() }
        // F2: legacy lock on K pointing to 晴空物语2 (2013); migrate so K is pending rescope and online_match_cache is empty.
        for (path, season, alt) in [(r.s1(1), 1, "Sky Tale"), (r.s2(1), 2, "Sky Tale 2")] {
            let id = try r.addFile(path, played: true)
            var record = MediaIdentityRecord(mediaID: id, parsed: MediaTitleParser.parse(url: r.root.appendingPathComponent(path)))
            record.season = season
            record.alternateTitle = alt
            record.seriesKey = anchorKey
            try r.store.saveIdentity(record)
        }
        try r.storePoster(key: anchorKey, id: "200", title: "晴空物语2", year: 2013, locked: true, legacyLock: true)
        #expect(r.store.migrate070Scopes(persistHistory: true).map(\.unitKey) == [unitKey])
        #expect(r.store.record(forKey: anchorKey)?.isPendingRescope == true)
        #expect(r.store.onlineMatch(forKey: anchorKey, kind: "series") == nil)

        // Pick an ordinary search candidate matching K's normalized title & year (isAnchorCandidate == false).
        let unitPage = try await r.page(unitKey)
        let ordinaryAnchor = r.candidate("100", "晴空物语", year: 2009)
        let outcome = await unitPage.matchSelectedUnit(ordinaryAnchor)
        #expect(outcome == .success(.mergedIntoAnchor(anchorKey: anchorKey, season: 2)))
        let decision = try #require(r.store.unitDecision(anchorKey: anchorKey, season: 2))
        #expect(decision.decision == .merge && decision.userLocked && decision.providerID == nil)
        #expect(r.store.record(forKey: unitKey) == nil)

        // Control: picking a different show still splits rather than merging.
        let other = await r.home.choose(r.candidate("999", "雾港的回声", year: 2015), forUnit: seasonTwo)
        #expect(other == .success(.split(unitKey: unitKey)))
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.providerID == "999")
    }
}
