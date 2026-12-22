import Foundation
import os
import Testing
@testable import Flayer

@MainActor @Suite(.serialized) struct OrganizerRegistrationRollbackTests {
    private typealias Failure = LocalFileOrganizer.Failure
    private let from = "时轨之门.mkv", to = "星环战记.mkv" // l10n-ignore

    @Test func changedAfterPreviewRollsBackOnlyNewRegistrationAndCanRetry() async throws {
        let f = try OrganizerFixture()
        let lib = MediaLibrary(databaseURL: f.state.appendingPathComponent("library.sqlite"))
        defer { lib.close() }
        let db = try #require(lib.database)
        try f.put(from, "first")
        let organizer = try lib.fileOrganizer(root: f.root, registered: nil, didCommit: nil)
        let plan = try await organizer.previewMoves([.init(from: from, to: to)])
        let ticket = try await organizer.confirmMoves(plan.id)
        try f.put(from, "changed-size")
        await #expect(throws: Failure.changed) { try await organizer.execute(ticket) }
        #expect(lib.folders.isEmpty)
        #expect(try db.scalarInt("SELECT count(*) FROM folders") == 0)
        #expect(try db.scalarInt("SELECT count(*) FROM library_catalog_root") == 0)
        let second = try await organizer.previewMoves([.init(from: from, to: to)])
        let again = try await organizer.confirmMoves(second.id)
        _ = try await organizer.execute(again)
        #expect(try f.get(to) == "changed-size")
        #expect(lib.folders.count == 1)
        #expect(try db.scalarInt("SELECT count(*) FROM library_catalog_root") == 1)
    }

    @Test func expiryDuringRegistrationRestoresBothRowsAndRegistrationClosure() async throws {
        let f = try OrganizerFixture(); try f.put(from)
        let lib = MediaLibrary(databaseURL: f.state.appendingPathComponent("library.sqlite")); defer { lib.close() }
        let db = try #require(lib.database)
        let sink = try OrganizerLibraryIndex(databaseURL: lib.databaseURL, root: f.root, folderID: nil)
        let now = OSAllocatedUnfairLock(initialState: TimeInterval(0))
        var registrations = 0
        let organizer = try LocalFileOrganizer(root: f.root, stateParent: f.state, registerOnRun: {
            let folder = try lib.registerOrganizerRoot(sink)
            registrations += 1
            if registrations == 1 { now.withLock { $0 += 301 } }
            return .init(authorized: { true }, index: { _,_ in }, rollback: { try lib.rollbackOrganizerRoot(folder) })
        }, clock: { now.withLock { $0 } })
        let p = try await organizer.previewMoves([.init(from: from, to: to)])
        let ticket = try await organizer.confirmMoves(p.id)
        await #expect(throws: Failure.expired) { try await organizer.execute(ticket) }
        #expect(lib.folders.isEmpty)
        #expect(try db.scalarInt("SELECT count(*) FROM library_catalog_root") == 0)
        #expect(try db.scalarInt("SELECT count(*) FROM folders") == 0)
        let q = try await organizer.previewMoves([.init(from: from, to: to)])
        let second = try await organizer.confirmMoves(q.id)
        _ = try await organizer.execute(second)
        #expect(registrations == 2 && lib.folders.count == 1 && f.exists(to))
    }

    @Test func outstandingOlderBatchDoesNotRegisterUnrelatedNewRun() async throws {
        let f = try OrganizerFixture(); try f.put(from); try f.put("晴空物语.mkv") // l10n-ignore
        let first = try LocalFileOrganizer(root: f.root, stateParent: f.state, afterMove: { _ in throw Failure.changed })
        let old = try await first.previewMoves([.init(from: "晴空物语.mkv", to: "雾港的回声.mkv")]) // l10n-ignore
        let oldTicket = try await first.confirmMoves(old.id)
        await #expect(throws: Failure.recoveryRequired(old.id)) { try await first.execute(oldTicket) }
        let lib = MediaLibrary(databaseURL: f.state.appendingPathComponent("library.sqlite")); defer { lib.close() }
        let db = try #require(lib.database)
        let second = try lib.fileOrganizer(root: f.root, registered: nil, didCommit: nil)
        let p = try await second.previewMoves([.init(from: from, to: to)])
        let t = try await second.confirmMoves(p.id)
        await #expect(throws: Failure.recoveryRequired(old.id)) { try await second.execute(t) }
        #expect(f.exists(from) && !f.exists(to) && lib.folders.isEmpty)
        #expect(try db.scalarInt("SELECT count(*) FROM folders") == 0)
        #expect(try db.scalarInt("SELECT count(*) FROM library_catalog_root") == 0)
    }

    @Test func failingIndexAfterDurableMoveRetainsNewBindingForRecovery() async throws {
        let f = try OrganizerFixture(); try f.put(from)
        let lib = MediaLibrary(databaseURL: f.state.appendingPathComponent("library.sqlite")); defer { lib.close() }
        let db = try #require(lib.database)
        try db.run("INSERT INTO media(path,title,kind) VALUES(?,'','file')", [.text(f.stored(from))])
        try db.execute("CREATE TRIGGER hold_index BEFORE UPDATE OF path ON media BEGIN SELECT RAISE(ABORT,'hold'); END;")
        let organizer = try lib.fileOrganizer(root: f.root, registered: nil, didCommit: nil)
        let p = try await organizer.previewMoves([.init(from: from, to: to)])
        let t = try await organizer.confirmMoves(p.id)
        await #expect(throws: Failure.indexPending(p.id)) { try await organizer.execute(t) }
        #expect(f.exists(to) && !f.exists(from))
        #expect(lib.folders.count == 1)
        #expect(try db.scalarInt("SELECT count(*) FROM library_catalog_root") == 1)
        try db.execute("DROP TRIGGER hold_index")
        _ = try await organizer.recover(p.id)
    }

    @Test func concurrentRegistrationIsNotOursToUndo() async throws {
        let f = try OrganizerFixture()
        let lib = MediaLibrary(databaseURL: f.state.appendingPathComponent("library.sqlite"))
        defer { lib.close() }
        try f.put(from)
        let organizer = try lib.fileOrganizer(root: f.root, registered: nil, didCommit: nil)
        let plan = try await organizer.previewMoves([.init(from: from, to: to)])
        let ticket = try await organizer.confirmMoves(plan.id)
        let other = try lib.registerCatalogFolder(f.root, kind: .local)
        await #expect(throws: Failure.unauthorized) { try await organizer.execute(ticket) }
        #expect(lib.folders.map(\.id) == [other.id])
        #expect(try lib.database?.scalarInt("SELECT count(*) FROM library_catalog_root WHERE folder_id=?", [.integer(other.id)]) == 1)
        #expect(!f.exists(to))
    }
}
