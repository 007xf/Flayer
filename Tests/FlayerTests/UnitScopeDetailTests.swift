import Foundation
import Testing
@testable import Flayer

private let anchorKey = "晴空物语|2009"
private let unitKey = "晴空物语|2009#s2"
private let seasonTwo = SeriesUnitScope(anchorKey: anchorKey, season: 2)!

/// The detail pages after a split season folder (070 decision 1): the predecessor stops listing the folder as a season and offers it as
/// a related group, the unit's own page reads exactly that folder as season 1 (unplayed files included, never walking up), and every
/// rebuild of the page keeps the unit data. The library is a real SQLite file and the folders are real files in a scratch folder.
@MainActor
@Suite("Detail pages: a split season folder", .serialized)
struct UnitScopeDetailTests {
    private struct Rig {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
    }

    private func rig() throws -> Rig {
        let root = try ArtworkTestSupport.scratchFolder("unit-detail")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        return Rig(root: root, library: library, store: store)
    }

    private func finish(_ r: Rig) {
        r.store.close()
        r.library.close()
        try? FileManager.default.removeItem(at: r.root)
    }

    private static let f1Root = "动漫/（2009）晴空物语"

    @discardableResult
    private func addFile(_ r: Rig, _ relative: String, played: Bool, identity: Bool = false) throws -> Int64 {
        let url = r.root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: url)
        let database = try #require(r.library.database)
        let stamp = HomeFixtures.epoch.timeIntervalSince1970
        try database.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, date_modified, last_played, play_count, duration, resume_position, watched)
            VALUES (?, ?, 'file', 'mkv', 1, ?, ?, ?, ?, 1440, 0, 0)
            """, [.text(url.standardizedFileURL.path), .text((url.lastPathComponent as NSString).deletingPathExtension), .real(stamp), .real(stamp),
                  played ? .real(stamp) : .null, .integer(played ? 1 : 0)])
        let id = database.lastInsertRowID
        if identity {
            try r.store.saveIdentity(MediaIdentityRecord(mediaID: id, parsed: MediaTitleParser.parse(url: url)))
        }
        return id
    }

    private func s1(_ n: Int) -> String { "\(Self.f1Root)/第一季/" + String(format: "Sky Tale S1 [%02d][Ma10p_2160p][x265_flac_ass].mkv", n) }
    private func s2(_ n: Int) -> String { "\(Self.f1Root)/第二季/" + String(format: "Sky Tale 2 [%02d][Ma10p_2160p][x265_flac_ass].mkv", n) }

    /// F1: `第一季` holds 26 files, `第二季` holds 13; only the first file of each folder was ever played.
    private func seedF1(_ r: Rig, season1: ClosedRange<Int> = 1...26, season2: ClosedRange<Int> = 1...13, identity: Bool = false) throws {
        for n in season1 { try addFile(r, s1(n), played: n == season1.lowerBound, identity: identity && n == season1.lowerBound) }
        for n in season2 { try addFile(r, s2(n), played: n == season2.lowerBound, identity: identity && n == season2.lowerBound) }
    }

    private func decide(_ r: Rig, locked: Bool = false) throws {
        try r.store.saveUnitDecision(SeriesUnitDecision(
            anchorKey: anchorKey, season: 2, decision: .split, provider: "tmdb", providerID: "200", media: .tv,
            matchedTitle: "晴空物语2", matchedYear: 2013, userLocked: locked, decidedAt: Date(timeIntervalSince1970: 1_800_000_000)
        ), persistHistory: true)
    }

    private func storeUnitPoster(_ r: Rig) throws {
        let artwork = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 6))
        try r.store.store(artwork, key: unitKey, source: .online, provider: "tmdb", providerID: "200",
                          contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "晴空物语2", matchedYear: 2013)
    }

    private func titles(_ r: Rig) -> HomeModel {
        HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
            .build(rows: HomeLibraryReader(databaseURL: r.library.databaseURL).rows())
    }

    private func service(_ r: Rig, listLocalFolder: (@Sendable (URL) -> [TitleDetailFolderDiscoverer.DiscoveredEntry]?)? = nil,
                         history: Bool = true) -> FlayerTitleDetailService {
        let discoverer = listLocalFolder.map { TitleDetailFolderDiscoverer(listLocalFolder: $0, cacheLifetime: 0) }
            ?? TitleDetailFolderDiscoverer(cacheLifetime: 0)
        return FlayerTitleDetailService(
            reader: .init(databaseURL: r.library.databaseURL, fileExists: { _ in true }),
            discoverer: discoverer, store: r.store,
            posters: FlayerPosterStore(artworkStore: r.store, resolver: nil, isPassive: true), online: nil,
            allowsMatching: { false }, recordsHistory: { history }, isPassive: false)
    }

    private func updates(_ service: FlayerTitleDetailService, _ title: HomeTitle) async -> [TitleDetailLocal] {
        var result: [TitleDetailLocal] = []
        for await update in service.localDetailsUpdates(for: title) { result.append(update) }
        return result
    }

    private func isUnderSeasonTwo(_ file: TitleDetailFile) -> Bool { file.url.deletingLastPathComponent().lastPathComponent == "第二季" }

    // MARK: The predecessor's page

    @Test func predecessorPageExcludesSplitSeasonAfterDiscovery() async throws {
        let r = try rig()
        defer { finish(r) }
        try seedF1(r)
        try decide(r)
        try storeUnitPoster(r)
        let title = try #require(titles(r).allTitles.first { $0.key == anchorKey })
        let all = await updates(service(r), title)
        let initial = try #require(all.first)
        let merged = try #require(all.last)
        #expect(all.count == 2)

        // Before discovery the wall already filed the played file under the unit's key, so the database read of the predecessor
        // holds only season 1 and no `第二季` season.
        #expect(initial.seasons.map(\.id) == [.numbered(1)])
        #expect(!initial.files.contains(where: isUnderSeasonTwo))

        // After discovery the unplayed files join the group, the season list still has only season 1.
        #expect(merged.seasons.map(\.id) == [.numbered(1), .related(key: unitKey)], "第二季 is not listed as a season")
        #expect(!merged.seasons.contains { $0.id == .numbered(2) })
        let group = try #require(merged.relatedSeries.first)
        #expect(merged.relatedSeries.count == 1 && group.splitUnitScope == seasonTwo && group.isSplitUnit)
        #expect(group.key == unitKey && group.compositeKey == unitKey)
        #expect(group.displayTitle(parentTitle: merged.displayTitle) == "晴空物语2" && group.matchedYear == 2013)
        #expect(group.tmdbSeriesID == "200" && group.canFetchTMDBTVData, "its header is fetched by the unit's own TMDB id")
        #expect(group.episodes.count == 13 && group.episodes.allSatisfy { $0.season == 1 })
        #expect(group.episodes.compactMap(\.episode).sorted() == Array(1...13), "episode numbers are unchanged")
        #expect(group.posterFile != nil, "the unit's own poster")
        #expect(group.folderURL?.lastPathComponent == "第二季")
        #expect(merged.relatedGroup(forSplitSeason: 2)?.key == unitKey)
        #expect(merged.unitDecisionsBySeason[2]?.isSplit == true)
    }

    @Test func predecessorEpisodeCountExcludesUnit() async throws {
        let r = try rig()
        defer { finish(r) }
        try seedF1(r)
        try decide(r)
        let title = try #require(titles(r).allTitles.first { $0.key == anchorKey })
        let merged = try #require(await updates(service(r), title).last)
        #expect(merged.files.count == 26)
        #expect(merged.seasons.first { $0.id == .numbered(1) }?.episodes.count == 26)
        #expect(!merged.files.contains(where: isUnderSeasonTwo))
        #expect(merged.files.allSatisfy { $0.season == 1 })
    }

    @Test func withoutADecisionThePredecessorStillListsSeasonTwoAsToday() async throws {
        let r = try rig()
        defer { finish(r) }
        try seedF1(r)
        let title = try #require(titles(r).allTitles.first { $0.key == anchorKey })
        let merged = try #require(await updates(service(r), title).last)
        #expect(merged.relatedSeries.isEmpty && merged.unitDecisionsBySeason.isEmpty && !merged.isUserLocked)
        #expect(merged.seasons.map(\.id) == [.numbered(1), .numbered(2)])
        #expect(merged.files.count == 39)
    }

    @Test func aMergeDecisionKeepsSeasonTwoInThePredecessor() async throws {
        let r = try rig()
        defer { finish(r) }
        try seedF1(r)
        try r.store.saveUnitDecision(SeriesUnitDecision(anchorKey: anchorKey, season: 2, decision: .merge, userLocked: true), persistHistory: true)
        let title = try #require(titles(r).allTitles.first { $0.key == anchorKey })
        let merged = try #require(await updates(service(r), title).last)
        #expect(merged.relatedSeries.isEmpty)
        #expect(merged.seasons.map(\.id) == [.numbered(1), .numbered(2)])
        #expect(merged.unitDecisionsBySeason[2]?.isMerge == true)
    }

    @Test func historyOffStillExcludesTheSplitSeasonFromTheDatabaseRead() async throws {
        let r = try rig()
        defer { finish(r) }
        try seedF1(r)
        try decide(r)
        let title = try #require(titles(r).allTitles.first { $0.key == anchorKey })
        // History off: discovery is skipped, the decision (already stored) is still read.
        let all = await updates(service(r, history: false), title)
        #expect(all.count == 1, "no discovery pass")
        let only = try #require(all.first)
        #expect(only.seasons.map(\.id) == [.numbered(1)] && !only.files.contains(where: isUnderSeasonTwo))
        let unitTitle = try #require(titles(r).allTitles.first { $0.key == unitKey })
        let unit = try #require(await updates(service(r, history: false), unitTitle).last)
        #expect(unit.files.count == 1 && unit.files.allSatisfy { $0.season == 1 && isUnderSeasonTwo($0) }, "no discovery: only the library's played row, as season 1")
    }

    // MARK: The unit's own page

    @Test func unitPageReadsExactlyItsFolderAsSeason1IncludingUnplayed() async throws {
        let r = try rig()
        defer { finish(r) }
        try seedF1(r)
        try decide(r)
        let unitTitle = try #require(titles(r).allTitles.first { $0.key == unitKey })
        #expect(unitTitle.items.count == 1, "the wall knows only the played file")
        let all = await updates(service(r), unitTitle)
        let initial = try #require(all.first)
        let page = try #require(all.last)
        // The database read alone holds the wall's played file; discovery adds the rest of the folder.
        #expect(initial.files.count == 1 && initial.files.allSatisfy { $0.season == 1 })
        #expect(page.files.count == 13)
        #expect(page.files.allSatisfy(isUnderSeasonTwo) && !page.files.contains { $0.url.path.contains("第一季") })
        #expect(page.files.allSatisfy { $0.season == 1 })
        #expect(page.files.compactMap(\.episode).sorted() == Array(1...13))
        #expect(page.seasons.map(\.id) == [.numbered(1)] && page.relatedSeries.isEmpty)
        #expect(page.splitUnitScope == seasonTwo && page.titleKey == unitKey && page.kind == .series)
        #expect(page.displayTitle == "晴空物语2" && page.year == 2013)
        #expect(page.unitDecisionsBySeason.keys.sorted() == [2] && !page.isUserLocked)
    }

    @Test func unitPageNeverWalksUp() async throws {
        let r = try rig()
        defer { finish(r) }
        try seedF1(r)
        try decide(r)
        // A file of the unit's folder that no library row knows, a stranger in it and a file of the sibling folder.
        let folder = r.root.appendingPathComponent("\(Self.f1Root)/第二季", isDirectory: true)
        try Data([1]).write(to: folder.appendingPathComponent("Sky Tale 2 [14][Ma10p_2160p][x265_flac_ass].mkv"))
        try Data([1]).write(to: folder.appendingPathComponent("Harbor Echo S01E01.mkv"))
        final class Listed: @unchecked Sendable {
            let lock = NSLock()
            var folders: [String] = []
        }
        let listed = Listed()
        let svc = service(r, listLocalFolder: { folder in
            listed.lock.withLock { listed.folders.append(folder.standardizedFileURL.path) }
            return TitleDetailFolderDiscoverer.defaultListLocalFolder(folder)
        })
        let unitTitle = try #require(titles(r).allTitles.first { $0.key == unitKey })
        let page = try #require(await updates(svc, unitTitle).last)
        #expect(page.files.count == 14, "13 library rows and the file only the folder listing knew")
        #expect(!page.files.contains { $0.url.lastPathComponent.hasPrefix("Harbor Echo") })
        #expect(page.files.allSatisfy(isUnderSeasonTwo))
        let names = listed.lock.withLock { listed.folders }.map { ($0 as NSString).lastPathComponent }
        #expect(names == ["第二季"], "only the unit's own folder is listed: never the series root and never 第一季")
    }

    @Test func explicitS2FileInSplitFolderFollowsUnit() async throws {
        let r = try rig()
        defer { finish(r) }
        try seedF1(r)
        // A file of 第二季 whose name says S02E14: the decision is per (K, N), so it belongs to the unit like its folder mates.
        let id = try addFile(r, "\(Self.f1Root)/第二季/Sky Tale S02E14 [Ma10p_2160p][x265_flac_ass].mkv", played: false)
        try decide(r)
        let anchor = try #require(titles(r).allTitles.first { $0.key == anchorKey })
        let predecessor = try #require(await updates(service(r), anchor).last)
        #expect(!predecessor.files.contains { $0.url.lastPathComponent.contains("S02E14") })
        #expect(predecessor.relatedGroup(forSplitSeason: 2)?.episodes.contains { $0.url.lastPathComponent.contains("S02E14") } == true)
        let unitTitle = try #require(titles(r).allTitles.first { $0.key == unitKey })
        let unit = try #require(await updates(service(r), unitTitle).last)
        _ = id
        let file = try #require(unit.files.first { $0.url.lastPathComponent.contains("S02E14") })
        #expect(file.season == 1 && file.episode == 14 && unit.files.count == 14)
    }

    @Test func openStandaloneRouteKeyReadsUnit() async throws {
        let r = try rig()
        defer { finish(r) }
        try seedF1(r)
        try decide(r)
        let anchor = try #require(titles(r).allTitles.first { $0.key == anchorKey })
        let page = try #require(await updates(service(r), anchor).last)
        let group = try #require(page.relatedGroup(for: unitKey))
        // The route of 打开单独页面: a title built from the related group, its key the group's composite key.
        let items: [HomeItem] = group.episodes.map { ep in
            HomeItem(id: ep.id, url: ep.url, title: ep.title, season: ep.season, episode: ep.episode, duration: ep.duration,
                     resumePosition: ep.resumePosition, watched: ep.watched, lastPlayed: ep.lastPlayed ?? .distantPast)
        }
        let resume = items.first(where: \.isResumable) ?? items.first(where: { !$0.watched }) ?? items[0]
        let standalone = HomeTitle(
            key: group.compositeKey, memberKeys: [group.compositeKey], displayTitle: group.displayTitle(parentTitle: page.displayTitle),
            kind: .series, guess: .series, year: group.matchedYear, items: items, resumeItem: resume,
            lastPlayed: items.map(\.lastPlayed).max() ?? .distantPast, progress: 0, isFinished: false, isUnfinished: false,
            remainingSeconds: nil, caption: .episodeCount(items.count), canReveal: true)
        #expect(standalone.key == unitKey)
        let read = try #require(await updates(service(r), standalone).last)
        #expect(read.splitUnitScope == seasonTwo && read.files.count == 13 && read.files.allSatisfy { $0.season == 1 })
        #expect(read.seasons.map(\.id) == [.numbered(1)])
        let direct = TitleDetailLocalReader(databaseURL: r.library.databaseURL, fileExists: { _ in true })
            .readWithRawFiles(title: standalone, posterFile: nil)
        #expect(direct.splitUnitScope == seasonTwo && direct.local.files.count == 13, "the reader opens the key as a unit page")
    }

    // MARK: Rebuilds keep the unit data

    @Test func isUserLockedAndDecisionsSurviveMerging() async throws {
        let decision = SeriesUnitDecision(anchorKey: anchorKey, season: 2, decision: .split, provider: "tmdb", providerID: "200", media: .tv,
                                          matchedTitle: "晴空物语2", matchedYear: 2013, userLocked: true)
        let file = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/Volumes/Shelf/Sky Tale S1 [01].mkv"), title: "x", season: 1, episode: 1)
        let extra = TitleDetailFile(id: -2, url: URL(fileURLWithPath: "/Volumes/Shelf/Sky Tale S1 [02].mkv"), title: "y", season: 1, episode: 2)
        let predecessor = TitleDetailLocal(titleKey: anchorKey, displayTitle: "晴空物语", year: 2009, kind: .series, files: [file],
                                           isUserLocked: true, unitDecisionsBySeason: [2: decision], fileExists: { _ in true })
        let simple = FlayerTitleDetailService.merging(initial: predecessor, discovered: [extra], preferredFileID: 1, fileExists: { _ in true })
        #expect(simple.files.count == 2 && simple.isUserLocked && simple.unitDecisionsBySeason == [2: decision] && simple.splitUnitScope == nil)

        let unit = TitleDetailLocal(titleKey: unitKey, displayTitle: "晴空物语2", year: 2013, kind: .series, files: [file],
                                    isUserLocked: true, splitUnitScope: seasonTwo, unitDecisionsBySeason: [2: decision], fileExists: { _ in true })
        let full = FlayerTitleDetailService.merging(
            initial: unit, rawFiles: [file], rawFilms: [], discoveredEpisodes: [extra], discoveredFilms: [],
            placementsByPath: [:], seriesKeys: [unitKey], seriesTitles: ["晴空物语2"], preferredFileID: 1, fileExists: { _ in true })
        #expect(full.files.count == 2 && full.isUserLocked && full.splitUnitScope == seasonTwo && full.unitDecisionsBySeason == [2: decision])
        let replaced = unit.replacing(files: [file, extra], fileExists: { _ in true })
        #expect(replaced.isUserLocked && replaced.splitUnitScope == seasonTwo && replaced.unitDecisionsBySeason == [2: decision])
        #expect(replaced.titleKey == unitKey && replaced.year == 2013 && replaced.files.count == 2)
    }

    @Test func relatedSplitGroupSurvivesTitleDetailModelRecompute() async throws {
        let r = try rig()
        defer { finish(r) }
        try seedF1(r)
        try decide(r, locked: true)
        try storeUnitPoster(r)
        let preferences = FlayerPreferencesStore(fileURL: r.root.appendingPathComponent("prefs.json"))
        preferences.value.persistHistory = true
        preferences.value.onlinePosterMatching = false
        let home = FlayerHomeService(library: r.library, preferences: preferences, online: nil,
                                     builder: HomeModelBuilder(fileExists: { _ in true }),
                                     discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), isPassive: false)
        defer { home.model.reader.close() }
        let anchor = try #require(titles(r).allTitles.first { $0.key == anchorKey })
        let model = TitleDetailModel(title: anchor, home: home)
        await model.run()
        await model.localReloadTask?.value
        await model.unitResolutionTask?.value

        let group = try #require(model.local.relatedSeries.first { $0.splitUnitScope == seasonTwo })
        #expect(model.local.relatedSeries.count == 1 && group.episodes.count == 13)
        #expect(model.local.seasons.map(\.id) == [.numbered(1), .related(key: unitKey)])
        #expect(model.local.unitDecisionsBySeason[2]?.userLocked == true, "the decisions survive the recompute")
        #expect(model.local.files.count == 26)
        // The page can select the group, and a season that disappears falls back to a valid selection.
        model.selectedSeason = .related(key: unitKey)
        #expect(model.local.seasons.contains { $0.id == .related(key: unitKey) })
        #expect(group.canFetchTMDBTVData && group.tmdbSeriesID == "200")
    }

    @Test func aUnitsOwnPageKeepsItsLockAndScopeThroughTheModel() async throws {
        let r = try rig()
        defer { finish(r) }
        try seedF1(r)
        try decide(r, locked: true)
        let preferences = FlayerPreferencesStore(fileURL: r.root.appendingPathComponent("prefs.json"))
        preferences.value.persistHistory = true
        let home = FlayerHomeService(library: r.library, preferences: preferences, online: nil,
                                     builder: HomeModelBuilder(fileExists: { _ in true }),
                                     discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), isPassive: false)
        defer { home.model.reader.close() }
        let unitTitle = try #require(titles(r).allTitles.first { $0.key == unitKey })
        let model = TitleDetailModel(title: unitTitle, home: home)
        await model.run()
        await model.localReloadTask?.value
        #expect(model.local.splitUnitScope == seasonTwo && model.local.isUserLocked)
        #expect(model.local.unitDecisionsBySeason[2]?.isSplit == true)
        #expect(model.local.files.count == 13 && model.local.relatedSeries.isEmpty)
    }

    // MARK: Drive pages

    private static let driveBase = URL(string: "https://nas.example.invalid/")!

    private func driveEntry(_ folders: [String], _ name: String) -> NetworkShareEntry {
        var url = Self.driveBase
        for folder in folders { url = url.appendingPathComponent(folder, isDirectory: true) }
        return NetworkShareEntry(url: url.appendingPathComponent(name), name: name, kind: .media, size: 1_000_000, modified: nil)
    }

    private func driveInput(season: String, names: [String], decisions: [Int: SeriesUnitDecision]) -> DriveTitleDetailSource.Input {
        let folders = ["动漫", "（2009）晴空物语", season]
        let entries = names.map { driveEntry(folders, $0) }
        return DriveTitleDetailSource.Input(driveName: "NAS", folderNames: folders, entries: entries, clicked: entries[0],
                                            stableURL: { $0.kind == .media ? $0.url : nil }, watch: { _ in nil },
                                            unitDecisions: decisions)
    }

    private func driveDecision(locked: Bool = false) -> SeriesUnitDecision {
        SeriesUnitDecision(anchorKey: anchorKey, season: 2, decision: .split, provider: "tmdb", providerID: "200", media: .tv,
                           matchedTitle: "晴空物语2", matchedYear: 2013, userLocked: locked)
    }

    @Test func driveFolderOfSplitSeasonReadsAsUnit() throws {
        let names = (1...3).map { String(format: "Sky Tale 2 [%02d][Ma10p_2160p][x265_flac_ass].mkv", $0) }
        // Without a decision the folder is season 2 of the anchor and the page's key is the anchor key.
        let plain = try #require(DriveTitleDetailSource.make(driveInput(season: "第二季", names: names, decisions: [:])))
        #expect(plain.local.titleKey == anchorKey, "the drive page's key is the library's anchor key")
        #expect(plain.local.splitUnitScope == nil && plain.local.files.allSatisfy { $0.season == 2 } && plain.season == 2)

        let unit = try #require(DriveTitleDetailSource.make(driveInput(season: "第二季", names: names, decisions: [2: driveDecision(locked: true)])))
        #expect(unit.local.titleKey == unitKey && unit.local.splitUnitScope == seasonTwo)
        #expect(unit.local.files.count == 3 && unit.local.files.allSatisfy { $0.season == 1 })
        #expect(unit.local.files.compactMap(\.episode).sorted() == [1, 2, 3])
        #expect(unit.local.displayTitle == "晴空物语2" && unit.local.year == 2013 && unit.local.isUserLocked)
        #expect(unit.season == 1)
        let query = try #require(unit.query)
        #expect(query.unitKey == unitKey && query.title == "晴空物语2" && query.year == 2013 && query.alternateTitle == nil && query.composite == nil,
                "the lookup carries the unit and the decision's own title, nothing of the folder")
        // Another decision for the same anchor (season 3, or a merge) never turns season 2's folder into a unit.
        let merge = SeriesUnitDecision(anchorKey: anchorKey, season: 2, decision: .merge, userLocked: true)
        let merged = try #require(DriveTitleDetailSource.make(driveInput(season: "第二季", names: names, decisions: [2: merge])))
        #expect(merged.local.titleKey == anchorKey && merged.local.files.allSatisfy { $0.season == 2 })
    }

    @Test func driveFolderOfTheFirstSeasonCarriesTheDecisionsOfItsAnchor() throws {
        let names = (1...3).map { String(format: "Sky Tale S1 [%02d][Ma10p_2160p][x265_flac_ass].mkv", $0) }
        let page = try #require(DriveTitleDetailSource.make(driveInput(season: "第一季", names: names, decisions: [2: driveDecision()])))
        #expect(page.local.titleKey == anchorKey && page.local.splitUnitScope == nil)
        #expect(page.local.unitDecisionsBySeason[2]?.isSplit == true)
        #expect(page.query?.unitKey == nil)
        // A decision of another anchor is ignored.
        let other = SeriesUnitDecision(anchorKey: "雾港的回声|2015", season: 2, decision: .split, provider: "tmdb", providerID: "9", media: .tv)
        let ignored = try #require(DriveTitleDetailSource.make(driveInput(season: "第一季", names: names, decisions: [2: other])))
        #expect(ignored.local.unitDecisionsBySeason.isEmpty)
    }

    @Test func driveSiblingSeasonExcludedAndOfferedAsRelated() async throws {
        let showURL = URL(string: "https://nas.example.invalid/Show-2011/")!
        let s1URL = URL(string: "https://nas.example.invalid/Show-2011/Season-1/")!
        let s2URL = URL(string: "https://nas.example.invalid/Show-2011/Season-2/")!
        let zeroURL = URL(string: "https://nas.example.invalid/Show-2011/zero/")!
        func media(_ folder: URL, _ name: String) -> NetworkShareEntry {
            NetworkShareEntry(url: folder.appendingPathComponent(name), name: name, kind: .media, size: 1_000_000_000, modified: nil)
        }
        let s1 = [media(s1URL, "Show S01E01.mkv"), media(s1URL, "Show S01E02.mkv")]
        let s2 = (1...3).map { media(s2URL, "Show 2 [0\($0)].mkv") }
        let zero = (1...3).map { media(zeroURL, "0\($0).mkv") }
        let folders: [URL: [NetworkShareEntry]] = [
            showURL: [
                NetworkShareEntry(url: s1URL, name: "Season 1", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: s2URL, name: "Season 2", kind: .folder, size: nil, modified: nil),
                NetworkShareEntry(url: zeroURL, name: " 0", kind: .folder, size: nil, modified: nil),
            ],
            s1URL: s1, s2URL: s2, zeroURL: zero,
        ]
        func discover(_ split: Set<Int>) async -> DriveDetailUnitDiscoveryResult {
            await DriveDetailUnitDiscoverer().discoverUnits(
                seriesRoot: DriveFolderRef(source: .remote(driveID: "nas"), url: showURL), seriesRootName: "Show (2011)",
                seriesRootAncestors: [], seriesTitleKey: "show|2011",
                currentFolder: DriveFolderRef(source: .remote(driveID: "nas"), url: s1URL), currentFolderEntries: s1,
                seriesMedianEpisodeSeconds: 1440, listing: FakeDriveListing(folders: folders), watch: FakeDriveWatchStore(),
                splitSeasons: split)
        }
        // Control: nothing is split, the sibling season is merged in as season 2 (0.6.2 behaviour).
        let control = await discover([])
        #expect(control.extraEpisodes.contains { $0.season == 2 } && control.splitSeasonUnits.isEmpty)
        // Split: the sibling season is no season of the page any more and comes back as its own group, read as season 1.
        let split = await discover([2])
        #expect(!split.extraEpisodes.contains { $0.season == 2 })
        let unit = try #require(split.splitSeasonUnits.first)
        #expect(split.splitSeasonUnits.count == 1 && unit.seasonNumber == 2 && unit.files.count == 3 && unit.files.allSatisfy { $0.season == 1 })
        #expect(unit.files.compactMap(\.episode).sorted() == [1, 2, 3])
        #expect(split.entriesByID.count >= 3, "the group's files can be played and marked")
        // Without any other unit the split folder still comes back.
        let onlyFolders = [showURL: Array(folders[showURL]!.prefix(2)), s1URL: s1, s2URL: s2]
        let alone = await DriveDetailUnitDiscoverer().discoverUnits(
            seriesRoot: DriveFolderRef(source: .remote(driveID: "nas"), url: showURL), seriesRootName: "Show (2011)",
            seriesRootAncestors: [], seriesTitleKey: "show|2011",
            currentFolder: DriveFolderRef(source: .remote(driveID: "nas"), url: s1URL), currentFolderEntries: s1,
            seriesMedianEpisodeSeconds: 1440, listing: FakeDriveListing(folders: onlyFolders), watch: FakeDriveWatchStore(),
            splitSeasons: [2])
        #expect(alone.units.isEmpty && alone.splitSeasonUnits.first?.files.count == 3)
    }

    @Test func driveRelatedSplitGroupReachesTheModel() async throws {
        let names = (1...3).map { String(format: "Sky Tale S1 [%02d][Ma10p_2160p][x265_flac_ass].mkv", $0) }
        let output = try #require(DriveTitleDetailSource.make(driveInput(season: "第一季", names: names, decisions: [2: driveDecision()])))
        let unitFolder = URL(string: "https://nas.example.invalid/动漫/（2009）晴空物语/第二季/")!
        let unitFiles = (1...3).map { n in
            TitleDetailFile(id: TitleDetailFile.ephemeralID(for: unitFolder.appendingPathComponent("u\(n).mkv")),
                            url: unitFolder.appendingPathComponent("u\(n).mkv"), title: "u\(n)", season: 1, episode: n)
        }
        let result = DriveDetailUnitDiscoveryResult(splitSeasonUnits: [
            DriveDetailSplitSeasonUnit(seasonNumber: 2, folderName: "第二季", folderURL: unitFolder, files: unitFiles)
        ])
        let binding = DriveDetailBinding(output: output, historyOn: { true }, discoverUnits: { result })
        let model = TitleDetailModel(drive: binding)
        await model.run()
        let group = try #require(model.local.relatedSeries.first)
        #expect(group.splitUnitScope == seasonTwo && group.episodes.count == 3 && group.tmdbSeriesID == "200")
        #expect(model.local.seasons.map(\.id) == [.numbered(1), .related(key: unitKey)])
        #expect(model.local.unitDecisionsBySeason[2]?.isSplit == true && model.local.isDrive)
        #expect(model.local.files.count == 3 && model.local.relatedSeries.count == 1)
    }

    @Test func driveUnitPageResolvesByTheDecisionAndNeverByName() async throws {
        let r = try rig()
        defer { finish(r) }
        try decide(r)
        let names = (1...3).map { String(format: "Sky Tale 2 [%02d][Ma10p_2160p][x265_flac_ass].mkv", $0) }
        let output = try #require(DriveTitleDetailSource.make(driveInput(season: "第二季", names: names, decisions: [2: driveDecision()])))
        let query = try #require(output.query)

        let transport = FakeArtworkTransport()
        transport.update { $0.tmdbShows = [OnlineFixtures.tmdbShow(id: 100, name: "晴空物语", date: "2009-04-05")] }
        let clock = FakeArtworkClock(Date())
        let online = OnlineArtworkService(transport: transport, clock: clock,
                                          keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
                                          isSwitchOn: { true }, isolated: false, minimumInterval: 0)
        let policy = DrivePicturePolicy(persistHistory: true, onlineMatching: true, onlineNoticeAcknowledged: true)
        let lookup = LiveDriveOnlineLookup(online: online, artworkStore: r.store, language: { "zh-Hans" }, clock: { clock.now() }, policyProvider: { policy })
        #expect(lookup.unitDecisions(forAnchorKey: anchorKey)[2]?.providerID == "200")

        guard case .matched(let match) = await lookup.lookup(query, policy: policy, includeDetails: false) else {
            Issue.record("the unit did not resolve from its decision")
            return
        }
        #expect(match.provider == "tmdb" && match.providerID == "200" && match.title == "晴空物语2" && match.year == 2013)
        #expect(match.hasEpisodeStills)
        let searches = transport.requests.filter { $0.url.path.hasPrefix("/3/search/") }
        #expect(searches.isEmpty, "a unit key is never looked up by name: the anchor's own 2009 entry would answer")

        // Without a decision the same query is a miss, still without any search.
        try r.store.removeUnitDecision(anchorKey: anchorKey, season: 2)
        let again = LiveDriveOnlineLookup(online: online, artworkStore: r.store, language: { "zh-Hans" }, clock: { clock.now() }, policyProvider: { policy })
        #expect(await again.lookup(query, policy: policy, includeDetails: false) == .noMatch)
        #expect(transport.requests.filter { $0.url.path.hasPrefix("/3/search/") }.isEmpty)
    }

    @Test func browserStateOpensTheSplitFolderAsUnitFromTheSharedStore() async throws {
        let r = try rig()
        defer { finish(r) }
        try decide(r, locked: true)
        let names = (1...3).map { String(format: "Sky Tale 2 [%02d][Ma10p_2160p][x265_flac_ass].mkv", $0) }
        let folders = ["动漫", "（2009）晴空物语", "第二季"]
        let entries = names.map { driveEntry(folders, $0) }
        let transport = FakeArtworkTransport()
        let clock = FakeArtworkClock(Date())
        let online = OnlineArtworkService(transport: transport, clock: clock,
                                          keys: .fake(store: RecordingCredentials([MetadataKeyLookup.tmdbAccount: OnlineFixtures.key])),
                                          isSwitchOn: { true }, isolated: false, minimumInterval: 0)
        let policy = DrivePicturePolicy(persistHistory: false, onlineMatching: false, onlineNoticeAcknowledged: false)
        let lookup = LiveDriveOnlineLookup(online: online, artworkStore: r.store, clock: { clock.now() }, policyProvider: { policy })
        let environment = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: r.root.appendingPathComponent("queue.json")), open: { _ in },
            openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] })
        let state = NASBrowserState(environment: environment, services: DriveBrowserServices(
            listing: FakeDriveListing(), watch: FakeDriveWatchStore(), pictures: GeneratedOnlyDrivePictureService(), lookup: lookup))
        state.recordsHistory = { false }
        state.lookupPolicy = { policy }
        let root = RemoteDriveFolder(url: Self.driveBase)
        var path: [NASBrowserState.Crumb] = [.init(title: "NAS", target: .remote(root))]
        var url = Self.driveBase
        for folder in folders {
            url = url.appendingPathComponent(folder, isDirectory: true)
            path.append(.init(title: folder, target: .remote(RemoteDriveFolder(url: url))))
        }
        state.seedForSnapshot(selection: .drive("nas"), path: path, files: entries)
        state.showDetail(entries[0])
        let binding = try #require(state.detail?.binding)
        // History is off: the decision is still read (nothing is written), and no request is made.
        #expect(binding.local.titleKey == unitKey && binding.local.splitUnitScope == seasonTwo)
        #expect(binding.local.files.allSatisfy { $0.season == 1 } && binding.local.displayTitle == "晴空物语2")
        #expect(binding.query?.unitKey == unitKey && binding.season == 1)
        #expect(transport.requests.isEmpty)
        #expect(r.store.unitDecisionCount == 1, "reading wrote nothing")
    }

    // MARK: U4 & T3

    private final class UnitDetailTMDBTransport: ArtworkTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [ArtworkHTTPRequest] = []
        private var shows: [Int: [String: Any]] = [:]

        var requests: [ArtworkHTTPRequest] { lock.withLock { log } }

        func answer(show id: Int, _ payload: [String: Any]) { lock.withLock { shows[id] = payload } }

        func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
            let shows: [Int: [String: Any]] = lock.withLock {
                log.append(request)
                return self.shows
            }
            let json: (Any) -> ArtworkHTTPResponse = { obj in
                ArtworkHTTPResponse(status: 200, body: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data())
            }
            if request.url.path == "/3/configuration" {
                return json(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w92", "w500", "original"]]])
            }
            let parts = request.url.path.split(separator: "/").map(String.init)
            if parts.count >= 3, parts[1] == "tv", let id = Int(parts[2]) {
                if parts.count == 4, parts[3] == "credits" {
                    return json(["id": id, "cast": [[String: Any]](), "crew": [[String: Any]]()])
                }
                if parts.count == 3, let payload = shows[id] {
                    return json(payload)
                }
            }
            return ArtworkHTTPResponse(status: 404)
        }
    }

    @Test func splitUnitTitleDetailsFetchesTMDBFromDecisionWithoutArtworkOrCacheRow() async throws {
        let r = try rig()
        defer { finish(r) }
        try seedF1(r)
        try decide(r)
        // Precondition (U4): neither artwork nor online_match_cache has a row for K#s2 — only `series_unit_decision`.
        #expect(r.store.record(forKey: unitKey) == nil)
        #expect(r.store.onlineMatch(forKey: unitKey, kind: "series") == nil)
        #expect(r.store.onlineMatch(forKey: unitKey, kind: "film") == nil)

        let transport = UnitDetailTMDBTransport()
        transport.answer(show: 200, [
            "id": 200,
            "name": "晴空物语2",
            "original_name": "Sky Tale 2",
            "original_language": "ja",
            "overview": "海港与天空的第二段旅程。",
            "first_air_date": "2013-04-02",
            "genres": [["id": 16, "name": "Animation"]],
            "seasons": [["season_number": 1, "name": "Season 1", "episode_count": 13, "overview": "x"]],
            "credits": ["cast": [[String: Any]](), "crew": [[String: Any]]()]
        ])
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let online = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let detailService = FlayerTitleDetailService(
            reader: .init(databaseURL: r.library.databaseURL, fileExists: { _ in true }),
            discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), store: r.store,
            posters: FlayerPosterStore(artworkStore: r.store, resolver: nil, isPassive: true), online: online,
            allowsMatching: { true }, recordsHistory: { true }, isPassive: false, now: { clock.now() })

        let unitTitle = try #require(titles(r).allTitles.first { $0.key == unitKey })
        var states: [TitleDetailEnrichment<TMDBTitleDetails>] = []
        for await state in detailService.titleDetails(for: unitTitle) { states.append(state) }

        guard case .ready(let details, _) = states.last else {
            Issue.record("expected .ready TMDB details from split decision, got \(states)")
            return
        }
        #expect(details.title == "晴空物语2")
        #expect(details.overview == "海港与天空的第二段旅程。")
        #expect(transport.requests.contains { $0.url.path == "/3/tv/200" })
        #expect(transport.requests.filter { $0.url.path.hasPrefix("/3/search/") }.isEmpty)

        // Negative control: once the split decision is removed (no artwork/cache/decision), details report .noMatch.
        try r.store.removeUnitDecision(anchorKey: anchorKey, season: 2)
        var afterRemoval: [TitleDetailEnrichment<TMDBTitleDetails>] = []
        for await state in detailService.titleDetails(for: unitTitle) { afterRemoval.append(state) }
        #expect(afterRemoval.last == .none(.noMatch))
    }

    @Test func splitUnitWithUserImageStillFetchesTMDBFromDecision() async throws {
        // N16: a split unit (`K#s2`) with a user-chosen poster image (`source == .user`, `userLocked == true`)
        // must still resolve its TMDB series ID from `series_unit_decision` instead of returning `.none(.noMatch)`.
        let r = try rig()
        defer { finish(r) }
        try seedF1(r)
        try decide(r)
        try storeUnitPoster(r)

        let image = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, seed: 12))
        let stored = try r.store.setUserImage(image, forUnit: seasonTwo)
        #expect(stored.source == .user && stored.userLocked)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.userLocked == true)
        #expect(r.store.onlineMatch(forKey: unitKey, kind: "series") == nil, "unit keys must never enter online_match_cache")

        let transport = UnitDetailTMDBTransport()
        transport.answer(show: 200, [
            "id": 200,
            "name": "晴空物语2",
            "original_name": "Sky Tale 2",
            "original_language": "ja",
            "overview": "海港与天空的第二段旅程。",
            "first_air_date": "2013-04-02",
            "genres": [["id": 16, "name": "Animation"]],
            "seasons": [["season_number": 1, "name": "Season 1", "episode_count": 13, "overview": "x"]],
            "credits": ["cast": [[String: Any]](), "crew": [[String: Any]]()]
        ])
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let online = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let detailService = FlayerTitleDetailService(
            reader: .init(databaseURL: r.library.databaseURL, fileExists: { _ in true }),
            discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), store: r.store,
            posters: FlayerPosterStore(artworkStore: r.store, resolver: nil, isPassive: true), online: online,
            allowsMatching: { true }, recordsHistory: { true }, isPassive: false, now: { clock.now() })

        let unitTitle = try #require(titles(r).allTitles.first { $0.key == unitKey })
        var states: [TitleDetailEnrichment<TMDBTitleDetails>] = []
        for await state in detailService.titleDetails(for: unitTitle) { states.append(state) }

        guard case .ready(let details, _) = states.last else {
            Issue.record("expected .ready TMDB details for split unit with user image, got \(states)")
            return
        }
        #expect(details.title == "晴空物语2")
        #expect(details.overview == "海港与天空的第二段旅程。")
        #expect(transport.requests.contains { $0.url.path == "/3/tv/200" })
        #expect(transport.requests.filter { $0.url.path.hasPrefix("/3/search/") }.isEmpty)
    }

    @Test func f2MigrationReadsAnchorAsUnlockedSeason1AndUnitAsLocked() async throws {
        let r = try rig()
        defer { finish(r) }
        // F2: played & identified files in 第一季 and 第二季, plus a legacy 0.6.2 lock on K pointing at 晴空物语2 (2013).
        try seedF1(r, identity: true)
        let artwork = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 6))
        try r.store.lockMatch(key: anchorKey, provider: "tmdb", providerID: "200",
                              matchedTitle: "晴空物语2", matchedYear: 2013, confirmedTileWide: false)
        try r.store.store(artwork, key: anchorKey, source: .online, provider: "tmdb", providerID: "200",
                          contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
                          matchedTitle: "晴空物语2", matchedYear: 2013)

        let migrated = r.store.migrate070Scopes(persistHistory: true)
        #expect(migrated.map(\.unitKey) == [unitKey])
        #expect(r.store.record(forKey: anchorKey)?.isPendingRescope == true)

        // Direct reader check on K: pending-rescope row is hidden, so K reads as unlocked 晴空物语 (2009), season 1 only.
        let anchorTitle = try #require(titles(r).allTitles.first { $0.key == anchorKey })
        let direct = TitleDetailLocalReader(databaseURL: r.library.databaseURL, fileExists: { _ in true })
            .read(title: anchorTitle, posterFile: nil)
        #expect(direct.displayTitle == "晴空物语")
        #expect(direct.year == 2009)
        #expect(!direct.isUserLocked)
        #expect(direct.seasons.map(\.id) == [.numbered(1), .related(key: unitKey)])
        #expect(!direct.files.contains(where: isUnderSeasonTwo))

        // Full TitleDetailModel check on K and K#s2 after discovery.
        let preferences = FlayerPreferencesStore(fileURL: r.root.appendingPathComponent("prefs.json"))
        preferences.value.persistHistory = true
        preferences.value.onlinePosterMatching = false
        let home = FlayerHomeService(library: r.library, preferences: preferences, online: nil,
                                     builder: HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }),
                                     discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), isPassive: false)
        defer { home.model.reader.close() }

        let anchorModel = TitleDetailModel(title: anchorTitle, home: home)
        await anchorModel.run()
        await anchorModel.localReloadTask?.value
        await anchorModel.unitResolutionTask?.value
        #expect(anchorModel.local.displayTitle == "晴空物语")
        #expect(anchorModel.local.year == 2009)
        #expect(!anchorModel.local.isUserLocked)
        #expect(anchorModel.local.seasons.map(\.id) == [.numbered(1), .related(key: unitKey)])
        #expect(anchorModel.local.files.count == 26 && anchorModel.local.files.allSatisfy { $0.season == 1 })
        let related = try #require(anchorModel.local.relatedGroup(forSplitSeason: 2))
        #expect(related.displayTitle(parentTitle: anchorModel.local.displayTitle) == "晴空物语2")
        #expect(related.matchedYear == 2013 && related.isUserLocked && related.episodes.count == 13)

        let unitTitle = try #require(titles(r).allTitles.first { $0.key == unitKey })
        let unitModel = TitleDetailModel(title: unitTitle, home: home)
        await unitModel.run()
        await unitModel.localReloadTask?.value
        #expect(unitModel.local.displayTitle == "晴空物语2")
        #expect(unitModel.local.year == 2013)
        #expect(unitModel.local.isUserLocked)
        #expect(unitModel.local.splitUnitScope == seasonTwo)
        #expect(unitModel.local.seasons.map(\.id) == [.numbered(1)] && unitModel.local.files.count == 13)
        anchorModel.stop()
        unitModel.stop()
    }

    @Test func driveLoadUnitOfflineStateIgnoresPendingRescopeAnchorAndResumesAfter062Write() async throws {
        let r = try rig()
        defer { finish(r) }
        // F2: legacy 0.6.2 lock on K pointing at 晴空物语2 (2013, TMDB 200) -> migrate070Scopes marks K pending rescope.
        try seedF1(r, identity: true)
        let artwork = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 6))
        try r.store.lockMatch(key: anchorKey, provider: "tmdb", providerID: "200",
                              matchedTitle: "晴空物语2", matchedYear: 2013, confirmedTileWide: false)
        try r.store.store(artwork, key: anchorKey, source: .online, provider: "tmdb", providerID: "200",
                          contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
                          matchedTitle: "晴空物语2", matchedYear: 2013)
        #expect(r.store.migrate070Scopes(persistHistory: true).map(\.unitKey) == [unitKey])
        #expect(r.store.record(forKey: anchorKey)?.isPendingRescope == true)

        let lookup = LiveDriveOnlineLookup(online: nil, artworkStore: r.store)
        let pendingState = await lookup.loadUnitOfflineState(for: [], anchorKey: anchorKey)
        #expect(pendingState.anchorProvider == nil && pendingState.anchorProviderID == nil,
                "pending-rescope anchor row must not leak the stale rescoped entry")

        // Simulate a 0.6.2 write overwriting `source_stamp` while leaving `rescoped_to` intact (becomes an active lock again).
        let database = try #require(r.library.database)
        try database.run("UPDATE artwork SET source_stamp = 'on' WHERE title_key = ?", [.text(anchorKey)])
        #expect(r.store.record(forKey: anchorKey)?.isPendingRescope == false)
        let reactivatedState = await lookup.loadUnitOfflineState(for: [], anchorKey: anchorKey)
        #expect(reactivatedState.anchorProvider == "tmdb" && reactivatedState.anchorProviderID == "200")
    }
}
