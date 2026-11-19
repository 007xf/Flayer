import AppKit
import Foundation
import os
import Testing
@testable import Flayer

@MainActor
@Suite struct PlayHistoryPrivacyTests {
    @Test func clearingHistoryHidesPlayedOnlyPathsAndRemovesTheCachesAndClassicRecents() throws {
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
        #expect(library.item(id: played.id) != nil)
        #expect(library.recentItems.isEmpty && library.history.isEmpty && classicRecents.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: thumbnails.path))
        #expect(!FileManager.default.fileExists(atPath: transcripts.path))
        #expect(throws: CancellationError.self) {
            try transcriptCache.write("stale result", name: "late.srt", generation: generation)
        }
        #expect(!FileManager.default.fileExists(atPath: transcripts.path))
    }

    @Test func playlistAutosaveTracksHistoryAtStartupAndWhenItChanges() throws {
        let rig = try HomeLibraryRig(label: "playlist-history-privacy")
        defer { rig.finish() }
        let name = "flayer.tests.history." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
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
        let name = "flayer.tests.history." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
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
        let name = "flayer.tests.history." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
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
        let name = "flayer.tests.history." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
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
}
