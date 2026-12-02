import AppKit
import Foundation
import os
import Testing
@testable import Flayer

@MainActor
@Suite struct PlayHistoryPrivacyTests {
    @Test func clearingHistoryDeletesPlayedOnlyPathsAndRemovesTheCachesAndClassicRecents() throws {
        let rig = try HomeLibraryRig(label: "play-history-privacy")
        defer { rig.finish() }
        let library = rig.library
        let played = try rig.insert("play-history only.mkv", daysAgo: 1)
        let favorite = try rig.insert("play-history favorite 50%_\\.mkv", daysAgo: 2)
        let catalogued = try rig.insert("play-history catalogued.mkv", daysAgo: 3)
        library.toggleFavorite(url: favorite.url)
        let folder = try #require(library.addFolder(catalogued.url.deletingLastPathComponent()))
        try #require(library.database).run("UPDATE media SET folder_id = ? WHERE id = ?", [.integer(folder.id), .integer(catalogued.id)])
        #expect(Set(library.searchResults("play-history ").map(\.id)) == [played.id, favorite.id, catalogued.id])

        let thumbnails = rig.root.appendingPathComponent("Thumbnails", isDirectory: true)
        try FileManager.default.createDirectory(at: thumbnails, withIntermediateDirectories: true)
        try ArtworkTestSupport.jpeg(width: 16, height: 16).write(to: thumbnails.appendingPathComponent("frame.jpg"))
        let cache = FlayerThumbnailCache(directory: thumbnails)
        let transcripts = rig.root.appendingPathComponent("Transcripts", isDirectory: true)
        try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
        try Data("old transcript".utf8).write(to: transcripts.appendingPathComponent("old.ai.en.srt"))
        let transcriptCache = FlayerTranscriptCache(directory: transcripts)
        let generation = transcriptCache.generation
        let transcript = try transcriptCache.write("transcript", name: "movie.ai.en.srt", generation: generation)
        try Data("translation".utf8).write(to: transcript.deletingLastPathComponent().appendingPathComponent("translated.srt"))
        var classicRecents = [URL(string: "https://example.invalid/video")!]
        let preferences = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("preferences.json"))
        let home = FlayerHomeService(library: library, preferences: preferences, online: nil,
                                     thumbnailCacheClearer: { cache.clear() }, transcriptCache: transcriptCache,
                                     classicRecentURLsClearer: { classicRecents.removeAll() })
        defer { home.model.reader.close() }
        home.clearPlayHistory()

        #expect(Set(library.searchResults("play-history ").map(\.id)) == [favorite.id, catalogued.id])
        #expect(library.searchResults("50%_\\").map(\.id) == [favorite.id])
        #expect(library.item(id: played.id) == nil)
        #expect(library.recentItems.isEmpty && library.history.isEmpty && classicRecents.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: thumbnails.path))
        #expect(!FileManager.default.fileExists(atPath: transcripts.path))
        #expect(throws: CancellationError.self) {
            try transcriptCache.write("stale result", name: "late.srt", generation: generation)
        }
        #expect(!FileManager.default.fileExists(atPath: transcripts.path))
    }

    @Test func clearingHistoryKeepsMediaWithIndependentLibraryRecords() throws {
        let rig = try HomeLibraryRig(label: "library-history-retention")
        defer { rig.finish() }
        let library = rig.library
        let hidden = try rig.insert("hidden.mkv", daysAgo: 1)
        library.removeFromRecent(mediaIDs: [hidden.id])
        try #require(library.item(id: hidden.id) != nil)

        let automatic = try rig.insert("automatic.mkv", daysAgo: 2)
        let autoSubtitle = rig.root.appendingPathComponent("automatic.srt")
        try Data("automatic".utf8).write(to: autoSubtitle)
        library.recordSubtitle(url: autoSubtitle, for: automatic.url, language: "en", format: "srt", autoLoaded: true)
        try #require(library.subtitles(for: automatic.url).count == 1)
        let manual = try rig.insert("manual.mkv", daysAgo: 3)
        let manualSubtitle = rig.root.appendingPathComponent("manual.srt")
        library.recordSubtitle(url: manualSubtitle, for: manual.url, language: "en", format: "srt", autoLoaded: false)
        let bookmarked = try rig.insert("bookmarked.mkv", daysAgo: 4, position: 42, watched: true)
        let bookmark = try #require(library.addBookmark(url: bookmarked.url, time: 9))
        let rated = try rig.insert("rated.mkv", daysAgo: 5)
        library.setRating(4, for: rated.url)
        let queued = try rig.insert("queued.mkv", daysAgo: 6)
        let playlist = try library.savePlaylist(name: "Saved", sources: [MediaSource(url: queued.url)])

        library.clearHistory()
        library.clearHistory()

        #expect(Set(library.allItems().map(\.id)) == [manual.id, bookmarked.id, rated.id, queued.id])
        #expect(library.statistics.itemCount == 4)
        #expect(library.bookmarks(for: bookmarked.url).map(\.id) == [bookmark.id])
        #expect(library.resumePosition(for: bookmarked.url) == nil)
        #expect(library.item(id: bookmarked.id)?.watched == false)
        #expect(library.item(id: rated.id)?.rating == 4)
        #expect(library.subtitles(for: manual.url).map(\.url) == [manualSubtitle])
        #expect(library.loadPlaylistItems(id: playlist.id).map(\.url) == [queued.url])
        let database = try #require(library.database)
        #expect(try database.scalarInt("SELECT COUNT(*) FROM subtitles WHERE media_id = ?", [.integer(automatic.id)]) == 0)
        #expect(FileManager.default.fileExists(atPath: autoSubtitle.path))
    }

    @Test func clearingHistoryDropsRecordsOfDownloadedSubtitlesInTheClearedFolders() throws {
        let rig = try HomeLibraryRig(label: "downloaded-subtitle-records")
        defer { rig.finish() }
        let library = rig.library
        let caches = library.subtitleCaches
        let downloaded = try rig.insert("downloaded.mkv", daysAgo: 1)
        library.recordSubtitle(url: caches.online.appendingPathComponent("a_b%.srt"), for: downloaded.url, language: "en", format: "srt", autoLoaded: false)
        let classic = try rig.insert("classic.mkv", daysAgo: 2)
        library.recordSubtitle(url: caches.classicOnline.appendingPathComponent("c.srt"), for: classic.url, language: "en", format: "srt", autoLoaded: false)
        let own = try rig.insert("own.mkv", daysAgo: 3)
        let ownFile = rig.root.appendingPathComponent("own.srt")
        library.recordSubtitle(url: ownFile, for: own.url, language: "en", format: "srt", autoLoaded: false)
        // A sibling folder whose name merely starts with the cleared one keeps its record.
        let sibling = try rig.insert("sibling.mkv", daysAgo: 4)
        let siblingFile = caches.online.deletingLastPathComponent().appendingPathComponent(caches.online.lastPathComponent + "Extra/s.srt")
        library.recordSubtitle(url: siblingFile, for: sibling.url, language: "en", format: "srt", autoLoaded: false)

        library.clearHistory()

        #expect(library.subtitles(for: downloaded.url).isEmpty)
        #expect(library.subtitles(for: classic.url).isEmpty)
        #expect(library.item(id: downloaded.id) == nil && library.item(id: classic.id) == nil)
        #expect(library.subtitles(for: own.url).map(\.url) == [ownFile])
        #expect(library.subtitles(for: sibling.url).map(\.url) == [siblingFile])
        #expect(Set(library.allItems().map(\.id)) == [own.id, sibling.id])
    }

    @Test func clearingHistoryRemovesSubtitleCachesAndFencesOldTranslationWrites() async throws {
        let rig = try HomeLibraryRig(label: "subtitle-cache-clear")
        defer { rig.finish() }
        let caches = rig.library.subtitleCaches
        let custom = rig.root.appendingPathComponent("Custom Cache", isDirectory: true)
        let fakeKey = Data(repeating: 7, count: 32)
        let digest = TranslationCacheStore.digest(engine: "fixture", sourceLanguage: "en", targetLanguage: "de",
                                                  text: "sample", glossary: [])
        let generation = TranslationCacheStore.generation(directory: custom)
        let translation = try TranslationCacheStore(directory: caches.translations, encryptionKey: fakeKey)
        let customTranslation = try TranslationCacheStore(directory: custom, encryptionKey: fakeKey, jobGeneration: generation)
        try await translation.put("sample translation", for: digest)
        try await customTranslation.put("sample translation", for: digest)
        let retained = custom.appendingPathComponent("unrelated.cache")
        try Data("unrelated".utf8).write(to: retained)
        let exported = rig.root.appendingPathComponent("exported.srt")
        try Data("user output".utf8).write(to: exported)
        let onlineGeneration = caches.downloadGeneration
        for directory in [caches.online, caches.classicOnline] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("download".utf8).write(to: directory.appendingPathComponent("download.srt"))
        }
        let preferences = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("preferences.json"),
                                                  mediaServerTokens: MemoryMediaServerTokenStore())
        let home = FlayerHomeService(library: rig.library, preferences: preferences, online: nil,
                                     translationCacheDirectory: { custom })
        defer { home.model.reader.close() }

        home.clearPlayHistory()

        for directory in [caches.translations, custom] {
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(digest + ".cache").path))
        }
        for directory in [caches.online, caches.classicOnline] {
            #expect(!FileManager.default.fileExists(atPath: directory.path))
        }
        #expect(caches.downloadGeneration != onlineGeneration)
        #expect(FileManager.default.fileExists(atPath: retained.path))
        #expect(FileManager.default.fileExists(atPath: exported.path))
        await #expect(throws: CancellationError.self) { try await customTranslation.put("stale", for: digest) }
        #expect(!FileManager.default.fileExists(atPath: custom.appendingPathComponent(digest + ".cache").path))
        let fresh = try TranslationCacheStore(directory: custom, encryptionKey: fakeKey,
                                              jobGeneration: TranslationCacheStore.generation(directory: custom))
        try await fresh.put("fresh", for: digest)
        #expect(await fresh.value(for: digest) == "fresh")
    }

    @Test func playlistAutosaveTracksHistoryAtStartupAndWhenItChanges() throws {
        let rig = try HomeLibraryRig(label: "playlist-history-privacy")
        defer { rig.finish() }
        let defaults = TemporaryDefaults.make()
        let file = rig.root.appendingPathComponent("playlist.json")
        let playlist = PlaylistStore(fileURL: file, defaults: defaults)
        let coordinator = PlaybackCoordinator(configuration: .init(audioEnabled: false, persistHistory: false),
                                              playlist: playlist, library: rig.library, commandDefaults: defaults)
        let media = MediaSource(url: rig.root.appendingPathComponent("queued.mkv"))
        playlist.load(sources: [media])
        playlist.autosaveEnabled = false
        playlist.autosaveEnabled = true
        playlist.flush()
        #expect(playlist.items.first?.url == media.url)
        #expect(!FileManager.default.fileExists(atPath: file.path))

        coordinator.configuration.persistHistory = true
        playlist.flush()
        #expect(PlaylistStore(fileURL: file, defaults: defaults).items.first?.url == media.url)
        let nextMedia = MediaSource(url: rig.root.appendingPathComponent("new.mkv"))
        playlist.load(sources: [nextMedia])
        coordinator.configuration.persistHistory = false
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(playlist.items == [nextMedia])
        playlist.flush()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func historyOffAtStartupDeletesTheExistingAutosaveWithoutRestoringIt() throws {
        let root = try ArtworkTestSupport.scratchFolder("playlist-history-startup")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = TemporaryDefaults.make()
        let file = root.appendingPathComponent("playlist.json")
        let media = MediaSource(url: root.appendingPathComponent("previous.mkv"))
        let previous = PlaylistStore(fileURL: file, defaults: defaults)
        previous.add(media)
        previous.flush()
        #expect(PlaylistStore(fileURL: file, defaults: defaults).items == [media])

        let playlist = PlaylistStore(fileURL: file, defaults: defaults, persistHistory: false)
        #expect(playlist.items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        playlist.add(media)
        playlist.saveNow()
        playlist.flush()
        #expect(playlist.items == [media])
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func reEnablingHistorySavesTheCurrentQueueOnFlush() throws {
        let root = try ArtworkTestSupport.scratchFolder("playlist-history-reenabled")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = TemporaryDefaults.make()
        let file = root.appendingPathComponent("playlist.json")
        let playlist = PlaylistStore(fileURL: file, defaults: defaults)
        let media = MediaSource(url: root.appendingPathComponent("queued.mkv"))
        playlist.add(media)
        playlist.flush()
        try #require(FileManager.default.fileExists(atPath: file.path))

        playlist.persistHistory = false
        #expect(!FileManager.default.fileExists(atPath: file.path))
        playlist.persistHistory = true
        playlist.flush()

        #expect(PlaylistStore(fileURL: file, defaults: defaults).items == [media])
    }

    @Test func clearingHistoryRemovesPlaylistAutosaveUntilTheQueueChangesAndKeepsNamedPlaylists() throws {
        let rig = try HomeLibraryRig(label: "clear-playlist-autosave")
        defer { rig.finish() }
        let defaults = TemporaryDefaults.make()
        let file = rig.root.appendingPathComponent("playlist.json")
        let playlist = PlaylistStore(fileURL: file, defaults: defaults)
        let namedMedia = MediaSource(url: rig.root.appendingPathComponent("named.mkv"))
        let named = try rig.library.savePlaylist(name: "Named playlist", sources: [namedMedia])
        let queued = MediaSource(url: rig.root.appendingPathComponent("queued.mkv"))
        playlist.add(queued)
        playlist.flush()
        #expect(FileManager.default.fileExists(atPath: file.path))
        let pending = MediaSource(url: rig.root.appendingPathComponent("pending.mkv"))
        playlist.add(pending)
        let preferences = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("preferences.json"))
        let home = FlayerHomeService(library: rig.library, preferences: preferences, online: nil,
                                     playlistAutosaveClearer: playlist.clearAutosave)
        defer { home.model.reader.close() }

        home.clearPlayHistory()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(playlist.items == [queued, pending])
        playlist.flush()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(rig.library.playlists.contains { $0.id == named.id })
        #expect(rig.library.loadPlaylistItems(id: named.id).map(\.url) == [namedMedia.url])

        let next = MediaSource(url: rig.root.appendingPathComponent("next.mkv"))
        playlist.add(next)
        playlist.flush()
        #expect(PlaylistStore(fileURL: file, defaults: defaults).items == [queued, pending, next])
    }

    @Test func historyOffStillProducesAThumbnailWithoutCreatingACacheFile() async throws {
        let root = try ArtworkTestSupport.scratchFolder("thumb-history-off")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("input.mp4")
        try Data([1]).write(to: file)
        let folder = root.appendingPathComponent("Thumbnails", isDirectory: true)
        let jpeg = ArtworkTestSupport.jpeg(width: 16, height: 16)
        let cache = FlayerThumbnailCache(directory: folder, persistsThumbnails: { false }) { _, _, _ in
            NSImage(data: jpeg).map { .init(image: $0, jpeg: jpeg) }
        }
        let frame = try #require(await cache.image(for: file))
        #expect(await cache.image(for: file) === frame)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test(arguments: [false, true])
    func anInflightExtractionRechecksHistoryAndDoesNotRestoreAClearedCache(clearsHistory: Bool) async throws {
        let root = try ArtworkTestSupport.scratchFolder("thumb-history-clear")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("input.mp4")
        try Data([1]).write(to: file)
        let folder = root.appendingPathComponent("Thumbnails", isDirectory: true)
        let jpeg = ArtworkTestSupport.jpeg(width: 16, height: 16)
        let started = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        var historyEnabled = true
        let cache = FlayerThumbnailCache(directory: folder, persistsThumbnails: { historyEnabled }) { _, _, _ in
            started.continuation.yield(())
            var done = finish.stream.makeAsyncIterator()
            _ = await done.next()
            return NSImage(data: jpeg).map { .init(image: $0, jpeg: jpeg) }
        }
        let thumbnail = Task { await cache.image(for: file) }
        var begins = started.stream.makeAsyncIterator()
        _ = await begins.next()
        if clearsHistory { cache.clear() } else { historyEnabled = false }
        finish.continuation.yield(())
        finish.continuation.finish()
        started.continuation.finish()
        #expect((await thumbnail.value == nil) == clearsHistory)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func thumbnailDiskAccessFollowsHistoryThroughDisableAndReenable() async throws {
        let root = try ArtworkTestSupport.scratchFolder("thumb-history-switch")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("input.mp4")
        try Data([1]).write(to: file)
        let folder = root.appendingPathComponent("Thumbnails", isDirectory: true)
        let preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("preferences.json"))
        let jpeg = ArtworkTestSupport.jpeg(width: 16, height: 16)
        let cache = FlayerThumbnailCache(directory: folder, persistsThumbnails: { preferences.value.persistHistory }) { _, _, _ in
            NSImage(data: jpeg).map { .init(image: $0, jpeg: jpeg) }
        }
        func output(at seconds: Double) -> URL {
            let key = FlayerThumbnailCache.cacheKey(file, seconds: seconds, width: 320)
            return folder.appendingPathComponent(key + ".jpg")
        }

        #expect(await cache.image(for: file, at: 1) != nil)
        #expect(try Data(contentsOf: output(at: 1)) == jpeg)
        preferences.value.persistHistory = false
        #expect(await cache.image(for: file, at: 2) != nil)
        #expect(!FileManager.default.fileExists(atPath: output(at: 2).path))
        cache.clear()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        preferences.value.persistHistory = true
        #expect(await cache.image(for: file, at: 3) != nil)
        #expect(try Data(contentsOf: output(at: 3)) == jpeg)
        #expect(!FileManager.default.fileExists(atPath: output(at: 1).path))
    }

    @Test func disablingHistoryDrainsThePendingThumbnailWriteBeforeReturning() async throws {
        let root = try ArtworkTestSupport.scratchFolder("thumb-history-drain")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("input.mp4")
        try Data([1]).write(to: file)
        let folder = root.appendingPathComponent("Thumbnails", isDirectory: true)
        let key = FlayerThumbnailCache.cacheKey(file, seconds: nil, width: 320)
        let output = folder.appendingPathComponent(key + ".jpg")
        let preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("preferences.json"))
        let jpeg = ArtworkTestSupport.jpeg(width: 16, height: 16)
        let extracted = OSAllocatedUnfairLock(initialState: false)
        let cache = FlayerThumbnailCache(directory: folder, persistsThumbnails: { preferences.value.persistHistory }) { _, _, _ in
            guard let image = NSImage(data: jpeg) else { return nil }
            extracted.withLock { $0 = true }
            return .init(image: image, jpeg: jpeg)
        }
        cache.submitDiskAccessForTesting = { queue, work in
            guard extracted.withLock({ $0 }) else {
                queue.async(execute: work)
                return
            }
            let releaseWrite = DispatchSemaphore(value: 0)
            let finishedWrite = OSAllocatedUnfairLock(initialState: false)
            queue.async {
                releaseWrite.wait()
                work()
                finishedWrite.withLock { $0 = true }
            }
            FlayerThumbnailCache.willDrainDiskForTesting = { releaseWrite.signal() }
            defer {
                FlayerThumbnailCache.willDrainDiskForTesting = nil
                releaseWrite.signal()
            }
            preferences.value.persistHistory = false
            #expect(finishedWrite.withLock { $0 })
            #expect((try? Data(contentsOf: output)) == jpeg)
        }

        #expect(await cache.image(for: file) != nil)
        #expect(!preferences.value.persistHistory)
        cache.submitDiskAccessForTesting = nil
        #expect(await cache.image(for: file, at: 1) != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [output.lastPathComponent])
    }

    @Test func clearingHistoryKeepsManualPlacementsWhileWipingAutomaticArtworkAndRefusesWritesWhenHistoryOff() throws {
        let rig = try HomeLibraryRig(label: "placement-privacy")
        defer { rig.finish() }
        let library = rig.library
        let film = try rig.insert("星环战记 Ⅰ 起源.mkv", daysAgo: 1)
        let store = try #require(library.artworkStore)
        let path = try #require(MediaLibrary.placementPath(for: film.url))
        try store.setPlacement(path: path, role: .film, seriesKey: "星环战记|2006", tmdbRef: "9001", persistHistory: true)
        try store.lockMatch(key: "untitled-film1", provider: "tmdb", providerID: "9001",
                            matchedTitle: "星环战记 Ⅰ 起源", matchedYear: 2017)
        let userPic = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.jpeg(width: 200, height: 300, seed: 9))
        try store.setUserImage(userPic, key: "user-kept")

        let preferences = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("preferences.json"))
        let home = FlayerHomeService(library: library, preferences: preferences, online: nil)
        defer { home.model.reader.close() }
        home.clearPlayHistory()

        // Manual placement survives 清除播放历史 just like user-chosen images, while automatic/online artwork is cleared.
        let kept = try #require(store.placement(forPath: path))
        #expect(kept.role == .film && kept.seriesKey == "星环战记|2006" && kept.tmdbRef == "9001")
        #expect(store.record(forKey: "user-kept")?.source == .user)
        #expect(store.record(forKey: "untitled-film1") == nil)

        // When persistHistory is off, reads and deletions succeed, while writes of new placements are still refused.
        preferences.value.persistHistory = false
        #expect(store.placement(forPath: path) == kept)
        #expect(throws: ArtworkStoreError.historyOff) {
            try store.setPlacement(path: path, role: .standalone, persistHistory: preferences.value.persistHistory)
        }
        #expect(store.placement(forPath: path) == kept)
        try store.removePlacement(forPath: path, persistHistory: preferences.value.persistHistory)
        #expect(store.placement(forPath: path) == nil)

        // Settings › 清除手动归类… deletes every placement row even while persistHistory is off,
        // returns .success(0) when already empty, and surfaces DB errors as .failure instead of 0.
        preferences.value.persistHistory = true
        try store.setPlacement(path: path, role: .film, seriesKey: "星环战记|2006", tmdbRef: "9001", persistHistory: true)
        preferences.value.persistHistory = false
        let cleared = try home.clearManualPlacements().get()
        #expect(cleared == 1 && store.placementCount == 0)
        #expect(try home.clearManualPlacements().get() == 0)
        store.close()
        if case .failure = home.clearManualPlacements() {
            // Expected: DB error surfaces as .failure rather than misreporting "nothing to clear".
        } else {
            Issue.record("clearManualPlacements should return .failure when the database delete fails")
        }
    }
}
