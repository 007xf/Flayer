import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Integrated SQLite persistence", .serialized)
struct AstraIntegratedPersistenceTests {
    @Test func rolledBackHistoryDoesNotReportSuccessOrClearIndependentCaches() throws {
        let rig = try HomeLibraryRig(label: "hist-rollback")
        defer { rig.finish() }
        let lib = rig.library, db = try #require(lib.database)
        let row = try rig.insert("Comet.mkv", daysAgo: 1, position: 41)
        try db.run("INSERT INTO history(media_id,path,title,played_at) VALUES(?,?,'test',1)", [.integer(row.id),.text(row.url.path)])
        try db.execute("CREATE TRIGGER refuse_history BEFORE DELETE ON history BEGIN SELECT RAISE(ABORT, 'injected'); END;")
        #expect(lib.clearHistory() == .transactionFailed)
        #expect(lib.resumePosition(for: row.url) == 41)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM history") == 1)
        try db.execute("DROP TRIGGER refuse_history")
        let cache = try #require(URL(string: "https://example.invalid/not-a-file"))
        #expect(lib.clearHistory(translationCacheDirectory: cache) == .partial(cacheFailures: ["subtitles"]))
        #expect(try db.scalarInt("SELECT COUNT(*) FROM history") == 0)
        #expect(lib.clearHistory() == .committed)
        lib.close()
        let reopened = MediaLibrary(databaseURL: lib.databaseURL)
        defer { reopened.close() }
        #expect(reopened.recent().isEmpty && reopened.historyEntries().isEmpty)
        #expect(reopened.database?.userVersion == 3)
    }

    @Test func unavailableDatabaseIsAFailureNotAnEmptyHistory() throws {
        let root = try ArtworkTestSupport.scratchFolder("missing-db")
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = MediaLibrary(databaseURL: root)
        defer { lib.close() }
        #expect(lib.database == nil)
        #expect(lib.clearHistory() == .databaseUnavailable)
    }

    @Test func favoriteDoesNotManufactureAPlayOrProbeAndRollbackIsAtomic() throws {
        let rig = try HomeLibraryRig(label: "fav-offline")
        defer { rig.finish() }
        let lib = rig.library, db = try #require(lib.database)
        let folder = rig.root.appendingPathComponent("Fictional shelf", isDirectory: true)
        var calls = 0
        lib.metadataProbe = { _ in calls += 1; return (MediaMetadata(),0,0) }
        try db.execute("CREATE TRIGGER refuse_fav BEFORE INSERT ON favorites BEGIN SELECT RAISE(ABORT, 'injected'); END;")
        #expect(throws: (any Error).self) { try lib.toggleFavoritePersisted(url: folder) }
        #expect(lib.item(for: folder) == nil)
        try db.execute("DROP TRIGGER refuse_fav")
        #expect(try lib.toggleFavoritePersisted(url: folder))
        #expect(calls == 0)
        #expect(lib.item(for: folder)?.playCount == 0)
        #expect(lib.historyEntries().isEmpty && lib.recent().isEmpty)
        let readback = MediaLibrary(databaseURL: lib.databaseURL)
        defer { readback.close() }
        #expect(readback.isFavorite(url: folder))
        #expect(readback.item(for: folder)?.lastPlayed == nil)
    }

    @Test func openedThenIndexedKeepsItsDeepestRootAndIsNotReprobed() async throws {
        let rig = try HomeLibraryRig(label: "member")
        defer { rig.finish() }
        let lib=rig.library
        let outer=rig.root.appendingPathComponent("Media",isDirectory:true), inner=outer.appendingPathComponent("Moon",isDirectory:true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let file=inner.appendingPathComponent("Fixture.mkv")
        try Data([1,2,3,4]).write(to:file)
        try FileManager.default.setAttributes([.modificationDate:Date(timeIntervalSince1970:1_630_000_000)],ofItemAtPath:file.path)
        var count=0
        lib.metadataProbe = { _ in count += 1; var meta=MediaMetadata(); meta.duration=100; meta.fileSize=4; return(meta,1,0) }
        lib.noteOpened(source: MediaSource(url:file))
        await lib.waitForPendingPlaybackMetadataProbes()
        #expect(count==1)
        let a=try #require(lib.addFolder(outer)), b=try #require(lib.addFolder(inner))
        #expect(await lib.scanFolder(a) == .completed)
        #expect(await lib.scanFolder(b) == .completed)
        #expect(await lib.scanFolder(a) == .completed)
        #expect(count==1)
        #expect(lib.item(for:file)?.folderID==b.id)
        #expect(lib.folders.first { $0.id==a.id }?.itemCount==0)
        #expect(lib.folders.first { $0.id==b.id }?.itemCount==1)
        #expect(lib.clearHistory() == .committed)
        let readback=MediaLibrary(databaseURL:lib.databaseURL)
        defer { readback.close() }
        #expect(readback.items(inFolder:b.id).map(\.url)==[file])
    }

    @Test func failedProbeStillOwnsDiscoveredFileAndRetriesLater() async throws {
        let rig=try HomeLibraryRig(label:"scan-probe")
        defer { rig.finish() }
        let root=rig.root.appendingPathComponent("Shelf",isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let file=root.appendingPathComponent("Fixture.mkv")
        try Data([1]).write(to:file)
        let lib=rig.library
        lib.metadataProbe = { _ in throw CocoaError(.fileReadCorruptFile) }
        lib.noteOpened(source:MediaSource(url:file))
        await lib.waitForPendingPlaybackMetadataProbes()
        let folder=try #require(lib.addFolder(root))
        #expect(await lib.scanFolder(folder) == .completed)
        #expect(lib.clearHistory() == .committed)
        #expect(lib.item(for:file)?.folderID==folder.id)
        lib.metadataProbe = { _ in var m=MediaMetadata(); m.duration=88; m.fileSize=1; return(m,1,0) }
        #expect(await lib.scanFolder(folder) == .completed)
        #expect(lib.item(for:file)?.duration==88)
    }

    @Test func emptyFailedAndCancelledScansHaveDistinctDurableOutcomes() async throws {
        let rig=try HomeLibraryRig(label:"scan-outcomes")
        defer { rig.finish() }
        let lib=rig.library,db=try #require(lib.database)
        let root=rig.root.appendingPathComponent("Temporary shelf",isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let folder=try #require(lib.addFolder(root))
        #expect(await lib.scanFolder(folder) == .completed)
        let stamp=try #require(try db.query("SELECT last_scan FROM folders WHERE id=?",[.integer(folder.id)]).first?["last_scan"]?.doubleValue)
        try Data([1]).write(to:root.appendingPathComponent("Fixture.mkv"))
        var count=0
        lib.metadataProbe = { _ in count += 1; withUnsafeCurrentTask { $0?.cancel() }; return (MediaMetadata(),0,0) }
        let result=await Task { await lib.scanFolder(folder) }.value
        #expect(result == .cancelled && count==1)
        try FileManager.default.removeItem(at:root)
        #expect(await lib.scanFolder(folder) == .failed)
        #expect(try db.query("SELECT last_scan FROM folders WHERE id=?",[.integer(folder.id)]).first?["last_scan"]?.doubleValue == stamp)
    }

    @Test func oneThousandFilesRefreshStatisticsOnceAndPersistAllRows() async throws {
        let rig=try HomeLibraryRig(label:"scan-count")
        defer { rig.finish() }
        let lib=rig.library
        let root=rig.root.appendingPathComponent("Synthetic",isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        for i in 0..<1000 { try Data([0]).write(to:root.appendingPathComponent("clip-\(i).mkv")) }
        let folder=try #require(lib.addFolder(root))
        var calls=0
        lib.metadataProbe = { _ in calls += 1; var m=MediaMetadata();m.duration=42;m.fileSize=1;return(m,1,0) }
        let before=lib.statisticsRefreshCount
        #expect(await lib.scanFolder(folder) == .completed)
        #expect(lib.statisticsRefreshCount-before==1 && lib.statistics.itemCount==1000 && calls==1000)
        #expect(lib.items(inFolder:folder.id,limit:1100).count==1000)
        #expect(lib.historyEntries().isEmpty)
    }

    @Test func bulkClearRollsBackEarlierChunksAndCanRetry() throws {
        let rig=try HomeLibraryRig(label:"bulk-atomic")
        defer { rig.finish() }
        let lib=rig.library, db=try #require(lib.database)
        try db.transaction {
            for i in 1...650 {
                try db.run("INSERT INTO media(id,path,title,kind,last_played) VALUES(?,?,'fixture','file',1)",[.integer(Int64(i)),.text("/fixture-\(i)")])
            }
        }
        try db.execute("CREATE TRIGGER refuse_large_update BEFORE UPDATE ON media WHEN NEW.id=620 BEGIN SELECT RAISE(ABORT,'fixture'); END")
        let ids=(1...650).map(Int64.init)
        lib.removeFromRecent(mediaIDs:ids)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media WHERE last_played IS NOT NULL")==650)
        try db.execute("DROP TRIGGER refuse_large_update")
        lib.removeFromRecent(mediaIDs:ids)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media WHERE last_played IS NOT NULL")==0)
    }
}
