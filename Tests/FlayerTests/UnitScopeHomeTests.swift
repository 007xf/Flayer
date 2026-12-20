import Foundation
import Testing
@testable import Flayer

private let anchorKey = "晴空物语|2009"
private let unitKey = "晴空物语|2009#s2"

/// The Home side of a split season folder (070 decision 1): the library is a real SQLite file, the decision is written through
/// the store, and the rows go through `HomeLibraryReader` and `HomeModelBuilder` exactly as the screen reads them.
@MainActor
@Suite("Home: a split season folder is its own tile", .serialized)
struct UnitScopeHomeTests {
    private struct Rig {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
    }

    private func rig() throws -> Rig {
        let root = try ArtworkTestSupport.scratchFolder("unit-home")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories)
        return Rig(root: root, library: library, store: store)
    }

    private func finish(_ r: Rig) {
        r.store.close()
        r.library.close()
        try? FileManager.default.removeItem(at: r.root)
    }

    private static let root = "/Volumes/Drive/动漫/（2009）晴空物语"

    private func season1(_ n: Int) -> String { Self.root + "/第一季/" + String(format: "Sky Tale S1 [%02d][Ma10p_2160p][x265_flac_ass].mkv", n) }
    private func season2(_ n: Int) -> String { Self.root + "/第二季/" + String(format: "Sky Tale 2 [%02d][Ma10p_2160p][x265_flac_ass].mkv", n) }

    /// Inserts a played row (`daysAgo` orders them) and, when asked, the identity a fresh parse gives it.
    @discardableResult
    private func play(_ r: Rig, _ path: String, daysAgo: Double, position: Double = 0, identity: Bool = true) throws -> Int64 {
        let database = try #require(r.library.database)
        let stamp = HomeFixtures.epoch.addingTimeInterval(-daysAgo * 86_400).timeIntervalSince1970
        let name = (path as NSString).lastPathComponent
        try database.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, date_modified, last_played, play_count, duration, resume_position, watched)
            VALUES (?, ?, 'file', 'mkv', 1, ?, ?, ?, 1, 1440, ?, 0)
            """, [.text(path), .text((name as NSString).deletingPathExtension), .real(stamp), .real(stamp), .real(stamp), .real(position)])
        let id = database.lastInsertRowID
        if identity {
            try r.store.saveIdentity(MediaIdentityRecord(mediaID: id, parsed: MediaTitleParser.parse(url: MediaLibrary.url(fromStored: path))))
        }
        return id
    }

    private func picture() throws -> NormalizedArtwork {
        try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 4))
    }

    private func storeOnline(_ r: Rig, key: String, id: String, title: String, year: Int) throws {
        _ = try r.store.store(try picture(), key: key, source: .online, provider: "tmdb", providerID: id,
                              contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: title, matchedYear: year)
    }

    private func decide(_ r: Rig, season: Int = 2, locked: Bool = false, kind: SeriesUnitDecisionKind = .split) throws {
        let decision = SeriesUnitDecision(anchorKey: anchorKey, season: season, decision: kind,
                                          provider: kind == .split ? "tmdb" : nil, providerID: kind == .split ? "200" : nil,
                                          media: kind == .split ? .tv : nil,
                                          matchedTitle: kind == .split ? "晴空物语2" : nil, matchedYear: kind == .split ? 2013 : nil,
                                          userLocked: locked, decidedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try r.store.saveUnitDecision(decision, persistHistory: true)
    }

    private let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in true })

    private func model(_ r: Rig) -> (HomeModel, HomeLibraryReader) {
        let reader = HomeLibraryReader(databaseURL: r.library.databaseURL)
        return (builder.build(rows: reader.rows()), reader)
    }

    /// The F1 library: season 1 and season 2 each played once, anchor matched, split decided, unit matched by id.
    private func seedSplit(_ r: Rig) throws -> (s1: Int64, s2: Int64) {
        let s1 = try play(r, season1(1), daysAgo: 3, position: 100)
        let s2 = try play(r, season2(1), daysAgo: 2, position: 100)
        try storeOnline(r, key: anchorKey, id: "100", title: "晴空物语", year: 2009)
        try storeOnline(r, key: unitKey, id: "200", title: "晴空物语2", year: 2013)
        try decide(r)
        return (s1, s2)
    }

    // MARK: Two tiles

    @Test func splitGivesTwoTitlesAndUnitReadsSeason1() throws {
        let r = try rig()
        defer { finish(r) }
        let ids = try seedSplit(r)
        let (home, _) = model(r)

        #expect(Set(home.allTitles.map(\.key)) == [anchorKey, unitKey])
        let anchor = try #require(home.allTitles.first { $0.key == anchorKey })
        let unit = try #require(home.allTitles.first { $0.key == unitKey })
        #expect(anchor.mediaIDs == [ids.s1] && unit.mediaIDs == [ids.s2], "each tile holds only its own folder's files")
        #expect(unit.isSplitUnit && unit.unitScope == SeriesUnitScope(anchorKey: anchorKey, season: 2) && !anchor.isSplitUnit)
        #expect(unit.displayTitle == "晴空物语2" && unit.year == 2013)
        let item = try #require(unit.items.first)
        #expect(item.season == 1 && item.episode == 1, "season 1 of its own entry, episode number unchanged")
        #expect(unit.caption == .episode(season: 1, episode: 1))
        #expect(anchor.items.first?.season == 1 && anchor.displayTitle == "晴空物语")
        // The split unit is a series tile of its own, not a member of the anchor.
        #expect(!anchor.memberKeys.contains(unitKey) && unit.memberKeys == [unitKey])
        #expect(home.title(forKey: unitKey)?.key == unitKey)
    }

    @Test func theUnitsEpisodeNumbersAreKeptAndAnUnmatchedUnitStillReadsSeason1() throws {
        let r = try rig()
        defer { finish(r) }
        // Episode 14 of the folder (numbers that did not restart still read as themselves) and no unit artwork row yet.
        try play(r, season1(1), daysAgo: 3)
        try play(r, Self.root + "/第二季/Sky Tale 2 [14][Ma10p_2160p].mkv", daysAgo: 1, position: 50)
        try decide(r)
        let (home, _) = model(r)
        let unit = try #require(home.allTitles.first { $0.key == unitKey })
        #expect(unit.items.first?.season == 1 && unit.items.first?.episode == 14)
        #expect(unit.displayTitle == "晴空物语2" && unit.year == 2013, "the decision carries the title and year until the row is stored")
        #expect(unit.caption == .episode(season: 1, episode: 14))
    }

    @Test func laterAddedFileLandsInUnit() throws {
        let r = try rig()
        defer { finish(r) }
        _ = try seedSplit(r)
        // A file nobody identified before the decision was written: no media_identity row.
        let later = try play(r, season2(5), daysAgo: 0.5, position: 80, identity: false)
        // And one identified after the decision from its own parse (stored season 2, key K).
        let identified = try play(r, season2(6), daysAgo: 0.4, position: 80, identity: true)
        let (home, _) = model(r)
        let unit = try #require(home.allTitles.first { $0.key == unitKey })
        #expect(Set(unit.mediaIDs).isSuperset(of: [later, identified]) && unit.items.count == 3)
        #expect(unit.items.allSatisfy { $0.season == 1 })
        #expect(home.allTitles.first { $0.key == anchorKey }?.items.count == 1)
    }

    @Test func historyOffRowLandsInUnit() throws {
        let r = try rig()
        defer { finish(r) }
        _ = try seedSplit(r)
        // A drive row with no media_identity (history off never writes one), stored as a percent-encoded URL.
        let remote = "https://dav.example.invalid/%E5%8A%A8%E6%BC%AB/%EF%BC%882009%EF%BC%89%E6%99%B4%E7%A9%BA%E7%89%A9%E8%AF%AD/%E7%AC%AC%E4%BA%8C%E5%AD%A3/Sky%20Tale%202%20%5B09%5D.mkv"
        let id = try play(r, remote, daysAgo: 0.2, position: 60, identity: false)
        let (home, _) = model(r)
        let unit = try #require(home.allTitles.first { $0.key == unitKey })
        #expect(unit.mediaIDs.contains(id))
        #expect(unit.items.first { $0.id == id }?.season == 1 && unit.items.first { $0.id == id }?.episode == 9)
    }

    @Test func aRowWithoutIdentityAndWithoutAnyArtworkStillSplits() throws {
        let r = try rig()
        defer { finish(r) }
        // Nothing but the decision, two bare rows: the parse alone decides.
        let a = try play(r, season1(1), daysAgo: 3, identity: false)
        let b = try play(r, season2(1), daysAgo: 2, identity: false)
        try decide(r, locked: false)
        let (home, _) = model(r)
        #expect(home.allTitles.first { $0.key == anchorKey }?.mediaIDs == [a])
        #expect(home.allTitles.first { $0.key == unitKey }?.mediaIDs == [b])
    }

    // MARK: Manual placements keep winning

    @Test func episodePlacementOnKWinsOverSplit() throws {
        let r = try rig()
        defer { finish(r) }
        let ids = try seedSplit(r)
        // The user put the season-2 file back into the anchor's series by hand.
        try r.store.setPlacement(path: season2(1), role: .episode, seriesKey: anchorKey)
        let (home, _) = model(r)
        #expect(home.allTitles.map(\.key) == [anchorKey], "no unit tile is left: the placement moved the file back")
        let anchor = try #require(home.allTitles.first)
        #expect(Set(anchor.mediaIDs) == [ids.s1, ids.s2])
        // The file reads as the anchor's own season 2 again, not as the unit's season 1.
        #expect(anchor.items.first { $0.id == ids.s2 }?.season == 2)
        #expect(!home.allTitles.contains { $0.isSplitUnit })
    }

    @Test func episodePlacementIntoTheUnitKeepsTheUnit() throws {
        let r = try rig()
        defer { finish(r) }
        let ids = try seedSplit(r)
        // A season-1 file placed by hand into the unit joins the unit tile.
        try r.store.setPlacement(path: season1(1), role: .episode, seriesKey: unitKey)
        let (home, _) = model(r)
        let unit = try #require(home.allTitles.first { $0.key == unitKey })
        #expect(Set(unit.mediaIDs) == [ids.s1, ids.s2])
    }

    @Test func standalonePlacementWinsOverSplit() throws {
        let r = try rig()
        defer { finish(r) }
        let ids = try seedSplit(r)
        try r.store.setPlacement(path: season2(1), role: .standalone)
        let (home, _) = model(r)
        #expect(!home.allTitles.contains { $0.isSplitUnit }, "the split file stays out of the unit tile")
        let alone = try #require(home.allTitles.first { $0.mediaIDs == [ids.s2] })
        #expect(alone.kind == .film && alone.key != unitKey)
    }

    @Test func filmPlacementWinsOverSplit() throws {
        let r = try rig()
        defer { finish(r) }
        let ids = try seedSplit(r)
        try r.store.setPlacement(path: season2(1), role: .film)
        let (home, _) = model(r)
        #expect(!home.allTitles.contains { $0.isSplitUnit })
        #expect(home.allTitles.first { $0.mediaIDs == [ids.s2] }?.kind == .film)
    }

    // MARK: A merge keeps season N

    @Test func mergeDecisionLeavesSeasonN() throws {
        let r = try rig()
        defer { finish(r) }
        let s1 = try play(r, season1(1), daysAgo: 3)
        let s2 = try play(r, season2(1), daysAgo: 2)
        try storeOnline(r, key: anchorKey, id: "100", title: "晴空物语", year: 2009)
        try decide(r, locked: true, kind: .merge)
        let (home, _) = model(r)
        #expect(home.allTitles.map(\.key) == [anchorKey])
        let anchor = try #require(home.allTitles.first)
        #expect(Set(anchor.mediaIDs) == [s1, s2])
        #expect(anchor.items.first { $0.id == s2 }?.season == 2, "season 2 stays season 2")
        #expect(!anchor.isSplitUnit)
    }

    @Test func aDecisionForAnotherSeasonOrAnotherAnchorChangesNothing() throws {
        let r = try rig()
        defer { finish(r) }
        try play(r, season1(1), daysAgo: 3)
        let s2 = try play(r, season2(1), daysAgo: 2)
        try r.store.saveUnitDecision(SeriesUnitDecision(anchorKey: anchorKey, season: 3, decision: .split, provider: "tmdb", providerID: "9", media: .tv), persistHistory: true)
        try r.store.saveUnitDecision(SeriesUnitDecision(anchorKey: "星环战记|2012", season: 2, decision: .split, provider: "tmdb", providerID: "8", media: .tv), persistHistory: true)
        let (home, _) = model(r)
        #expect(home.allTitles.map(\.key) == [anchorKey])
        #expect(home.allTitles.first?.items.first { $0.id == s2 }?.season == 2)
    }

    @Test func aDecisionIsAppliedToEveryFileOfThatSeasonNumber() throws {
        let r = try rig()
        defer { finish(r) }
        try play(r, season1(1), daysAgo: 3)
        // The stated rule (d1 hazard 11): a decision is per (K, N), so a file whose season N comes from S02E01 in its own name
        // lands in the unit as well when it sits under the same key.
        let named = try play(r, Self.root + "/第二季/Sky Tale S02E04.mkv", daysAgo: 1)
        try decide(r)
        let (home, _) = model(r)
        #expect(home.allTitles.first { $0.key == unitKey }?.mediaIDs == [named])
    }

    // MARK: Lock state

    @Test func pendingRescopeRowReadsAsUnlocked() throws {
        let r = try rig()
        defer { finish(r) }
        let ids = try seedSplit(r)
        // The 0.6.1 hand match on K was copied to K#s2; K keeps the row for 0.6.2 with the pending-rescope stamp.
        try r.store.lockMatch(key: unitKey, provider: "tmdb", providerID: "200",
                              contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "晴空物语2", matchedYear: 2013, confirmedTileWide: true)
        try r.store.lockMatch(key: anchorKey, provider: "tmdb", providerID: "200",
                              contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "晴空物语2", matchedYear: 2013)
        let database = try #require(r.library.database)
        try database.run("UPDATE artwork SET rescoped_to = ?, source_stamp = ? WHERE title_key = ?",
                         [.text(unitKey), .text(ArtworkStore.pendingRescopeStamp), .text(anchorKey)])
        let (home, _) = model(r)
        let anchor = try #require(home.allTitles.first { $0.key == anchorKey })
        let unit = try #require(home.allTitles.first { $0.key == unitKey })
        #expect(!anchor.isUserLocked, "a pending-rescope row is read as unlocked")
        #expect(anchor.displayTitle == "晴空物语", "its matched title is not shown either")
        #expect(unit.isUserLocked && unit.displayTitle == "晴空物语2")
        #expect(anchor.mediaIDs == [ids.s1])

        // S1/R10: if 0.6.2 writes over K afterwards (clearing source_stamp while keeping rescoped_to), Home treats it as an active user lock again.
        try database.run("UPDATE artwork SET source_stamp = '' WHERE title_key = ?", [.text(anchorKey)])
        let (afterOldWrite, _) = model(r)
        let anchorAfter = try #require(afterOldWrite.allTitles.first { $0.key == anchorKey })
        #expect(anchorAfter.isUserLocked && anchorAfter.displayTitle == "晴空物语2")
    }

    @Test func aLockedUnitDecisionOrArtworkMakesTheUnitLocked() throws {
        let r = try rig()
        defer { finish(r) }
        try play(r, season2(1), daysAgo: 1)
        try decide(r, locked: true)
        let (home, _) = model(r)
        #expect(home.allTitles.first { $0.key == unitKey }?.isUserLocked == true)
    }

    @Test func anUnlockedAutomaticSplitIsNotLocked() throws {
        let r = try rig()
        defer { finish(r) }
        _ = try seedSplit(r)
        let (home, _) = model(r)
        #expect(home.allTitles.first { $0.key == unitKey }?.isUserLocked == false)
        #expect(home.allTitles.first { $0.key == anchorKey }?.isUserLocked == false)
    }

    // MARK: One statement

    @Test func homeReaderIssuesOneQuery() throws {
        let r = try rig()
        defer { finish(r) }
        _ = try seedSplit(r)
        try decide(r, season: 3, locked: true, kind: .merge)
        let reader = HomeLibraryReader(databaseURL: r.library.databaseURL)
        let rows = reader.rows()
        #expect(reader.queryCount == 1, "decisions and K#sN artwork ride in the same statement")
        let split = try #require(rows.first { $0.unitDecision?.season == 2 })
        #expect(split.unitArtwork?.providerID == "200" && split.unitArtwork?.matchedTitle == "晴空物语2")
        _ = builder.build(rows: rows)
        _ = reader.rows()
        #expect(reader.queryCount == 2, "one statement per read, whatever the number of titles or decisions")
    }

    @Test func theDecisionSubqueryKeepsASeparatorInAMatchedTitleFromBreakingTheRow() throws {
        let r = try rig()
        defer { finish(r) }
        try play(r, season2(1), daysAgo: 1)
        // A matched title that carries the reader's own separators (0x1E, 0x1F) must not split the packed list.
        let nasty = SeriesUnitDecision(anchorKey: anchorKey, season: 2, decision: .split, provider: "tmdb", providerID: "200", media: .tv,
                                       matchedTitle: "晴空\u{1E}物语\u{1F}2", matchedYear: 2013, userLocked: false,
                                       decidedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try r.store.saveUnitDecision(nasty, persistHistory: true)
        let (home, reader) = model(r)
        #expect(reader.queryCount == 1)
        let unit = try #require(home.allTitles.first { $0.key == unitKey })
        #expect(unit.displayTitle == "晴空 物语 2" && unit.year == 2013)
    }

    @Test func conventionalLibraryIsUnchangedByAnEmptyDecisionTable() throws {
        let r = try rig()
        defer { finish(r) }
        let a = try play(r, "/Volumes/Drive/Show (2011)/Season 1/Show S01E01.mkv", daysAgo: 2)
        let b = try play(r, "/Volumes/Drive/Show (2011)/Season 2/Show S02E01.mkv", daysAgo: 1)
        let (home, _) = model(r)
        #expect(home.allTitles.count == 1 && Set(home.allTitles[0].mediaIDs) == [a, b])
        #expect(home.allTitles[0].items.first { $0.id == b }?.season == 2)
    }

    // MARK: Tile-wide scope vs Pass 3 fold (F1, S5, S3, S2, S4, U2)

    @Test func a2FoldedTileWideMatchPreservesSeason2AndDoesNotLockAliasKey() async throws {
        let r = try await UnitSurfaceRig.make(online: true)
        defer { r.finish() }
        let s1ID = try r.addFile(r.s1(1), played: true, identity: true)
        let a2Rel = "\(UnitSurfaceRig.f1Root)/2/01.mkv"
        let a2ID = try r.addFile(a2Rel, played: true, identity: true)
        let a2Key = try #require(r.store.identity(mediaID: a2ID)?.seriesKey)
        #expect(a2Key != anchorKey && !a2Key.isEmpty)
        try r.store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: a2Key, kind: "series", provider: "tmdb", providerID: "100",
            matchedTitle: "晴空物语", matchedYear: 2009,
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            unitRole: "season:2", anchorKey: anchorKey,
            isMiss: false, fetchedAt: Date(), expiresAt: Date().addingTimeInterval(30 * 86_400)
        ))
        let before = try r.title(anchorKey)
        #expect(before.memberKeys.contains(a2Key) && before.onlineFoldedMemberKeys.isEmpty)
        #expect(before.items.first { $0.id == a2ID }?.season == 2)
        #expect(before.artworkItems.map(\.mediaID) == [s1ID], "artworkItems stays strictly on the anchor's own files")

        let chosen = await r.home.choose(r.candidate("300", "晴空物语", year: 2009), for: before)
        #expect((try? chosen.get()) != nil)
        #expect(r.store.record(forKey: anchorKey)?.userLocked == true && r.store.record(forKey: anchorKey)?.providerID == "300")
        #expect(r.store.record(forKey: a2Key) == nil, "A2 alias key must not be locked by tile-wide match")
        #expect(r.store.identity(mediaID: a2ID)?.seriesKey == a2Key, "A2 file keeps its own series_key")

        // Even after a poster resolve run on the locked tile, the A2 file keeps its alias key and season 2.
        let resolver = try #require(r.home.resolver)
        _ = await resolver.resolve(seriesKey: before.key, items: before.artworkItems, onlineAllowed: false)
        #expect(r.store.identity(mediaID: a2ID)?.seriesKey == a2Key)

        let after = r.titles().allTitles
        #expect(after.map(\.key) == [anchorKey])
        #expect(Set(after[0].mediaIDs) == [s1ID, a2ID])
        #expect(after[0].items.first { $0.id == a2ID }?.season == 2, "A2 season 2 mapping is preserved")
    }

    @Test func yearLessFoldTileWideMatchImageAndRestoreKeepSingleKeyBehavior() async throws {
        let r = try await UnitSurfaceRig.make(online: true)
        defer { r.finish() }
        let datedID = try r.addFile("Harbor Echo (2018) S01E01.mkv", played: true, identity: true)
        let plainID = try r.addFile("Harbor Echo S01E02.mkv", played: true, identity: true)
        let datedKey = "harborecho|2018"
        let plainKey = "harborecho"
        let before = try r.title(datedKey)
        #expect(Set(before.memberKeys) == [datedKey, plainKey] && before.onlineFoldedMemberKeys.isEmpty && before.aliasMemberKeys.isEmpty)
        #expect(Set(before.mediaIDs) == [datedID, plainID])
        #expect(before.artworkItems.map(\.mediaID) == [datedID, plainID], "Pass 1 undated files stay in artworkItems (dated lead first)")

        // Tile-wide match writes lock only to the dated display key and re-keys undated files onto title.key identically to 0.6.2.
        let matched = await r.home.choose(r.candidate("410", "Harbor Echo", year: 2018), for: before)
        #expect((try? matched.get()) != nil)
        #expect(r.store.record(forKey: datedKey)?.userLocked == true && r.store.record(forKey: datedKey)?.providerID == "410")
        #expect(r.store.record(forKey: plainKey) == nil)
        #expect(r.store.identity(mediaID: plainID)?.seriesKey == datedKey, "Pass 1 undated file is re-keyed onto title.key as in 0.6.2")

        // A freshly added undated episode still folds via Pass 1; chooseImage and restoreAutomaticPoster act only on datedKey.
        _ = try r.addFile("Harbor Echo S01E03.mkv", played: true, identity: true)
        let refolded = try r.title(datedKey)
        #expect(Set(refolded.memberKeys) == [datedKey, plainKey] && refolded.onlineFoldedMemberKeys.isEmpty)

        let imageFile = r.root.appendingPathComponent("custom.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 7).write(to: imageFile)
        let imaged = await r.home.chooseImage(for: refolded, at: imageFile)
        #expect((try? imaged.get()) != nil)
        #expect(r.store.record(forKey: datedKey)?.source == .user && r.store.record(forKey: plainKey) == nil)

        // Pre-existing row on plainKey is untouched by restoreAutomaticPoster on a Pass-1-only fold.
        try r.store.lockMatch(key: plainKey, provider: "tmdb", providerID: "999", confirmedTileWide: true)
        let restored = await r.home.restoreAutomaticPoster(for: try r.title(datedKey))
        #expect((try? restored.get()) != nil)
        #expect(r.store.record(forKey: datedKey) == nil)
        #expect(r.store.record(forKey: plainKey)?.providerID == "999", "Pass 1 undated key is outside onlineFoldedMemberKeys")
    }

    @Test func chooseForUnitMatchesAnchorByNormalizedTitleAndYearWhenAnchorIsPendingAndCacheGone() async throws {
        let r = try await UnitSurfaceRig.make(online: true)
        defer { r.finish() }
        try r.seedF1()
        // Anchor has only a pending-rescope row and no online_match_cache -> resolvedAnchorIdentity is nil.
        try r.storePoster(key: anchorKey, id: "200", title: "晴空物语2", year: 2013, locked: true, legacyLock: true)
        let database = try #require(r.library.database)
        try database.run("UPDATE artwork SET rescoped_to = ?, source_stamp = ? WHERE title_key = ?",
                         [.text(unitKey), .text(ArtworkStore.pendingRescopeStamp), .text(anchorKey)])
        try r.storePoster(key: unitKey, id: "200", title: "晴空物语2", year: 2013, locked: true)
        try r.decide(locked: true, kind: .split)

        let scope = SeriesUnitScope(anchorKey: anchorKey, season: 2)!
        // A different year still splits (does not falsely merge a remake).
        let remake = r.candidate("305", "晴空物语", year: 2015)
        let splitResult = await r.home.choose(remake, forUnit: scope, isAnchorCandidate: false)
        #expect(splitResult == .success(.split(unitKey: unitKey)))
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.decision == .split)

        // Picking an ordinary search result matching the anchor key's normalized title and year writes a locked merge.
        let ordinaryAnchor = r.candidate("100", "晴空物语 (2009)", year: 2009)
        let mergedResult = await r.home.choose(ordinaryAnchor, forUnit: scope, isAnchorCandidate: false)
        #expect(mergedResult == .success(.mergedIntoAnchor(anchorKey: anchorKey, season: 2)))
        let decision = try #require(r.store.unitDecision(anchorKey: anchorKey, season: 2))
        #expect(decision.decision == .merge && decision.userLocked)
        #expect(r.store.record(forKey: unitKey) == nil)
    }

    @Test func choosingAUserImageOnAnAutoSplitUnitLocksTheDecisionAndRestoreClearsIt() async throws {
        let r = try await UnitSurfaceRig.make(online: false)
        defer { r.finish() }
        try r.seedF1()
        try r.storePoster(key: anchorKey, id: "100", title: "晴空物语", year: 2009)
        try r.decide(locked: false, kind: .split)
        try r.storePoster(key: unitKey, id: "200", title: "晴空物语2", year: 2013)

        let unitTile = try r.title(unitKey)
        #expect(unitTile.isSplitUnit && !unitTile.isUserLocked)
        let imageFile = r.root.appendingPathComponent("unit-cover.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 11).write(to: imageFile)

        let result = await r.home.chooseImage(for: unitTile, at: imageFile)
        #expect((try? result.get()) != nil)
        #expect(r.store.record(forKey: unitKey)?.source == .user && r.store.record(forKey: unitKey)?.userLocked == true)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.userLocked == true, "user image on an auto-split unit locks its decision (S4)")
        #expect(try r.title(unitKey).isUserLocked)

        // Tile-wide restore on the split unit tile removes both the K#sN image lock and the locked decision (S3).
        let restored = await r.home.restoreAutomaticPoster(for: try r.title(unitKey))
        #expect((try? restored.get()) != nil)
        #expect(r.store.record(forKey: unitKey) == nil)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2) == nil)
    }

    @Test func evaluateAutoSplitsInvalidatesAnchorKeyDecisionCountForOpenDetailReload() async throws {
        let root = try ArtworkTestSupport.scratchFolder("u2-anchor-invalidate")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        defer {
            library.close()
            try? FileManager.default.removeItem(at: root)
        }
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        // Script `/3/tv/100` (1 season of 26) and `/3/tv/200` (1 season of 13) through a custom transport.
        let transport = U2SplitTransport()
        let service = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"))
        preferences.value.persistHistory = true
        preferences.value.onlinePosterMatching = true
        let home = FlayerHomeService(library: library, preferences: preferences, online: service,
                                     builder: HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }),
                                     discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0), isPassive: false)
        defer { home.model.reader.close() }
        home.applyPreferences()
        await home.settled()

        let artwork = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 5))
        try store.store(artwork, key: anchorKey, source: .online, provider: "tmdb", providerID: "100",
                        expiresAt: Date().addingTimeInterval(90 * 86_400), sourceStamp: "on",
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "晴空物语", matchedYear: 2009)
        var items: [ArtworkItem] = []
        for n in 1...3 {
            let s1URL = root.appendingPathComponent("动漫/（2009）晴空物语/第一季/Sky Tale S1 [0\(n)].mkv")
            let s2URL = root.appendingPathComponent("动漫/（2009）晴空物语/第二季/Sky Tale 2 [0\(n)].mkv")
            items.append(ArtworkItem(mediaID: Int64(n), url: s1URL, libraryTitle: s1URL.deletingPathExtension().lastPathComponent))
            items.append(ArtworkItem(mediaID: Int64(10 + n), url: s2URL, libraryTitle: s2URL.deletingPathExtension().lastPathComponent))
        }
        let anchorBefore = home.posters.decisions[anchorKey] ?? 0
        let unitBefore = home.posters.decisions[unitKey] ?? 0

        let result = await home.evaluateAutoSplits(anchorKey: anchorKey, items: items)
        #expect(result.didRun && result.splits.count == 1)
        #expect((home.posters.decisions[anchorKey] ?? 0) > anchorBefore, "U2: anchor key must be invalidated so an open K detail page reloads")
        #expect((home.posters.decisions[unitKey] ?? 0) > unitBefore)
    }

    // MARK: N2, N3, N10, T1 / N23 (BE2 fix round 2)

    @Test func tileWideUserImageOnOnlineFoldedTileKeepsFoldRestoresBothKeysAndPreserves062Read() async throws {
        let r = try await UnitSurfaceRig.make(online: false)
        defer { r.finish() }
        // Two distinct series folders matching the same TMDB TV entry (9102):
        // key1 is hand-matched (no online_match_cache row); key2 is automatic WITH an online_match_cache row whose
        // provider_id ("5555") differs from its artwork row's ("9102"), so any write/overwrite would be caught.
        let id1 = try r.addFile("动漫/Harbor Echo/Harbor Echo S01E01.mkv", played: true, identity: true)
        let id2 = try r.addFile("动漫/雾港的回声/雾港的回声 S01E02.mkv", played: true, identity: true)
        let key1 = "harborecho"
        let key2 = "雾港的回声"
        try r.storePoster(key: key1, id: "9102", title: "雾港的回声", year: 2018, locked: true)
        try r.storePoster(key: key2, id: "9102", title: "雾港的回声", year: 2018, locked: false)
        try r.store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: key2, kind: "series", provider: "tmdb", providerID: "5555",
            matchedTitle: "灯塔的约定", matchedYear: 2017, originalTitle: "Lighthouse Original",
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            posterPath: "/lighthouse.jpg", backdropPath: "/lighthouse-bg.jpg", overview: "Lighthouse overview",
            originalLanguage: "ja", isMiss: false,
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
            expiresAt: Date(timeIntervalSince1970: 1_805_000_000)
        ))
        #expect(r.store.onlineMatch(forKey: key1, kind: "series") == nil, "locked key initially has no online_match_cache row")
        #expect(r.store.onlineMatch(forKey: key2, kind: "series")?.providerID == "5555")

        func dumpOnlineMatchCache() throws -> [[String: SQLiteValue]] {
            let db = try SQLiteDatabase(path: r.library.databaseURL.path, readOnly: true)
            defer { db.close() }
            return try db.query("SELECT * FROM online_match_cache ORDER BY title_key, kind")
        }

        // Literal 0.6.2 (4f69eff) HomeLibraryReader SQL statement copied whole (including c_unit_roles subquery over online_match_cache).
        func read062HomeRows() throws -> [[String: SQLiteValue]] {
            let db = try SQLiteDatabase(path: r.library.databaseURL.path, readOnly: true)
            defer { db.close() }
            return try db.query("""
                SELECT m.id AS id, m.path AS path, m.title AS title, m.duration AS duration, m.last_played AS last_played,
                       m.resume_position AS resume_position, m.watched AS watched,
                       i.title AS i_title, i.alt_title AS i_alt_title, i.year AS i_year, i.season AS i_season, i.episode AS i_episode,
                       i.kind AS i_kind, i.guess AS i_guess, i.series_key AS i_series_key, i.source AS i_source,
                       a.user_locked AS a_user_locked, a.source AS a_source, a.provider AS a_provider, a.provider_id AS a_provider_id,
                       a.content_media AS a_content_media, a.content_genres AS a_content_genres,
                       a.matched_title AS a_matched_title, a.matched_year AS a_matched_year,
                       p.role AS p_role, p.series_key AS p_series_key, p.tmdb_ref AS p_tmdb_ref, p.updated_at AS p_updated_at,
                       (SELECT group_concat(title_key || char(31) || COALESCE(unit_role, '') || char(31) || COALESCE(anchor_key, '') || char(31) || COALESCE(content_media, ''), char(30)) FROM online_match_cache WHERE is_miss = 0 AND (unit_role IS NOT NULL OR anchor_key IS NOT NULL OR content_media IS NOT NULL)) AS c_unit_roles
                FROM media m
                LEFT JOIN media_identity i ON i.media_id = m.id
                LEFT JOIN artwork a ON a.title_key = i.series_key AND i.series_key != ''
                LEFT JOIN media_placement p ON p.path = m.path
                WHERE m.last_played IS NOT NULL
                ORDER BY m.last_played DESC, m.id DESC LIMIT ?
                """, [.integer(Int64(HomeLibraryReader.defaultRowLimit))])
        }

        let cacheBefore = try dumpOnlineMatchCache()
        let legacyBefore = try read062HomeRows()
        #expect(legacyBefore.count == 2)

        let reader = HomeLibraryReader(databaseURL: r.library.databaseURL)
        defer { reader.close() }
        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
        let before = builder.build(rows: reader.rows()).allTitles
        #expect(reader.queryCount == 1)
        #expect(before.count == 1)
        let foldedBefore = before[0]
        #expect(foldedBefore.key == key1 && foldedBefore.onlineFoldedMemberKeys == [key2])
        #expect(Set(foldedBefore.mediaIDs) == [id1, id2])

        // 1. Tile-wide 选择图片… writes .user rows with bound `fold_entry`, leaves `online_match_cache` byte-for-byte unchanged,
        // and keeps Home folded into ONE tile.
        let imageFile = r.root.appendingPathComponent("folded-user.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 14).write(to: imageFile)
        let imaged = await r.home.chooseImage(for: foldedBefore, at: imageFile)
        #expect((try? imaged.get()) != nil)

        #expect(try dumpOnlineMatchCache() == cacheBefore, "N2: setUserImage must leave online_match_cache byte-for-byte unchanged")
        for key in [key1, key2] {
            let rec = try #require(r.store.record(forKey: key))
            #expect(rec.source == .user && rec.userLocked)
            #expect(rec.provider.isEmpty && rec.providerID.isEmpty && rec.matchedTitle == nil && rec.contentFacts == nil,
                    ".user artwork rows must keep empty provider/provider_id/matched_title/content_facts for 0.6.2 compatibility")
        }

        let afterImage = builder.build(rows: reader.rows()).allTitles
        #expect(reader.queryCount == 2, "HomeLibraryReader stays one SQL statement per read")
        #expect(afterImage.count == 1, "N2: Home must still show ONE tile after tile-wide chooseImage on a Pass-3 folded tile")
        let foldedAfterImage = afterImage[0]
        #expect(foldedAfterImage.isUserLocked)
        #expect(foldedAfterImage.key == key1 && foldedAfterImage.onlineFoldedMemberKeys == [key2],
                "winner key must not change after tile-wide user image")
        #expect(Set(foldedAfterImage.mediaIDs) == [id1, id2])

        // 2. Literal 0.6.2 (4f69eff) full Home SQL read: identical before and after except the image columns themselves (c_unit_roles unchanged!).
        let legacyAfter = try read062HomeRows()
        #expect(legacyAfter.count == legacyBefore.count)
        let imageColumns: Set<String> = [
            "a_user_locked", "a_source", "a_provider", "a_provider_id",
            "a_content_media", "a_content_genres", "a_matched_title", "a_matched_year"
        ]
        for (beforeRow, afterRow) in zip(legacyBefore, legacyAfter) {
            #expect(Set(beforeRow.keys) == Set(afterRow.keys))
            for col in beforeRow.keys where !imageColumns.contains(col) {
                #expect(afterRow[col] == beforeRow[col], "0.6.2 column \(col) must stay identical before and after chooseImage")
            }
            #expect(afterRow["a_source"]?.stringValue == "user")
            #expect(afterRow["a_user_locked"]?.intValue == 1)
            #expect((afterRow["a_provider"]?.stringValue ?? "").isEmpty)
            #expect((afterRow["a_provider_id"]?.stringValue ?? "").isEmpty)
            #expect(afterRow["a_content_media"]?.stringValue == nil)
            #expect(afterRow["a_content_genres"]?.stringValue == nil)
            #expect(afterRow["a_matched_title"]?.stringValue == nil)
            #expect(afterRow["a_matched_year"]?.intValue == nil)
        }

        // 2b. A second tile-wide image preserves both the fold and the winner key `key1`.
        let secondImageFile = r.root.appendingPathComponent("folded-user-2.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 18).write(to: secondImageFile)
        #expect((try? await r.home.chooseImage(for: foldedAfterImage, at: secondImageFile).get()) != nil)
        #expect(try dumpOnlineMatchCache() == cacheBefore)
        let afterSecondImage = builder.build(rows: reader.rows()).allTitles
        #expect(afterSecondImage.count == 1 && afterSecondImage[0].key == key1 && afterSecondImage[0].onlineFoldedMemberKeys == [key2],
                "winner key must stay \(key1) after a second tile-wide image")

        // 3. Clearing thumbnail cache (清除缩略图缓存) wipes online_match_cache; check ONE tile and same winner separately.
        r.store.clearCache()
        #expect(try dumpOnlineMatchCache().isEmpty)
        let afterClearCache = builder.build(rows: reader.rows()).allTitles
        #expect(afterClearCache.count == 1, "N2: fold must survive clearCache")
        #expect(afterClearCache[0].key == key1 && afterClearCache[0].onlineFoldedMemberKeys == [key2])

        // 3b. Clearing downloaded posters (clearOnlineArtwork) also keeps ONE tile and the same winner key.
        _ = r.store.clearOnlineArtwork()
        #expect(try dumpOnlineMatchCache().isEmpty)
        let afterClearOnline = builder.build(rows: reader.rows()).allTitles
        #expect(afterClearOnline.count == 1, "N2: fold must survive clearOnlineArtwork")
        let foldedAfterClears = afterClearOnline[0]
        #expect(foldedAfterClears.isUserLocked)
        #expect(foldedAfterClears.key == key1 && foldedAfterClears.onlineFoldedMemberKeys == [key2])

        // 4. Tile-wide 恢复自动海报 after both clears reaches and unlocks BOTH keys (and clears fold_entry).
        let restored = await r.home.restoreAutomaticPoster(for: foldedAfterClears)
        #expect((try? restored.get()) != nil)
        #expect(r.store.record(forKey: key1) == nil && r.store.record(forKey: key2) == nil, "both keys must be unlocked after restore")
        let checkDB = try SQLiteDatabase(path: r.library.databaseURL.path, readOnly: true)
        let remainingFold = try checkDB.scalarInt("SELECT COUNT(*) FROM artwork WHERE fold_entry IS NOT NULL")
        checkDB.close()
        #expect(remainingFold == 0, "restore clears fold_entry along with the .user artwork rows")
    }

    @Test func tileWideUserImageKeepsFoldWhenOneKeyIsSeriesOnlyThroughContentMedia() async throws {
        // Round 4 item 1: one key with episode files and one key with a single movie-kind file (no online_match_cache row),
        // both matched to the same TMDB TV entry (`content_media = 'tv'`), must stay ONE folded tile after a tile-wide user
        // image and after each clear action, and restore must reach both keys.
        let r = try await UnitSurfaceRig.make(online: false)
        defer { r.finish() }
        let epID = try r.addFile("动漫/Harbor Echo/Harbor Echo S01E01.mkv", played: true, identity: true)
        let movieKindID = try r.addFile("动漫/雾港的回声.mkv", played: true, identity: true)
        let epKey = "harborecho"
        let movieKey = "雾港的回声"
        #expect(r.store.identity(mediaID: movieKindID)?.kind == .movie)
        try r.storePoster(key: epKey, id: "9102", title: "雾港的回声", year: 2018, locked: true)
        try r.storePoster(key: movieKey, id: "9102", title: "雾港的回声", year: 2018, locked: false)
        #expect(r.store.onlineMatch(forKey: epKey, kind: "series") == nil)
        #expect(r.store.onlineMatch(forKey: movieKey, kind: "series") == nil)

        let reader = HomeLibraryReader(databaseURL: r.library.databaseURL)
        defer { reader.close() }
        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
        let before = builder.build(rows: reader.rows()).allTitles
        #expect(before.count == 1 && before[0].key == epKey && before[0].onlineFoldedMemberKeys == [movieKey])
        #expect(Set(before[0].mediaIDs) == [epID, movieKindID])

        let imageFile = r.root.appendingPathComponent("tv-movie-fold.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 24).write(to: imageFile)
        #expect((try? await r.home.chooseImage(for: before[0], at: imageFile).get()) != nil)

        let afterImage = builder.build(rows: reader.rows()).allTitles
        #expect(afterImage.count == 1, "movie-kind key matched to TV must remain isSeries == true via fold_entry.media")
        #expect(afterImage[0].key == epKey && afterImage[0].onlineFoldedMemberKeys == [movieKey])

        _ = r.store.clearOnlineArtwork()
        let afterClearOnline = builder.build(rows: reader.rows()).allTitles
        #expect(afterClearOnline.count == 1 && afterClearOnline[0].key == epKey && afterClearOnline[0].onlineFoldedMemberKeys == [movieKey])

        r.store.clearCache()
        let afterClearCache = builder.build(rows: reader.rows()).allTitles
        #expect(afterClearCache.count == 1 && afterClearCache[0].key == epKey && afterClearCache[0].onlineFoldedMemberKeys == [movieKey])

        #expect((try? await r.home.restoreAutomaticPoster(for: afterClearCache[0]).get()) != nil)
        #expect(r.store.record(forKey: epKey) == nil && r.store.record(forKey: movieKey) == nil)
    }

    @Test func onlineRowWithNullContentMediaUsesCacheMediaForFoldEntryWithoutModifyingCache() async throws {
        // Round 4 item 2: an active `.online` row with NULL `content_media` whose key has `online_match_cache.content_media = 'tv'`
        // reads (never writes) that cache media inside `setUserImage`'s transaction and keeps ONE tile after a tile-wide image.
        let r = try await UnitSurfaceRig.make(online: false)
        defer { r.finish() }
        let id1 = try r.addFile("动漫/Harbor Echo/Harbor Echo S01E01.mkv", played: true, identity: true)
        let id2 = try r.addFile("动漫/雾港的回声/雾港的回声 S01E02.mkv", played: true, identity: true)
        let key1 = "harborecho"
        let key2 = "雾港的回声"
        let imgArt = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 25))
        // key1: active .online row with NULL content_media + cache row supplying `tv`.
        try r.store.store(imgArt, key: key1, source: .online, provider: "tmdb", providerID: "9102",
                          contentFacts: nil, matchedTitle: "雾港的回声", matchedYear: 2018)
        try r.store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: key1, kind: "series", provider: "tmdb", providerID: "9102",
            matchedTitle: "雾港的回声", matchedYear: 2018,
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            isMiss: false, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
            expiresAt: Date(timeIntervalSince1970: 1_805_000_000)
        ))
        // key2: normal .online row with `content_media = 'tv'`.
        try r.storePoster(key: key2, id: "9102", title: "雾港的回声", year: 2018, locked: false)

        let db = try #require(r.library.database)
        let cacheBefore = try db.query("SELECT * FROM online_match_cache ORDER BY title_key, kind")
        let reader = HomeLibraryReader(databaseURL: r.library.databaseURL)
        defer { reader.close() }
        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
        let before = builder.build(rows: reader.rows()).allTitles
        #expect(before.count == 1 && Set(before[0].mediaIDs) == [id1, id2])

        let imageFile = r.root.appendingPathComponent("null-media-user.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 26).write(to: imageFile)
        #expect((try? await r.home.chooseImage(for: before[0], at: imageFile).get()) != nil)

        #expect(try db.query("SELECT * FROM online_match_cache ORDER BY title_key, kind") == cacheBefore,
                "reading cache media inside setUserImage must leave online_match_cache byte-for-byte unchanged")
        let afterImage = builder.build(rows: reader.rows()).allTitles
        #expect(afterImage.count == 1 && Set(afterImage[0].mediaIDs) == [id1, id2])

        r.store.clearCache()
        let afterClear = builder.build(rows: reader.rows()).allTitles
        #expect(afterClear.count == 1 && Set(afterClear[0].mediaIDs) == [id1, id2])
        #expect((try? await r.home.restoreAutomaticPoster(for: afterClear[0]).get()) != nil)
        #expect(r.store.record(forKey: key1) == nil && r.store.record(forKey: key2) == nil)
    }

    @Test func tileWideUserImagePreservesWinnerKeyWhenNoKeyWasHandMatched() async throws {
        // Round 4 item 3: in the F3 shape where NEITHER key was hand-matched before the image,
        // the winner key must remain identical across first image, second image, clearCache, and clearOnlineArtwork.
        let r = try await UnitSurfaceRig.make(online: false)
        defer { r.finish() }
        let id1 = try r.addFile("动漫/（2011）时轨之门/ 0/【01】【零点的回响】.mkv", played: true, identity: false)
        let id2 = try r.addFile("动漫/（2011）时轨之门/ 0/【02】【闭合曲线的碑文】.mkv", played: true, identity: false)
        let keyA = "零点的回响"
        let keyB = "时轨之门0"
        var recA = MediaIdentityRecord(mediaID: id1, parsed: ParsedMediaTitle())
        recA.title = "零点的回响"; recA.kind = .episode; recA.season = 1; recA.episode = 1; recA.seriesKey = keyA; recA.source = .nfo
        var recB = MediaIdentityRecord(mediaID: id2, parsed: ParsedMediaTitle())
        recB.title = "时轨之门 0"; recB.kind = .episode; recB.season = 1; recB.episode = 2; recB.seriesKey = keyB; recB.source = .nfo
        try r.store.saveIdentity(recA)
        try r.store.saveIdentity(recB)
        try r.storePoster(key: keyA, id: "9102", title: "时轨之门 0", year: 2018, locked: false)
        try r.storePoster(key: keyB, id: "9102", title: "时轨之门 0", year: 2018, locked: false)

        let reader = HomeLibraryReader(databaseURL: r.library.databaseURL)
        defer { reader.close() }
        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
        let before = builder.build(rows: reader.rows()).allTitles
        #expect(before.count == 1)
        let winnerKey = before[0].key
        let memberKeys = before[0].onlineFoldedMemberKeys
        #expect(winnerKey == keyB && memberKeys == [keyA])

        let img1 = r.root.appendingPathComponent("f3-user-1.png")
        let img2 = r.root.appendingPathComponent("f3-user-2.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 27).write(to: img1)
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 28).write(to: img2)

        #expect((try? await r.home.chooseImage(for: before[0], at: img1).get()) != nil)
        let afterImg1 = builder.build(rows: reader.rows()).allTitles
        #expect(afterImg1.count == 1 && afterImg1[0].key == winnerKey && afterImg1[0].onlineFoldedMemberKeys == memberKeys)

        #expect((try? await r.home.chooseImage(for: afterImg1[0], at: img2).get()) != nil)
        let afterImg2 = builder.build(rows: reader.rows()).allTitles
        #expect(afterImg2.count == 1 && afterImg2[0].key == winnerKey && afterImg2[0].onlineFoldedMemberKeys == memberKeys)

        r.store.clearCache()
        let afterCache = builder.build(rows: reader.rows()).allTitles
        #expect(afterCache.count == 1 && afterCache[0].key == winnerKey && afterCache[0].onlineFoldedMemberKeys == memberKeys)

        _ = r.store.clearOnlineArtwork()
        let afterOnline = builder.build(rows: reader.rows()).allTitles
        #expect(afterOnline.count == 1 && afterOnline[0].key == winnerKey && afterOnline[0].onlineFoldedMemberKeys == memberKeys)
    }

    @Test func userImageFoldEntryEdgeCasesAnd062RewriteInvalidation() async throws {
        let r = try await UnitSurfaceRig.make(online: false)
        defer { r.finish() }
        let id1 = try r.addFile("动漫/Harbor Echo/Harbor Echo S01E01.mkv", played: true, identity: true)
        let id2 = try r.addFile("动漫/雾港的回声/雾港的回声 S01E02.mkv", played: true, identity: true)
        let id3 = try r.addFile("动漫/时轨之门/时轨之门 S01E01.mkv", played: true, identity: true)
        _ = (id1, id2, id3)
        let key1 = "harborecho"
        let key2 = "雾港的回声"
        let key3 = "时轨之门"

        let reader = HomeLibraryReader(databaseURL: r.library.databaseURL)
        defer { reader.close() }
        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
        let imageA = r.root.appendingPathComponent("imgA.png")
        let imageB = r.root.appendingPathComponent("imgB.png")
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 15).write(to: imageA)
        try ArtworkTestSupport.png(width: 300, height: 450, seed: 16).write(to: imageB)

        // (a) A 0.6.2-era `.user` image without `fold_entry` (NULL) does NOT fold even if a stale `online_match_cache` row
        // matches another tile's online entry (finding A2 scenario).
        try r.store.saveOnlineMatch(OnlineMatchCacheRecord(
            titleKey: key1, kind: "series", provider: "tmdb", providerID: "9102",
            matchedTitle: "时轨之门", matchedYear: 2018,
            contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
            isMiss: false, fetchedAt: Date(), expiresAt: Date().addingTimeInterval(30 * 86_400)
        ))
        _ = try r.store.setUserImage(try ArtworkImageNormalizer.normalize(fileAt: imageA), key: key1)
        try r.storePoster(key: key3, id: "9102", title: "时轨之门", year: 2018, locked: false)
        let afterLegacyUser = builder.build(rows: reader.rows()).allTitles
        #expect(Set(afterLegacyUser.map(\.key)) == [key1, key2, key3],
                "0.6.2 .user image without fold_entry must not fold via stale online_match_cache (A2)")

        // (b) Tile-wide match to tmdb 200 -> 0.7.0 setUserImage writes bound fold_entry -> folds key1 + key2, never key3 (tmdb 9102)!
        try r.store.revertUserChoice(key: key1)
        try r.storePoster(key: key1, id: "200", title: "雾港的回声", year: 2018, locked: true)
        try r.storePoster(key: key2, id: "200", title: "雾港的回声", year: 2018, locked: false)
        _ = try r.store.setUserImage(try ArtworkImageNormalizer.normalize(fileAt: imageA), key: key1)
        _ = try r.store.setUserImage(try ArtworkImageNormalizer.normalize(fileAt: imageA), key: key2)
        let foldedTwo = builder.build(rows: reader.rows()).allTitles
        #expect(foldedTwo.count == 2, "key1+key2 fold via fold_entry=200; key3 stays separate despite key1's stale cache=9102")
        let echoTile = try #require(foldedTwo.first { $0.key == key1 || $0.key == key2 })
        #expect(Set([echoTile.key] + echoTile.onlineFoldedMemberKeys) == [key1, key2])

        // (c) Replacing a 0.7.0 `.user` image a second time in 0.7.0 preserves valid fold_entry re-bound to the new file.
        _ = try r.store.setUserImage(try ArtworkImageNormalizer.normalize(fileAt: imageB), key: key1)
        let afterSecondImage = builder.build(rows: reader.rows()).allTitles
        #expect(afterSecondImage.count == 2, "replacing a .user image in 0.7.0 preserves valid fold_entry")

        // (d) Simulate 0.6.2's own `setUserImage` upsert rewriting key1 with a new `file` while leaving the unknown
        // `fold_entry` column untouched: stale file binding MUST NOT fold.
        let db = try #require(r.library.database)
        let nowStamp = Date().timeIntervalSince1970
        try db.run("""
            INSERT INTO artwork (title_key, source, provider, provider_id, file, file_size, width, height, source_stamp, fetched_at, expires_at, attempts, user_locked, last_used_at, content_media, content_genres, matched_title, matched_year)
            VALUES (?, 'user', '', '', 'legacy-062-newfile.png', 123, 300, 450, '', ?, NULL, 0, 1, ?, NULL, NULL, NULL, NULL)
            ON CONFLICT(title_key) DO UPDATE SET
                source=excluded.source, provider=excluded.provider, provider_id=excluded.provider_id, file=excluded.file,
                file_size=excluded.file_size, width=excluded.width, height=excluded.height, source_stamp=excluded.source_stamp,
                fetched_at=excluded.fetched_at, expires_at=excluded.expires_at, attempts=excluded.attempts,
                user_locked=excluded.user_locked, last_used_at=excluded.last_used_at,
                content_media=excluded.content_media, content_genres=excluded.content_genres,
                matched_title=excluded.matched_title, matched_year=excluded.matched_year
            """, [.text(key1), .real(nowStamp), .real(nowStamp)])
        let after062Rewrite = builder.build(rows: reader.rows()).allTitles
        #expect(Set(after062Rewrite.map(\.key)) == [key1, key2, key3],
                "stale fold_entry whose file binding no longer matches after a 0.6.2 rewrite must not fold")

        // (e) A split unit key `K#s2` NEVER gets `fold_entry`.
        try r.seedF1()
        try r.decide(locked: false, kind: .split)
        try r.storePoster(key: unitKey, id: "200", title: "晴空物语2", year: 2013, locked: false)
        _ = try r.store.setUserImage(try ArtworkImageNormalizer.normalize(fileAt: imageA), forUnit: SeriesUnitScope(anchorKey: anchorKey, season: 2)!)
        let unitFoldRow = try db.query("SELECT fold_entry FROM artwork WHERE title_key = ?", [.text(unitKey)]).first
        #expect(unitFoldRow?["fold_entry"]?.stringValue == nil, "split unit key K#sN must never receive fold_entry")

        // (f) Non-`.user` artwork rows ignore `fold_entry` whatever it holds, AND replacing a `.generated` row with
        // `setUserImage` leaves `fold_entry` NULL so the key does not fold.
        let genArt = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 17))
        try r.store.revertUserChoice(key: key1)
        let genRec = try r.store.store(genArt, key: key1, source: .generated, sourceStamp: "gen|1")
        let fakeEncoded = try #require(ArtworkFoldEntry(provider: "tmdb", media: .tv, providerID: "200", matchedTitle: "雾港的回声").encode(boundToFile: genRec.fileName))
        try db.run("UPDATE artwork SET fold_entry = ? WHERE title_key = ?", [.text(fakeEncoded), .text(key1)])
        let afterGenFold = builder.build(rows: reader.rows()).allTitles
        #expect(Set(afterGenFold.map(\.key)) == [key1, key2, key3, anchorKey, unitKey],
                "non-.user rows must ignore fold_entry even if the column is populated")
        _ = try r.store.setUserImage(try ArtworkImageNormalizer.normalize(fileAt: imageB), key: key1)
        let replacedGenRow = try db.query("SELECT fold_entry FROM artwork WHERE title_key = ?", [.text(key1)]).first
        #expect(replacedGenRow?["fold_entry"]?.stringValue == nil,
                "replacing a .generated row with a user image must leave fold_entry NULL")
        let afterReplacedGen = builder.build(rows: reader.rows()).allTitles
        #expect(Set(afterReplacedGen.map(\.key)) == [key1, key2, key3, anchorKey, unitKey],
                "user image replacing a .generated row must not fold")

        // (g) History off: chooseImage writes `.user` row with consistent `fold_entry` and touches zero cache rows.
        let cacheBeforeHistoryOff = try db.query("SELECT * FROM online_match_cache ORDER BY title_key, kind")
        r.preferences.value.persistHistory = false
        r.home.applyPreferences()
        await r.home.settled()
        let key2Tile = try #require(builder.build(rows: reader.rows()).allTitles.first { $0.key == key2 })
        let offResult = await r.home.chooseImage(for: key2Tile, at: imageB)
        #expect((try? offResult.get()) != nil)
        let key2FoldRow = try db.query("SELECT file, fold_entry FROM artwork WHERE title_key = ?", [.text(key2)]).first
        let key2Decoded = ArtworkFoldEntry.decode(key2FoldRow?["fold_entry"]?.stringValue, boundToFile: key2FoldRow?["file"]?.stringValue ?? "")
        #expect(key2Decoded?.provider == "tmdb" && key2Decoded?.providerID == "200" && key2Decoded?.media == .tv)
        #expect(try db.query("SELECT * FROM online_match_cache ORDER BY title_key, kind") == cacheBeforeHistoryOff)
    }

    @Test func absorbedGroupsYearLessFileIsNeverRekeyedOntoPass3Winner() async throws {
        let r = try await UnitSurfaceRig.make(online: true)
        defer { r.finish() }
        // Winner A (locked TMDB 501) + Absorbed Group B (雾港的回声|2015 + Pass-1 undated 雾港的回声 S01E05.mkv).
        let aID = try r.addFile("动漫/时轨之门 (2015)/时轨之门 S01E01.mkv", played: true, identity: true)
        let bDatedID = try r.addFile("动漫/雾港的回声 (2015)/雾港的回声 S01E02.mkv", played: true, identity: true)
        let bPlainID = try r.addFile("动漫/雾港的回声 S01E05.mkv", played: true, identity: true)
        let aKey = "时轨之门|2015"
        let bDatedKey = "雾港的回声|2015"
        let bPlainKey = "雾港的回声"
        try r.storePoster(key: aKey, id: "501", title: "时轨之门", year: 2015, locked: true)
        try r.storePoster(key: bDatedKey, id: "501", title: "时轨之门", year: 2015, locked: false)

        let tile = try r.title(aKey)
        #expect(tile.key == aKey)
        #expect(tile.onlineFoldedMemberKeys == [bDatedKey])
        #expect(tile.artworkItems.map(\.mediaID) == [aID], "N3: absorbed group's undated file must stay out of winner's artworkItems")

        // Tile-wide match locks [aKey, bDatedKey] only; running poster pipeline on winner must NEVER re-key bPlainID to aKey!
        let matched = await r.home.choose(r.candidate("502", "时轨之门", year: 2015), for: tile)
        #expect((try? matched.get()) != nil)
        #expect(r.store.record(forKey: aKey)?.providerID == "502")
        #expect(r.store.record(forKey: bDatedKey)?.providerID == "502")
        #expect(r.store.record(forKey: bPlainKey) == nil, "Pass-1 key of absorbed group is not a Pass-3 lock target")
        let resolver = try #require(r.home.resolver)
        _ = await resolver.resolve(seriesKey: tile.key, items: tile.artworkItems, onlineAllowed: false)
        #expect(r.store.identity(mediaID: bPlainID)?.seriesKey == bPlainKey, "N3: absorbed undated file must keep its own series_key")
        #expect(r.store.identity(mediaID: bDatedID)?.seriesKey == bDatedKey)
    }

    @Test func realHomeServicePosterStoreTriggerSplitsInvalidatesAnchorAndUnitRefreshesHomeAndRunsOnce() async throws {
        // T1 + N23: exercises the REAL `onUnitDecisionsChanged` closure installed by `FlayerHomeService.init`
        // with a subscribed split-eligible tile on `home.posters`.
        let root = try ArtworkTestSupport.scratchFolder("t1-real-home-handler")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let transport = U2SplitTransport()
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let online = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"))
        preferences.value.persistHistory = true
        preferences.value.onlinePosterMatching = true
        let home = FlayerHomeService(library: library, preferences: preferences, online: online,
                                     builder: HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }),
                                     isPassive: false)
        defer {
            home.model.reader.close()
            store.close()
            library.close()
            try? FileManager.default.removeItem(at: root)
        }

        // Seed 2 played S1 + 2 played S2 F1 files and an unlocked TMDB anchor match.
        for n in 1...2 {
            for rel in ["动漫/（2009）晴空物语/第一季/Sky Tale S1 [0\(n)].mkv", "动漫/（2009）晴空物语/第二季/Sky Tale 2 [0\(n)].mkv"] {
                let url = root.appendingPathComponent(rel)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data([1]).write(to: url)
                library.noteOpened(source: MediaSource(url: url))
            }
        }
        let anchorImg = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 5))
        try store.store(anchorImg, key: anchorKey, source: .online, provider: "tmdb", providerID: "100",
                        expiresAt: Date().addingTimeInterval(90 * 86_400), sourceStamp: "on",
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "晴空物语", matchedYear: 2009)

        home.start()
        await home.settled()
        try #require(await wait { home.model.model.allTitles.count == 1 })
        let anchorTile = try #require(home.model.model.allTitles.first { $0.key == anchorKey })
        #expect((home.posters.decisions[anchorKey] ?? 0) == 0 && (home.posters.decisions[unitKey] ?? 0) == 0)

        // Subscribe on the real `home.posters` (leaving FlayerHomeService.init's real handler intact!).
        let collector = UpdateCollector(home.posters, anchorTile)
        try #require(await wait { collector.updates.count >= 1 })
        try #require(await wait { home.model.model.allTitles.count == 2 })
        // D3 / Round 4 item 10: drain auto-split tasks and settle, then wait (bounded) until `isIdle` and the
        // observable state (decisions + published poster files) stays unchanged across two consecutive polls after idle.
        await home.posters.waitForAutoSplits()
        await home.settled()
        var previousSnapshot: ([String: Int], URL?)?
        try #require(await wait {
            guard home.posters.isIdle else { previousSnapshot = nil; return false }
            let current = (home.posters.decisions, home.posters.publishedFile(for: anchorTile))
            if let prev = previousSnapshot, prev.0 == current.0, prev.1 == current.1 {
                return true
            }
            previousSnapshot = current
            return false
        })
        await home.posters.waitForAutoSplits()
        try #require(await wait { home.posters.isIdle })

        #expect(store.unitDecision(anchorKey: anchorKey, season: 2)?.providerID == "200")
        #expect(Set(home.model.model.allTitles.map(\.key)) == [anchorKey, unitKey], "real handler refreshes Home into 2 tiles")
        #expect((home.posters.decisions[anchorKey] ?? 0) == 1, "real handler bumps anchor decision count so an open page reloads")
        #expect((home.posters.decisions[unitKey] ?? 0) == 1, "real handler invalidates split unit key")
        #expect(home.posters.autoSplitPassesStarted == 1, "N23: announcing split must not erase checkedAutoSplit[K] or run a 2nd pass")
        await collector.finish()
    }

    @Test func automaticRevertAnnouncesAnchorAndUnitInvalidationAndRefreshesHome() async throws {
        // N10: when a pass reverts an unlocked split, Home refreshes back to 1 tile and both K and K#s2 are invalidated.
        let root = try ArtworkTestSupport.scratchFolder("n10-revert-announce")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let store = try #require(library.artworkStore)
        let transport = U2SplitTransport()
        let clock = FakeArtworkClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let online = OnlineArtworkService.fake(transport: transport, clock: clock, keys: .fake(saved: OnlineFixtures.key))
        let preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"))
        preferences.value.persistHistory = true
        preferences.value.onlinePosterMatching = true
        let home = FlayerHomeService(library: library, preferences: preferences, online: online,
                                     builder: HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }),
                                     isPassive: false)
        defer {
            home.model.reader.close()
            store.close()
            library.close()
            try? FileManager.default.removeItem(at: root)
        }

        var items: [ArtworkItem] = []
        for n in 1...2 {
            for rel in ["动漫/（2009）晴空物语/第一季/Sky Tale S1 [0\(n)].mkv", "动漫/（2009）晴空物语/第二季/Sky Tale 2 [0\(n)].mkv"] {
                let url = root.appendingPathComponent(rel)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data([1]).write(to: url)
                library.noteOpened(source: MediaSource(url: url))
                if let row = library.item(for: url) {
                    items.append(ArtworkItem(mediaID: row.id, url: url, libraryTitle: url.deletingPathExtension().lastPathComponent))
                }
            }
        }
        let anchorImg = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 5))
        try store.store(anchorImg, key: anchorKey, source: .online, provider: "tmdb", providerID: "100",
                        expiresAt: Date().addingTimeInterval(90 * 86_400), sourceStamp: "on",
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "晴空物语", matchedYear: 2009)
        try store.saveUnitDecision(
            SeriesUnitDecision(anchorKey: anchorKey, season: 2, decision: .split, provider: "tmdb", providerID: "200",
                               media: .tv, matchedTitle: "晴空物语2", matchedYear: 2013, userLocked: false, decidedAt: Date()),
            persistHistory: true)
        try store.store(anchorImg, key: unitKey, source: .online, provider: "tmdb", providerID: "200",
                        expiresAt: Date().addingTimeInterval(90 * 86_400), sourceStamp: "on",
                        contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: "晴空物语2", matchedYear: 2013)

        home.start()
        await home.settled()
        try #require(await wait { home.model.model.allTitles.count == 2 })

        // Cache contrary TMDB anchor details containing season 2 -> pass reverts the unlocked split and announces it.
        let lang = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let contrary = TMDBTitleDetails(title: "晴空物语", originalTitle: "Sky Tale", releaseDate: "2009-04-05",
                                        seasons: [TMDBSeasonSummary(seasonNumber: 1, episodeCount: 26),
                                                  TMDBSeasonSummary(seasonNumber: 2, episodeCount: 13)])
        let entry = TitleDetailCache.Entry(value: contrary, expiresAt: Date().addingTimeInterval(86_400))
        store.detailCache.write(try JSONEncoder().encode(entry), key: "tv/100/\(lang)", extension: "json", generation: store.currentGeneration)

        let anchorDecBefore = home.posters.decisions[anchorKey] ?? 0
        let unitDecBefore = home.posters.decisions[unitKey] ?? 0
        let result = await home.evaluateAutoSplits(anchorKey: anchorKey, items: items)
        #expect(result.didRun && result.splits.isEmpty && result.reverted == [SeriesUnitScope(anchorKey: anchorKey, season: 2)!])
        #expect((home.posters.decisions[anchorKey] ?? 0) > anchorDecBefore, "N10: anchor decision bumped for open detail reload")
        #expect((home.posters.decisions[unitKey] ?? 0) > unitDecBefore, "N10: reverted unit key invalidated")
        try #require(await wait { home.model.model.allTitles.count == 1 })
        #expect(home.model.model.allTitles.map(\.key) == [anchorKey])
    }
}

private final class U2SplitTransport: ArtworkTransport, @unchecked Sendable {
    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        if request.isImage {
            return ArtworkHTTPResponse(status: 200, body: ArtworkTestSupport.jpeg(width: 500, height: 750, seed: 8))
        }
        func json(_ obj: Any) -> ArtworkHTTPResponse {
            ArtworkHTTPResponse(status: 200, body: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data())
        }
        let path = request.url.path
        if path == "/3/configuration" {
            return json(["images": ["secure_base_url": "https://image.tmdb.org/t/p/", "poster_sizes": ["w92", "w500", "original"]]])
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
        return ArtworkHTTPResponse(status: 404)
    }
}
