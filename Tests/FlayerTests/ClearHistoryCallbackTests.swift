import Foundation
import Testing
@testable import Flayer

@MainActor @Suite(.serialized) struct ClearHistoryCallbackTests {
    @Test func rejectedSQLClearLeavesHomeCallbacksAndHistoryGenerationAlone() throws {
        let rig = try HomeLibraryRig(label: "sql-clear")
        defer { rig.finish() }
        let lib = rig.library, db = try #require(lib.database)
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs"), mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.value.onlinePosterMatching = false
        var calls = 0
        let home = FlayerHomeService(library: lib, preferences: prefs, online: nil, isPassive: true,
                                     thumbnailCacheClearer: { calls += 1 }, classicRecentURLsClearer: { calls += 1 },
                                     playlistAutosaveClearer: { calls += 1 }, artworkPlaybackCaptureInvalidator: { calls += 1 },
                                     remoteCacheClearer: { calls += 1 })
        defer { home.model.reader.close() }
        let file = try rig.insert("时轨之门.mkv", daysAgo: 2, position: 12) // l10n-ignore
        try db.run("INSERT INTO history(media_id,path,title,played_at) VALUES(?,?,'',1)", [.integer(file.id), .text(file.url.path)])
        try db.execute("CREATE TRIGGER refuse_clear BEFORE DELETE ON history BEGIN SELECT RAISE(ABORT,'refused'); END;")
        let before = lib.historyRevision
        #expect(home.clearPlayHistory() == .transactionFailed)
        #expect(lib.historyRevision == before && calls == 0)
        #expect(try db.scalarInt("SELECT count(*) FROM history") == 1)
        #expect(lib.resumePosition(for: file.url) == 12)
    }

    @Test(arguments: ["mode", "owner", "future"])
    func unreadableStoreClearsHistoryAndCachesWithoutOrphaningPossibleCopies(_ cause: String) throws {
        let rig = try HomeLibraryRig(label: "history")
        defer { rig.finish() }
        let lib = rig.library, fm = FileManager.default
        let db = try #require(lib.database)
        let p = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs"), mediaServerTokens: MemoryMediaServerTokenStore())
        p.value.onlinePosterMatching = false
        var clears = 0
        let home = FlayerHomeService(library: lib, preferences: p, online: nil, isPassive: true,
                                     thumbnailCacheClearer: { clears += 1 }, classicRecentURLsClearer: { clears += 1 },
                                     playlistAutosaveClearer: { clears += 1 }, remoteCacheClearer: { clears += 1 })
        defer { home.model.reader.close() }
        let root = rig.root.appendingPathComponent(OfflineEpisodeDisk.storeFolder, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        let marker = root.appendingPathComponent(".offline-owner")
        try OfflineEpisodeDisk.writeNew(Data((cause == "owner" ? "invalid" : UUID().uuidString).utf8), marker)
        var catalog = OfflineEpisodeCatalog(); if cause == "future" { catalog.schema += 1 }
        try OfflineEpisodeDisk.writeNew(try JSONEncoder().encode(catalog), root.appendingPathComponent("catalog-v1.json"))
        if cause == "mode" { try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: root.path) }
        #expect(throws: OfflineEpisodeError.self) { try OfflineEpisodeDisk.storedIdentities(beside: lib.databaseURL) }
        let file = try rig.insert("时轨之门.mkv", daysAgo: 2, position: 12, watched: true) // l10n-ignore
        try db.run("INSERT INTO history(media_id,path,title,played_at) VALUES(?,?,'',1)", [.integer(file.id), .text(file.url.path)])
        let remote = URL(string: "https://archive.invalid/media/")!.appendingPathComponent("星环战记.mp4") // l10n-ignore
        for path in [remote.absoluteString, remote.absoluteString + "?signed=private", "https://archive.invalid/media/file.txt"] {
            try db.run("INSERT INTO media(path,title,kind,container,date_added,last_played,resume_position,watched,play_count) VALUES(?,'','url','mp4',1,8,9,1,2)", [.text(path)])
        }
        let before = lib.historyRevision
        let result = home.clearPlayHistory()
        #expect(result.didCommit && result == .offlineIndexUnreadable(cacheFailures: []))
        #expect(lib.historyRevision == before + 1 && clears == 4)
        #expect(try db.scalarInt("SELECT count(*) FROM history") == 0)
        #expect(lib.item(id: file.id) == nil)
        #expect(try db.query("SELECT path FROM media").compactMap { $0["path"]?.stringValue } == [remote.absoluteString])
        #expect(try db.scalarInt("SELECT count(*) FROM media WHERE last_played IS NOT NULL OR resume_position!=0 OR watched!=0 OR play_count!=0") == 0)
    }
}
