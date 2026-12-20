import Darwin
import Foundation
import Testing
@testable import Flayer

final class OrganizerFixture {
    let dir: URL, root: URL, state: URL
    let fm = FileManager.default
    init() throws {
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        dir = tmp
            .appendingPathComponent("flayer-org-test-" + UUID().uuidString, isDirectory: true)
        root = dir.appendingPathComponent("Media", isDirectory: true)
        state = dir.appendingPathComponent("State", isDirectory: true)
        try fm.createDirectory(at: root.appendingPathComponent("Season"), withIntermediateDirectories: true)
        try fm.createDirectory(at: state, withIntermediateDirectories: true)
    }
    deinit { try? fm.removeItem(at: dir) }
    func stored(_ n: String) -> String { root.standardizedFileURL.path + "/" + n }
    func url(_ n: String) -> URL { root.appendingPathComponent(n) }
    func put(_ n: String, _ contents: String = "fixture") throws { try Data(contents.utf8).write(to: url(n)) }
    func get(_ n: String) throws -> String { try String(contentsOf: url(n), encoding: .utf8) }
    func exists(_ n: String) -> Bool { fm.fileExists(atPath: url(n).path) }
    func open() throws -> LocalFileOrganizer { try .init(root: root, stateParent: state) }
}

@Suite("Local file organizer contract", .serialized)
struct LocalFileOrganizerTests {
    typealias Failure = LocalFileOrganizer.Failure
    @Test func previewAndCancelChangeNothingAndDoNotCreateJournalOrTrash() async throws {
        let f = try OrganizerFixture(); try f.put("旧片.mkv")
        let o = try f.open(), p = try await o.previewMoves([.init(from: "旧片.mkv", to: "Season/新片.mkv")])
        #expect(p.entries == [.init(from: "旧片.mkv", to: "Season/新片.mkv")]); #expect(try await o.history().isEmpty)
        let t = try await o.previewTrash(["旧片.mkv"])
        #expect(t.entries == [.init(from: "旧片.mkv", to: nil)])
        await #expect(throws: Failure.invalidConfirmation) { try await o.confirmMoves(t.id) }
        await #expect(throws: Failure.invalidConfirmation) { try await o.confirmTrash(p.id) }
        let ticket = try await o.confirmMoves(p.id); await o.cancel(p.id)
        await #expect(throws: Failure.invalidConfirmation) { try await o.execute(ticket) }
        #expect(try f.get("旧片.mkv") == "fixture"); #expect(!f.exists("Season/新片.mkv"))
        #expect(!f.exists(OrganizerFS.trash)); #expect(try f.fm.contentsOfDirectory(atPath: f.state.path).isEmpty)
    }

    @Test func batchMoveUndoAfterRelaunchPreservesBytesAndDoesNotReplayConfirmation() async throws {
        let f = try OrganizerFixture(); try f.put("A.mkv", "A"); try f.put("B.srt", "B")
        let o = try f.open(), p = try await o.previewMoves([
            .init(from: "A.mkv", to: "Season/C.mkv"), .init(from: "B.srt", to: "Season/C.srt")])
        let t = try await o.confirmMoves(p.id)
        await #expect(throws: Failure.invalidConfirmation) { try await o.confirmMoves(p.id) }
        let applied = try await o.execute(t)
        #expect(applied.phase == .applied); #expect(applied.entries == p.entries)
        #expect(!f.exists("A.mkv")); #expect(try f.get("Season/C.srt") == "B")
        await #expect(throws: Failure.invalidConfirmation) { try await o.execute(t) }
        let reopened = try f.open()
        #expect(try await reopened.history().map(\.id) == [p.id])
        #expect(try await reopened.undo(p.id).phase == .undone)
        #expect(try await reopened.undo(p.id).phase == .undone)
        #expect(try f.get("A.mkv") == "A"); #expect(try f.get("B.srt") == "B"); #expect(!f.exists("Season/C.mkv"))
    }

    @Test func trashNeedsItsOwnConsentIsRecoverableAndKeepsOtherFiles() async throws {
        let f = try OrganizerFixture(); try f.put("A.mkv","full bytes"); try f.put("A.srt","unselected")
        let o = try f.open(), p = try await o.previewTrash(["A.mkv"])
        await #expect(throws: Failure.invalidConfirmation) { try await o.confirmMoves(p.id) }
        #expect(!f.exists(OrganizerFS.trash)); #expect(f.exists("A.mkv"))
        let t = try await o.confirmTrash(p.id); let r = try await o.execute(t)
        #expect(r.action == .trash); #expect(r.phase == .applied)
        #expect(!f.exists("A.mkv")); #expect(try f.get("A.srt") == "unselected")
        #expect(try f.get(LocalFileOrganizer.trashPath(p.id, index: 0)) == "full bytes")
        let reopened = try f.open(); #expect(try await reopened.undo(r.id).phase == .undone)
        #expect(try f.get("A.mkv") == "full bytes")
    }

    @Test func staleTicketFailsClosedWhetherReplacedEditedOrDestinationAppeared() async throws {
        let f = try OrganizerFixture(); try f.put("A.mkv","old")
        let o = try f.open()
        let p = try await o.previewMoves([.init(from:"A.mkv", to:"Season/C.mkv")]); let t = try await o.confirmMoves(p.id)
        try f.fm.moveItem(at: f.url("A.mkv"), to: f.url("original-held.mkv")); try f.put("A.mkv","NEW")
        await #expect(throws: Failure.changed) { try await o.execute(t) }
        await #expect(throws: Failure.invalidConfirmation) { try await o.execute(t) }
        #expect(try f.get("A.mkv") == "NEW"); #expect(!f.exists("Season/C.mkv"))
        let q = try await o.previewMoves([.init(from:"A.mkv",to:"Season/C.mkv")]); let qt = try await o.confirmMoves(q.id)
        try f.put("A.mkv","changed in place with a different length")
        await #expect(throws: Failure.changed) { try await o.execute(qt) }
        let v = try await o.previewMoves([.init(from:"A.mkv",to:"Season/C.mkv")]); let vt = try await o.confirmMoves(v.id)
        try f.put("Season/C.mkv","do not overwrite")
        await #expect(throws: Failure.destinationExists) { try await o.execute(vt) }
        #expect(try f.get("Season/C.mkv") == "do not overwrite")
        #expect(try await o.history().isEmpty)
    }

    @Test func undoRefusesNewOriginalAndChangedDestinationBeforeMovingAnySidecar() async throws {
        let f = try OrganizerFixture(); try f.put("A.mkv","A"); try f.put("A.srt","S")
        let o = try f.open(), p = try await o.previewMoves([.init(from:"A.mkv",to:"Season/X.mkv"),.init(from:"A.srt",to:"Season/X.srt")])
        let t = try await o.confirmMoves(p.id); _ = try await o.execute(t)
        try f.put("A.mkv","unrelated")
        await #expect(throws: Failure.destinationExists) { try await o.undo(p.id) }
        #expect(f.exists("Season/X.srt")); #expect(!f.exists("A.srt")); #expect(try f.get("A.mkv") == "unrelated")
        try f.fm.moveItem(at: f.url("A.mkv"), to: f.url("B.mkv")); try f.put("Season/X.mkv","edited after moving")
        await #expect(throws: Failure.changed) { try await o.undo(p.id) }
        #expect(f.exists("Season/X.srt")); #expect(try await o.history().first?.phase == .applied)
    }

    @Test func onlyExplicitRecoveryRollsBackInterruptedBatchAfterReopening() async throws {
        let f = try OrganizerFixture(); try f.put("A.mkv","A"); try f.put("A.srt","S")
        let interrupted = try LocalFileOrganizer(root: f.root, stateParent: f.state, afterMove: { n in
            if n == 1 { throw Failure.io(EIO) }
        })
        let p = try await interrupted.previewMoves([.init(from:"A.mkv",to:"Season/X.mkv"),.init(from:"A.srt",to:"Season/X.srt")])
        let t = try await interrupted.confirmMoves(p.id)
        await #expect(throws: Failure.recoveryRequired(p.id)) { try await interrupted.execute(t) }
        #expect(f.exists("Season/X.mkv")); #expect(f.exists("A.srt"))
        let next = try f.open(); #expect(try await next.history().first?.phase == .applying)
        #expect(f.exists("Season/X.mkv")) // opening and history never replay anything
        let other = try await next.previewTrash(["A.srt"]); let ot = try await next.confirmTrash(other.id)
        await #expect(throws: Failure.recoveryRequired(p.id)) { try await next.execute(ot) }
        await #expect(throws: Failure.wrongState) { try await next.undo(p.id) }
        #expect(try await next.recover(p.id).phase == .undone)
        #expect(try f.get("A.mkv") == "A"); #expect(try f.get("A.srt") == "S"); #expect(!f.exists("Season/X.mkv"))
    }

    @Test func interruptedUndoCanBeRecoveredAndConflictsRequireHumanResolution() async throws {
        let f = try OrganizerFixture(); try f.put("A.mkv","A"); try f.put("B.mkv","B")
        let o = try f.open(), p = try await o.previewMoves([.init(from:"A.mkv",to:"Season/X.mkv"),.init(from:"B.mkv",to:"Season/Y.mkv")])
        let t = try await o.confirmMoves(p.id); _ = try await o.execute(t)
        let interrupted = try LocalFileOrganizer(root: f.root, stateParent: f.state, afterMove: { _ in throw Failure.io(EIO) })
        await #expect(throws: Failure.recoveryRequired(p.id)) { try await interrupted.undo(p.id) }
        #expect(try await o.history().first?.phase == .undoing); #expect(f.exists("B.mkv")); #expect(!f.exists("A.mkv"))
        try f.put("A.mkv","new")
        await #expect(throws: Failure.destinationExists) { try await o.recover(p.id) }
        #expect(try f.get("A.mkv") == "new"); #expect(try f.get("Season/X.mkv") == "A")
        try f.fm.moveItem(at: f.url("A.mkv"), to: f.url("separate.mkv"))
        #expect(try await o.recover(p.id).phase == .undone)
        #expect(try f.get("A.mkv") == "A"); #expect(try f.get("separate.mkv") == "new")
    }

    @Test func traversalDuplicateAliasDirectoryAndHardLinkAreRefused() async throws {
        let f = try OrganizerFixture(); try f.put("A.mkv")
        let o = try f.open()
        for path in ["/tmp/x.mkv", "../x.mkv", "Season/../x.mkv", "Season//x.mkv", ".hidden/x.mkv",
                     "Season/./x.mkv", "A\\B.mkv", "bad\0suffix", OrganizerFS.trash + "/x"] {
            await #expect(throws: Failure.unsafePath) { try await o.previewMoves([.init(from:"A.mkv",to:path)]) }
        }
        await #expect(throws: Failure.ambiguousPlan) { try await o.previewMoves([.init(from:"A.mkv",to:"a.MKV")]) }
        await #expect(throws: Failure.ambiguousPlan) { try await o.previewTrash(["A.mkv","A.mkv"]) }
        if f.exists("a.MKV") { // case-insensitive APFS: never lose identity through an alternate spelling
            await #expect(throws: Failure.ambiguousPlan) { try await o.previewTrash(["a.MKV"]) }
        }
        await #expect(throws: Failure.ambiguousPlan) { try await o.previewTrash([]) }
        await #expect(throws: Failure.notRegularFile) { try await o.previewTrash(["Season"]) }
        try f.fm.linkItem(at: f.url("A.mkv"), to: f.url("B.mkv"))
        await #expect(throws: Failure.notRegularFile) { try await o.previewTrash(["A.mkv"]) }
    }

    @Test func symlinksStaleDirectoryAndReadOnlyRootAreRefused() async throws {
        let f = try OrganizerFixture(); try f.put("A.mkv")
        let o = try f.open()
        try f.fm.createSymbolicLink(at:f.url("linked"),withDestinationURL:f.state)
        try f.fm.createSymbolicLink(at:f.url("linked.mkv"),withDestinationURL:f.url("A.mkv"))
        await #expect(throws: Failure.unsafePath) { try await o.previewMoves([.init(from:"A.mkv",to:"linked/other.mkv")]) }
        await #expect(throws: Failure.notRegularFile) { try await o.previewTrash(["linked.mkv"]) }
        let p = try await o.previewMoves([.init(from:"A.mkv",to:"Season/B.mkv")]); let t = try await o.confirmMoves(p.id)
        try f.fm.moveItem(at:f.url("Season"),to:f.url("Old")); try f.fm.createDirectory(at:f.url("Season"),withIntermediateDirectories:false)
        await #expect(throws: Failure.changed) { try await o.execute(t) }
        #expect(f.exists("A.mkv")); #expect(!f.exists("Season/B.mkv"))
        let alias = f.dir.appendingPathComponent("alias")
        try f.fm.createSymbolicLink(at:alias,withDestinationURL:f.root)
        #expect(throws: Failure.unsafePath) { try LocalFileOrganizer(root:alias,stateParent:f.state) }
        #expect(throws: Failure.unsafeRoot) { try LocalFileOrganizer(root:URL(string:"https://example.invalid")!,stateParent:f.state) }
        #expect(throws: Failure.unsafeRoot) { try LocalFileOrganizer(root:URL(string:"file://other.example.invalid/media")!,stateParent:f.state) }
        try f.fm.setAttributes([.posixPermissions:0o555],ofItemAtPath:f.root.path)
        defer { try? f.fm.setAttributes([.posixPermissions:0o755],ofItemAtPath:f.root.path) }
        #expect(throws: Failure.notWritable) { try LocalFileOrganizer(root:f.root,stateParent:f.state) }
    }

    @Test func rootReplacedAndUntrustedStorageNeverRedirectWrites() async throws {
        let f = try OrganizerFixture(); try f.put("A.mkv","old")
        let o = try f.open(), p = try await o.previewTrash(["A.mkv"]), t = try await o.confirmTrash(p.id)
        try f.fm.moveItem(at:f.root,to:f.dir.appendingPathComponent("original")); try f.fm.createDirectory(at:f.root,withIntermediateDirectories:false)
        try f.put("A.mkv","new")
        await #expect(throws: Failure.changed) { try await o.execute(t) }
        #expect(try f.get("A.mkv") == "new")
        let x = try f.open(); let q = try await x.previewTrash(["A.mkv"]); let qt = try await x.confirmTrash(q.id)
        try f.fm.createSymbolicLink(at:f.url(OrganizerFS.trash),withDestinationURL:f.state)
        await #expect(throws: Failure.unsafePath) { try await x.execute(qt) }
        #expect(try f.get("A.mkv") == "new")
    }

    @Test func monotonicExpiryAndCrossInstanceConsent() async throws {
        final class Clock: @unchecked Sendable {
            let lock = NSLock(); private var value = 0.0
            func now() -> Double { lock.lock(); defer { lock.unlock() }; return value }
            func advance() { lock.lock(); value += 301; lock.unlock() }
        }
        let f = try OrganizerFixture(); try f.put("A.mkv")
        let clock = Clock(), o = try LocalFileOrganizer(root:f.root,stateParent:f.state,clock:{ clock.now() })
        let p = try await o.previewTrash(["A.mkv"]); clock.advance()
        await #expect(throws: Failure.expired) { try await o.confirmTrash(p.id) }
        let q = try await o.previewTrash(["A.mkv"]); let qt = try await o.confirmTrash(q.id)
        let foreign = try f.open()
        await #expect(throws: Failure.invalidConfirmation) { try await foreign.execute(qt) }
        clock.advance()
        await #expect(throws: Failure.expired) { try await o.execute(qt) }
        #expect(try f.get("A.mkv") == "fixture"); #expect(!f.exists(OrganizerFS.trash))
    }

    @Test func independentPlansNeverOverwriteEachOther() async throws {
        let f = try OrganizerFixture(); try f.put("A.mkv","A"); try f.put("B.mkv","B")
        let a = try f.open(), b = try f.open()
        let pa = try await a.previewMoves([.init(from:"A.mkv",to:"winner.mkv")])
        let pb = try await b.previewMoves([.init(from:"B.mkv",to:"winner.mkv")])
        let ta = try await a.confirmMoves(pa.id), tb = try await b.confirmMoves(pb.id)
        async let ra: LocalFileOrganizer.Receipt? = try? a.execute(ta)
        async let rb: LocalFileOrganizer.Receipt? = try? b.execute(tb)
        let results = await [ra, rb].compactMap { $0 }
        #expect(results.count == 1); let winner = try #require(results.first)
        let bytes = try f.get("winner.mkv")
        #expect((bytes == "A" && f.exists("B.mkv")) || (bytes == "B" && f.exists("A.mkv")))
        _ = try await a.undo(winner.id); #expect(try f.get("A.mkv") == "A"); #expect(try f.get("B.mkv") == "B")
    }

    @Test @MainActor func registeredLibraryEntryPointRejectsArbitraryUnregisteredOrRevokedPaths() async throws {
        let f = try OrganizerFixture(); try f.put("A.mkv"); try f.put("private.txt","untouched")
        let lib = MediaLibrary(databaseURL:f.state.appendingPathComponent("library.sqlite"))
        defer { lib.close() }
        #expect(throws: Failure.unauthorized) { try lib.fileOrganizer(folderID: -999) }
        let folder = try #require(lib.addFolder(f.root, recursive:false))
        let o = try lib.fileOrganizer(folderID:folder.id)
        await #expect(throws: Failure.unauthorized) { try await o.previewTrash(["private.txt"]) }
        await #expect(throws: Failure.unauthorized) { try await o.previewMoves([.init(from:"A.mkv",to:"Season/B.mkv")]) }
        let p = try await o.previewMoves([.init(from:"A.mkv",to:"B.mkv")])
        let t = try await o.confirmMoves(p.id); _ = try await o.execute(t)
        #expect(try await o.undo(p.id).phase == .undone); #expect(try f.get("A.mkv") == "fixture")
        let q = try await o.previewTrash(["A.mkv"]); let qt = try await o.confirmTrash(q.id)
        lib.removeFolder(id:folder.id)
        await #expect(throws: Failure.unauthorized) { try await o.execute(qt) }
        #expect(try f.get("A.mkv") == "fixture"); #expect(try f.get("private.txt") == "untouched")
    }
}
