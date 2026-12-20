import Foundation
import Testing
@testable import Flayer

private let anchor = "晴空物语|2009"

@MainActor
@Suite("Series unit decisions in the artwork store", .serialized)
struct UnitDecisionStoreTests {
    private struct Fixture {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
        let clock: FixedClock
    }

    private final class FixedClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.lock(); defer { lock.unlock() }; return current }
        func advance(days: Double) { lock.lock(); current = current.addingTimeInterval(days * 86_400); lock.unlock() }
    }

    private func fixture() throws -> Fixture {
        let root = try ArtworkTestSupport.scratchFolder("unit-decisions")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let clock = FixedClock()
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories, clock: { clock.now })
        return Fixture(root: root, library: library, store: store, clock: clock)
    }

    private func finish(_ f: Fixture) {
        f.store.close()
        f.library.close()
        try? FileManager.default.removeItem(at: f.root)
    }

    private func picture(seed: Int = 1) throws -> NormalizedArtwork {
        try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: seed))
    }

    private func split(_ season: Int = 2, locked: Bool = true, key: String = anchor) -> SeriesUnitDecision {
        SeriesUnitDecision(anchorKey: key, season: season, decision: .split, provider: "tmdb", providerID: "9002", media: .tv,
                           matchedTitle: "晴空物语 2", matchedYear: 2012, userLocked: locked, decidedAt: Date(timeIntervalSince1970: 1_800_000_100))
    }

    // MARK: The API

    @Test func aDecisionRoundTripsWithEveryField() throws {
        let f = try fixture()
        defer { finish(f) }
        try f.store.saveUnitDecision(split(), persistHistory: true)
        let merge = SeriesUnitDecision(anchorKey: anchor, season: 3, decision: .merge, userLocked: true, decidedAt: Date(timeIntervalSince1970: 1_800_000_200))
        try f.store.saveUnitDecision(merge, persistHistory: true)
        let other = SeriesUnitDecision(anchorKey: "星环战记|2015", season: 2, decision: .split, provider: "tmdb", providerID: "77", media: .tv,
                                       matchedTitle: "星环战记 2", matchedYear: 2018, userLocked: false)
        try f.store.saveUnitDecision(other, persistHistory: true)

        let one = try #require(f.store.unitDecision(anchorKey: anchor, season: 2))
        #expect(one.anchorKey == anchor && one.season == 2 && one.decision == .split)
        #expect(one.provider == "tmdb" && one.providerID == "9002" && one.media == .tv)
        #expect(one.matchedTitle == "晴空物语 2" && one.matchedYear == 2012 && one.userLocked)
        #expect(abs(one.decidedAt.timeIntervalSince1970 - 1_800_000_100) < 0.001)
        #expect(one.unitKey == anchor + "#s2")

        let kept = try #require(f.store.unitDecision(anchorKey: anchor, season: 3))
        #expect(kept.decision == .merge && kept.provider == nil && kept.providerID == nil && kept.media == nil && kept.userLocked)

        #expect(Set(f.store.unitDecisions(forAnchorKeys: [anchor]).map(\.season)) == [2, 3])
        #expect(f.store.unitDecisions(forAnchorKeys: [anchor, "星环战记|2015"]).count == 3)
        #expect(f.store.unitDecisions(forAnchorKeys: ["雾港的回声"]).isEmpty)
        #expect(f.store.allUnitDecisions().count == 3 && f.store.unitDecisionCount == 3)
        #expect(f.store.unitDecision(anchorKey: anchor, season: 4) == nil)
    }

    @Test func writingWithHistoryOffThrowsAndWritesNothing() throws {
        let f = try fixture()
        defer { finish(f) }
        #expect(throws: ArtworkStoreError.historyOff) { try f.store.saveUnitDecision(split(), persistHistory: false) }
        #expect(f.store.unitDecisionCount == 0 && f.store.allUnitDecisions().isEmpty)
    }

    @Test func anUnlockedWriteNeverOverwritesALockedRow() throws {
        let f = try fixture()
        defer { finish(f) }
        try f.store.saveUnitDecision(split(locked: true), persistHistory: true)
        let automatic = SeriesUnitDecision(anchorKey: anchor, season: 2, decision: .merge, userLocked: false)
        #expect(throws: ArtworkStoreError.locked) { try f.store.saveUnitDecision(automatic, persistHistory: true) }
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2)?.decision == .split)
        // The user's own write replaces it.
        let mine = SeriesUnitDecision(anchorKey: anchor, season: 2, decision: .merge, userLocked: true)
        try f.store.saveUnitDecision(mine, persistHistory: true)
        let now = try #require(f.store.unitDecision(anchorKey: anchor, season: 2))
        #expect(now.decision == .merge && now.userLocked && now.providerID == nil)
        // An unlocked row may be replaced by an unlocked one.
        try f.store.saveUnitDecision(split(3, locked: false), persistHistory: true)
        try f.store.saveUnitDecision(SeriesUnitDecision(anchorKey: anchor, season: 3, decision: .merge, userLocked: false), persistHistory: true)
        #expect(f.store.unitDecision(anchorKey: anchor, season: 3)?.decision == .merge)
    }

    @Test func removingARowWorksAlsoWithHistoryOff() throws {
        let f = try fixture()
        defer { finish(f) }
        try f.store.saveUnitDecision(split(), persistHistory: true)
        // The store has no history switch for deletes: deleting stored state never records anything.
        try f.store.removeUnitDecision(anchorKey: anchor, season: 2)
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2) == nil && f.store.unitDecisionCount == 0)
        // Removing what is not there is not an error.
        try f.store.removeUnitDecision(anchorKey: anchor, season: 2)
    }

    @Test func anInvalidScopeThrowsUnsupported() throws {
        let f = try fixture()
        defer { finish(f) }
        for bad in [split(0), split(-1), split(2, key: ""), split(2, key: anchor + "#s2"), split(2, key: "network-abcdef")] {
            #expect(throws: ArtworkStoreError.unsupported) { try f.store.saveUnitDecision(bad, persistHistory: true) }
        }
        #expect(f.store.unitDecisionCount == 0)
    }

    // MARK: Clearing

    private func seed(_ f: Fixture) throws {
        try f.store.saveUnitDecision(split(), persistHistory: true)
        try f.store.lockMatch(key: anchor + "#s2", provider: "tmdb", providerID: "9002", matchedTitle: "晴空物语 2", matchedYear: 2012, confirmedTileWide: true)
        try f.store.store(try picture(), key: anchor + "#s2", source: .online, provider: "tmdb", providerID: "9002", matchedTitle: "晴空物语 2", matchedYear: 2012)
        try f.store.store(try picture(seed: 2), key: anchor, source: .online, provider: "tmdb", providerID: "100",
                          expiresAt: f.clock.now.addingTimeInterval(-60), matchedTitle: "晴空物语", matchedYear: 2009)
    }

    @Test func theCacheClearingActionsKeepTheDecision() throws {
        let f = try fixture()
        defer { finish(f) }
        try seed(f)
        f.store.clearCache()
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2)?.userLocked == true)
        try seed(f)
        _ = f.store.clearOnlineArtwork()
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2)?.providerID == "9002")
        try seed(f)
        f.store.forget(mediaIDs: [], titleKeys: [anchor, anchor + "#s2"])
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2)?.decision == .split)
        try seed(f)
        f.clock.advance(days: 400)
        _ = f.store.purgeExpired()
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2)?.decision == .split, "purging expired rows never deletes a decision")
        f.store.trimCache()
        #expect(f.store.unitDecisionCount == 1)
    }

    @Test func clearAutomaticRemovesDecisionsLikeHandMatchedOnlineLocks() throws {
        let f = try fixture()
        defer { finish(f) }
        try seed(f)
        try f.store.setUserImage(try picture(seed: 3), key: "雾港的回声")
        #expect(f.store.record(forKey: anchor + "#s2")?.userLocked == true)
        try f.store.clearAutomatic()
        #expect(f.store.unitDecisionCount == 0 && f.store.allUnitDecisions().isEmpty)
        #expect(f.store.record(forKey: anchor + "#s2") == nil, "the hand-matched online lock goes with the decision")
        #expect(f.store.record(forKey: "雾港的回声")?.source == .user, "a user's own image stays")
    }

    @Test func clearingTheLibraryHistoryRemovesDecisionsToo() throws {
        let f = try fixture()
        defer { finish(f) }
        try seed(f)
        f.library.clearHistory()
        #expect(f.store.unitDecisionCount == 0)
    }

    // MARK: S4 / R2 / R8 / S6: conditional auto-revert, user image locking, atomic commits

    @Test func removeUnlockedUnitDecisionIfUnchangedGuardsLockTimestampAndUserImage() throws {
        let f = try fixture()
        defer { finish(f) }
        let unitKey = anchor + "#s2"
        let t0 = Date(timeIntervalSince1970: 1_800_000_100)
        let t1 = Date(timeIntervalSince1970: 1_800_000_200)

        // 1. Exact unlocked match -> deletes both decision and unlocked artwork (plus cache file).
        try f.store.saveUnitDecision(split(2, locked: false), persistHistory: true)
        let art1 = try f.store.store(try picture(seed: 1), key: unitKey, source: .online, provider: "tmdb", providerID: "9002",
                                     matchedTitle: "晴空物语 2", matchedYear: 2012)
        let art1URL = try #require(f.store.fileURL(for: art1))
        #expect(FileManager.default.fileExists(atPath: art1URL.path))
        let removed1 = try f.store.removeUnlockedUnitDecisionIfUnchanged(anchorKey: anchor, season: 2, expectedDecidedAt: t0)
        #expect(removed1)
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2) == nil && f.store.record(forKey: unitKey) == nil)
        #expect(!FileManager.default.fileExists(atPath: art1URL.path))

        // 2. Concurrently locked decision -> refuses delete and preserves artwork + file.
        try f.store.saveUnitDecision(split(2, locked: true), persistHistory: true)
        let art2 = try f.store.store(try picture(seed: 2), key: unitKey, source: .online, provider: "tmdb", providerID: "9002",
                                     matchedTitle: "晴空物语 2", matchedYear: 2012)
        let art2URL = try #require(f.store.fileURL(for: art2))
        let removed2 = try f.store.removeUnlockedUnitDecisionIfUnchanged(anchorKey: anchor, season: 2, expectedDecidedAt: t0)
        #expect(!removed2)
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2)?.userLocked == true)
        #expect(f.store.record(forKey: unitKey)?.fileName == art2.fileName && FileManager.default.fileExists(atPath: art2URL.path))

        // 3. Replaced unlocked decision with different `decided_at` -> refuses delete and preserves artwork.
        try f.store.removeUnitDecision(anchorKey: anchor, season: 2)
        var newer = split(2, locked: false)
        newer.decidedAt = t1
        try f.store.saveUnitDecision(newer, persistHistory: true)
        let removed3 = try f.store.removeUnlockedUnitDecisionIfUnchanged(anchorKey: anchor, season: 2, expectedDecidedAt: t0)
        #expect(!removed3)
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2)?.decidedAt == t1)
        #expect(f.store.record(forKey: unitKey) != nil)

        // 4. Unit holds a `.user` image while decision is unlocked (e.g. legacy/direct SQL) -> refuses delete.
        try f.store.setUserImage(try picture(seed: 3), key: unitKey)
        // Force decision back to user_locked = 0 directly to test the artwork-side guard independently.
        try f.library.database!.run("UPDATE series_unit_decision SET user_locked = 0, decided_at = ? WHERE anchor_key = ? AND season = 2",
                                    [.real(t0.timeIntervalSince1970), .text(anchor)])
        let removed4 = try f.store.removeUnlockedUnitDecisionIfUnchanged(anchorKey: anchor, season: 2, expectedDecidedAt: t0)
        #expect(!removed4)
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2) != nil && f.store.record(forKey: unitKey)?.source == .user)
    }

    @Test func settingUserImageOnAutoSplitUnitLocksTheDecisionAtomically() throws {
        let f = try fixture()
        defer { finish(f) }
        let scope = SeriesUnitScope(anchorKey: anchor, season: 2)!
        try f.store.saveUnitDecision(split(2, locked: false), persistHistory: true)
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2)?.userLocked == false)

        let stored = try f.store.setUserImage(try picture(seed: 4), forUnit: scope)
        #expect(stored.source == .user && stored.userLocked)
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2)?.userLocked == true,
                "setting a user image on an auto-split unit must lock the decision")

        // Verify rollback when decision update fails: image file cleaned up, prior state preserved.
        try f.library.database!.run("UPDATE series_unit_decision SET user_locked = 0 WHERE anchor_key = ? AND season = 2", [.text(anchor)])
        try f.library.database!.execute("""
            CREATE TRIGGER fail_lock_decision BEFORE UPDATE ON series_unit_decision
            BEGIN SELECT RAISE(ABORT, 'forced update failure'); END;
            """)
        defer { try? f.library.database?.execute("DROP TRIGGER IF EXISTS fail_lock_decision;") }
        let userFilesBefore = (try? FileManager.default.contentsOfDirectory(atPath: f.library.artworkDirectories.userImages.path)) ?? []
        #expect(throws: Error.self) {
            _ = try f.store.setUserImage(try picture(seed: 5), forUnit: scope)
        }
        let userFilesAfter = (try? FileManager.default.contentsOfDirectory(atPath: f.library.artworkDirectories.userImages.path)) ?? []
        #expect(userFilesAfter == userFilesBefore, "failed transaction must remove the newly written image file and preserve the old one")
        #expect(f.store.record(forKey: scope.unitKey)?.fileName == stored.fileName)
    }

    @Test func commitUnitMatchAndMergeRollBackCleanlyOnFailure() throws {
        let f = try fixture()
        defer { finish(f) }
        let scope = SeriesUnitScope(anchorKey: anchor, season: 2)!

        // Seed existing user image on unit + unlocked split decision.
        let initialUserImg = try f.store.setUserImage(try picture(seed: 6), key: scope.unitKey)
        let initialUserURL = try #require(f.store.fileURL(for: initialUserImg))
        try f.store.saveUnitDecision(split(2, locked: true), persistHistory: true)

        // Force failure on series_unit_decision write -> commitUnitMatch must roll back both artwork and new cache file.
        try f.library.database!.execute("""
            CREATE TRIGGER fail_unit_commit BEFORE INSERT ON series_unit_decision
            BEGIN SELECT RAISE(ABORT, 'forced commit failure'); END;
            """)
        try f.library.database!.execute("""
            CREATE TRIGGER fail_unit_commit_upd BEFORE UPDATE ON series_unit_decision
            BEGIN SELECT RAISE(ABORT, 'forced commit update failure'); END;
            """)
        let cacheBefore = (try? FileManager.default.contentsOfDirectory(atPath: f.library.artworkDirectories.cache.path)) ?? []
        #expect(throws: Error.self) {
            try f.store.commitUnitMatch(try picture(seed: 7), scope: scope, provider: "tmdb", providerID: "9999",
                                        matchedTitle: "晴空物语 3", matchedYear: 2014)
        }
        #expect(f.store.record(forKey: scope.unitKey)?.source == .user && f.store.record(forKey: scope.unitKey)?.fileName == initialUserImg.fileName)
        #expect(FileManager.default.fileExists(atPath: initialUserURL.path), "existing user image must survive failed commitUnitMatch")
        let cacheAfter = (try? FileManager.default.contentsOfDirectory(atPath: f.library.artworkDirectories.cache.path)) ?? []
        #expect(cacheAfter == cacheBefore, "no leaked cache poster after failed commitUnitMatch")
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2)?.providerID == "9002")

        // Force failure on commitUnitMerge -> existing K#sN artwork, file, and split decision stay intact!
        #expect(throws: Error.self) {
            try f.store.commitUnitMerge(scope: scope)
        }
        #expect(f.store.record(forKey: scope.unitKey)?.fileName == initialUserImg.fileName)
        #expect(FileManager.default.fileExists(atPath: initialUserURL.path), "existing poster file must survive failed commitUnitMerge")
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2)?.decision == .split)

        // Drop triggers -> commitUnitMerge succeeds atomically.
        try f.library.database!.execute("DROP TRIGGER fail_unit_commit; DROP TRIGGER fail_unit_commit_upd;")
        try f.store.commitUnitMerge(scope: scope)
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2)?.decision == .merge)
        #expect(f.store.record(forKey: scope.unitKey) == nil && !FileManager.default.fileExists(atPath: initialUserURL.path))
    }

    @Test func removeUnlockedUnitDecisionIfUnchangedHandlesFractionalSecondTimestamps() throws {
        // N20: verify SQLite REAL round-trip equality with sub-second `decided_at` timestamps.
        let f = try fixture()
        defer { finish(f) }
        let fractional = Date(timeIntervalSince1970: 1_800_000_123.375)
        let nearby = Date(timeIntervalSince1970: 1_800_000_123.376)
        var decision = split(2, locked: false)
        decision.decidedAt = fractional
        try f.store.saveUnitDecision(decision, persistHistory: true)
        let saved = try #require(f.store.unitDecision(anchorKey: anchor, season: 2))
        #expect(saved.decidedAt == fractional)

        #expect(try !f.store.removeUnlockedUnitDecisionIfUnchanged(anchorKey: anchor, season: 2, expectedDecidedAt: nearby))
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2) != nil)

        #expect(try f.store.removeUnlockedUnitDecisionIfUnchanged(anchorKey: anchor, season: 2, expectedDecidedAt: saved.decidedAt))
        #expect(f.store.unitDecision(anchorKey: anchor, season: 2) == nil)
    }
}
