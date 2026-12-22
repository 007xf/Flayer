import Foundation
import os
import Testing
@testable import Flayer

@MainActor @Suite(.serialized) struct OrganizerRegistrationOwnershipTests {
    private typealias Failure = LocalFileOrganizer.Failure
    private let from = "时轨之门.mkv", to = "星环战记.mkv" // l10n-ignore

    @Test func publishedJournalRetainsCatalogBindingIfDirectorySyncFails() async throws {
        let f = try OrganizerFixture(); try f.put(from)
        let lib = MediaLibrary(databaseURL: f.state.appendingPathComponent("library.sqlite")); defer { lib.close() }
        let sink = try OrganizerLibraryIndex(databaseURL: lib.databaseURL, root: f.root, folderID: nil)
        let organizer = try LocalFileOrganizer(root: f.root, stateParent: f.state, authorized: { false }, registerOnRun: {
            let folder = try lib.registerOrganizerRoot(sink)
            return .init(authorized: { true }, index: { _, _ in }, rollback: { try lib.rollbackOrganizerRoot(folder) })
        }, syncNewJournalDirectory: { _ in throw Failure.io(5) })
        let plan = try await organizer.previewMoves([.init(from: from, to: to)])
        let ticket = try await organizer.confirmMoves(plan.id)
        await #expect(throws: Failure.io(5)) { try await organizer.execute(ticket) }
        #expect(lib.folders.count == 1)
        #expect(f.exists(from) && !f.exists(to))
        let receipt = try await organizer.recover(plan.id)
        #expect(receipt.id == plan.id && receipt.phase == .undone && f.exists(from) && !f.exists(to))
    }

    @Test func rollbackErrorDoesNotHideExpiryOrPreventTheNextConfirmedRun() async throws {
        let f = try OrganizerFixture(); try f.put(from)
        let lib = MediaLibrary(databaseURL: f.state.appendingPathComponent("library.sqlite")); defer { lib.close() }
        let sink = try OrganizerLibraryIndex(databaseURL: lib.databaseURL, root: f.root, folderID: nil)
        let now = OSAllocatedUnfairLock(initialState: TimeInterval(0))
        var registrations = 0, rollbacks = 0
        let organizer = try LocalFileOrganizer(root: f.root, stateParent: f.state, registerOnRun: {
            let folder = try lib.registerOrganizerRoot(sink)
            registrations += 1
            if registrations == 1 { now.withLock { $0 += 301 } }
            return .init(authorized: { true }, index: { _, _ in }, rollback: {
                rollbacks += 1
                if rollbacks == 1 { throw Failure.io(5) }
                try lib.rollbackOrganizerRoot(folder)
            })
        }, clock: { now.withLock { $0 } })
        let first = try await organizer.previewMoves([.init(from: from, to: to)])
        let firstTicket = try await organizer.confirmMoves(first.id)
        await #expect(throws: Failure.expired) { try await organizer.execute(firstTicket) }
        #expect(f.exists(from) && !f.exists(to))
        let retry = try await organizer.previewMoves([.init(from: from, to: to)])
        let retryTicket = try await organizer.confirmMoves(retry.id)
        _ = try await organizer.execute(retryTicket)
        #expect(f.exists(to) && lib.folders.count == 1)
    }

    @Test func aSecondWindowConfirmingTheProvisionalRowKeepsItAfterRollback() async throws {
        let f = try OrganizerFixture(); try f.put(from)
        let url = f.state.appendingPathComponent("library.sqlite")
        let one = MediaLibrary(databaseURL: url), two = MediaLibrary(databaseURL: url)
        defer { one.close(); two.close() }
        let sink = try OrganizerLibraryIndex(databaseURL: url, root: f.root, folderID: nil)
        let now = OSAllocatedUnfairLock(initialState: TimeInterval(0))
        let organizer = try LocalFileOrganizer(root: f.root, stateParent: f.state, registerOnRun: {
            let folder = try one.registerOrganizerRoot(sink)
            _ = try two.registerCatalogFolder(f.root, kind: .local)
            now.withLock { $0 += 301 }
            return .init(authorized: { true }, index: { _, _ in }, rollback: { try one.rollbackOrganizerRoot(folder) })
        }, clock: { now.withLock { $0 } })
        let first = try await organizer.previewMoves([.init(from: from, to: to)])
        let ticket = try await organizer.confirmMoves(first.id)
        await #expect(throws: Failure.expired) { try await organizer.execute(ticket) }
        let db = try #require(two.database)
        #expect(try db.scalarInt("SELECT count(*) FROM folders") == 1)
        #expect(try db.scalarInt("SELECT count(*) FROM library_catalog_root") == 1)
        #expect(f.exists(from) && !f.exists(to))
    }
}
