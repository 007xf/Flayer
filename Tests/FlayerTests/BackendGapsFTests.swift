import Darwin
import Foundation
import Testing
@testable import Flayer

@Suite("Library, subtitles and organizer interface gaps", .serialized)
struct BackendGapsFTests {
    typealias Failure = LocalFileOrganizer.Failure

    @Test @MainActor func scanFailuresAreTypedScopedAndClearedBySuccessOrRemoval() async throws {
        let f = try OrganizerFixture()
        let library = MediaLibrary(databaseURL: f.state.appendingPathComponent("wall.sqlite"))
        defer { library.close() }
        let folder = try library.registerCatalogFolder(f.root, kind: .local)
        var stale = LibraryFolder(url: f.root, recursive: false)
        stale.id = folder.id
        #expect(await library.scanFolder(stale) == .failed)
        #expect(library.catalogScanErrors[folder.id] == .sourceChanged)
        let other = try library.registerCatalogFolder(f.url("Season"), kind: .local)
        #expect(await library.scanFolder(other) == .completed)
        #expect(library.catalogScanErrors[folder.id] == .sourceChanged)
        let cancelled = Task { () -> MediaLibrary.ScanOutcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await library.scanFolder(folder)
        }
        #expect(await cancelled.value == .cancelled)
        #expect(library.catalogScanErrors[folder.id] == .sourceChanged)
        #expect(await library.scanFolder(folder) == .completed)
        #expect(library.catalogScanErrors.isEmpty)
        #expect(await library.scanFolder(stale) == .failed)
        library.removeFolder(id: folder.id)
        #expect(library.catalogScanErrors.isEmpty)
    }

    @Test @MainActor func filteredPagesCountOnlyWallMembersAndExposeMeasuredSeconds() async throws {
        let f = try OrganizerFixture()
        try f.put("时轨之门.mkv")
        try f.put("晴空物语.mkv")
        try f.put("Season/星环战记.mkv")
        let library = MediaLibrary(databaseURL: f.state.appendingPathComponent("wall.sqlite"))
        defer { library.close() }
        let first = try library.registerCatalogFolder(f.root, kind: .local)
        let other = try library.registerCatalogFolder(f.url("Season"), kind: .local)
        #expect(await library.scanFolder(first) == .completed)
        #expect(await library.scanFolder(other) == .completed)
        let db = try #require(library.database)
        try db.run("INSERT INTO media(path,title,folder_id) VALUES(?,?,?)",
                   [.text(f.stored("雾港的回声.mkv")), .text("雾港的回声"), .integer(first.id)])
        #expect(try library.catalogCount() == 3)
        #expect(try library.catalogCount(folderID: first.id) == 2)
        #expect(try library.catalogCount(folderID: other.id) == 1)
        #expect(try library.catalogCount(folderID: -1) == 0)
        library.saveResumePosition(source: MediaSource(url: f.url("时轨之门.mkv")), seconds: 37, duration: 140)
        let a = try library.catalogPage(folderID: first.id, limit: 1)
        let b = try library.catalogPage(folderID: first.id, after: try #require(a.next), limit: 1)
        let cards = a.cards + b.cards
        #expect(b.next == nil && Set(cards.map(\.id)).count == 2)
        #expect(cards.allSatisfy { $0.folderID == first.id })
        #expect(cards.compactMap(\.duration) == [140])
        #expect(cards.first(where: { $0.duration != nil })?.resumeSeconds == 37)
        #expect(try library.catalogPage(folderID: other.id).cards.first?.duration == nil)
        #expect(throws: LibraryCatalogError.invalidPageSize) { try library.catalogPage(folderID: first.id, limit: 0) }
    }

    @Test func allCatalogAndLocalSubtitleErrorsAreLocalized() {
        let catalog: [LibraryCatalogError] = [.invalidRoot, .rootUnavailable, .sidecarScopeUnavailable, .scanIncomplete,
                                              .sourceChanged, .invalidPageSize, .itemUnavailable, .databaseUnavailable]
        let subtitle: [SubtitleOnlineError] = [.notLocalFile, .fileTooSmall, .noResults]
        let source = FlayerL10n.$override.withValue(.zhHans) {
            catalog.compactMap(\.errorDescription) + subtitle.compactMap(\.errorDescription)
        }
        #expect(Set(source).count == 11)
        #expect(source.allSatisfy { $0.contains("。") })
        let translated = FlayerL10n.$override.withValue(.en) {
            catalog.compactMap(\.errorDescription) + subtitle.compactMap(\.errorDescription)
        }
        #expect(translated.count == 11)
        #expect(translated.allSatisfy { !$0.isEmpty && !source.contains($0) })
    }

    @Test func optInPreviewIsReadOnlyAndUndoRemovesSharedNewParentsAfterReopen() async throws {
        let f = try OrganizerFixture(), o = try f.open()
        try f.put("时轨之门.mkv"); try f.put("时轨之门.srt")
        let moves: [LocalFileOrganizer.Move] = [
            .init(from: "时轨之门.mkv", to: "Season/S1/E1/时轨之门.mkv"),
            .init(from: "时轨之门.srt", to: "Season/S1/E1/时轨之门.srt")
        ]
        await #expect(throws: Failure.notFound) { try await o.previewMoves(moves) }
        let p = try await o.previewMoves(moves, createMissingParents: true)
        #expect(p.missingParents == ["Season/S1", "Season/S1/E1"])
        #expect(!f.exists("Season/S1"))
        #expect(try f.fm.contentsOfDirectory(atPath: f.state.path).isEmpty)
        let t = try await o.confirmMoves(p.id)
        #expect(try await o.execute(t).phase == .applied)
        #expect(f.exists(moves[0].to) && f.exists(moves[1].to))
        let reopened = try f.open()
        #expect(try await reopened.undo(p.id).phase == .undone)
        #expect(try await reopened.undo(p.id).phase == .undone)
        #expect(!f.exists("Season/S1") && f.exists("Season"))
        #expect(f.exists(moves[0].from) && f.exists(moves[1].from))
    }

    @Test func optInStillRejectsAliasesSymlinksAndStaleParents() async throws {
        let f = try OrganizerFixture(), o = try f.open()
        try f.put("时轨之门.mkv"); try f.put("星环战记.mkv")
        let first = LocalFileOrganizer.Move(from: "时轨之门.mkv", to: "S1/时轨之门.mkv")
        await #expect(throws: Failure.ambiguousPlan) {
            try await o.previewMoves([first, .init(from: "星环战记.mkv", to: "s1/星环战记.mkv")], createMissingParents: true)
        }
        await #expect(throws: Failure.ambiguousPlan) {
            try await o.previewMoves([first, .init(from: "星环战记.mkv", to: "S1")], createMissingParents: true)
        }
        try f.fm.createSymbolicLink(at: f.url("alias"), withDestinationURL: f.state)
        await #expect(throws: Failure.unsafePath) {
            try await o.previewMoves([.init(from: "时轨之门.mkv", to: "alias/S1/时轨之门.mkv")], createMissingParents: true)
        }
        let p = try await o.previewMoves([first], createMissingParents: true)
        let ticket = try await o.confirmMoves(p.id)
        try f.fm.createDirectory(at: f.url("S1"), withIntermediateDirectories: false)
        await #expect(throws: Failure.changed) { try await o.execute(ticket) }
        #expect(try await o.history().isEmpty)
        #expect(f.exists("S1") && f.exists(first.from) && !f.exists(first.to))
    }

    @Test func interruptionDuringDirectoryCreationCannotAdoptACompetingFolder() async throws {
        let f = try OrganizerFixture(), clash = f.url("S2")
        try f.put("时轨之门.mkv"); try f.put("星环战记.mkv")
        let o = try LocalFileOrganizer(root: f.root, stateParent: f.state, index: { _, pass in
            if pass == .preflight { try FileManager.default.createDirectory(at: clash, withIntermediateDirectories: false) }
        })
        let p = try await o.previewMoves([.init(from: "时轨之门.mkv", to: "S1/时轨之门.mkv"),
                                          .init(from: "星环战记.mkv", to: "S2/星环战记.mkv")], createMissingParents: true)
        let t = try await o.confirmMoves(p.id)
        await #expect(throws: Failure.recoveryRequired(p.id)) { try await o.execute(t) }
        let reopened = try f.open()
        #expect(try await reopened.recover(p.id).phase == .undone)
        #expect(f.exists("时轨之门.mkv") && f.exists("星环战记.mkv") && !f.exists("S1") && f.exists("S2"))
        #expect(try f.fm.contentsOfDirectory(atPath: f.root.path).filter { $0.hasPrefix(".flayer-mkdir-") }.isEmpty)
    }

    @Test func interruptedMoveRecoveryNeverRemovesNewContentInCreatedDirectories() async throws {
        let f = try OrganizerFixture()
        try f.put("时轨之门.mkv"); try f.put("星环战记.mkv")
        let o = try LocalFileOrganizer(root: f.root, stateParent: f.state, afterMove: { _ in throw Failure.changed })
        let p = try await o.previewMoves([.init(from: "时轨之门.mkv", to: "S1/E1/时轨之门.mkv"),
                                          .init(from: "星环战记.mkv", to: "S1/E2/星环战记.mkv")], createMissingParents: true)
        let t = try await o.confirmMoves(p.id)
        await #expect(throws: Failure.recoveryRequired(p.id)) { try await o.execute(t) }
        try f.put("S1/E2/.keep", "keep")
        let reopened = try f.open()
        #expect(try await reopened.recover(p.id).phase == .undone)
        #expect(try f.get("S1/E2/.keep") == "keep")
        #expect(f.exists("时轨之门.mkv") && f.exists("星环战记.mkv") && !f.exists("S1/E1"))
    }

    @Test func undoCannotRemoveReplacedDirectoryEvenIfMediaWasMovedBackIntoIt() async throws {
        let f = try OrganizerFixture(), o = try f.open()
        try f.put("时轨之门.mkv")
        let p = try await o.previewMoves([.init(from: "时轨之门.mkv", to: "S1/时轨之门.mkv")], createMissingParents: true)
        let ticket = try await o.confirmMoves(p.id)
        _ = try await o.execute(ticket)
        try f.fm.moveItem(at: f.url("S1"), to: f.url("S2"))
        try f.fm.createDirectory(at: f.url("S1"), withIntermediateDirectories: false)
        try f.fm.moveItem(at: f.url("S2/时轨之门.mkv"), to: f.url("S1/时轨之门.mkv"))
        await #expect(throws: Failure.changed) { try await o.undo(p.id) }
        #expect(f.exists("S1/时轨之门.mkv") && f.exists("S2"))
    }

    @Test @MainActor func indexRecoveryCompletesBeforeRemovingNewParents() async throws {
        let f = try OrganizerFixture()
        try f.put("晴空物语.mkv")
        let library = MediaLibrary(databaseURL: f.state.appendingPathComponent("wall.sqlite"))
        defer { library.close() }
        let folder = try library.registerCatalogFolder(f.root, kind: .local)
        #expect(await library.scanFolder(folder) == .completed)
        let id = try #require(try library.catalogPage().cards.first?.id)
        let sink = try OrganizerLibraryIndex(databaseURL: library.databaseURL, root: folder.url, folderID: folder.id)
        let o = try LocalFileOrganizer(root: folder.url, stateParent: f.state, index: { record, pass in
            try sink.sync(record, pass)
            if pass == .undo { throw Failure.changed }
        })
        let p = try await o.previewMoves([.init(from: "晴空物语.mkv", to: "S1/晴空物语.mkv")], createMissingParents: true)
        let ticket = try await o.confirmMoves(p.id)
        _ = try await o.execute(ticket)
        #expect(library.item(for: f.url("S1/晴空物语.mkv"))?.id == id)
        await #expect(throws: Failure.indexPending(p.id)) { try await o.undo(p.id) }
        #expect(f.exists("S1") && f.exists("晴空物语.mkv"))
        let reopened = try library.fileOrganizer(folderID: folder.id)
        #expect(try await reopened.recover(p.id).phase == .undone)
        #expect(!f.exists("S1") && library.item(for: f.url("晴空物语.mkv"))?.id == id)
    }

    @Test func quarantineIsReadOnlyAndTracksOnlyVerifiedPhysicalFiles() async throws {
        let f = try OrganizerFixture(), o = try f.open()
        try f.put("时轨之门.mkv"); try f.put("星环战记.mkv")
        #expect(try await o.quarantineItems().isEmpty)
        #expect(!f.exists(OrganizerFS.trash))
        let interrupted = try LocalFileOrganizer(root: f.root, stateParent: f.state, afterMove: { _ in throw Failure.changed })
        let p = try await interrupted.previewTrash(["时轨之门.mkv", "星环战记.mkv"])
        let ticket = try await interrupted.confirmTrash(p.id)
        await #expect(throws: Failure.recoveryRequired(p.id)) { try await interrupted.execute(ticket) }
        let partial = try await o.quarantineItems()
        #expect(partial.map(\.originalPath) == ["时轨之门.mkv"])
        #expect(partial.first?.phase == .applying && partial.first?.transactionID == p.id)
        _ = try await o.recover(p.id)
        #expect(try await o.quarantineItems().isEmpty)
        let whole = try await o.previewTrash(["时轨之门.mkv", "星环战记.mkv"])
        let confirmed = try await o.confirmTrash(whole.id)
        let result = try await o.execute(confirmed)
        let reopened = try f.open()
        #expect(try await reopened.quarantineItems().count == 2)
        try f.put(LocalFileOrganizer.trashPath(whole.id, index: 0), "changed after move")
        let remaining = try await reopened.quarantineItems()
        #expect(remaining.map(\.originalPath) == ["星环战记.mkv"])
        #expect(remaining.first?.phase == .applied && remaining.first?.created == result.created)
        let revoked = try LocalFileOrganizer(root: f.root, stateParent: f.state, authorized: { false })
        await #expect(throws: Failure.unauthorized) { try await revoked.quarantineItems() }
    }

    @Test func replacedAncestorAfterIndexUndoLeavesDescendantsAndUnblocksRoot() async throws {
        let f = try OrganizerFixture(), root = f.root
        try f.put("clip.mkv")
        let organizer = try LocalFileOrganizer(root: root, stateParent: f.state, index: { _, pass in
            guard pass == .undo else { return }
            let fm = FileManager.default
            let first = root.appendingPathComponent("New"), held = root.appendingPathComponent("Held")
            try fm.moveItem(at: first, to: held)
            try fm.createDirectory(at: first, withIntermediateDirectories: false)
            // The immediate parent of Child still has its original inode.
            try fm.moveItem(at: held.appendingPathComponent("Episode"), to: first.appendingPathComponent("Episode"))
        })
        let p = try await organizer.previewMoves([.init(from: "clip.mkv", to: "New/Episode/Child/clip.mkv")],
                                                 createMissingParents: true)
        let token = try await organizer.confirmMoves(p.id)
        _ = try await organizer.execute(token)
        let result = try await organizer.undo(p.id)
        #expect(result.phase == .undone)
        #expect(result.leftBehindDirectories == ["New", "New/Episode", "New/Episode/Child"])
        #expect(try f.get("clip.mkv") == "fixture")
        #expect(f.exists("New/Episode/Child") && f.exists("Held"))
        let reopened = try f.open()
        #expect(try await reopened.history().first?.leftBehindDirectories == result.leftBehindDirectories)
        let next = try await reopened.previewMoves([.init(from: "clip.mkv", to: "Season/clip.mkv")])
        let second = try await reopened.confirmMoves(next.id)
        #expect(try await reopened.execute(second).phase == .applied)
    }

    @Test func removingCheckpointAfterCaseOnlyRenameLeavesFolderAndFinishesOnce() async throws {
        let f = try OrganizerFixture(), o = try f.open()
        try f.put("clip.mkv")
        let p = try await o.previewMoves([.init(from: "clip.mkv", to: "Case/Folder/clip.mkv")], createMissingParents: true)
        let token = try await o.confirmMoves(p.id)
        _ = try await o.execute(token)
        let journal = OrganizerJournal(parent: f.state)
        let (root, key) = try OrganizerFS.localRoot(f.root)
        try journal.withLock(create: false) { dir in
            var record = try journal.read(p.id, key: key, dir: dir)
            record.phase = .undoing
            try journal.write(record, dir: dir)
            try OrganizerFS.move(record.steps[0], backwards: true, root: root, key: key)
            record.directoryPlan?.stage = .removing
            try journal.write(record, dir: dir)
        }
        // Two renames exercise case-only changes on both APFS variants.
        try f.fm.moveItem(at: f.url("Case"), to: f.url("temp"))
        try f.fm.moveItem(at: f.url("temp"), to: f.url("case"))
        let reopened = try f.open()
        let result = try await reopened.recover(p.id)
        #expect(result.phase == .undone)
        #expect(result.leftBehindDirectories == ["Case", "Case/Folder"])
        #expect(f.exists("case/Folder") && f.exists("clip.mkv"))
        #expect(try await reopened.recover(p.id).leftBehindDirectories == result.leftBehindDirectories)
        #expect(try journal.withLock(create: false) { try journal.outstanding(key, dir: $0) } == nil)
    }

    @Test func removingReplayDoesNotReportAlreadyRemovedDirectories() async throws {
        let f = try OrganizerFixture(), o = try f.open()
        try f.put("clip.mkv")
        let p = try await o.previewMoves([.init(from: "clip.mkv", to: "New/Child/clip.mkv")], createMissingParents: true)
        let token = try await o.confirmMoves(p.id)
        _ = try await o.execute(token)
        let journal = OrganizerJournal(parent: f.state)
        let (root, key) = try OrganizerFS.localRoot(f.root)
        try journal.withLock(create: false) { dir in
            var record = try journal.read(p.id, key: key, dir: dir)
            record.phase = .undoing
            try journal.write(record, dir: dir)
            try OrganizerFS.move(record.steps[0], backwards: true, root: root, key: key)
            record.directoryPlan?.stage = .removing
            try journal.write(record, dir: dir)
            try record.directoryPlan?.clean(root: root, key: key)
            // Simulate an exit before persisting .undone.
        }
        try #require(!f.exists("New"))
        let reopened = try f.open()
        let result = try await reopened.recover(p.id)
        #expect(result.phase == .undone)
        #expect(result.leftBehindDirectories.isEmpty)
        #expect(try await reopened.history().first?.leftBehindDirectories == [])
        #expect(try f.get("clip.mkv") == "fixture")
        #expect(try journal.withLock(create: false) { try journal.outstanding(key, dir: $0) } == nil)
    }

    @Test func removingReplayReportsStagingNameButDoesNotSearchForMovedFolders() async throws {
        for staged in [true, false] {
            let f = try OrganizerFixture(), o = try f.open()
            try f.put("clip.mkv")
            let p = try await o.previewMoves([.init(from: "clip.mkv", to: "Season/New/clip.mkv")],
                                             createMissingParents: true)
            let ticket = try await o.confirmMoves(p.id)
            _ = try await o.execute(ticket)
            let journal = OrganizerJournal(parent: f.state)
            let (root, key) = try OrganizerFS.localRoot(f.root)
            let stageName = try journal.withLock(create: false) { dir in
                var record = try journal.read(p.id, key: key, dir: dir)
                record.phase = .undoing
                try journal.write(record, dir: dir)
                try OrganizerFS.move(record.steps[0], backwards: true, root: root, key: key)
                record.directoryPlan?.stage = .removing
                try journal.write(record, dir: dir)
                let plan = try #require(record.directoryPlan)
                return String(plan.workspaceName.dropLast("stage".count)) + "0"
            }
            // Recreate a crash after the exclusive rename. A new file precludes
            // removal and the missing parent prevents a safe rename back.
            let destination = staged ? stageName : "Elsewhere"
            try f.fm.moveItem(at: f.url("Season/New"), to: f.url(destination))
            try f.put(destination + "/.keep", "keep")
            try f.fm.moveItem(at: f.url("Season"), to: f.url("MovedSeason"))
            let reopened = try f.open()
            let receipt = try await reopened.recover(p.id)
            let expected = staged ? [stageName] : []
            #expect(receipt.phase == .undone)
            #expect(receipt.leftBehindDirectories == expected)
            #expect(try await reopened.history().first?.leftBehindDirectories == expected)
            #expect(try await reopened.recover(p.id).leftBehindDirectories == expected)
            #expect(try f.get(destination + "/.keep") == "keep")
            #expect(!f.exists("Season") && f.exists("MovedSeason"))
            #expect(try f.get("clip.mkv") == "fixture")
        }
    }

    @Test func removingReplayReportsEntryUnderItsOwnStagingNameAfterFailedRestore() async throws {
        for missingParent in [false, true] {
            let f = try OrganizerFixture(), o = try f.open()
            try f.put("时轨之门.mkv")
            let p = try await o.previewMoves([.init(from: "时轨之门.mkv", to: "New/Child/时轨之门.mkv")],
                                             createMissingParents: true)
            let ticket = try await o.confirmMoves(p.id)
            _ = try await o.execute(ticket)
            let journal = OrganizerJournal(parent: f.state)
            let (root, key) = try OrganizerFS.localRoot(f.root)
            let stage1 = try journal.withLock(create: false) { dir in
                var record = try journal.read(p.id, key: key, dir: dir)
                record.phase = .undoing
                try journal.write(record, dir: dir)
                try OrganizerFS.move(record.steps[0], backwards: true, root: root, key: key)
                record.directoryPlan?.stage = .removing
                try journal.write(record, dir: dir)
                let plan = try #require(record.directoryPlan)
                try #require(plan.entries.count == 2 && plan.entries[1].path == "New/Child")
                return String(plan.workspaceName.dropLast("stage".count)) + "1"
            }
            // Entry 1's own folder sits under entry 1's own staging name with new content,
            // matching the state left when removeCreated cannot safely restore it.
            try f.fm.moveItem(at: f.url("New/Child"), to: f.url(stage1))
            try f.put(stage1 + "/.keep", "keep")
            if missingParent {
                try f.fm.moveItem(at: f.url("New"), to: f.url("MovedNew"))
            } else {
                // Parent exists, but a competing folder occupies the planned path (EEXIST on restore).
                try f.fm.createDirectory(at: f.url("New/Child"), withIntermediateDirectories: false)
            }
            let reopened = try f.open()
            let receipt = try await reopened.recover(p.id)
            let expected = missingParent ? [stage1] : ["New", stage1]
            #expect(receipt.phase == .undone)
            #expect(receipt.leftBehindDirectories == expected)
            #expect(try await reopened.history().first?.leftBehindDirectories == expected)
            #expect(try await reopened.recover(p.id).leftBehindDirectories == expected)
            #expect(try f.get(stage1 + "/.keep") == "keep")
            #expect(try f.get("时轨之门.mkv") == "fixture")
            if missingParent {
                #expect(!f.exists("New") && f.exists("MovedNew"))
            } else {
                #expect(f.exists("New/Child"))
            }
        }
    }

    @Test func preparingRecoveryPreservesReplacedOrRecasedParentsAndFinishes() async throws {
        for recase in [false, true] {
            let f = try OrganizerFixture(), clash = f.url("Clash")
            try f.put("one.mkv"); try f.put("two.mkv")
            let o = try LocalFileOrganizer(root: f.root, stateParent: f.state, index: { _, pass in
                if pass == .preflight { try FileManager.default.createDirectory(at: clash, withIntermediateDirectories: false) }
            })
            let p = try await o.previewMoves([.init(from: "one.mkv", to: "New/Child/one.mkv"),
                                              .init(from: "two.mkv", to: "Clash/two.mkv")], createMissingParents: true)
            let token = try await o.confirmMoves(p.id)
            await #expect(throws: Failure.recoveryRequired(p.id)) { try await o.execute(token) }
            try #require(f.exists("New/Child"))
            try f.fm.moveItem(at: clash, to: f.url("Other"))
            try f.fm.moveItem(at: f.url("New"), to: f.url("Held"))
            if recase {
                try f.fm.moveItem(at: f.url("Held"), to: f.url("new"))
            } else {
                try f.fm.createDirectory(at: f.url("New"), withIntermediateDirectories: false)
            }
            let reopened = try f.open()
            let result = try await reopened.recover(p.id)
            #expect(result.phase == .undone)
            let expected = recase ? ["New", "New/Child"] : ["New"]
            #expect(result.leftBehindDirectories == expected)
            #expect(try await reopened.recover(p.id).leftBehindDirectories == expected)
            #expect(f.exists(recase ? "new/Child" : "Held/Child"))
            #expect(f.exists(recase ? "new" : "New"))
            #expect(f.exists("Other") && !f.exists("Clash"))
            #expect(try f.get("one.mkv") == "fixture")
            #expect(try f.get("two.mkv") == "fixture")
            let journal = OrganizerJournal(parent: f.state)
            let (_, key) = try OrganizerFS.localRoot(f.root)
            #expect(try journal.withLock(create: false) { try journal.outstanding(key, dir: $0) } == nil)
            #expect(try f.fm.contentsOfDirectory(atPath: f.root.path).filter { $0.hasPrefix(".flayer-mkdir-") }.isEmpty)
        }
    }

    @Test func quarantineOmitsDamagedLeavesButPropagatesStorageAndJournalFailures() async throws {
        let f = try OrganizerFixture(), o = try f.open()
        let names = ["folder.mkv", "symlink.mkv", "linked.mkv", "good.mkv"]
        for name in names { try f.put(name) }
        let p = try await o.previewTrash(names)
        let token = try await o.confirmTrash(p.id)
        _ = try await o.execute(token)
        let paths = names.indices.map { LocalFileOrganizer.trashPath(p.id, index: $0) }
        try f.fm.moveItem(at: f.url(paths[0]), to: f.url("held.mkv"))
        try f.fm.createDirectory(at: f.url(paths[0]), withIntermediateDirectories: false)
        try f.fm.moveItem(at: f.url(paths[1]), to: f.url("other.mkv"))
        try f.fm.createSymbolicLink(at: f.url(paths[1]), withDestinationURL: f.url("other.mkv"))
        try f.fm.linkItem(at: f.url(paths[2]), to: f.url("alias.mkv"))
        let reopened = try f.open()
        let visible = try await reopened.quarantineItems()
        #expect(visible.map(\.originalPath) == ["good.mkv"])
        #expect(visible.map(\.transactionID) == [p.id])
        await #expect(throws: Failure.notRegularFile) { try await reopened.undo(p.id) }
        #expect(try f.get(paths[3]) == "fixture")
        #expect(!f.exists("good.mkv"))
        let trash = f.url(OrganizerFS.trash)
        try #require(chmod(trash.path, 0o755) == 0)
        await #expect(throws: Failure.untrustedStorage) { try await reopened.quarantineItems() }
        try #require(chmod(trash.path, 0o700) == 0)
        // The failed undo never passed preflight. Confirm the iterator reads
        // the applied archive, then also exercise a live slot shadowing it.
        let journal = OrganizerJournal(parent: f.state)
        let (_, key) = try OrganizerFS.localRoot(f.root)
        let dir = f.state.appendingPathComponent(OrganizerJournal.name)
        for phase in [LocalFileOrganizer.Phase.applied, .undoing] {
            try journal.withLock(create: false) { fd in
                if phase == .undoing {
                    var current = try journal.read(p.id, key: key, dir: fd)
                    current.phase = .undoing
                    try journal.write(current, dir: fd)
                }
                var records: [OrganizerRecord] = []
                try journal.forEachRecord(key, in: fd) { records.append($0) }
                try #require(records.count == 1)
                try #require(records[0].id == p.id && records[0].phase == phase)
            }
            let files = try f.fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            let matches = try files.filter { url in
                guard url.pathExtension == "json" else { return false }
                let row = try JSONDecoder().decode(OrganizerRecord.self, from: Data(contentsOf: url))
                return row.root == key && row.id == p.id && row.phase == phase
            }
            try #require(matches.count == 1)
            let selected = matches[0]
            let before = try await reopened.quarantineItems()
            if phase == .applied { #expect(before.map(\.originalPath) == ["good.mkv"]) }
            let original = try Data(contentsOf: selected)
            let handle = try FileHandle(forWritingTo: selected)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 0)
            await #expect(throws: Failure.journalInvalid) { try await reopened.quarantineItems() }
            try handle.write(contentsOf: original)
            let restored = try await reopened.quarantineItems()
            #expect(restored.map(\.originalPath) == before.map(\.originalPath))
        }
    }

    @Test func createdDirectoryModeMatchesOrdinaryMkdirUnderProcessUmask() async throws {
        let f = try OrganizerFixture(), o = try f.open()
        try f.put("clip.mkv")
        let (root, _) = try OrganizerFS.localRoot(f.root)
        try #require(mkdirat(root.value, "Reference", 0o777) == 0)
        func mode(_ path: String) throws -> mode_t {
            let dir = try OrganizerFS.FD(openat(root.value, path, OrganizerFS.dirFlags))
            return try OrganizerFS.info(dir).st_mode & 0o777
        }
        let expected = try mode("Reference")
        let p = try await o.previewMoves([.init(from: "clip.mkv", to: "New/Child/clip.mkv")], createMissingParents: true)
        let token = try await o.confirmMoves(p.id)
        let result = try await o.execute(token)
        #expect(result.leftBehindDirectories.isEmpty)
        #expect(try mode("New") == expected)
        #expect(try mode("New/Child") == expected)
        #expect(try f.fm.contentsOfDirectory(atPath: f.root.path).filter { $0.hasPrefix(".flayer-mkdir-") }.isEmpty)
        #expect(try await o.undo(p.id).leftBehindDirectories.isEmpty)
    }

    @Test func recoveryRemovesOnlyEmptyJournaledWorkspaceBeforeInodeCheckpoint() async throws {
        for populated in [false, true] {
            let f = try OrganizerFixture()
            try f.put("clip.mkv")
            let (root, key) = try OrganizerFS.localRoot(f.root)
            let target = "New/clip.mkv"
            let plan = try #require(try OrganizerDirectoryPlan.preview([target], root: root, key: key))
            let file = try #require(try OrganizerFS.stamp(root, "clip.mkv", device: key.device))
            let step = OrganizerStep(from: "clip.mkv", to: target, file: file, fromParent: key, toParent: nil)
            let record = OrganizerRecord(version: 1, id: UUID(), root: key, action: .move, created: Date(),
                                         phase: .applying, steps: [step], directoryPlan: plan)
            let journal = OrganizerJournal(parent: f.state)
            try journal.withLock(create: true) { dir in
                try journal.write(record, dir: dir, new: true)
                let disk = try journal.read(record.id, key: key, dir: dir)
                #expect(disk.directoryPlan?.workspaceName == plan.workspaceName)
                try #require(mkdirat(root.value, plan.workspaceName, 0o700) == 0)
            }
            if populated { try f.put(plan.workspaceName + "/.keep", "keep") }
            try #require(mkdirat(root.value, ".flayer-mkdir-unrelated", 0o700) == 0)
            let reopened = try f.open()
            let result = try await reopened.recover(record.id)
            #expect(result.phase == .undone)
            #expect(f.exists(plan.workspaceName) == populated)
            #expect(result.leftBehindDirectories == (populated ? [plan.workspaceName] : []))
            if populated { #expect(try f.get(plan.workspaceName + "/.keep") == "keep") }
            #expect(f.exists(".flayer-mkdir-unrelated") && f.exists("clip.mkv") && !f.exists("New"))
        }
    }

    @Test func recoveryHandlesPendingChildMkdirAndLegacyNonceWithoutAdoptingAnotherName() async throws {
        for legacy in [false, true] {
            let f = try OrganizerFixture()
            try f.put("clip.mkv")
            let (root, key) = try OrganizerFS.localRoot(f.root)
            let target = "New/clip.mkv"
            let plan = try #require(try OrganizerDirectoryPlan.preview([target], root: root, key: key))
            let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(plan))
            var document = try #require(raw as? [String: Any])
            let nonce = try #require(document["nonce"] as? String)
            let parent: OrganizerFS.FD
            if legacy {
                // v1 before the private workspace extension.
                document.removeValue(forKey: "workspace")
                parent = root
            } else {
                parent = try OrganizerFS.privateDirectory(root, plan.workspaceName, create: true)
                let identity = OrganizerFS.Key(try OrganizerFS.info(parent))
                document["workspace"] = ["key": try JSONSerialization.jsonObject(with: JSONEncoder().encode(identity))]
            }
            let decoded = try JSONDecoder().decode(OrganizerDirectoryPlan.self,
                                                   from: JSONSerialization.data(withJSONObject: document))
            let file = try #require(try OrganizerFS.stamp(root, "clip.mkv", device: key.device))
            let step = OrganizerStep(from: "clip.mkv", to: target, file: file, fromParent: key, toParent: nil)
            let record = OrganizerRecord(version: 1, id: UUID(), root: key, action: .move, created: Date(),
                                         phase: .applying, steps: [step], directoryPlan: decoded)
            let journal = OrganizerJournal(parent: f.state)
            let pending = ".flayer-mkdir-\(nonce)-0", unrelated = ".flayer-mkdir-\(nonce)-1"
            try journal.withLock(create: true) { dir in
                try journal.write(record, dir: dir, new: true)
                try #require(mkdirat(parent.value, pending, legacy ? 0o700 : 0o777) == 0)
                try #require(mkdirat(root.value, unrelated, 0o700) == 0)
            }
            let o = try f.open()
            let result = try await o.recover(record.id)
            #expect(result.phase == .undone)
            #expect(result.leftBehindDirectories.isEmpty)
            #expect(!f.exists(plan.workspaceName) && !f.exists(pending))
            #expect(f.exists(unrelated) && f.exists("clip.mkv") && !f.exists("New"))
        }
    }

    @Test func quarantineSkipsOnlyOutOfScopeRecordsAndPreservesRestoreChecks() async throws {
        let f = try OrganizerFixture(), o = try f.open()
        var ids: [UUID] = []
        for path in ["Season/blocked.mkv", "allowed.mkv"] {
            try f.put(path)
            let p = try await o.previewTrash([path])
            let token = try await o.confirmTrash(p.id)
            ids.append(try await o.execute(token).id)
        }
        let restricted = try LocalFileOrganizer(root: f.root, stateParent: f.state, scope: { paths in
            if paths.contains(where: { $0.hasPrefix("Season/") }) { throw Failure.unauthorized }
        })
        let visible = try await restricted.quarantineItems()
        #expect(visible.map(\.originalPath) == ["allowed.mkv"])
        #expect(visible.map(\.transactionID) == [ids[1]])
        let denied = ids[0]
        await #expect(throws: Failure.unauthorized) { try await restricted.undo(denied) }
        #expect(try await o.quarantineItems().count == 2)
        let broken = try LocalFileOrganizer(root: f.root, stateParent: f.state, scope: { _ in throw Failure.indexConflict })
        await #expect(throws: Failure.indexConflict) { try await broken.quarantineItems() }
    }
}
