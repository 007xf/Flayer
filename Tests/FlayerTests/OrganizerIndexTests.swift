import Darwin
import Foundation
import Testing
@testable import Flayer

@Suite("Organizer SQLite state relocation", .serialized)
@MainActor struct OrganizerIndexTests {
    typealias F = LocalFileOrganizer.Failure

    private func fixture() throws -> (OrganizerFixture, MediaLibrary, SQLiteDatabase, LibraryFolder) {
        let f = try OrganizerFixture(); try f.put("A.mkv","main"); try f.put("A.srt","sub")
        let lib = MediaLibrary(databaseURL: f.state.appendingPathComponent("library.sqlite"))
        let db = try #require(lib.database), folder = try #require(lib.addFolder(f.root))
        let p = f.stored("A.mkv"), side = f.stored("A.srt")
        try db.run("INSERT INTO media(id,path,title,file_size,folder_id,resume_position,rating,watched,play_count) VALUES(412,?,'original display name',4,?,37,4,1,8)",
                   [.text(p),.integer(folder.id)])
        try db.run("INSERT INTO history(media_id,path,position) VALUES(412,?,37)",[.text(p)])
        try db.run("INSERT INTO favorites(media_id,note) VALUES(412,'keep')")
        try db.run("INSERT INTO bookmarks(media_id,path,time,title) VALUES(412,?,12,'chapter')",[.text(p)])
        try db.run("INSERT INTO subtitles(media_id,path,language) VALUES(412,?,'fr')",[.text(side)])
        try db.run("INSERT INTO playlists(id,name) VALUES(14,'Saved')")
        try db.run("INSERT INTO playlist_items(playlist_id,position,path,kind) VALUES(14,7,?,'file')",[.text(p)])
        try db.run("INSERT INTO media_identity(media_id,title,series_key) VALUES(412,'fixed','fixture|2026')")
        try db.run("INSERT INTO artwork(title_key,source,user_locked) VALUES('fixture|2026','user',1)")
        try db.run("INSERT INTO media_placement(path,role,series_key,updated_at) VALUES(?,'series','fixture|2026',100)",[.text(p)])
        return (f,lib,db,folder)
    }
    private func check(_ db: SQLiteDatabase, media path: String, subtitle: String, folder: Int64?) throws {
        let row = try #require(db.query("SELECT id,path,folder_id,resume_position,rating,watched,play_count,title FROM media WHERE id=412").first)
        #expect(row["path"]?.stringValue == path); #expect(row["folder_id"]?.intValue == folder)
        #expect(row["resume_position"]?.doubleValue == 37); #expect(row["rating"]?.intValue == 4)
        #expect(row["watched"]?.boolValue == true); #expect(row["play_count"]?.intValue == 8)
        #expect(row["title"]?.stringValue == "original display name")
        for table in ["history","bookmarks","playlist_items","media_placement"] {
            #expect(try db.query("SELECT path FROM \(table)").map { $0["path"]?.stringValue } == [path])
        }
        #expect(try db.query("SELECT path FROM subtitles WHERE media_id=412").first?["path"]?.stringValue == subtitle)
        #expect(try db.query("SELECT f.note,a.user_locked FROM favorites f JOIN media_identity i ON i.media_id=f.media_id JOIN artwork a ON a.title_key=i.series_key WHERE f.media_id=412").first?["user_locked"]?.boolValue == true)
        #expect(try db.query("SELECT position FROM playlist_items WHERE playlist_id=14").first?["position"]?.intValue == 7)
    }

    @Test func renameAndMoveMaintainOneMediaIDAllReferencesAndArtwork() async throws {
        let (f,lib,db,fold) = try fixture(); defer { lib.close() }
        let nested = try #require(lib.addFolder(f.url("Season")))
        let s = try lib.fileOrganizer(folderID:fold.id)
        let p = try await s.previewMoves([.init(from:"A.mkv",to:"Season/X.mkv"),.init(from:"A.srt",to:"Season/X.srt")])
        let t = try await s.confirmMoves(p.id); _ = try await s.execute(t)
        try check(db,media:f.stored("Season/X.mkv"),subtitle:f.stored("Season/X.srt"),folder:nested.id)
        #expect(try db.query("SELECT item_count FROM folders WHERE id=?", [.integer(nested.id)]).first?["item_count"]?.intValue == 1)
        let reopened = try lib.fileOrganizer(folderID: fold.id)
        _ = try await reopened.undo(p.id)
        try check(db,media:f.stored("A.mkv"),subtitle:f.stored("A.srt"),folder:fold.id)
        #expect(try f.get("A.mkv") == "main"); #expect(try f.get("A.srt") == "sub")
    }

    @Test func trashTombstonesAreNotPlayablePathsAndUndoRestoresExistingIdentity() async throws {
        let (f,lib,db,fold) = try fixture(); defer { lib.close() }
        let o = try lib.fileOrganizer(folderID:fold.id), p = try await o.previewTrash(["A.mkv"])
        let t = try await o.confirmTrash(p.id); _ = try await o.execute(t)
        let tombstone = "flayer-organizer-trash://local/\(p.id.uuidString)/0"
        #expect(LocalFileOrganizer.isTrashedLibraryURL(try #require(URL(string:tombstone))))
        #expect(lib.loadPlaylistItems(id:14).isEmpty)
        lib.clearURLHistory() // unrelated remote-history cleanup must not consume local undo state
        try check(db,media:tombstone,subtitle:f.stored("A.srt"),folder:nil)
        #expect(!f.exists("A.mkv")); #expect(try f.get("A.srt") == "sub")
        let reopened = try lib.fileOrganizer(folderID:fold.id); _ = try await reopened.undo(p.id)
        try check(db,media:f.stored("A.mkv"),subtitle:f.stored("A.srt"),folder:fold.id)
    }

    @Test func existingDatabaseDestinationNeverMergesOrMovesFiles() async throws {
        let (f,lib,db,folder) = try fixture(); defer { lib.close() }
        try db.run("INSERT INTO media(path,title) VALUES(?,'different record')",[.text(f.stored("Z.mkv"))])
        let o = try lib.fileOrganizer(folderID:folder.id), p = try await o.previewMoves([.init(from:"A.mkv",to:"Z.mkv")])
        let t = try await o.confirmMoves(p.id)
        await #expect(throws:F.indexConflict) { try await o.execute(t) }
        #expect(try await o.history().isEmpty); #expect(try f.get("A.mkv") == "main"); #expect(!f.exists("Z.mkv"))
        try check(db,media:f.stored("A.mkv"),subtitle:f.stored("A.srt"),folder:folder.id)
    }

    @Test func failedSQLiteCommitsExposePendingDirectionAndCanRetryWithoutMovingAgain() async throws {
        let (f,lib,db,folder) = try fixture(); defer { lib.close() }
        func reject() throws {
            try db.execute("CREATE TRIGGER organizer_fixture_failure BEFORE UPDATE OF path ON history BEGIN SELECT RAISE(ABORT,'synthetic transient'); END;")
        }
        let s = try lib.fileOrganizer(folderID:folder.id), p = try await s.previewMoves([.init(from:"A.mkv",to:"X.mkv")])
        let t = try await s.confirmMoves(p.id); try reject()
        await #expect(throws:F.indexPending(p.id)) { try await s.execute(t) }
        #expect(try await s.history().first?.phase == .indexingApply)
        try check(db,media:f.stored("A.mkv"),subtitle:f.stored("A.srt"),folder:folder.id)
        #expect(try f.get("X.mkv") == "main")
        try db.execute("DROP TRIGGER organizer_fixture_failure")
        let reopened = try lib.fileOrganizer(folderID:folder.id)
        #expect(try await reopened.recover(p.id).phase == .applied)
        try check(db,media:f.stored("X.mkv"),subtitle:f.stored("A.srt"),folder:folder.id)
        try reject()
        await #expect(throws:F.indexPending(p.id)) { try await reopened.undo(p.id) }
        #expect(try await s.history().first?.phase == .indexingUndo)
        try check(db,media:f.stored("X.mkv"),subtitle:f.stored("A.srt"),folder:folder.id)
        #expect(try f.get("A.mkv") == "main"); try db.execute("DROP TRIGGER organizer_fixture_failure")
        #expect(try await s.recover(p.id).phase == .undone)
        try check(db,media:f.stored("A.mkv"),subtitle:f.stored("A.srt"),folder:folder.id)
    }

    @Test func completedDatabaseCommitIsNotAppliedTwiceAfterLostAcknowledgment() async throws {
        let (f,lib,db,folder) = try fixture(); defer { lib.close() }
        let index = try OrganizerLibraryIndex(databaseURL:lib.databaseURL,root:f.root,folderID:folder.id)
        let interrupted = try LocalFileOrganizer(root:f.root,stateParent:f.state,index:{ record, pass in
            try index.sync(record,pass); if pass == .apply { throw F.io(EIO) }
        })
        let p = try await interrupted.previewMoves([.init(from:"A.mkv",to:"X.mkv")]); let t = try await interrupted.confirmMoves(p.id)
        await #expect(throws:F.indexPending(p.id)) { try await interrupted.execute(t) }
        try check(db,media:f.stored("X.mkv"),subtitle:f.stored("A.srt"),folder:folder.id)
        let o = try lib.fileOrganizer(folderID:folder.id)
        #expect(try await o.recover(p.id).phase == .applied); _ = try await o.undo(p.id)
        try check(db,media:f.stored("A.mkv"),subtitle:f.stored("A.srt"),folder:folder.id)
    }

    @Test func anUncommittedIndexFailureCanBeUndoneInsteadOfRetried() async throws {
        let (f,lib,db,folder) = try fixture(); defer { lib.close() }
        try db.execute("CREATE TRIGGER organizer_fixture_failure BEFORE UPDATE OF path ON history BEGIN SELECT RAISE(ABORT,'synthetic'); END;")
        let o = try lib.fileOrganizer(folderID:folder.id), p = try await o.previewTrash(["A.mkv"])
        let t = try await o.confirmTrash(p.id)
        await #expect(throws:F.indexPending(p.id)) { try await o.execute(t) }
        #expect(try await o.undo(p.id).phase == .undone)
        #expect(try f.get("A.mkv") == "main")
        try check(db,media:f.stored("A.mkv"),subtitle:f.stored("A.srt"),folder:folder.id)
    }

    @Test func aPlaybackOnlyRowKeepsItsOriginalUnassignedFolderOnUndo() async throws {
        let (f,lib,db,folder) = try fixture(); defer { lib.close() }
        try db.run("UPDATE media SET folder_id=NULL WHERE id=412")
        let o = try lib.fileOrganizer(folderID:folder.id)
        let p = try await o.previewMoves([.init(from:"A.mkv",to:"X.mkv")])
        let t = try await o.confirmMoves(p.id); _ = try await o.execute(t)
        _ = try await o.undo(p.id)
        try check(db,media:f.stored("A.mkv"),subtitle:f.stored("A.srt"),folder:nil)
    }

    @Test func aLegacyPhysicalRootSpellingKeepsTheSameMediaRowOnUndo() async throws {
        let (f,lib,db,folder) = try fixture(); defer { lib.close() }
        let known = f.stored("A.mkv")
        guard let alias = OrganizerLibraryIndex.variants(known).dropFirst().first else { return }
        try db.run("UPDATE media SET path=? WHERE id=412",[.text(alias)])
        let service = try lib.fileOrganizer(folderID:folder.id)
        let preview = try await service.previewMoves([.init(from:"A.mkv",to:"X.mkv")])
        let ticket = try await service.confirmMoves(preview.id); _ = try await service.execute(ticket)
        #expect(try db.query("SELECT path FROM media WHERE id=412").first?["path"]?.stringValue == f.stored("X.mkv"))
        _ = try await service.undo(preview.id)
        #expect(try db.query("SELECT path FROM media WHERE id=412").first?["path"]?.stringValue == alias)
        #expect(try f.get("A.mkv") == "main")
    }

    @Test func foreignVolumeIdentityGuardNeedsNoMountedCloudDrive() async throws {
        let f = try OrganizerFixture(); try f.put("A.mkv")
        let (dir,k) = try OrganizerFS.localRoot(f.root)
        #expect(throws:F.unsupportedFilesystem) { try OrganizerFS.stamp(dir,"A.mkv",device:k.device ^ 1) }
        var s = try OrganizerFS.info(dir); s.st_dev ^= 1
        #expect(throws:F.unsupportedFilesystem) { try OrganizerFS.parent("Season/X.mkv",root:dir,key:OrganizerFS.Key(s)) }
    }
}
