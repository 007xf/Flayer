import Foundation
import Testing
@testable import Flayer

private let anchorKey = "晴空物语|2009"
private let unitKey = "晴空物语|2009#s2"
private let seasonTwo = SeriesUnitScope(anchorKey: anchorKey, season: 2)!

// Counter-example -> how it is handled -> test. (`d1-refute.md` = D1, `d2-refute.md` = D2; "UnitScopeDetail" = UnitScopeDetailTests, ...)
//
// D1 1  year rule rejects the 2013 entry           -> composite floor `candidate year >= anchor year - 1`, query year nil
//                                                    -> AutoSplitMatcherAndResolverTests.f1HappyPathSplitsStandaloneSequelOverSeasonEntryAndPreservesPrivacy,
//                                                       .step4RejectsSeasonOnlyEntryEarlierYearAndSameID, .yearAgreesDropsLaterSequelWhenFolderYearIsPassed,
//                                                       AutoSplitPassTests.f1SplitsWhenAnchorLacksSeason2AndA2013EntryWith13EpisodesExists
// D1 2  Bangumi / TVmaze anchors split everything  -> positive evidence only (TMDB anchor and a fetched season list lacking N)
//                                                    -> AutoSplitPassTests.noSplitForBangumiAnchor, AutoSplitMatcherAndResolverTests.nonTMDBOfflineFetchFailedAndLockedAnchorsKeep062Behaviour
// D1 3  predecessor page (local and drive) lists   -> the reader, the discoverer and the drive source skip a split folder and offer it as a
//       the split folder as a season                  related group -> UnitScopeDetailTests.predecessorPageExcludesSplitSeasonAfterDiscovery,
//                                                       .driveSiblingSeasonExcludedAndOfferedAsRelated, .driveFolderOfSplitSeasonReadsAsUnit,
//                                                       .relatedSplitGroupSurvivesTitleDetailModelRecompute
// D1 4  new, unplayed, history-off files           -> the unit is derived at read time from (K, N), nothing is rewritten
//                                                    -> UnitScopeHomeTests.laterAddedFileLandsInUnit, .historyOffRowLandsInUnit,
//                                                       .aRowWithoutIdentityAndWithoutAnyArtworkStillSplits, UnitScopeDetailTests.unitPageReadsExactlyItsFolderAsSeason1IncludingUnplayed,
//                                                       AutoSplitPassTests.libraryRowsOfAFolderAreDirectChildrenOnlyAndEscaped
// D1 5  a wrong automatic split can not be undone  -> a locked `merge` decision that the pass never overrides; restore deletes it
//                                                    -> d1r5_aWrongAutomaticSplitIsUndoneByALockedMergeAndNoPassSplitsItAgain,
//                                                       AutoSplitPassTests.lockedMergeIsNeverOverriddenAndRestoreLetsThePassDecideAgain,
//                                                       UnitScreenSurfaceTests.chooseAnchorCandidateFromUnitPageWritesLockedMergeAndReturnsNavigation
// D1 6  the decision flips back or is lost         -> sticky row in its own table, outside every cache
//                                                    -> AutoSplitPassTests.decisionIsStickyAcrossExpiredCacheAndOffline, .aFreshContraryAnswerRevertsOnlyAnUnlockedSplit,
//                                                       UnitDecisionStoreTests.theCacheClearingActionsKeepTheDecision
// D1 7  file count is the wrong measure            -> distinct episode numbers, extras ignored, only for the first decision
//                                                    -> AutoSplitMatcherAndResolverTests.duplicatesExtrasSpecialsToleranceAndNearCountFitWorkAsDecided
// D1 8  0.6.2 opens a database of the new build    -> additive schema, no `user_version` bump; 0.6.2's queries still work
//                                                    -> d1r8_theNewBuildKeepsEveryOldColumnAndTheSchemaVersion, Migration070ScopesTests.reader062QueriesStillWork,
//                                                       .aDatabaseWrittenByTheOldBuildOpensWithoutTheNewColumn
// D1 9  conventional libraries                     -> a season written in the file name is never a candidate; zero extra requests
//                                                    -> AutoSplitPassTests.conventionalLibraryMakesNoExtraRequestAndModelUnchanged, .noSplitWhenSeasonComesFromS02E01InFileName,
//                                                       UnitScopeHomeTests.conventionalLibraryIsUnchangedByAnEmptyDecisionTable,
//                                                       UnitScreenSurfaceTests.hasMultipleUnitsForF1AndNotForOneSeason
// D1 10 privacy, history off, offline              -> only "anchor title N", the alternate title and earlier ids are sent; nothing with history off
//                                                    -> AutoSplitPassTests.historyOffWritesNothing, .noSplitOffline, .detailTriggerStaysSilentForUnitsHistoryOffAndPassive,
//                                                       .f1SplitsWhenAnchorLacksSeason2AndA2013EntryWith13EpisodesExists (request text)
// D2 C1 tile-wide match from the detail poster     -> unit scope only from the explicit `匹配本季…` or a tile that already is a unit
//                                                    -> d2rC1_aTileWideMatchOnATwoFolderShowStaysTileWide, UnitHandMatchTests.aTileWideMatchOnAnOrdinaryTwoSeasonShowSplitsNothing
// D2 C2 files that are not in the rewrite          -> never rewrite `series_key`; the unit is derived by (K, N)
//                                                    -> UnitHandMatchTests.aUnitKeyIsNeverWrittenOntoAFile, UnitScopeHomeTests.laterAddedFileLandsInUnit
// D2 C3 unit season read as the entry's season     -> a split unit reads as season 1 of its entry, episode numbers unchanged
//                                                    -> UnitScopeHomeTests.splitGivesTwoTitlesAndUnitReadsSeason1, UnitScopeDetailTests.unitPageReadsExactlyItsFolderAsSeason1IncludingUnplayed
// D2 C4 migration false positive (same work)      -> local, exact evidence only
//                                                    -> Migration070ScopesTests.c4SameWorkLockedOnPurposeLeftAlone and the leftAlone... cases
// D2 C5 migration marker wiped                     -> `artwork.rescoped_to`, no clear path removes it
//                                                    -> Migration070ScopesTests.markerSurvivesEveryClearPath
// D2 C6 unlock without deleting leaves the poster  -> pending row reads unlocked and expired, `run` re-resolves
//                                                    -> Migration070ScopesTests.pendingRowReadsUnlockedAndExpiredAndRunReResolves, .theRescopedRowReadsAsUnlockedAndExpiredEverywhere
// D2 C7 history off, matching off, offline         -> `choose` throws, the migration never runs with history off and runs when it is switched on
//                                                    -> UnitHandMatchTests.withHistoryOffNothingIsWrittenAndRestoreStillWorks, .aTileWideMatchWithHistoryOffOrMatchingOffWritesNothing,
//                                                       Migration070ScopesTests.atLaunchTheMigrationRunsOnceBeforeHomeStartsAndNeverWithHistoryOff,
//                                                       UnitScreenSurfaceTests.withHistoryOffTheUnitActionsWriteNothing
// D2 C8 conventional libraries                     -> migration and dialog seed touch nothing
//                                                    -> Migration070ScopesTests.leftAlone... cases, UnitScopeHomeTests.conventionalLibraryIsUnchangedByAnEmptyDecisionTable
// D2 C9 restore on a unit                          -> deletes the `K#sN` lock and the decision row; the pass may decide again
//                                                    -> UnitHandMatchTests.restoringAUnitDeletesTheLockAndTheDecision, AutoSplitPassTests.lockedMergeIsNeverOverriddenAndRestoreLetsThePassDecideAgain,
//                                                       UnitScreenSurfaceTests.isSelectedUnitLockedAfterSeasonScopedMatchAndFalseAfterRestore
// D2 C10 fold meets a locked unit                  -> a unit is never folded into its anchor; a tile-wide match on a folded tile writes every member key
//                                                    -> d2rC10_tileWideMatchOnFoldedTileLocksEveryMember, OnlineEntryFoldTests.splitUnitNeverFoldsIntoAnchorEvenWithAnchorID,
//                                                       UnitHandMatchTests.aTileFoldedFromTwoKeysLocksBothWithOnePosterRequest
// F3   two keys, one online entry                  -> migrate061Identities parsed the stored drive URL with parse(path:), which does not
//                                                    percent-decode -> parse(url: MediaLibrary.url(fromStored:)); OnlineEntryFoldTests.migrate061FixesPercentEncodedDriveKeysIdempotently

/// The counter-examples of the two refutation notes that no earlier suite covered, one test each, named after the counter-example.
@MainActor
@Suite("Counter-examples of the season units", .serialized)
struct UnitCounterExampleTests {
    @Test func d1r5_aWrongAutomaticSplitIsUndoneByALockedMergeAndNoPassSplitsItAgain() async throws {
        let r = try await UnitSurfaceRig.make(online: true)
        defer { r.finish() }
        try r.seedF1()
        try r.storePoster(key: anchorKey, id: "100", title: "晴空物语", year: 2009)
        try r.decide()   // the automatic (unlocked) split of the pass
        try r.storePoster(key: unitKey, id: "200", title: "晴空物语2", year: 2013)
        #expect(r.titles().allTitles.map(\.key).sorted() == [anchorKey, unitKey].sorted(), "two tiles after the automatic split")

        // The user opens the unit's page and picks the anchor's own entry.
        let unitPage = try await r.page(unitKey)
        let anchorRow = try #require(unitPage.unitMatchContext()?.anchorCandidate)
        #expect(anchorRow.providerID == "100", "K's own entry is the candidate that is always in the list")
        let outcome = await unitPage.matchSelectedUnit(anchorRow, isAnchorCandidate: true)
        #expect(outcome == .success(.mergedIntoAnchor(anchorKey: anchorKey, season: 2)))
        let titles = r.titles().allTitles
        #expect(titles.map(\.key) == [anchorKey], "one tile again")
        #expect(titles.first?.items.contains { $0.season == 2 } == true, "episode 1 of the second folder is season 2 of the anchor again")

        // The next pass over every file does not split it again, and asks nothing (a locked decision wins before any request).
        let requests = r.transport.count
        let artworkItems = r.titles().allTitles[0].items.map { ArtworkItem(mediaID: $0.id, url: $0.url, libraryTitle: $0.title) }
        let again = await r.home.evaluateAutoSplits(anchorKey: anchorKey, items: artworkItems)
        #expect(again.splits.isEmpty && r.transport.count == requests)
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2)?.decision == .merge)

        // Restore removes the lock; the decision is the pass's again.
        let restored = await r.home.restoreAutomaticUnit(seasonTwo)
        #expect(restored == .success(.mergedIntoAnchor(anchorKey: anchorKey, season: 2)))
        #expect(r.store.unitDecision(anchorKey: anchorKey, season: 2) == nil)
    }

    @Test func d1r8_theNewBuildKeepsEveryOldColumnAndTheSchemaVersion() async throws {
        let r = try await UnitSurfaceRig.make()
        defer { r.finish() }
        let database = try SQLiteDatabase(path: r.library.databaseURL.path, readOnly: true)
        // 0.6.2 wrote schema version 3 and opens a database with a version it knows; the new build must not move it.
        #expect(ArtworkSchema.version == 3 && MediaLibrary.schemaVersion == 3)
        #expect(database.userVersion == 3, "no `user_version` bump")
        func columns(_ table: String) throws -> [String] {
            try database.query("PRAGMA table_info(\(table))").compactMap { $0["name"]?.stringValue }
        }
        // The columns 0.6.2 reads, byte for byte (additions only).
        let identity = ["media_id", "title", "alt_title", "year", "season", "season_end", "episode", "episode_end", "kind", "guess",
                        "series_key", "provider_ids", "source", "identified_at", "file_size", "file_modified"]
        let artwork = ["title_key", "source", "provider", "provider_id", "file", "file_size", "width", "height", "source_stamp",
                       "fetched_at", "expires_at", "attempts", "user_locked", "last_used_at"]
        #expect(Set(identity).isSubset(of: Set(try columns("media_identity"))))
        #expect(Set(artwork).isSubset(of: Set(try columns("artwork"))))
        #expect(Set(try columns("artwork")).subtracting(artwork).contains("rescoped_to"))
        // The new column is nullable with no default: a row written by 0.6.2's INSERT stays valid.
        let info = try database.query("PRAGMA table_info(artwork)").first { $0["name"]?.stringValue == "rescoped_to" }
        #expect(info?["notnull"]?.intValue == 0)
        #expect(database.tableExists("series_unit_decision"))
    }

    @Test func d2rC1_aTileWideMatchOnATwoFolderShowStaysTileWide() async throws {
        let r = try await UnitSurfaceRig.make(online: true)
        defer { r.finish() }
        try r.seedF1()
        // The identities of the two played files, as the wall's resolver writes them.
        for url in [r.root.appendingPathComponent(r.s1(1)), r.root.appendingPathComponent(r.s2(1))] {
            let id = try #require(r.library.item(for: url)?.id)
            try r.store.saveIdentity(MediaIdentityRecord(mediaID: id, parsed: MediaTitleParser.parse(url: url)))
        }
        let tile = try r.title(anchorKey)
        // The detail page's poster menu and the Home tile menu both call this: tile-wide.
        let result = await r.home.choose(r.candidate("300", "晴空物语", year: 2009), for: tile)
        #expect((try? result.get()) != nil)
        #expect(r.store.record(forKey: anchorKey)?.userLocked == true && r.store.record(forKey: anchorKey)?.providerID == "300")
        #expect(r.store.unitDecisionCount == 0 && r.store.record(forKey: unitKey) == nil, "season 2 does not become a unit of its own")
        #expect(r.store.migrate070Scopes(persistHistory: true).isEmpty, "the deliberate lock is never re-scoped")
        #expect(r.titles().allTitles.map(\.key) == [anchorKey])
        // The page still offers the season-scoped match only through the explicit item.
        let page = try await r.page(anchorKey)
        page.select(season: .numbered(2))
        #expect(page.selectedUnitScope == seasonTwo && page.isSelectedUnitLocked == false)
    }

    @Test func d2rC10_tileWideMatchOnFoldedTileLocksEveryMember() async throws {
        let r = try await UnitSurfaceRig.make(online: true)
        defer { r.finish() }
        // F3: two keys, one online entry; the first is the user's lock, the second an automatic row (0.6.1 and 0.6.2 keys).
        let keys = ["零点的回响", "时轨之门0"]
        var ids: [Int64] = []
        for (index, key) in keys.enumerated() {
            let id = try r.addFile("动漫/（2011）时轨之门/0/Time Gate 0 [0\(index + 1)].mkv", played: true)
            var record = MediaIdentityRecord(mediaID: id, parsed: MediaTitleParser.parse(url: r.root.appendingPathComponent("动漫/（2011）时轨之门/0/Time Gate 0 [0\(index + 1)].mkv")),
                                             source: .nfo)
            record.seriesKey = key
            record.season = 1
            record.episode = index + 1
            record.kind = .episode
            try r.store.saveIdentity(record)
            ids.append(id)
        }
        try r.storePoster(key: keys[0], id: "9102", title: "时轨之门 0", year: 2018, locked: true)
        try r.storePoster(key: keys[1], id: "9102", title: "时轨之门 0", year: 2018)
        let tile = try #require(r.titles().allTitles.first)
        #expect(r.titles().allTitles.count == 1 && Set(tile.memberKeys) == Set(keys) && tile.isUserLocked, "folded: one tile, locked by one member")

        let result = await r.home.choose(r.candidate("9300", "时轨之门", year: 2016), for: tile)
        #expect((try? result.get()) != nil)
        for key in keys {
            let record = try #require(r.store.record(forKey: key))
            #expect(record.userLocked && record.providerID == "9300", "\(key) is locked to the new entry")
        }
        // Each file keeps its own key (no partial re-keying of the tile's files to the winner).
        #expect(r.store.identity(mediaID: ids[0])?.seriesKey == keys[0] && r.store.identity(mediaID: ids[1])?.seriesKey == keys[1])
        #expect(r.titles().allTitles.count == 1, "still one tile on the new shared entry")

        // Restore on the folded tile reaches every member key.
        let folded = try #require(r.titles().allTitles.first)
        let restored = await r.home.restoreAutomaticPoster(for: folded)
        #expect((try? restored.get()) != nil)
        for key in keys { #expect(r.store.record(forKey: key)?.userLocked != true) }
    }
}
