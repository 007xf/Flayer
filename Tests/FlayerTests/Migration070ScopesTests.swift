import Foundation
import Testing
@testable import Flayer

// The 0.7.0 migration of locks stored against a shared key (070-decision section 3, shape F2). The rule, as decided:
//
//   "re-scoped automatically only on exact local evidence, with no requests:
//    - K has two or more units;
//    - matched_title equals composite(anchor title, N) or unit N's own alternate title for exactly one unit N >= 2;
//    - that unit's alternate title differs from unit 1's;
//    - matched_year is later than K's year.
//    Then: copy the lock to K#sN, write a locked split decision, and set artwork.rescoped_to = 'K#sN' on K's row.
//    Readers and ArtworkResolver.run treat a row with rescoped_to as unlocked and expired, so K re-resolves; posters for
//    K and K#sN are invalidated. The column is the marker: a row that has it is never examined again, and no clear path
//    removes it. Runs at launch and when history is switched on."
//
// Everything here is store level on a temporary database, with no transport; the one resolver test and the service tests
// use fakes only. The 0.6.2 queries are the texts of commit 4f69eff.

private let anchor = "晴空物语|2009"
private let unitTwo = "晴空物语|2009#s2"

@MainActor
@Suite("0.7.0 scope migration of shared-key locks", .serialized)
struct Migration070ScopesTests {
    private struct Rig {
        let root: URL
        let library: MediaLibrary
        let store: ArtworkStore
        let clock: Clock
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.lock(); defer { lock.unlock() }; return current }
        func advance(days: Double) { lock.lock(); current = current.addingTimeInterval(days * 86_400); lock.unlock() }
    }

    private func rig(cacheLimit: Int = ArtworkStore.defaultCacheLimit) throws -> Rig {
        let root = try ArtworkTestSupport.scratchFolder("migrate070")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let clock = Clock()
        let store = try ArtworkStore(databaseURL: library.databaseURL, directories: library.artworkDirectories, cacheLimit: cacheLimit, clock: { clock.now })
        return Rig(root: root, library: library, store: store, clock: clock)
    }

    private func finish(_ r: Rig) {
        r.store.close()
        r.library.close()
        try? FileManager.default.removeItem(at: r.root)
    }

    private func picture(seed: Int = 1) throws -> NormalizedArtwork {
        try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 300, height: 450, seed: seed))
    }

    // MARK: Shapes

    /// A file in the library. `identified` writes the name-sourced identity row the way the resolver does; `nil` leaves the
    /// file unidentified (the migration then reads its units from the parsed path). `edit` changes the identity row, to
    /// build evidence the parser does not produce by itself.
    @discardableResult
    private func addFile(_ r: Rig, _ relative: String, identified: Bool = true, edit: ((inout MediaIdentityRecord) -> Void)? = nil) throws -> Int64 {
        let url = r.root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: url)
        r.library.noteOpened(source: MediaSource(url: url))
        let id = try #require(r.library.item(for: url)?.id)
        if identified {
            var record = MediaIdentityRecord(mediaID: id, parsed: MediaTitleParser.parse(url: url))
            edit?(&record)
            try r.store.saveIdentity(record)
        }
        return id
    }

    private static let f1Root = "动漫/（2009）晴空物语"

    /// F1 as on the disk: `第一季` holds `Sky Tale S1 [nn]`, `第二季` holds `Sky Tale 2 [nn]`.
    @discardableResult
    private func addF1(_ r: Rig, secondSeasonIdentified: Bool = true) throws -> [Int64] {
        var ids: [Int64] = []
        for n in 1...2 { ids.append(try addFile(r, "\(Self.f1Root)/第一季/Sky Tale S1 [0\(n)].mkv")) }
        for n in 1...2 { ids.append(try addFile(r, "\(Self.f1Root)/第二季/Sky Tale 2 [0\(n)].mkv", identified: secondSeasonIdentified)) }
        return ids
    }

    /// F2: the one locked row on the shared key, pointing at the 2013 entry, with a picture.
    private func lockLegacy(_ r: Rig, key: String = anchor, matchedTitle: String = "晴空物语2", matchedYear: Int = 2013,
                            providerID: String = "200") throws {
        try r.store.lockMatch(key: key, provider: "tmdb", providerID: providerID,
                              contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]), matchedTitle: matchedTitle, matchedYear: matchedYear)
        try r.store.store(try picture(), key: key, source: .online, provider: "tmdb", providerID: providerID,
                          matchedTitle: matchedTitle, matchedYear: matchedYear)
    }

    /// Identity rows of an anchor with the given per-unit alternate titles (the parser is bypassed on purpose).
    private func addUnits(_ r: Rig, key: String, title: String, year: Int, units: [(season: Int, alt: String)]) throws {
        for unit in units {
            try addFile(r, "units/\(title)/S\(unit.season)/\(title) \(unit.season) E01.mkv") { record in
                record.title = title
                record.alternateTitle = unit.alt
                record.year = year
                record.season = unit.season
                record.seriesKey = key
            }
        }
    }

    private func db(_ r: Rig) throws -> SQLiteDatabase { try SQLiteDatabase(path: r.library.databaseURL.path, readOnly: true) }

    private func rows(_ r: Rig, _ sql: String, _ bindings: [SQLiteValue] = []) throws -> [[String: SQLiteValue]] {
        try db(r).query(sql, bindings)
    }

    private func count(_ r: Rig, _ sql: String, _ bindings: [SQLiteValue] = []) throws -> Int {
        Int(try db(r).scalarInt(sql, bindings) ?? -1)
    }

    /// The marker of a row: nil for NULL, the text otherwise; `.some(nil)` is not used, a missing row is `missing`.
    private func marker(_ r: Rig, _ key: String) throws -> String? {
        let found = try rows(r, "SELECT rescoped_to FROM artwork WHERE title_key = ?", [.text(key)])
        guard let row = found.first else { return "<missing>" }
        if case .text(let value)? = row["rescoped_to"] { return value }
        return nil
    }

    /// Every row of the three tables the migration may write, as sorted text, for "changes nothing".
    private func dump(_ r: Rig) throws -> String {
        var lines: [String] = []
        for (table, order) in [("artwork", "title_key"), ("series_unit_decision", "anchor_key, season"), ("online_match_cache", "title_key, kind")] {
            for row in try rows(r, "SELECT * FROM \(table) ORDER BY \(order)") {
                lines.append(table + ": " + row.keys.sorted().map { "\($0)=\(row[$0]!)" }.joined(separator: "|"))
            }
        }
        return lines.joined(separator: "\n")
    }

    /// `examined`: true when the candidate entered full evaluation and was marked `rescoped_to = ''` ("examined, stays tile-wide")
    /// so later launches never re-parse it (R3 / S7 Ruling 3); false when rejected cheaply in Step 2 or Step 4 with 0 parses.
    private func isUntouched(_ r: Rig, key: String = anchor, examined: Bool = false) throws -> Bool {
        let expectedMarker: String? = examined ? "" : nil
        return try marker(r, key) == expectedMarker && count(r, "SELECT COUNT(*) FROM series_unit_decision") == 0
            && count(r, "SELECT COUNT(*) FROM artwork WHERE title_key LIKE '%#s%'") == 0
    }

    // MARK: F2

    @Test func theShapeParsesAsTheFactsSay() throws {
        let r = try rig()
        defer { finish(r) }
        let ids = try addF1(r)
        let one = try #require(r.store.identity(mediaID: ids[0]))
        let two = try #require(r.store.identity(mediaID: ids[2]))
        #expect(one.seriesKey == anchor && two.seriesKey == anchor)
        #expect(one.season == 1 && two.season == 2)
        #expect(!two.alternateTitle.isEmpty && two.alternateTitle != one.alternateTitle)
    }

    @Test(arguments: [true, false])
    func f2RowRescopedOnceAndOnlyOnce(secondSeasonIdentified: Bool) throws {
        let r = try rig()
        defer { finish(r) }
        try addF1(r, secondSeasonIdentified: secondSeasonIdentified)
        // The cache row first: a locked row refuses cache writes.
        let cacheKey = OnlineMatchCacheRecord(titleKey: anchor, kind: "series", provider: "tmdb", providerID: "200", matchedTitle: "晴空物语2",
                                              expiresAt: r.clock.now.addingTimeInterval(86_400))
        try r.store.saveOnlineMatch(cacheKey)
        try lockLegacy(r)
        try #require(try count(r, "SELECT COUNT(*) FROM online_match_cache WHERE title_key = ?", [.text(anchor)]) == 1)

        let scopes = r.store.migrate070Scopes(persistHistory: true)
        #expect(scopes.map(\.unitKey) == [unitTwo])

        // The copy: locked, marked as deliberate (''), same match and a picture file of its own.
        let unit = try #require(r.store.record(forKey: unitTwo))
        #expect(unit.userLocked && unit.provider == "tmdb" && unit.providerID == "200" && unit.matchedTitle == "晴空物语2" && unit.matchedYear == 2013)
        #expect(!unit.fileName.isEmpty)
        #expect(try marker(r, unitTwo) == "")
        // The decision: locked split with the same match.
        let decision = try #require(r.store.unitDecision(anchorKey: anchor, season: 2))
        #expect(decision.decision == .split && decision.userLocked && decision.providerID == "200" && decision.provider == "tmdb")
        #expect(decision.matchedTitle == "晴空物语2" && decision.matchedYear == 2013 && decision.media == .tv)
        // K: the marker, and the old lock still in the row (what 0.6.2 reads).
        #expect(try marker(r, anchor) == unitTwo)
        let kRow = try #require(try rows(r, "SELECT user_locked, matched_title, matched_year, provider_id FROM artwork WHERE title_key = ?", [.text(anchor)]).first)
        #expect(kRow["user_locked"]?.intValue == 1 && kRow["matched_title"]?.stringValue == "晴空物语2" && kRow["provider_id"]?.stringValue == "200")
        // The cache of K is gone (a pending row must not feed the next resolution).
        #expect(try count(r, "SELECT COUNT(*) FROM online_match_cache WHERE title_key = ?", [.text(anchor)]) == 0)
        // No identity row was rewritten.
        #expect(try count(r, "SELECT COUNT(*) FROM media_identity WHERE series_key LIKE '%#s%'") == 0)

        // Once and only once: nothing is returned and not one cell changes.
        let before = try dump(r)
        #expect(r.store.migrate070Scopes(persistHistory: true).isEmpty)
        #expect(try dump(r) == before)
    }

    @Test func theRescopedRowReadsAsUnlockedAndExpiredEverywhere() throws {
        let r = try rig()
        defer { finish(r) }
        try addF1(r)
        try lockLegacy(r)
        _ = r.store.migrate070Scopes()
        let record = try #require(r.store.record(forKey: anchor))
        #expect(!record.userLocked && record.isPendingRescope && record.isExpired(at: r.clock.now) && record.rescopedTo == unitTwo)
        if case .expired = r.store.lookup(key: anchor) {} else { Issue.record("a pending row must read as expired") }
        #expect(r.store.contentFacts(forKey: anchor) == nil)
        #expect(r.store.storedAnchorMatch(enclosingTitle: "晴空物语", enclosingYear: 2009) == nil, "the anchor lookup of a drive page must not take the old lock")
        // The unit row is a normal locked row, ready to show.
        if case .ready = r.store.lookup(key: unitTwo) {} else { Issue.record("the unit row must be ready") }
        // The Home reader joins no pending row: the files of K read as "no lock".
        let reader = HomeLibraryReader(databaseURL: r.library.databaseURL)
        defer { reader.close() }
        let homeRows = reader.rows()
        #expect(!homeRows.isEmpty)
        for row in homeRows where row.identity?.seriesKey == anchor {
            #expect(row.identity?.userLocked == false && row.identity?.matchedTitle == nil, "Home sees an unlocked K")
        }
    }

    // MARK: Leave it alone

    @Test func c4SameWorkLockedOnPurposeLeftAlone() throws {
        let r = try rig()
        defer { finish(r) }
        let key = "mistharbor|2010"
        // `Mist Harbor/S01`, `S02`: every file is named `Mist Harbor 2 S0xE0y`, so both units carry the same alternate title.
        try addUnits(r, key: key, title: "Mist Harbor", year: 2010, units: [(1, "Mist Harbor 2"), (2, "Mist Harbor 2")])
        try lockLegacy(r, key: key, matchedTitle: "Mist Harbor 2", matchedYear: 2013, providerID: "300")
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try isUntouched(r, key: key, examined: true))
        let rec = try #require(r.store.record(forKey: key))
        #expect(rec.userLocked && !rec.isPendingRescope && rec.providerID == "300" && rec.matchedTitle == "Mist Harbor 2")
    }

    @Test func leftAloneWhenOnlyOneUnit() throws {
        let r = try rig()
        defer { finish(r) }
        try addUnits(r, key: anchor, title: "晴空物语", year: 2009, units: [(1, "Sky Tale")])
        try lockLegacy(r)
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try isUntouched(r))
    }

    @Test func leftAloneWhenUnitOneIsMissing() throws {
        let r = try rig()
        defer { finish(r) }
        // Units 2 and 3 only: the composite of unit 2 matches, but the rule counts unit 1 among the units.
        try addUnits(r, key: anchor, title: "晴空物语", year: 2009, units: [(2, "Sky Tale 2"), (3, "Sky Tale 3")])
        try lockLegacy(r)
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try isUntouched(r))
    }

    @Test(arguments: [2009, 2006])
    func leftAloneWhenYearNotLater(matchedYear: Int) throws {
        let r = try rig()
        defer { finish(r) }
        try addF1(r)
        try lockLegacy(r, matchedYear: matchedYear)
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try isUntouched(r))
    }

    @Test func leftAloneWhenUnitAltEqualsUnit1Alt() throws {
        let r = try rig()
        defer { finish(r) }
        try addUnits(r, key: anchor, title: "晴空物语", year: 2009, units: [(1, "Sky Tale"), (2, "Sky Tale")])
        try lockLegacy(r, matchedTitle: "晴空物语 2")
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try isUntouched(r, examined: true))
        #expect(r.store.record(forKey: anchor)?.userLocked == true)
    }

    @Test func leftAloneWhenUnitHasNoAlternateTitle() throws {
        let r = try rig()
        defer { finish(r) }
        try addUnits(r, key: anchor, title: "晴空物语", year: 2009, units: [(1, "Sky Tale"), (2, "")])
        try lockLegacy(r)
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try isUntouched(r, examined: true))
        #expect(r.store.record(forKey: anchor)?.userLocked == true)
    }

    @Test func leftAloneWhenTwoUnitsMatch() throws {
        let r = try rig()
        defer { finish(r) }
        // Unit 2 matches by composite ("晴空物语 2"), unit 3 by its own alternate title: not exactly one unit.
        try addUnits(r, key: anchor, title: "晴空物语", year: 2009, units: [(1, "Sky Tale"), (2, "Sky Tale 2"), (3, "晴空物语2")])
        try lockLegacy(r)
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try isUntouched(r, examined: true))
        #expect(r.store.record(forKey: anchor)?.userLocked == true)
    }

    @Test func leftAloneWhenTheMatchNamesNoUnit() throws {
        let r = try rig()
        defer { finish(r) }
        try addF1(r)
        try lockLegacy(r, matchedTitle: "灯塔的约定", matchedYear: 2015)
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try isUntouched(r, examined: true))
        #expect(r.store.record(forKey: anchor)?.userLocked == true)
    }

    @Test(arguments: [SeriesUnitDecisionKind.merge, SeriesUnitDecisionKind.split])
    func leftAloneWhenDecisionAlreadyExists(kind: SeriesUnitDecisionKind) throws {
        let r = try rig()
        defer { finish(r) }
        try addF1(r)
        try lockLegacy(r)
        try r.store.saveUnitDecision(SeriesUnitDecision(anchorKey: anchor, season: 2, decision: kind, provider: kind == .split ? "tmdb" : nil,
                                                       providerID: kind == .split ? "201" : nil, media: kind == .split ? .tv : nil,
                                                       userLocked: false), persistHistory: true)
        let before = try dump(r)
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try dump(r) == before)
        #expect(try marker(r, anchor) == nil, "B1 reverted: qualifying lock skipped due to existing decision keeps rescoped_to NULL")
        #expect(r.store.record(forKey: anchor)?.userLocked == true && r.store.record(forKey: anchor)?.isPendingRescope == false)
        #expect(r.store.unitDecision(anchorKey: anchor, season: 2)?.decision == kind)
        #expect(try count(r, "SELECT COUNT(*) FROM artwork WHERE title_key LIKE '%#s%'") == 0)

        // Once the decision is removed ("恢复本季自动识别"), a subsequent launch can re-scope the legacy lock.
        try r.store.removeUnitDecision(anchorKey: anchor, season: 2)
        let rescoped = r.store.migrate070Scopes()
        #expect(rescoped.map(\.unitKey) == [unitTwo])
        #expect(r.store.record(forKey: anchor)?.isPendingRescope == true)
        #expect(r.store.record(forKey: unitTwo)?.providerID == "200")
    }

    @Test func leftAloneWhenTheUnitRowIsAlreadyLockedByHand() throws {
        let r = try rig()
        defer { finish(r) }
        try addF1(r)
        try lockLegacy(r)
        try r.store.lockMatch(key: unitTwo, provider: "tmdb", providerID: "999", matchedTitle: "灯塔的约定", matchedYear: 2015, confirmedTileWide: true)
        let before = try dump(r)
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try dump(r) == before)
        #expect(try marker(r, anchor) == nil, "B1 reverted: qualifying lock skipped due to hand-locked unit keeps rescoped_to NULL")
        #expect(r.store.record(forKey: anchor)?.userLocked == true && r.store.record(forKey: anchor)?.isPendingRescope == false)
        #expect(r.store.record(forKey: unitTwo)?.providerID == "999")
        #expect(try count(r, "SELECT COUNT(*) FROM series_unit_decision") == 0)
    }

    @Test func crossScriptMissIsSafe() throws {
        let r = try rig()
        defer { finish(r) }
        try addF1(r)
        // 晴空物話 (traditional) is not 晴空物语: the exact rule misses and errs on the safe side.
        try lockLegacy(r, matchedTitle: "晴空物話2")
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try isUntouched(r, examined: true))
        #expect(r.store.record(forKey: anchor)?.userLocked == true)
    }

    @Test func rowsThatAreNotAnOnlineLockAreNeverExamined() throws {
        let r = try rig()
        defer { finish(r) }
        try addF1(r)
        // The user's own picture on the key, an automatic row, a deliberate 0.7.0 lock: none of them is a candidate.
        try r.store.setUserImage(try picture(seed: 4), key: anchor)
        #expect(r.store.migrate070Scopes().isEmpty)
        try r.store.revertUserChoice(key: anchor)
        try r.store.store(try picture(seed: 5), key: anchor, source: .online, provider: "tmdb", providerID: "200", matchedTitle: "晴空物语2", matchedYear: 2013)
        #expect(r.store.migrate070Scopes().isEmpty)
        try r.store.lockMatch(key: anchor, provider: "tmdb", providerID: "200", matchedTitle: "晴空物语2", matchedYear: 2013, confirmedTileWide: true)
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try count(r, "SELECT COUNT(*) FROM series_unit_decision") == 0)
    }

    // MARK: History off, atomicity

    @Test func disabledDuringParseCannotPublishAnOldMigrationEvenAfterReenable() throws {
        let r = try rig()
        defer { finish(r) }
        try addF1(r)
        try lockLegacy(r)
        let before = try dump(r)
        let store = r.store
        let token = try #require(store.frameWorkToken)
        store.migrate070ParseHook = {
            store.setFrameWorkEnabled(false)
            store.setFrameWorkEnabled(true)
        }
        defer { store.migrate070ParseHook = nil }
        #expect(store.migrate070Scopes(ifFrameToken: token).isEmpty)
        #expect(try dump(r) == before)
        store.migrate070ParseHook = nil
        let next = try #require(store.frameWorkToken)
        #expect(next != token)
        #expect(store.migrate070Scopes(ifFrameToken: next).map(\.unitKey) == [unitTwo])
    }

    @Test func turningOffDuringStartDoesNotWriteHistoryAndRestartCanResume() async throws {
        let r = try serviceRig(history: true)
        defer { finish(r) }
        try seedF2(r)
        r.service.onBeforeMigration = { @MainActor in
            r.preferences.value.persistHistory = false
            r.service.applyPreferences()
        }
        r.service.start()
        await r.service.settled()
        #expect(r.store.unitDecisionCount == 0 && r.store.record(forKey: anchor)?.userLocked == true)
        r.preferences.value.persistHistory = true
        r.service.applyPreferences()
        await r.service.settled()
        #expect(r.store.unitDecisionCount == 1 && r.store.record(forKey: unitTwo)?.userLocked == true)
    }

    @Test func historyOffWritesNothing() throws {
        let r = try rig()
        defer { finish(r) }
        try addF1(r)
        try lockLegacy(r)
        let before = try dump(r)
        #expect(r.store.migrate070Scopes(persistHistory: false).isEmpty)
        #expect(try dump(r) == before)
        // With the history on afterwards it runs.
        #expect(r.store.migrate070Scopes(persistHistory: true).count == 1)
    }

    @Test func aFailedWriteLeavesNothingOfTheCandidate() throws {
        let r = try rig()
        defer { finish(r) }
        try addF1(r)
        try lockLegacy(r)
        let before = try dump(r)
        let writer = try SQLiteDatabase(path: r.library.databaseURL.path)
        try writer.execute("""
            CREATE TRIGGER fail_unit_decision BEFORE INSERT ON series_unit_decision
            BEGIN SELECT RAISE(ABORT, 'forced failure'); END;
            """)
        #expect(r.store.migrate070Scopes().isEmpty, "a candidate that could not be written is not reported")
        #expect(try dump(r) == before, "no unit row, no decision, no marker")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: r.library.artworkDirectories.cache.path)) ?? []
        #expect(files.count == 1, "the copied picture file went with the rollback")
        // The failure is not remembered: once the trigger is gone the next run migrates.
        try writer.execute("DROP TRIGGER fail_unit_decision;")
        writer.close()
        #expect(r.store.migrate070Scopes().map(\.unitKey) == [unitTwo])
    }

    // MARK: The marker

    private func migrated(_ r: Rig, reresolved: Bool) throws {
        try addF1(r)
        try lockLegacy(r)
        try #require(r.store.migrate070Scopes().count == 1)
        if reresolved {
            // What the automatic run does for K afterwards: the 2009 entry, unlocked, and the marker stays.
            try r.store.store(try picture(seed: 7), key: anchor, source: .online, provider: "tmdb", providerID: "100",
                              expiresAt: r.clock.now.addingTimeInterval(30 * 86_400), matchedTitle: "晴空物语", matchedYear: 2009)
        }
    }

    @Test func storeAfterTheMigrationWritesAnUnlockedRowAndKeepsTheMarker() throws {
        let r = try rig()
        defer { finish(r) }
        try migrated(r, reresolved: true)
        let kRow = try #require(try rows(r, "SELECT user_locked, provider_id, matched_title, rescoped_to FROM artwork WHERE title_key = ?", [.text(anchor)]).first)
        #expect(kRow["user_locked"]?.intValue == 0 && kRow["provider_id"]?.stringValue == "100" && kRow["rescoped_to"]?.stringValue == unitTwo)
        let record = try #require(r.store.record(forKey: anchor))
        #expect(!record.userLocked && !record.isPendingRescope && record.matchedTitle == "晴空物语")
        #expect(r.store.migrate070Scopes().isEmpty, "a row with the marker is never examined again")
    }

    @Test(arguments: ["clearCache", "clearOnlineArtwork", "forget", "purgeExpired", "trimCache"], [false, true])
    func markerSurvivesEveryClearPath(action: String, reresolved: Bool) throws {
        let r = try rig(cacheLimit: action == "trimCache" ? 1 : ArtworkStore.defaultCacheLimit)
        defer { finish(r) }
        try migrated(r, reresolved: reresolved)
        let decisions = try dump(r).split(separator: "\n").filter { $0.hasPrefix("series_unit_decision") }
        r.clock.advance(days: 400)
        switch action {
        case "clearCache": r.store.clearCache()
        case "clearOnlineArtwork": _ = r.store.clearOnlineArtwork()
        case "forget": r.store.forget(mediaIDs: [], titleKeys: [anchor, unitTwo])
        case "purgeExpired": _ = r.store.purgeExpired()
        default: r.store.trimCache()
        }
        // The row (or the stub that replaced it) keeps the marker; the decision is not touched; nothing is examined again.
        #expect(try marker(r, anchor) == unitTwo, "\(action): the marker must stay on K")
        #expect(try dump(r).split(separator: "\n").filter { $0.hasPrefix("series_unit_decision") } == decisions)
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(try count(r, "SELECT COUNT(*) FROM series_unit_decision") == 1)
        // The unit's copy is a deliberate row ('') and survives with its marker as well.
        #expect(try marker(r, unitTwo) == "")
    }

    @Test func userRelockAfterMigrationIsNotRescoped() throws {
        let r = try rig()
        defer { finish(r) }
        try migrated(r, reresolved: true)
        // The user picks the 2013 entry for the whole tile again, by hand.
        try r.store.lockMatch(key: anchor, provider: "tmdb", providerID: "200", matchedTitle: "晴空物语2", matchedYear: 2013)
        #expect(try marker(r, anchor) == "", "a later lock on K is a deliberate tile-wide lock")
        let record = try #require(r.store.record(forKey: anchor))
        #expect(record.userLocked && !record.isPendingRescope)
        // Not even after the unit decision is gone: the marker is what remembers.
        try r.store.removeUnitDecision(anchorKey: anchor, season: 2)
        #expect(r.store.migrate070Scopes().isEmpty)
        #expect(r.store.record(forKey: anchor)?.userLocked == true)
    }

    @Test func aUserImageAfterMigrationAlsoWritesTheDeliberateMarker() throws {
        let r = try rig()
        defer { finish(r) }
        try migrated(r, reresolved: false)
        try r.store.setUserImage(try picture(seed: 8), key: anchor)
        #expect(try marker(r, anchor) == "")
        #expect(r.store.migrate070Scopes().isEmpty)
    }

    // MARK: Decision rule 13: every file of the season number

    @Test func theDecisionAppliesToEveryFileOfThatSeasonNumber() throws {
        let r = try rig()
        defer { finish(r) }
        // A file whose season comes from SxxEyy, not from the folder, counts for the unit like the others (stated rule).
        try addFile(r, "\(Self.f1Root)/第一季/Sky Tale S1 [01].mkv")
        try addFile(r, "\(Self.f1Root)/Sky Tale 2 S02E05.mkv") { $0.season = 2; $0.alternateTitle = "Sky Tale 2"; $0.seriesKey = anchor }
        try lockLegacy(r)
        #expect(r.store.migrate070Scopes().map(\.unitKey) == [unitTwo])
    }

    // MARK: Re-resolution of K

    @Test func pendingRowReadsUnlockedAndExpiredAndRunReResolves() async throws {
        let r = try rig()
        defer { finish(r) }
        let ids = try addF1(r)
        try lockLegacy(r)
        try #require(r.store.migrate070Scopes().count == 1)

        var router = FakeArtworkTransport.Router()
        router.tmdbShows = [OnlineFixtures.tmdbShow(id: 100, name: "晴空物语", original: "Sky Tale", date: "2009-04-05", poster: "/sky.jpg")]
        let transport = FakeArtworkTransport(router)
        let fakeClock = FakeArtworkClock(r.clock.now)
        let service = OnlineArtworkService.fake(transport: transport, clock: fakeClock, keys: .fake(saved: OnlineFixtures.key))
        let producer = ArtworkProducer(providers: service.providers(), onlineEnabled: true, sampleFrames: false)
        let resolver = ArtworkResolver(store: r.store, producer: producer, clock: { r.clock.now })
        await resolver.setRecordsHistory(true)
        let items = (1...2).compactMap { n -> ArtworkItem? in
            let url = r.root.appendingPathComponent("\(Self.f1Root)/第一季/Sky Tale S1 [0\(n)].mkv")
            return r.library.item(for: url).map { ArtworkItem(mediaID: $0.id, url: url) }
        }
        try #require(items.count == 2 && ids.count == 4)

        _ = await resolver.resolve(seriesKey: anchor, items: items)
        #expect(!transport.requests.isEmpty, "the pending lock did not stop the automatic run")
        let kRow = try #require(try rows(r, "SELECT user_locked, provider_id, rescoped_to FROM artwork WHERE title_key = ?", [.text(anchor)]).first)
        #expect(kRow["user_locked"]?.intValue == 0, "K re-resolved without a lock")
        #expect(kRow["provider_id"]?.stringValue == "100", "the 2009 entry, found by name")
        #expect(kRow["rescoped_to"]?.stringValue == unitTwo, "the marker stays")
        // The unit keeps its lock: the 2013 entry.
        let unit = try #require(r.store.record(forKey: unitTwo))
        #expect(unit.userLocked && unit.providerID == "200")
        // And no file carries a unit key.
        #expect(try count(r, "SELECT COUNT(*) FROM media_identity WHERE series_key LIKE '%#s%'") == 0)
    }

    // MARK: 0.6.2 compatibility

    /// The 0.6.2 Home query (`git show 4f69eff:Sources/Flayer/Library/HomeLibraryReader.swift`), the content and matched-title
    /// field groups on; the optional placement and unit-role groups are left out.
    private static let home062 = """
        SELECT m.id AS id, m.path AS path, m.title AS title, m.duration AS duration, m.last_played AS last_played,
               m.resume_position AS resume_position, m.watched AS watched,
               i.title AS i_title, i.alt_title AS i_alt_title, i.year AS i_year, i.season AS i_season, i.episode AS i_episode,
               i.kind AS i_kind, i.guess AS i_guess, i.series_key AS i_series_key, i.source AS i_source,
               a.user_locked AS a_user_locked, a.source AS a_source, a.provider AS a_provider, a.provider_id AS a_provider_id, a.content_media AS a_content_media, a.content_genres AS a_content_genres, a.matched_title AS a_matched_title, a.matched_year AS a_matched_year
        FROM media m
        LEFT JOIN media_identity i ON i.media_id = m.id
        LEFT JOIN artwork a ON a.title_key = i.series_key AND i.series_key != ''
        WHERE m.last_played IS NOT NULL
        ORDER BY m.last_played DESC, m.id DESC LIMIT ?
        """

    /// The 0.6.2 detail query (`git show 4f69eff:Sources/Flayer/Library/TitleDetailLocalReader.swift`, `rows(ids:keys:)`).
    private static let detail062 = """
        WITH home_files AS (SELECT id, folder_id FROM media WHERE id IN (%IDS%)),
             title_files AS (
                SELECT id FROM home_files
                UNION SELECT media_id FROM media_identity WHERE series_key IN (%KEYS%)
                UNION SELECT candidate.id FROM media candidate
                    WHERE candidate.folder_id IN (SELECT folder_id FROM home_files)
                    AND NOT EXISTS (SELECT 1 FROM media_identity WHERE media_id = candidate.id)
             )
        SELECT m.*, i.media_id AS identity_id, i.kind AS identity_kind, i.series_key, i.source AS identity_source,
               i.season, i.season_end, i.episode, i.episode_end, a.user_locked AS artwork_user_locked, a.matched_title AS artwork_matched_title, a.matched_year AS artwork_matched_year, a.content_media AS artwork_content_media
        FROM title_files f JOIN media m ON m.id = f.id
        LEFT JOIN media_identity i ON i.media_id = m.id
        LEFT JOIN artwork a ON a.title_key = i.series_key AND i.series_key != ''
        ORDER BY m.last_played DESC, m.id DESC
        """

    private func text(_ rows: [[String: SQLiteValue]]) -> [String] {
        rows.map { row in row.keys.sorted().map { "\($0)=\(row[$0]!)" }.joined(separator: "|") }
    }

    @Test func reader062QueriesStillWork() throws {
        let r = try rig()
        defer { finish(r) }
        let ids = try addF1(r)
        try lockLegacy(r)
        let homeBefore = text(try rows(r, Self.home062, [.integer(100)]))
        let detailSQL = Self.detail062.replacingOccurrences(of: "%IDS%", with: ids.map { _ in "?" }.joined(separator: ", "))
            .replacingOccurrences(of: "%KEYS%", with: "?")
        let detailBindings: [SQLiteValue] = ids.map(SQLiteValue.integer) + [.text(anchor)]
        let detailBefore = text(try rows(r, detailSQL, detailBindings))
        try #require(!homeBefore.isEmpty && !detailBefore.isEmpty)

        try #require(r.store.migrate070Scopes().count == 1)

        let homeAfter = try rows(r, Self.home062, [.integer(100)])
        let detailAfter = try rows(r, detailSQL, detailBindings)
        // The old merged tile: every file of K still joins the old lock, the 2013 entry, user-locked.
        #expect(text(homeAfter) == homeBefore, "the K#s2 rows do not change what 0.6.2 reads for K's files")
        #expect(text(detailAfter) == detailBefore)
        for row in homeAfter {
            #expect(row["a_user_locked"]?.intValue == 1 && row["a_matched_title"]?.stringValue == "晴空物语2" && row["a_matched_year"]?.intValue == 2013)
        }
        for row in detailAfter {
            #expect(row["artwork_user_locked"]?.intValue == 1 && row["artwork_matched_title"]?.stringValue == "晴空物语2")
        }
        // K's row keeps its 0.6.2 columns. After K re-resolves 0.6.2 sees the new automatic row instead (decision C6): the
        // old lock stays readable by 0.6.2 only until then.
        try r.store.store(try picture(seed: 7), key: anchor, source: .online, provider: "tmdb", providerID: "100",
                          expiresAt: r.clock.now.addingTimeInterval(30 * 86_400), matchedTitle: "晴空物语", matchedYear: 2009)
        let later = try rows(r, Self.home062, [.integer(100)])
        #expect(later.allSatisfy { $0["a_user_locked"]?.intValue == 0 && $0["a_matched_title"]?.stringValue == "晴空物语" })
    }

    @Test func aDatabaseWrittenByTheOldBuildOpensWithoutTheNewColumn() throws {
        // A 0.6.2 file has no `rescoped_to` and no decision table: opening it adds them in place, with no version change.
        let root = try ArtworkTestSupport.scratchFolder("migrate070-old")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("library.sqlite")
        let library = MediaLibrary(databaseURL: url)
        library.close()
        let before = try SQLiteDatabase(path: url.path, readOnly: true)
        let version = try before.scalarInt("PRAGMA user_version")
        before.close()
        let again = MediaLibrary(databaseURL: url)
        defer { again.close() }
        let store = try ArtworkStore(databaseURL: url, directories: again.artworkDirectories)
        defer { store.close() }
        #expect(store.migrate070Scopes().isEmpty)
        let after = try SQLiteDatabase(path: url.path, readOnly: true)
        defer { after.close() }
        #expect(try after.scalarInt("PRAGMA user_version") == version)
        #expect(after.columnExists("rescoped_to", in: "artwork") && after.tableExists("series_unit_decision"))
    }

    // MARK: FlayerHomeService: launch and history switch

    @MainActor private struct ServiceRig {
        let library: HomeLibraryRig
        let preferences: FlayerPreferencesStore
        let service: FlayerHomeService
        var store: ArtworkStore { library.library.artworkStore! }
    }

    private func serviceRig(history: Bool, reopeningFixtureRoot root: URL? = nil) throws -> ServiceRig {
        let library = try HomeLibraryRig(label: "migrate070-service", reopeningFixtureRoot: root)
        let preferences = FlayerPreferencesStore(fileURL: library.root.appendingPathComponent("preferences.json"))
        preferences.value.persistHistory = history
        let service = FlayerHomeService(library: library.library, preferences: preferences, online: nil,
                                        builder: HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }), isPassive: false,
                                        opener: { _ in }, revealer: { _ in }, thumbnailCacheClearer: {})
        return ServiceRig(library: library, preferences: preferences, service: service)
    }

    private func finish(_ s: ServiceRig) {
        s.service.model.reader.close()
        s.library.finish()
    }

    /// F2 written straight through the rig's own store, so the service sees the same database.
    private func seedF2(_ s: ServiceRig) throws {
        let store = s.store
        for (folder, name, season, alt) in [("第一季", "Sky Tale S1 [01].mkv", 1, "Sky Tale"), ("第二季", "Sky Tale 2 [01].mkv", 2, "Sky Tale 2")] {
            let url = s.library.root.appendingPathComponent("动漫/（2009）晴空物语/\(folder)/\(name)")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
            s.library.library.noteOpened(source: MediaSource(url: url))
            let id = try #require(s.library.library.item(for: url)?.id)
            var record = MediaIdentityRecord(mediaID: id, parsed: MediaTitleParser.parse(url: url))
            record.season = season
            record.alternateTitle = alt
            record.seriesKey = anchor
            try store.saveIdentity(record)
        }
        try store.lockMatch(key: anchor, provider: "tmdb", providerID: "200", matchedTitle: "晴空物语2", matchedYear: 2013)
    }

    @Test func atLaunchTheMigrationRunsOnceBeforeHomeStartsAndNeverWithHistoryOff() async throws {
        // Materialize a real pre-existing shared-key lock while recording is enabled.
        // Close both helpers before constructing a *new* history-off session against the same SQLite file.
        let previous = try serviceRig(history: true)
        defer { finish(previous) } // sole removal owner of this test's random fixture directory
        try seedF2(previous)
        previous.service.model.reader.close()
        previous.library.library.close()
        let off = try serviceRig(history: false, reopeningFixtureRoot: previous.library.root)
        defer { off.service.model.reader.close(); off.library.library.close() }
        #expect(throws: ArtworkStoreError.historyOff) {
            try off.store.lockMatch(key: "new-private-write", provider: "tmdb", providerID: "201")
        }
        off.service.start()
        await off.service.settled()
        #expect(off.store.unitDecisionCount == 0, "history off: nothing is written at launch")
        #expect(off.store.record(forKey: anchor)?.userLocked == true)
        // A preference change that leaves the history off does not run it either.
        off.service.applyPreferences()
        await off.service.settled()
        #expect(off.store.unitDecisionCount == 0)

        // Switching the history on runs it, once.
        off.preferences.value.persistHistory = true
        off.service.applyPreferences()
        await off.service.settled()
        #expect(off.store.unitDecisionCount == 1)
        #expect(off.store.record(forKey: unitTwo)?.userLocked == true)
        let rescopedMarker = off.store.record(forKey: anchor)?.rescopedTo
        #expect(rescopedMarker == unitTwo)
        // Off and on again: examined again would change nothing, and the marker keeps it so.
        off.preferences.value.persistHistory = false
        off.service.applyPreferences()
        off.preferences.value.persistHistory = true
        off.service.applyPreferences()
        await off.service.settled()
        #expect(off.store.unitDecisionCount == 1 && off.store.record(forKey: anchor)?.rescopedTo == unitTwo)

        let on = try serviceRig(history: true)
        defer { finish(on) }
        try seedF2(on)
        on.service.start()
        await on.service.settled()
        #expect(on.store.unitDecisionCount == 1, "history on: the launch run migrates before Home starts")
        #expect(on.store.record(forKey: unitTwo)?.userLocked == true)
        #expect(on.store.record(forKey: anchor)?.rescopedTo == unitTwo)
    }

    // MARK: S1 / R10: 0.6.2 downgrade writes after migration

    /// Literal 0.6.2 `ArtworkStore.upsert` SQL (`git show 4f69eff:Sources/Flayer/Artwork/ArtworkStore.swift:1585-1605`):
    /// updates every 0.6.2 column (including `source_stamp`) and leaves additive 0.7.0 `rescoped_to` untouched.
    private static let upsert062SQL = """
        INSERT INTO artwork (
            title_key, source, provider, provider_id, file, file_size, width, height,
            source_stamp, fetched_at, expires_at, attempts, user_locked, last_used_at,
            content_media, content_genres, matched_title, matched_year
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(title_key) DO UPDATE SET
            source=excluded.source, provider=excluded.provider, provider_id=excluded.provider_id,
            file=excluded.file, file_size=excluded.file_size, width=excluded.width, height=excluded.height,
            source_stamp=excluded.source_stamp, fetched_at=excluded.fetched_at, expires_at=excluded.expires_at,
            attempts=excluded.attempts, user_locked=excluded.user_locked, last_used_at=excluded.last_used_at,
            content_media=excluded.content_media, content_genres=excluded.content_genres,
            matched_title=excluded.matched_title, matched_year=excluded.matched_year
        """

    @Test(arguments: ["userImage", "differentMatch", "sameMatchAgain", "sameMatchBareLock"])
    func downgrade062UserWriteAfterMigrationSurvivesReopenAndResolve(mode: String) async throws {
        let r = try rig()
        defer { finish(r) }
        let ids = try addF1(r)
        try lockLegacy(r)
        let originalRow = try #require(try rows(r, "SELECT fetched_at, expires_at FROM artwork WHERE title_key = ?", [.text(anchor)]).first)
        let originalFetchedAt = originalRow["fetched_at"]?.doubleValue ?? r.clock.now.timeIntervalSince1970

        // 1. 0.7.0 migrates K -> K#s2, leaving K pending rescope (`rescoped_to = K#s2`, `source_stamp = 'rescoped:070'`).
        try #require(r.store.migrate070Scopes().map(\.unitKey) == [unitTwo])
        let stampRow = try #require(try rows(r, "SELECT source_stamp, rescoped_to FROM artwork WHERE title_key = ?", [.text(anchor)]).first)
        #expect(stampRow["source_stamp"]?.stringValue == ArtworkStore.pendingRescopeStamp)
        #expect(stampRow["rescoped_to"]?.stringValue == unitTwo)

        // 2. Simulate 0.6.2 opening the DB and writing a user choice via literal 0.6.2 upsert SQL.
        let writer = try SQLiteDatabase(path: r.library.databaseURL.path)
        let expectedFileURL: URL?
        let expectedProviderID: String
        let expectedSource: ArtworkSource
        let expectedMatchedTitle: String?
        switch mode {
        case "userImage":
            let fileName = "user-062-pic.png"
            let url = r.library.artworkDirectories.userImages.appendingPathComponent(fileName)
            try FileManager.default.createDirectory(at: r.library.artworkDirectories.userImages, withIntermediateDirectories: true)
            let data = ArtworkTestSupport.png(width: 300, height: 450, seed: 11)
            try data.write(to: url)
            try writer.run(Self.upsert062SQL, [
                .text(anchor), .text("user"), .text(""), .text(""), .text(fileName),
                .integer(Int64(data.count)), .integer(300), .integer(450),
                .text(""), .real(originalFetchedAt), .null, .integer(0), .integer(1), .real(originalFetchedAt),
                .null, .null, .null, .null
            ])
            expectedFileURL = url
            expectedProviderID = ""
            expectedSource = .user
            expectedMatchedTitle = nil
        case "differentMatch":
            let fileName = "cache-062-diff.jpg"
            try FileManager.default.createDirectory(at: r.library.artworkDirectories.cache, withIntermediateDirectories: true)
            let url = r.library.artworkDirectories.cache.appendingPathComponent(fileName)
            let data = ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 12)
            try data.write(to: url)
            try writer.run(Self.upsert062SQL, [
                .text(anchor), .text("online"), .text("tmdb"), .text("555"), .text(fileName),
                .integer(Int64(data.count)), .integer(300), .integer(450),
                .text("on"), .real(originalFetchedAt + 60), .real(originalFetchedAt + 86_400 * 30),
                .integer(0), .integer(1), .real(originalFetchedAt + 60),
                .text("tv"), .text("16"), .text("星环战记"), .integer(2016)
            ])
            expectedFileURL = url
            expectedProviderID = "555"
            expectedSource = .online
            expectedMatchedTitle = "星环战记"
        case "sameMatchAgain":
            // Exact same entry AND exact same fetched_at timestamp as before migration!
            let fileName = "cache-062-same.jpg"
            try FileManager.default.createDirectory(at: r.library.artworkDirectories.cache, withIntermediateDirectories: true)
            let url = r.library.artworkDirectories.cache.appendingPathComponent(fileName)
            let data = ArtworkTestSupport.jpeg(width: 300, height: 450, seed: 13)
            try data.write(to: url)
            try writer.run(Self.upsert062SQL, [
                .text(anchor), .text("online"), .text("tmdb"), .text("200"), .text(fileName),
                .integer(Int64(data.count)), .integer(300), .integer(450),
                .text("on"), .real(originalFetchedAt), .real(originalFetchedAt + 86_400 * 30),
                .integer(0), .integer(1), .real(originalFetchedAt),
                .text("tv"), .text("16"), .text("晴空物语2"), .integer(2013)
            ])
            expectedFileURL = url
            expectedProviderID = "200"
            expectedSource = .online
            expectedMatchedTitle = "晴空物语2"
        default:
            // Bare 0.6.2 `lockMatch` repeating the exact same entry at the exact same timestamp (no `store` yet).
            try writer.run(Self.upsert062SQL, [
                .text(anchor), .text("online"), .text("tmdb"), .text("200"), .text(""),
                .integer(0), .integer(0), .integer(0),
                .text(""), .real(originalFetchedAt), .real(originalFetchedAt),
                .integer(0), .integer(1), .real(originalFetchedAt),
                .text("tv"), .text("16"), .text("晴空物语2"), .integer(2013)
            ])
            expectedFileURL = nil
            expectedProviderID = "200"
            expectedSource = .online
            expectedMatchedTitle = "晴空物语2"
        }
        writer.close()

        // 3. Reopen 0.7.0 store + HomeLibraryReader + ArtworkResolver.
        let reopened = try ArtworkStore(databaseURL: r.library.databaseURL, directories: r.library.artworkDirectories, clock: { r.clock.now })
        defer { reopened.close() }

        // Marker `rescoped_to = K#s2` stays intact, and migration never re-examines K.
        #expect(try marker(r, anchor) == unitTwo)
        #expect(reopened.migrate070Scopes().isEmpty)

        // K is treated as an active effective user lock (NOT pending rescope!).
        let rec = try #require(reopened.record(forKey: anchor))
        #expect(rec.userLocked && !rec.isPendingRescope && rec.source == expectedSource && rec.providerID == expectedProviderID)
        #expect(rec.matchedTitle == expectedMatchedTitle)
        if let expectedFileURL {
            if case .ready(let readyRec, let readyURL) = reopened.lookup(key: anchor) {
                #expect(readyRec.userLocked && readyURL.path == expectedFileURL.path)
            } else {
                Issue.record("\(mode): lookup must return .ready for the 0.6.2 user write")
            }
        }

        // HomeLibraryReader sees the active user lock too.
        let reader = HomeLibraryReader(databaseURL: r.library.databaseURL)
        defer { reader.close() }
        let s1Row = try #require(reader.rows().first { $0.mediaID == ids[0] })
        #expect(s1Row.identity?.userLocked == true && s1Row.identity?.artworkSource == expectedSource)

        // ArtworkResolver.resolve NEVER overwrites the lock and NEVER deletes the image file!
        var router = FakeArtworkTransport.Router()
        router.tmdbShows = [OnlineFixtures.tmdbShow(id: 100, name: "晴空物语", original: "Sky Tale", date: "2009-04-05", poster: "/sky.jpg")]
        let transport = FakeArtworkTransport(router)
        let fakeClock = FakeArtworkClock(r.clock.now)
        let service = OnlineArtworkService.fake(transport: transport, clock: fakeClock, keys: .fake(saved: OnlineFixtures.key))
        let producer = ArtworkProducer(providers: service.providers(), onlineEnabled: true, sampleFrames: false)
        let resolver = ArtworkResolver(store: reopened, producer: producer, clock: { r.clock.now })
        await resolver.setRecordsHistory(true)
        let items = (1...2).compactMap { n -> ArtworkItem? in
            let url = r.root.appendingPathComponent("\(Self.f1Root)/第一季/Sky Tale S1 [0\(n)].mkv")
            return r.library.item(for: url).map { ArtworkItem(mediaID: $0.id, url: url) }
        }
        let outcome = await resolver.resolve(seriesKey: anchor, items: items)
        #expect(outcome.reusedExisting && transport.requests.isEmpty)
        let afterRec = try #require(reopened.record(forKey: anchor))
        #expect(afterRec.userLocked && afterRec.source == expectedSource && afterRec.providerID == expectedProviderID)
        if let expectedFileURL {
            #expect(FileManager.default.fileExists(atPath: expectedFileURL.path), "\(mode): 0.6.2 image file must survive resolve")
        }
        // `store` with another provider is also rejected as locked.
        #expect(throws: ArtworkStoreError.locked) {
            try reopened.store(try picture(seed: 19), key: anchor, source: .online, provider: "tmdb", providerID: "100",
                               matchedTitle: "晴空物语", matchedYear: 2009)
        }
        if let expectedFileURL {
            #expect(FileManager.default.fileExists(atPath: expectedFileURL.path))
        }
    }

    @Test func downgrade062MarkUsedAndClearCacheKeepRowPendingRescope() throws {
        let r = try rig()
        defer { finish(r) }
        try addF1(r)
        try lockLegacy(r)
        try #require(r.store.migrate070Scopes().map(\.unitKey) == [unitTwo])

        // 0.6.2 `markUsed` and `clearCache` update only `last_used_at` / `file` / `expires_at`, never `source_stamp`.
        let writer = try SQLiteDatabase(path: r.library.databaseURL.path)
        try writer.run("UPDATE artwork SET last_used_at = ? WHERE title_key = ?", [.real(r.clock.now.timeIntervalSince1970 + 120), .text(anchor)])
        try writer.run("UPDATE artwork SET file = '', file_size = 0, width = 0, height = 0, expires_at = ? WHERE source != 'user' AND user_locked = 1",
                       [.real(r.clock.now.timeIntervalSince1970 + 180)])
        writer.close()

        let reopened = try ArtworkStore(databaseURL: r.library.databaseURL, directories: r.library.artworkDirectories, clock: { r.clock.now })
        defer { reopened.close() }
        let rec = try #require(reopened.record(forKey: anchor))
        #expect(!rec.userLocked && rec.isPendingRescope && rec.rescopedTo == unitTwo)
        if case .expired = reopened.lookup(key: anchor) {} else { Issue.record("pending row stays expired after 0.6.2 markUsed/clearCache") }
    }

    // MARK: R3 / S7: cheap SQL filtering & unlocked parsing

    @Test func twoHundredNonQualifyingHandMatchedTitlesWithUnidentifiedMediaDoZeroParses() throws {
        let r = try rig()
        defer { finish(r) }
        let db = try #require(r.library.database)
        let now = r.clock.now.timeIntervalSince1970

        try db.transaction {
            // 150 dated locked titles whose matched_year <= key year (100 equal, 50 earlier).
            for i in 1...150 {
                let keyYear = i <= 100 ? 2010 : 2015
                let matchedYear = i <= 100 ? 2010 : 2012
                let key = "星环战记\(i)|\(keyYear)"
                try db.run("INSERT INTO media (path, kind, title, date_added, last_played) VALUES (?, 'file', ?, ?, ?)",
                           [.text("/v/星环战记\(i) (\(keyYear))/S01/E01.mkv"), .text("E01.mkv"), .real(now), .real(now)])
                let mid = db.lastInsertRowID
                try db.run("""
                    INSERT INTO media_identity (media_id, title, alt_title, year, season, episode, kind, guess, series_key, source, identified_at)
                    VALUES (?, ?, 'Star', ?, 1, 1, 'episode', 'series', ?, 'name', ?)
                    """, [.integer(mid), .text("星环战记\(i)"), .integer(Int64(keyYear)), .text(key), .real(now)])
                try db.run("""
                    INSERT INTO artwork (title_key, source, provider, provider_id, file, file_size, width, height, source_stamp,
                                         fetched_at, expires_at, attempts, user_locked, last_used_at, matched_title, matched_year)
                    VALUES (?, 'online', 'tmdb', ?, '', 0, 0, 0, '', ?, ?, 0, 1, ?, ?, ?)
                    """, [.text(key), .text("\(1000 + i)"), .real(now), .real(now + 86_400), .real(now),
                          .text("星环战记\(i) 2"), .integer(Int64(matchedYear))])
            }
            // 50 undated locked titles whose stored row year >= matched_year.
            for i in 1...50 {
                let key = "灯塔的约定\(i)"
                try db.run("INSERT INTO media (path, kind, title, date_added, last_played) VALUES (?, 'file', ?, ?, ?)",
                           [.text("/v/灯塔的约定\(i)/S01/E01.mkv"), .text("E01.mkv"), .real(now), .real(now)])
                let mid = db.lastInsertRowID
                try db.run("""
                    INSERT INTO media_identity (media_id, title, alt_title, year, season, episode, kind, guess, series_key, source, identified_at)
                    VALUES (?, ?, 'Beacon', 2018, 1, 1, 'episode', 'series', ?, 'name', ?)
                    """, [.integer(mid), .text("灯塔的约定\(i)"), .text(key), .real(now)])
                try db.run("""
                    INSERT INTO artwork (title_key, source, provider, provider_id, file, file_size, width, height, source_stamp,
                                         fetched_at, expires_at, attempts, user_locked, last_used_at, matched_title, matched_year)
                    VALUES (?, 'online', 'tmdb', ?, '', 0, 0, 0, '', ?, ?, 0, 1, ?, ?, 2018)
                    """, [.text(key), .text("\(2000 + i)"), .real(now), .real(now + 86_400), .real(now), .text("灯塔的约定\(i) 2")])
            }
            // 20 unidentified media rows in `media` (no `media_identity`).
            for i in 1...20 {
                try db.run("INSERT INTO media (path, kind, title, date_added, last_played) VALUES (?, 'file', ?, ?, ?)",
                           [.text("/v/归航/Unidentified_\(i).mkv"), .text("Unidentified_\(i).mkv"), .real(now), .real(now)])
            }
        }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func inc() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let parses = Counter()
        r.store.migrate070ParseHook = { parses.inc() }
        defer { r.store.migrate070ParseHook = nil }

        #expect(r.store.migrate070Scopes(persistHistory: true).isEmpty)
        #expect(parses.count == 0, "200 non-qualifying hand-matched titles + unidentified media must incur 0 parses")
    }

    @Test func singleSeasonLaterYearTitlesWithoutUnidentifiedMediaDoZeroParsesAndParsingDoesNotHoldLock() throws {
        let r = try rig()
        defer { finish(r) }
        let db = try #require(r.library.database)
        let now = r.clock.now.timeIntervalSince1970

        // Single-season dated title with matched_year > keyYear and NO unidentified media: SQL GROUP BY skips it (0 parses).
        try db.transaction {
            let key = "雾港的回声|2009"
            try db.run("INSERT INTO media (path, kind, title, date_added, last_played) VALUES (?, 'file', 'E01.mkv', ?, ?)",
                       [.text("/v/（2009）雾港的回声/第一季/Harbor Echo [01].mkv"), .real(now), .real(now)])
            let mid = db.lastInsertRowID
            try db.run("""
                INSERT INTO media_identity (media_id, title, alt_title, year, season, episode, kind, guess, series_key, source, identified_at)
                VALUES (?, '雾港的回声', 'Harbor Echo', 2009, 1, 1, 'episode', 'series', ?, 'name', ?)
                """, [.integer(mid), .text(key), .real(now)])
            try db.run("""
                INSERT INTO artwork (title_key, source, provider, provider_id, file, file_size, width, height, source_stamp,
                                     fetched_at, expires_at, attempts, user_locked, last_used_at, matched_title, matched_year)
                VALUES (?, 'online', 'tmdb', '3001', '', 0, 0, 0, '', ?, ?, 0, 1, ?, '雾港的回声 2', 2013)
                """, [.text(key), .real(now), .real(now + 86_400), .real(now)])
        }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func inc() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let parses = Counter()
        r.store.migrate070ParseHook = { parses.inc() }
        #expect(r.store.migrate070Scopes(persistHistory: true).isEmpty)
        #expect(parses.count == 0, "SQL GROUP BY season count < 2 skips parsing when no unidentified rows exist")

        // Now add F2 (qualifying) and prove `ArtworkStore.lock` is NOT held during parsing by calling a locked store getter inside the hook!
        try addF1(r)
        try lockLegacy(r)
        let storeRef = r.store
        r.store.migrate070ParseHook = {
            parses.inc()
            // `unitDecisionCount` acquires `ArtworkStore.lock` (non-recursive NSLock); this would deadlock if lock were held while parsing.
            _ = storeRef.unitDecisionCount
        }
        defer { r.store.migrate070ParseHook = nil }

        #expect(r.store.migrate070Scopes(persistHistory: true).map(\.unitKey) == [unitTwo])
        #expect(parses.count > 0)
    }

    @Test func nonQualifyingDatedSingleSeasonAndUndatedNullYearWithThousandsOfUnidentifiedRowsDoZeroParsesOnSecondLaunchAndSurvive062Relock() throws {
        // R3 / S7 (Ruling 3): both common non-qualifying shapes alongside 2,000 unidentified rows.
        // First launch may parse and marks each row `rescoped_to = ''` ("examined, stays tile-wide").
        // Second launch performs ZERO parses. A later 0.6.2 lock on either row still reads as the user's lock.
        let r = try rig()
        defer { finish(r) }
        let db = try #require(r.library.database)
        let now = r.clock.now.timeIntervalSince1970
        let datedKey = "星环战记|2009"
        let undatedKey = "灯塔的约定"

        try db.transaction {
            // Shape 1: dated key with matched_year > key year and only one season.
            try db.run("INSERT INTO media (path, kind, title, date_added, last_played) VALUES (?, 'file', 'E01.mkv', ?, ?)",
                       [.text("/v/（2009）星环战记/第一季/Star Ring [01].mkv"), .real(now), .real(now)])
            let m1 = db.lastInsertRowID
            try db.run("""
                INSERT INTO media_identity (media_id, title, alt_title, year, season, episode, kind, guess, series_key, source, identified_at)
                VALUES (?, '星环战记', 'Star Ring', 2009, 1, 1, 'episode', 'series', ?, 'name', ?)
                """, [.integer(m1), .text(datedKey), .real(now)])
            try db.run("""
                INSERT INTO artwork (title_key, source, provider, provider_id, file, file_size, width, height, source_stamp,
                                     fetched_at, expires_at, attempts, user_locked, last_used_at, matched_title, matched_year)
                VALUES (?, 'online', 'tmdb', '4001', '', 0, 0, 0, '', ?, ?, 0, 1, ?, '星环战记 2', 2013)
                """, [.text(datedKey), .real(now), .real(now + 86_400), .real(now)])

            // Shape 2: undated key whose identity years are all NULL.
            try db.run("INSERT INTO media (path, kind, title, date_added, last_played) VALUES (?, 'file', 'E01.mkv', ?, ?)",
                       [.text("/v/灯塔的约定/第一季/Beacon [01].mkv"), .real(now), .real(now)])
            let m2 = db.lastInsertRowID
            try db.run("""
                INSERT INTO media_identity (media_id, title, alt_title, year, season, episode, kind, guess, series_key, source, identified_at)
                VALUES (?, '灯塔的约定', 'Beacon', NULL, 1, 1, 'episode', 'series', ?, 'name', ?)
                """, [.integer(m2), .text(undatedKey), .real(now)])
            try db.run("""
                INSERT INTO artwork (title_key, source, provider, provider_id, file, file_size, width, height, source_stamp,
                                     fetched_at, expires_at, attempts, user_locked, last_used_at, matched_title, matched_year)
                VALUES (?, 'online', 'tmdb', '4002', '', 0, 0, 0, '', ?, ?, 0, 1, ?, '灯塔的约定 2', 2015)
                """, [.text(undatedKey), .real(now), .real(now + 86_400), .real(now)])

            // 2,000 unidentified media rows (no media_identity).
            for i in 1...2_000 {
                try db.run("INSERT INTO media (path, kind, title, date_added, last_played) VALUES (?, 'file', ?, ?, ?)",
                           [.text("/v/归航/Unidentified_\(i).mkv"), .text("Unidentified_\(i).mkv"), .real(now), .real(now)])
            }
        }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func inc() { lock.withLock { value += 1 } }
            func reset() { lock.withLock { value = 0 } }
            var count: Int { lock.withLock { value } }
        }
        let parses = Counter()
        r.store.migrate070ParseHook = { parses.inc() }
        defer { r.store.migrate070ParseHook = nil }

        // First launch: evaluates both shapes, migrates nothing, marks both `rescoped_to = ''`.
        #expect(r.store.migrate070Scopes(persistHistory: true).isEmpty)
        #expect(parses.count > 0)
        #expect(try marker(r, datedKey) == "" && marker(r, undatedKey) == "")
        #expect(r.store.record(forKey: datedKey)?.userLocked == true && r.store.record(forKey: datedKey)?.isPendingRescope == false)
        #expect(r.store.record(forKey: undatedKey)?.userLocked == true && r.store.record(forKey: undatedKey)?.isPendingRescope == false)

        // Second launch: ZERO parses despite 2,000 unidentified rows still in `media`.
        parses.reset()
        #expect(r.store.migrate070Scopes(persistHistory: true).isEmpty)
        #expect(parses.count == 0, "R3/S7: examined non-qualifying rows must incur 0 parses on subsequent launches")

        // A later 0.6.2 lock (literal 4f69eff upsert SQL) on both rows still reads as the user's effective lock.
        let later = now + 3_600
        let writer = try SQLiteDatabase(path: r.library.databaseURL.path)
        for (key, pid, title, year) in [(datedKey, "4099", "星环战记 终章", 2016), (undatedKey, "4098", "灯塔的约定 特别篇", 2017)] {
            try writer.run("""
                INSERT INTO artwork (title_key, source, provider, provider_id, file, file_size, width, height,
                                     source_stamp, fetched_at, expires_at, attempts, user_locked, last_used_at,
                                     content_media, content_genres, matched_title, matched_year)
                VALUES (?, 'online', 'tmdb', ?, '', 0, 0, 0, '', ?, ?, 0, 1, ?, 'tv', '16', ?, ?)
                ON CONFLICT(title_key) DO UPDATE SET
                    source=excluded.source, provider=excluded.provider, provider_id=excluded.provider_id,
                    file=excluded.file, file_size=excluded.file_size, width=excluded.width, height=excluded.height,
                    source_stamp=excluded.source_stamp, fetched_at=excluded.fetched_at, expires_at=excluded.expires_at,
                    attempts=excluded.attempts, user_locked=excluded.user_locked, last_used_at=excluded.last_used_at,
                    content_media=excluded.content_media, content_genres=excluded.content_genres,
                    matched_title=excluded.matched_title, matched_year=excluded.matched_year
                """, [.text(key), .text(pid), .real(later), .real(later + 86_400), .real(later), .text(title), .integer(Int64(year))])
        }
        writer.close()

        let reopened = try ArtworkStore(databaseURL: r.library.databaseURL, directories: r.library.artworkDirectories, clock: { r.clock.now })
        defer { reopened.close() }
        reopened.migrate070ParseHook = { parses.inc() }
        #expect(reopened.migrate070Scopes(persistHistory: true).isEmpty && parses.count == 0)
        for (key, pid, title) in [(datedKey, "4099", "星环战记 终章"), (undatedKey, "4098", "灯塔的约定 特别篇")] {
            let rec = try #require(reopened.record(forKey: key))
            #expect(rec.userLocked && !rec.isPendingRescope && rec.providerID == pid && rec.matchedTitle == title)
        }
    }

    @Test func concurrentRowRewriteBetweenStep1AndCommitSkipsCandidateWithoutCorruptingDecision() throws {
        // N1 (Ruling 4): if K's locked row is overwritten with a different provider/id/title/year (leaving rescoped_to NULL)
        // between Step 1 and the commit lock, migrate070Scopes skips it instead of mixing old/new metadata.
        let r = try rig()
        defer { finish(r) }
        try addF1(r)
        try lockLegacy(r)

        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            func take() -> Bool { lock.withLock { if fired { return false }; fired = true; return true } }
        }
        let once = Once()
        let storeRef = r.store
        r.store.migrate070ParseHook = {
            guard once.take() else { return }
            // Writer without `confirmedTileWide` (like TitleDetailModel's lockMatch calls): overwrites lock leaving rescoped_to NULL.
            try? storeRef.lockMatch(key: anchor, provider: "tmdb", providerID: "999",
                                    contentFacts: PosterContentFacts(media: .tv, genreIDs: [16]),
                                    matchedTitle: "灯塔的约定", matchedYear: 2016, confirmedTileWide: false)
        }
        defer { r.store.migrate070ParseHook = nil }

        #expect(r.store.migrate070Scopes(persistHistory: true).isEmpty)
        #expect(r.store.unitDecision(anchorKey: anchor, season: 2) == nil, "N1: must not write decision mixing old title with new providerID")
        #expect(r.store.record(forKey: unitTwo) == nil)
        let rec = try #require(r.store.record(forKey: anchor))
        #expect(rec.userLocked && !rec.isPendingRescope && rec.providerID == "999" && rec.matchedTitle == "灯塔的约定" && rec.matchedYear == 2016)
        #expect(try marker(r, anchor) == nil)
    }
}
