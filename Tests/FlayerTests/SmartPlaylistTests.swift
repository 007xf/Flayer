import Foundation
import Testing
@testable import Flayer

@MainActor
private final class SmartFixture {
    let rig: HomeLibraryRig, db: SQLiteDatabase
    var access: SmartPlaylistAccess? = .init(scope: .local, privacy: .standard)
    var time = Date(timeIntervalSince1970: 1_800_000_000)
    init() throws {
        let r = try HomeLibraryRig(label: "smart-playlist")
        rig = r
        db = try #require(r.library.database)
    }
    func finish() { rig.finish() }
    func service(_ scope: SmartPlaylistScope = .local) throws -> SmartPlaylistService {
        try SmartPlaylistService(library: rig.library, scope: scope, current: { [weak self] in self?.access },
                                 now: { [weak self] in self?.time ?? .distantPast })
    }
    @discardableResult
    func add(_ path: String, title: String = "Film", seconds: Double = 30, days: Int = 0, watched: Bool = false,
             plays: Int = 0, resume: Double = 0, folder: Int64? = nil) throws -> Int64 {
        let date = time.addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
        try db.run("""
            INSERT INTO media(path,title,kind,duration,date_added,watched,last_played,play_count,resume_position,folder_id)
            VALUES(?,?,'file',?,?,?,?,?,?,?)
            """, [.text(path), .text(title), .real(seconds), .real(date), .integer(watched ? 1 : 0),
                  plays > 0 ? .real(date) : .null, .integer(Int64(plays)), .real(resume), folder.map(SQLiteValue.integer) ?? .null])
        return db.lastInsertRowID
    }
}

@MainActor
struct SmartPlaylistTests {
    @Test func closedGrammarNameBoundsAndNoImplicitMigration() throws {
        let f = try SmartFixture(); defer { f.finish() }
        let s = try f.service()
        #expect(try s.list().isEmpty)
        #expect(!f.db.tableExists("smart_playlist_v1"))
        let bad: [SmartPlaylistRule] = [.all([]), .any([]), .durationLessThan(seconds: 0), .durationAtLeast(seconds: .max),
                                        .playedWithin(days: -1), .addedWithin(days: 3_651),
                                        .all(Array(repeating: .kind(.audio), count: 32)),
                                        .all([.any([.all([.any([.all([.kind(.video)])])])])])]
        for rule in bad { #expect(throws: SmartPlaylistError.invalidRule) { try s.save(name: "X", rule: rule) } }
        for name in ["", "   ", "a\0b", "bad\nname", String(repeating: "a", count: 101)] {
            #expect(throws: SmartPlaylistError.invalidName) { try s.save(name: name, rule: .kind(.audio)) }
        }
        #expect(!f.db.tableExists("smart_playlist_v1"))
        let n = try s.save(name: "  Café ');SELECT 1;--  ", rule: .kind(.audio))
        #expect(n.name == "Café ');SELECT 1;--")
        #expect(throws: SmartPlaylistError.duplicateName) { try s.save(name: "cafe\u{301} ');select 1;--", rule: .kind(.video)) }
        #expect(f.db.tableExists("media"))
    }

    @Test func compositionStrictBoundariesAndUnknowns() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let s = try f.service()
        let a = try f.add("/fixture/just.mp4", seconds: 1_799, days: 7)
        let b = try f.add("/fixture/album.flac", seconds: 1, days: 6)
        _ = try f.add("/fixture/exact.mp4", seconds: 1_800); _ = try f.add("/fixture/zero.mp4", seconds: 0)
        _ = try f.add("/fixture/old.mp4", days: 8); _ = try f.add("/fixture/future.mp4", days: -1)
        _ = try f.add("/fixture/seen.mp4", watched: true); _ = try f.add("/fixture/list.m3u8")
        let rule = SmartPlaylistRule.all([.watch(.unwatched), .addedWithin(days: 7), .durationLessThan(seconds: 1_800),
                                         .any([.kind(.video), .kind(.audio)])])
        let d = try s.save(name: "My half hour", rule: rule)
        #expect(try await s.page(d.id).items.map(\.id) == [b, a])
        #expect(try s.definition(d.id).rule == rule)
        #expect(try f.db.scalarInt("SELECT count(*) FROM playlist_items") == 0)
        let ge = try s.save(name: "Long", rule: .durationAtLeast(seconds: 1_800))
        #expect(try await s.page(ge.id).items.count == 1)
    }

    @Test func historiesAndProbeKindsUseExistingLibrarySemantics() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let s = try f.service()
        let idle = try f.add("/fixture/idle.dat"), started = try f.add("/fixture/part.dat", plays: 1, resume: 12)
        let done = try f.add("/fixture/end.dat", days: 21, watched: true, plays: 1)
        _ = try f.add("/fixture/flag.dat", watched: true)
        try f.db.run("UPDATE media SET audio_codec='aac' WHERE id=?", [.integer(idle)])
        try f.db.run("UPDATE media SET audio_codec='aac',width=1920 WHERE id=?", [.integer(started)])
        let cases: [(SmartPlaylistRule, [Int64])] = [(.watch(.unwatched), [started,idle]), (.watch(.neverPlayed), [idle]),
            (.watch(.inProgress), [started]), (.playedWithin(days: 10), [started]), (.kind(.audio), [idle])]
        for (i, entry) in cases.enumerated() {
            let id = try s.save(name: "Policy \(i)", rule: entry.0).id
            #expect(try await s.page(id).items.map(\.id) == entry.1)
        }
        let id = try s.save(name: "Recent or finished", rule: .any([.watch(.inProgress), .all([.watch(.watched), .playedWithin(days: 22)])])).id
        #expect(try await s.page(id).items.map(\.id) == [done, started])
    }

    @Test func editsAndReopenPreserveIdentityNotMembershipManualPlaylistsUntouched() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let s = try f.service()
        let a = try f.add("/fixture/a.mkv")
        let manual = MediaSource(url: URL(fileURLWithPath: "/fixture/manual.mp4", isDirectory: false))
        let fixed = try f.rig.library.savePlaylist(name: "Evening", sources: [manual])
        let def = try s.save(name: "Evening", rule: .watch(.neverPlayed))
        let root = f.rig.root
        f.rig.library.close()
        let l = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { l.close() }
        let reopened = try SmartPlaylistService(library: l, scope: .local, current: { .init(scope: .local, privacy: .standard) })
        #expect(try reopened.list() == [def])
        #expect(try await reopened.page(def.id).items.map(\.id) == [a])
        let edited = try reopened.save(name: "Evening 2", rule: .kind(.video), replacing: def)
        #expect(edited.id == def.id && edited.revision == 2)
        #expect(throws: SmartPlaylistError.revisionConflict) { try reopened.remove(def) }
        #expect(throws: SmartPlaylistError.revisionConflict) { try reopened.save(name: "Old editor", rule: .kind(.video), replacing: def) }
        try reopened.remove(edited)
        #expect(try reopened.list().isEmpty)
        #expect(l.loadPlaylistItems(id: fixed.id).map(\.url) == [manual.url])
    }

    @Test func cursorSeekIsStableAcrossInsertAndUsesOneClockAnchor() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let s = try f.service()
        var ids: [Int64] = []
        for i in 1...8 { ids.append(try f.add("/fixture/\(i).mkv", days: 7)) }
        let d = try s.save(name: "Week", rule: .addedWithin(days: 7))
        let one = try await s.page(d.id, limit: 3)
        #expect(one.items.map(\.id) == Array(ids.suffix(3).reversed()))
        f.time = f.time.addingTimeInterval(86_400)
        let newID = try f.add("/fixture/new.mkv")
        let oneCursor: SmartPlaylistCursor = try #require(one.next)
        let two = try await s.page(d.id, after: oneCursor, limit: 3)
        let twoCursor: SmartPlaylistCursor = try #require(two.next)
        let three = try await s.page(d.id, after: twoCursor, limit: 3)
        #expect((one.items + two.items + three.items).map(\.id) == Array(ids.reversed()))
        #expect(three.next == nil)
        #expect(try await s.page(d.id).items.map(\.id) == [newID])
    }

    @Test func cursorBoundToServicePlaylistRevisionPrivacyAndHistoryClear() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let s = try f.service(), t = try f.service()
        for i in 1...5 { try f.add("/fixture/t\(i).mkv") }
        let a = try s.save(name: "A", rule: .kind(.video)), b = try s.save(name: "B", rule: .kind(.video))
        let c = try #require(try await s.page(a.id, limit: 1).next)
        await #expect(throws: SmartPlaylistError.staleCursor) { try await t.page(a.id, after: c) }
        await #expect(throws: SmartPlaylistError.staleCursor) { try await s.page(b.id, after: c) }
        for size in [0,101] { await #expect(throws: SmartPlaylistError.invalidPage) { try await s.page(a.id, limit: size) } }
        f.access = .init(scope: .local, privacy: .standard, generation: 1)
        await #expect(throws: SmartPlaylistError.staleCursor) { try await s.page(a.id, after: c) }
        f.access = .init(scope: .local, privacy: .standard)
        #expect(f.rig.library.clearHistory().didCommit)
        await #expect(throws: SmartPlaylistError.staleCursor) { try await s.page(a.id, after: c) }
        for i in 1...2 { try f.add("/fixture/fresh\(i).mkv") }
        let c2 = try #require(try await s.page(a.id, limit: 1).next)
        _ = try s.save(name: "A", rule: .kind(.audio), replacing: a)
        await #expect(throws: SmartPlaylistError.staleCursor) { try await s.page(a.id, after: c2) }
    }

    @Test func historyOffDoesNotInferMembershipOrLeakOpenedButUnindexedRows() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let s = try f.service()
        try f.db.run("INSERT INTO folders(path) VALUES(?)", [.text("/fixture/indexed")])
        let libraryID = try f.add("/fixture/indexed/saved.mkv", folder: f.db.lastInsertRowID)
        _ = try f.add("/fixture/remembered-only.mkv", plays: 1)
        let visible = try s.save(name: "Videos", rule: .kind(.video))
        let protected = try s.save(name: "Combined", rule: .any([.kind(.video), .watch(.unwatched)]))
        f.access = .init(scope: .local, privacy: .historyOff)
        #expect(try await s.page(visible.id).items.map(\.id) == [libraryID])
        await #expect(throws: SmartPlaylistError.privacyRestricted) { try await s.page(protected.id) }
        #expect(throws: SmartPlaylistError.privacyRestricted) { try s.save(name: "Never", rule: .kind(.audio)) }
        f.access = .init(scope: .local, privacy: .privateSession)
        #expect(throws: SmartPlaylistError.privacyRestricted) { try s.list() }
        await #expect(throws: SmartPlaylistError.privacyRestricted) { try await s.playbackSource(in: visible.id, for: libraryID) }
        #expect(throws: SmartPlaylistError.privacyRestricted) { try s.remove(visible) }
        f.access = .init(scope: .local, privacy: .historyOff)
        try s.remove(protected)
        #expect(try s.list() == [visible])
    }

    @Test func cloudOwnerAndProviderMustMatchAndNoSignedOrArbitraryURLIsSelected() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let a = CloudAccountReference(service: .googleDrive, key: String(repeating:"a",count:32))
        let b = CloudAccountReference(service: .googleDrive, key: String(repeating:"b",count:32))
        let o = CloudAccountReference(service: .oneDrive, key: a.key)
        #expect(throws: SmartPlaylistError.invalidScope) { try f.service(.cloud(.init(service:.googleDrive,key:"invalid"))) }
        func route(_ ref: CloudAccountReference) -> String {
            CloudDriveAddress(service: ref.service, accountKey: ref.key).url(itemID: "same/file", name:"Original file.mkv").absoluteString
        }
        let local = try f.add("/fixture/own.mkv")
        let target = try f.add(route(a))
        for bad in [route(b),route(o),route(a) + "?token=x",route(a) + "#x",route(a) + "/extra",
                    "https://fixtures.invalid/no-network.mkv","//remote/synthetic.mkv","not-a-file"] {
            try f.add(bad)
        }
        let localService = try f.service()
        let d = try localService.save(name: "Selection", rule: .durationLessThan(seconds:100))
        #expect(try await localService.page(d.id).items.map(\.id) == [local])
        f.access = .init(scope: .cloud(a), privacy: .standard)
        let s = try f.service(.cloud(a)), own = try s.save(name:"Selection",rule:.durationLessThan(seconds:100))
        #expect(try await s.page(own.id).items.map(\.id) == [target])
        let source = try await s.playbackSource(in: own.id, for: target)
        #expect(source.url.absoluteString == route(a) && source.driveID == "gdrive/" + a.key && source.headers.isEmpty)
        await #expect(throws: SmartPlaylistError.notFound) { try await s.playbackSource(in: own.id, for: local) }
        #expect(throws: SmartPlaylistError.notFound) { try s.definition(d.id) }
        f.access = .init(scope: .cloud(b), privacy: .standard)
        #expect(throws: SmartPlaylistError.scopeChanged) { try s.list() }
        let other = try f.service(.cloud(b))
        #expect(try other.list().isEmpty)
        #expect(throws: SmartPlaylistError.notFound) { try other.remove(own) }
        f.access = .init(scope: .cloud(a), privacy: .historyOff)
        await #expect(throws: SmartPlaylistError.privacyRestricted) { try await s.page(own.id) }
        f.access = nil
        await #expect(throws: SmartPlaylistError.scopeChanged) { try await s.playbackSource(in: own.id, for: target) }
    }

    @Test func liveRowsAndExplicitPlayUseCurrentRulesPathsAndNormalQueue() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let s = try f.service(), d = try s.save(name: "New", rule: .watch(.neverPlayed))
        let a = try f.add("/fixture/movie.mp4")
        #expect(try await s.page(d.id).items.map(\.id) == [a])
        try f.db.run("UPDATE media SET path=? WHERE id=?", [.text("/fixture/renamed.mp4"), .integer(a)])
        let chosen = try await s.playbackSource(in: d.id, for: a)
        let queue = PlaylistStore(fileURL: f.rig.root.appendingPathComponent("test-queue.json"), defaults: TemporaryDefaults.make(), persistHistory:false)
        queue.load(sources:[chosen])
        #expect(queue.items.map(\.url.path) == ["/fixture/renamed.mp4"])
        try f.db.run("UPDATE media SET watched=1 WHERE id=?", [.integer(a)])
        #expect(try await s.page(d.id).items.isEmpty)
        await #expect(throws: SmartPlaylistError.notFound) { try await s.playbackSource(in: d.id, for: a) }
    }

    @Test func sparseMultipleWindowsNoDropsAndCancellation() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        try f.db.execute("""
            WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<2049)
            INSERT INTO media(path,title,duration) SELECT '/fixture/'||x||'.mkv','Fixture',CASE WHEN x%510=1 THEN 15 ELSE 999 END FROM n
            """)
        let s = try f.service(), id = try s.save(name:"Sparse", rule:.durationLessThan(seconds:20)).id
        let first = try await s.page(id,limit:2)
        let firstCursor: SmartPlaylistCursor = try #require(first.next)
        let second = try await s.page(id,after:firstCursor,limit:2)
        let secondCursor: SmartPlaylistCursor = try #require(second.next)
        let third = try await s.page(id,after:secondCursor,limit:2)
        #expect((first.items + second.items + third.items).map(\.id) == [2041,1531,1021,511,1])
        #expect(third.next == nil)
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await s.page(id)
        }
        await #expect(throws: SmartPlaylistError.cancelled) { try await task.value }
    }

    @Test func staleAccessBeforeDeliveryReturnsNoMetadata() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let control = try f.service()
        let id = try control.save(name:"Restricted",rule:.kind(.video)).id
        _ = try f.add("/fixture/hidden.mkv")
        var reads = 0
        let s = try SmartPlaylistService(library:f.rig.library,scope:.local,current:{
            reads += 1
            return .init(scope:.local,privacy: reads <= 2 ? .standard : .privateSession)
        })
        await #expect(throws: SmartPlaylistError.privacyRestricted) { try await s.page(id) }
    }

    @Test func eventsSignalWatchWritesWithoutPollingOrRewritingMembership() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let s = try f.service()
        var seen: [SmartPlaylistChange] = []
        let stream = try s.changes()
        let consumer = Task { @MainActor in for await event in stream { seen.append(event) } }
        defer { consumer.cancel() }
        #expect(await wait(2) { seen.contains(.refresh) })
        let id = try s.save(name:"Watch",rule:.watch(.unwatched)).id
        #expect(await wait(2) { seen.contains(.definitionsChanged) })
        let a = try f.add("/fixture/evt.mkv"), source = try await s.playbackSource(in:id,for:a)
        _ = f.rig.library.setWatched([source], watched:true, persistHistory:true)
        #expect(await wait(2) { seen.contains(.libraryChanged) })
        #expect(try await s.page(id).items.isEmpty)
    }

    @Test func corruptSerializedRulesDoNotSilentlyBecomeMatchAll() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let s = try f.service(), d = try s.save(name:"Corrupt",rule:.kind(.audio))
        let invalid = Data(#"{"sql":"SELECT * FROM media"}"#.utf8)
        try f.db.run("UPDATE smart_playlist_v1 SET rule=? WHERE id=?", [.blob(invalid),.text(d.id.uuidString)])
        #expect(throws: SmartPlaylistError.corruptDefinition) { try s.definition(d.id) }
        await #expect(throws: SmartPlaylistError.corruptDefinition) { try await s.page(d.id) }
        try s.remove(d)
        #expect(try s.list().isEmpty)
    }

    @Test func aCorruptDurationCannotQualifyAsLongOrShort() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let s = try f.service()
        let expected = try f.add("/fixture/true.mkv",seconds:120)
        let a = try f.add("/fixture/text.mkv"), b = try f.add("/fixture/infinity.mkv")
        try f.db.run("UPDATE media SET duration='not-a-number' WHERE id=?", [.integer(a)])
        try f.db.run("UPDATE media SET duration=1e999 WHERE id=?", [.integer(b)])
        let longer = try s.save(name:"Valid longer",rule:.durationAtLeast(seconds:100))
        let shorter = try s.save(name:"Valid shorter",rule:.durationLessThan(seconds:150))
        #expect(try await s.page(longer.id).items.map(\.id) == [expected])
        #expect(try await s.page(shorter.id).items.map(\.id) == [expected])
    }

    @Test func tamperedDeepPayloadAndNonintegerRevisionsFailClosedWithoutCrashing() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let s = try f.service(), d = try s.save(name:"Bad",rule:.kind(.audio))
        let nested = Data((String(repeating:"[",count:256) + "1" + String(repeating:"]",count:256)).utf8)
        try f.db.run("UPDATE smart_playlist_v1 SET rule=? WHERE id=?", [.blob(nested), .text(d.id.uuidString)])
        #expect(throws: SmartPlaylistError.corruptDefinition) { try s.definition(d.id) }
        try f.db.run("UPDATE smart_playlist_v1 SET revision=1e300 WHERE id=?", [.text(d.id.uuidString)])
        #expect(throws: SmartPlaylistError.corruptDefinition) { try s.list() }
        #expect(throws: SmartPlaylistError.corruptDefinition) { try s.remove(d) }
    }

    @Test func capsArePerScopeAndExplicitNamesSurviveHistoryClear() throws {
        let f = try SmartFixture(); defer { f.finish() }
        let s = try f.service()
        for i in 1...SmartPlaylistService.maxDefinitions { _ = try s.save(name:"R\(i)",rule:.kind(.video)) }
        #expect(throws: SmartPlaylistError.capacity) { try s.save(name:"Overflow",rule:.kind(.audio)) }
        #expect(f.rig.library.clearHistory().didCommit)
        #expect(try s.list().count == SmartPlaylistService.maxDefinitions)
    }

    @Test func sessionFactoryCannotOverrideSystemHistoryOrInventAnAccount() async throws {
        let f = try SmartFixture(); defer { f.finish() }
        let defaults = TemporaryDefaults.make()
        let queue = PlaylistStore(fileURL:f.rig.root.appendingPathComponent("queue.json"),defaults:defaults,persistHistory:false)
        let coordinator = PlaybackCoordinator(configuration:.init(audioEnabled:false,persistHistory:false),playlist:queue,
                                               library:f.rig.library,commandDefaults:defaults)
        let session = FlayerSession(controller:coordinator)
        let s = try session.smartPlaylists(for:.local) { .init(scope:.local,privacy:.standard) }
        #expect(throws: SmartPlaylistError.privacyRestricted) { try s.save(name:"Off",rule:.kind(.audio)) }
        coordinator.configuration.persistHistory = true
        let d = try s.save(name:"On",rule:.watch(.unwatched))
        coordinator.configuration.persistHistory = false
        await #expect(throws: SmartPlaylistError.privacyRestricted) { try await s.page(d.id) }
        let foreign = SmartPlaylistScope.cloud(.init(service:.googleDrive,key:String(repeating:"a",count:32)))
        let hidden = try session.smartPlaylists(for:foreign) { .init(scope:foreign,privacy:.standard) }
        #expect(throws: SmartPlaylistError.scopeChanged) { try hidden.list() }
    }
}
