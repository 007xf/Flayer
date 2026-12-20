import Foundation
import Testing
@testable import Flayer

@MainActor
@Suite("Title detail local data")
struct TitleDetailLocalTests {
    @Test func driveTrackCountsUseEmbeddedEngineTracksOnlyWhenHistoryIsOn() throws {
        let rig = try HomeLibraryRig(label: "drive-track-counts")
        defer { rig.finish() }
        let library = rig.library
        let database = try #require(library.database)
        let defaults = TemporaryDefaults.make()
        let playlist = PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults)
        let configuration = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false,
                                                             persistHistory: false, playbackRangeStorageURL: nil)
        let player = PlaybackCoordinator(configuration: configuration, playlist: playlist, library: library,
                                         commandDefaults: defaults)
        let url = URL(string: "https://drive.example.invalid/Estuary.mkv")!
        var source = MediaSource(url: url, kind: .url)
        source.driveID = "fixture"
        // Seed a previously played item so a missing history row cannot hide a count write.
        library.noteOpened(source: source)
        let builder = HomeModelBuilder(fileExists: { _ in false }, acceptsRemote: { $0 == url })
        let title = try #require(builder.build(rows: HomeLibraryReader(databaseURL: library.databaseURL).rows()).allTitles.first)
        let detail = TitleDetailLocalReader(databaseURL: library.databaseURL, fileExists: builder.fileExists,
                                            acceptsRemote: builder.acceptsRemote)

        // The scripted engine reports both embedded tracks and tracks added outside the container.
        player.model.tracks = [
            .init(id: .init(kind: .video, raw: "1"), title: "Picture"),
            .init(id: .init(kind: .audio, raw: "1"), title: "Main audio"),
            .init(id: .init(kind: .audio, raw: "2"), title: "Commentary"),
            .init(id: .init(kind: .audio, raw: "3"), title: "External audio", isExternal: true),
            .init(id: .init(kind: .subtitle, raw: "1"), title: "Captions"),
            .init(id: .init(kind: .subtitle, raw: "2"), title: "Sidecar", isExternal: true)
        ]
        player.noteSuccessfulOpen(source)
        #expect(library.history.count == 1)
        #expect(try database.scalarInt("SELECT COUNT(*) FROM media_track_counts") == 0)

        player.configuration.persistHistory = true
        player.noteSuccessfulOpen(source)
        #expect(library.history.count == 2)
        let file = try #require(detail.read(title: title, posterFile: nil).playbackFile)
        #expect(file.url == url)
        #expect(file.technical.audioTrackCount == 2)
        #expect(file.technical.subtitleTrackCount == 1)

        // The rating keeps the media row when history is cleared, but its playback-derived counts go away.
        try database.run("UPDATE media SET rating = 4 WHERE id = ?", [.integer(file.id)])
        library.clearHistory()
        #expect(library.item(id: file.id)?.rating == 4)
        #expect(try database.scalarInt("SELECT COUNT(*) FROM media_track_counts") == 0)
    }

    @Test func localOpenSavesEmbeddedTrackCountsAndReplacesNullRow() throws {
        let rig = try HomeLibraryRig(label: "local-track-counts")
        defer { rig.finish() }
        let library = rig.library
        let database = try #require(library.database)
        let defaults = TemporaryDefaults.make()
        let playlist = PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults)
        let configuration = PlaybackCoordinatorConfiguration(softwareRendering: true, audioEnabled: false,
                                                             persistHistory: true, playbackRangeStorageURL: nil)
        let player = PlaybackCoordinator(configuration: configuration, playlist: playlist, library: library,
                                         commandDefaults: defaults)
        let fileURL = rig.root.appendingPathComponent("动漫/（2007）晴空物语/【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】.mkv")
        let source = MediaSource(url: fileURL, kind: .file)

        // Seed an unprobed NULL row (as an AVFoundation probe of an MKV file leaves behind).
        library.noteOpened(source: source)
        let mediaID = try #require(library.item(for: fileURL)?.id)
        try database.run("INSERT OR REPLACE INTO media_track_counts (media_id, audio_count, subtitle_count) VALUES (?, NULL, NULL)", [.integer(mediaID)])

        player.model.tracks = [
            .init(id: .init(kind: .video, raw: "1"), title: "HEVC"),
            .init(id: .init(kind: .audio, raw: "1"), title: "FLAC"),
            .init(id: .init(kind: .audio, raw: "2"), title: "Commentary"),
            .init(id: .init(kind: .audio, raw: "3"), title: "External", isExternal: true),
            .init(id: .init(kind: .subtitle, raw: "1"), title: "ASS"),
            .init(id: .init(kind: .subtitle, raw: "2"), title: "Sidecar", isExternal: true),
        ]
        player.noteSuccessfulOpen(source)

        let wall = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false })
            .build(rows: HomeLibraryReader(databaseURL: library.databaseURL).rows())
        let title = try #require(wall.allTitles.first)
        let detail = TitleDetailLocalReader(databaseURL: library.databaseURL, fileExists: { _ in true }).read(title: title, posterFile: nil)
        let file = try #require(detail.playbackFile)
        #expect(file.technical.audioTrackCount == 2)
        #expect(file.technical.subtitleTrackCount == 1)
        #expect(file.episodeTitle == "起跑的少女")
    }

    @Test func nilProbeNeverOverwritesRealTrackCountsAndEmptyOrImageSourcesWriteNothing() async throws {
        let rig = try HomeLibraryRig(label: "track-counts-guards")
        defer { rig.finish() }
        let library = rig.library
        let database = try #require(library.database)

        let dir = rig.root.appendingPathComponent("Videos", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in ["Estuary (2016).mkv", "Silent (2016).mkv", "Cover.png"] {
            try Data([0x00]).write(to: dir.appendingPathComponent(name))
        }
        let mkvURL = try #require(PlaylistStore.mediaFiles(in: dir).first { $0.lastPathComponent == "Estuary (2016).mkv" })
        let emptyTracksURL = dir.appendingPathComponent("Silent (2016).mkv")
        let imageURL = dir.appendingPathComponent("Cover.png")

        // 1. Store real counts first via recordTrackCounts, then run the scanFolder probe path returning nil/nil.
        let mkvSource = MediaSource(url: mkvURL, kind: .file)
        library.noteOpened(source: mkvSource)
        library.cancelPlaybackMetadataProbes()
        let mkvID = try #require(library.item(for: mkvURL)?.id)
        library.recordTrackCounts(for: mkvSource, tracks: [
            .init(id: .init(kind: .audio, raw: "1"), title: "A1"),
            .init(id: .init(kind: .audio, raw: "2"), title: "A2"),
            .init(id: .init(kind: .subtitle, raw: "1"), title: "S1"),
        ])
        #expect(try database.scalarInt("SELECT audio_count FROM media_track_counts WHERE media_id = ?", [.integer(mkvID)]) == 2)
        #expect(try database.scalarInt("SELECT subtitle_count FROM media_track_counts WHERE media_id = ?", [.integer(mkvID)]) == 1)

        var probedPaths: [String] = []
        library.metadataProbe = { source in
            probedPaths.append(source.url.path)
            return (MediaMetadata(title: source.displayTitle, duration: 0, container: "mkv"), nil, nil)
        }
        try database.run("INSERT INTO folders (id, path, recursive) VALUES (1, ?, 0)", [.text(dir.path)])
        var folder = LibraryFolder(url: dir, recursive: false)
        folder.id = 1
        await library.scanFolder(folder)
        #expect(probedPaths.contains(mkvURL.path), "scanFolder ran the nil/nil probe path on mkvURL")
        #expect(try database.scalarInt("SELECT COUNT(*) FROM media WHERE path LIKE '%Estuary (2016).mkv'") == 1,
                "scanFolder updated the existing media row rather than inserting a symlink duplicate")
        #expect(try database.scalarInt("SELECT audio_count FROM media_track_counts WHERE media_id = ?", [.integer(mkvID)]) == 2,
                "nil probe must not erase real audio track count")
        #expect(try database.scalarInt("SELECT subtitle_count FROM media_track_counts WHERE media_id = ?", [.integer(mkvID)]) == 1,
                "nil probe must not erase real subtitle track count")

        // 2. Empty tracks writes nothing.
        let emptySource = MediaSource(url: emptyTracksURL, kind: .file)
        library.noteOpened(source: emptySource)
        library.cancelPlaybackMetadataProbes()
        let emptyID = try #require(library.item(for: emptyTracksURL)?.id)
        try database.run("DELETE FROM media_track_counts WHERE media_id = ?", [.integer(emptyID)])
        library.recordTrackCounts(for: emptySource, tracks: [])
        #expect(try database.scalarInt("SELECT COUNT(*) FROM media_track_counts WHERE media_id = ?", [.integer(emptyID)]) == 0)

        // 3. Image source writes nothing even when tracks are non-empty.
        let imageSource = MediaSource(url: imageURL, kind: .file)
        #expect(imageSource.isImage)
        library.noteOpened(source: imageSource)
        library.cancelPlaybackMetadataProbes()
        let imageID = try #require(library.item(for: imageURL)?.id)
        try database.run("DELETE FROM media_track_counts WHERE media_id = ?", [.integer(imageID)])
        library.recordTrackCounts(for: imageSource, tracks: [
            .init(id: .init(kind: .audio, raw: "1"), title: "A1"),
        ])
        #expect(try database.scalarInt("SELECT COUNT(*) FROM media_track_counts WHERE media_id = ?", [.integer(imageID)]) == 0)
    }

    @Test func filmUsesLibraryTechnicalFactsAndWallPosterAndBuildsOpenRequests() throws {
        let rig = try HomeLibraryRig(label: "film-detail")
        defer { rig.finish() }
        let main = try rig.insert("Estuary (2016).mkv", daysAgo: 2, duration: 4800, position: 1200)
        let alternate = try rig.insert("Estuary (2016).mp4", daysAgo: 1, duration: 4790)
        let poster = rig.root.appendingPathComponent("01 poster.jpg")
        let frame = rig.root.appendingPathComponent("02 frame.jpg")
        let db = try #require(rig.library.database)
        try db.run("""
            UPDATE media SET width = 1920, height = 1080, video_codec = 'h264', audio_codec = 'aac', thumbnail_path = ?
            WHERE id = ?
            """, [.text(frame.path), .integer(main.id)])
        try db.run("INSERT INTO media_track_counts VALUES (?, 2, 0)", [.integer(main.id)])
        let wall = HomeFixtures.builder.build(rows: HomeLibraryReader(databaseURL: rig.library.databaseURL).rows())
        let title = try #require(wall.allTitles.first)
        let detail = reader(rig).read(title: title, posterFile: poster)

        #expect(detail.displayTitle == "Estuary")
        #expect(detail.year == 2016)
        #expect(detail.kind == .film)
        #expect(detail.posterFile == poster)
        #expect(detail.backdropFile == frame)
        #expect(detail.backdropSource == main.url)
        #expect(detail.files.map(\.url) == [alternate.url, main.url])
        #expect(detail.seasons.isEmpty)
        #expect(detail.nextUp == nil)
        let file = try #require(detail.playbackFile)
        #expect(file.url == main.url)
        #expect(file.duration == 4800)
        #expect(file.resumePosition == 1200)
        #expect(file.progressFraction == 0.25)
        #expect(file.technical == .init(container: "mkv", videoCodec: "h264", audioCodec: "aac",
                                         resolution: .init(width: 1920, height: 1080), audioTrackCount: 2, subtitleTrackCount: 0))
        #expect(detail.files.first?.technical.subtitleTrackCount == nil)
        try expectRequest(detail.continueRequest, url: main.url, startTime: 1200)
        try expectRequest(detail.playFromStartRequest, url: main.url, startTime: 0)
        try expectRequest(detail.files.first?.continueRequest, url: alternate.url, startTime: nil)
    }

    @Test func seriesUsesIdentityRangesSpecialsAndUnplayedRowsWithUnnumberedLast() throws {
        let rig = try HomeLibraryRig(label: "series-detail")
        defer { rig.finish() }
        let special = try rig.insert("Holiday.mkv", daysAgo: 4, watched: true)
        let first = try rig.insert("Pilot.mkv", daysAgo: 3, watched: true)
        let span = try rig.insert("Double bill.mkv", daysAgo: 2, duration: 1500, position: 600)
        let latest = try rig.insert("Changing tides.mkv", daysAgo: 1, duration: 1500, position: 400)
        let unplayed = try rig.insert("High water.mkv", daysAgo: 4, duration: 1500)
        let unknown = try rig.insert("Behind the quay.mkv", daysAgo: 5)
        let absolute = try rig.insert("Absolute cut.mkv", daysAgo: 6)
        let store = try #require(rig.library.artworkStore)
        let identities: [(id: Int64, kind: MediaTitleKind, season: Int?, episode: Int?, end: Int?)] = [
            (latest.id, .episode, 2, 2, nil), (unplayed.id, .episode, 2, 1, nil),
            (span.id, .episode, 1, 2, 3), (first.id, .episode, 1, 1, nil),
            (special.id, .special, nil, 1, nil), (unknown.id, .episode, nil, nil, nil),
            (absolute.id, .episode, nil, 13, nil)
        ]
        for entry in identities {
            var parsed = ParsedMediaTitle()
            parsed.title = "Dockside"
            parsed.year = 2018
            parsed.kind = entry.kind
            parsed.season = entry.season
            parsed.episode = entry.episode
            parsed.episodeEnd = entry.end
            try store.saveIdentity(.init(mediaID: entry.id, parsed: parsed, source: .nfo, identifiedAt: HomeFixtures.epoch))
        }
        let db = try #require(rig.library.database)
        try db.run("UPDATE media SET last_played = NULL, play_count = 0 WHERE id = ?", [.integer(unplayed.id)])
        let wall = HomeFixtures.builder.build(rows: HomeLibraryReader(databaseURL: rig.library.databaseURL).rows())
        let title = try #require(wall.allTitles.first)
        #expect(!title.mediaIDs.contains(unplayed.id))
        #expect(title.resumeItem.id == latest.id)

        let detail = reader(rig).read(title: title, posterFile: nil)
        #expect(detail.displayTitle == "Dockside")
        #expect(detail.year == 2018)
        #expect(detail.kind == .series)
        #expect(detail.seasons.map(\.id) == [.specials, .numbered(1), .numbered(2), .unnumbered])
        #expect(detail.seasons.map(\.seasonNumber) == [0, 1, 2, nil])
        #expect(detail.seasons.map { $0.episodes.map(\.id) } == [[special.id], [first.id, span.id], [unplayed.id, latest.id], [absolute.id, unknown.id]])
        let file = try #require(detail.nextUp)
        #expect(file.id == span.id)
        #expect(file.episode == 2 && file.episodeEnd == 3)
        #expect(file.progressFraction == 0.4)
        // The wall resumes the most recently played resumable file; the page's Continue agrees with it.
        let resumed = try #require(detail.playbackFile)
        #expect(resumed.id == latest.id)
        #expect(detail.backdropFile == nil && detail.backdropSource == latest.url)
        try expectRequest(detail.continueRequest, url: latest.url, startTime: 400)
        try expectRequest(detail.playFromStartRequest, url: latest.url, startTime: 0)
        try expectRequest(detail.seasons[2].episodes.first?.playFromStartRequest, url: unplayed.url, startTime: 0)
    }

    @Test func continueFollowsTheWallResumeItemAndAnUnwatchedSpecialIsNotNextUp() throws {
        let rig = try HomeLibraryRig(label: "special-detail")
        defer { rig.finish() }
        let special = try rig.insert("Holiday.mkv", daysAgo: 5, duration: 1500)
        let episode = try rig.insert("Pilot.mkv", daysAgo: 3, watched: true)
        let next = try rig.insert("Second.mkv", daysAgo: 4, duration: 1500)
        let resumed = try rig.insert("Third.mkv", daysAgo: 1, duration: 1500, position: 500)
        let store = try #require(rig.library.artworkStore)
        let identities: [(id: Int64, kind: MediaTitleKind, season: Int?, episode: Int?)] = [
            (special.id, .special, nil, 1), (episode.id, .episode, 1, 1), (next.id, .episode, 1, 2), (resumed.id, .episode, 1, 3)
        ]
        for entry in identities {
            var parsed = ParsedMediaTitle()
            parsed.title = "Dockside"
            parsed.kind = entry.kind
            parsed.season = entry.season
            parsed.episode = entry.episode
            try store.saveIdentity(.init(mediaID: entry.id, parsed: parsed, source: .nfo, identifiedAt: HomeFixtures.epoch))
        }
        let db = try #require(rig.library.database)
        try db.run("UPDATE media SET last_played = NULL, play_count = 0 WHERE id IN (?, ?)", [.integer(special.id), .integer(next.id)])
        let wall = HomeFixtures.builder.build(rows: HomeLibraryReader(databaseURL: rig.library.databaseURL).rows())
        let title = try #require(wall.allTitles.first)
        #expect(title.resumeItem.id == resumed.id)

        let detail = reader(rig).read(title: title, posterFile: nil)
        #expect(detail.seasons.first?.id == .specials)
        // Specials are listed first but the next unwatched numbered episode wins next-up over the unwatched special.
        #expect(detail.nextUp?.id == next.id)
        #expect(detail.playbackFile?.id == resumed.id)
        try expectRequest(detail.continueRequest, url: resumed.url, startTime: 500)

        // With the resumable file finished, Continue falls to next-up, still not the special.
        rig.library.markWatched(url: resumed.url)
        let afterResume = reader(rig).read(title: title, posterFile: nil)
        #expect(afterResume.nextUp?.id == next.id)
        #expect(afterResume.playbackFile?.id == next.id)

        // Only when nothing numbered is unwatched does the special become next-up.
        rig.library.markWatched(url: next.url)
        let onlySpecial = reader(rig).read(title: title, posterFile: nil)
        #expect(onlySpecial.nextUp?.id == special.id)
    }

    @Test func nextUpTracksWatchedStateAndFallsBackToTheWallSelection() throws {
        let rig = try HomeLibraryRig(label: "next-detail")
        defer { rig.finish() }
        let earliest = try rig.insert("Dockside S01E01.mkv", daysAgo: 2)
        let latest = try rig.insert("Dockside S02E01.mkv", daysAgo: 1)
        let wall = HomeFixtures.builder.build(rows: HomeLibraryReader(databaseURL: rig.library.databaseURL).rows())
        let title = try #require(wall.allTitles.first)
        let detailReader = reader(rig)
        #expect(detailReader.read(title: title, posterFile: nil).nextUp?.id == earliest.id)

        rig.library.markWatched(url: earliest.url)
        #expect(detailReader.read(title: title, posterFile: nil).nextUp?.id == latest.id)

        rig.library.markWatched(url: latest.url)
        let finished = detailReader.read(title: title, posterFile: nil)
        #expect(finished.nextUp == nil)
        #expect(finished.files.allSatisfy { $0.watched && $0.progressFraction == 1 })
        #expect(finished.playbackFile?.id == latest.id)
        try expectRequest(finished.playFromStartRequest, url: latest.url, startTime: 0)
    }

    @Test func scannedFolderFilesUseLocalNamesWithoutIncludingAnotherTitle() throws {
        let rig = try HomeLibraryRig(label: "folder-detail")
        defer { rig.finish() }
        let folder = rig.root.appendingPathComponent("Media", isDirectory: true)
        let played = try rig.insert("Lanterns S01E01.mkv", daysAgo: 1, folder: folder.path)
        let unplayed = try rig.insert("Lanterns S02E01.mkv", daysAgo: 2, folder: folder.path)
        let unrelated = try rig.insert("Beacon S02E01.mkv", daysAgo: 2, folder: folder.path)
        let db = try #require(rig.library.database)
        try db.run("INSERT INTO folders (id, path) VALUES (1, ?)", [.text(folder.path)])
        try db.run("UPDATE media SET folder_id = 1")
        try db.run("UPDATE media SET last_played = NULL, play_count = 0 WHERE id IN (?, ?)", [.integer(unplayed.id), .integer(unrelated.id)])
        let wall = HomeFixtures.builder.build(rows: HomeLibraryReader(databaseURL: rig.library.databaseURL).rows())
        let title = try #require(wall.allTitles.first)
        #expect(title.mediaIDs == [played.id])
        let detail = reader(rig).read(title: title, posterFile: nil)
        #expect(detail.files.map(\.id) == [played.id, unplayed.id])
        #expect(detail.seasons.map(\.id) == [.numbered(1), .numbered(2)])
    }

    @Test func progressHandlesWatchedUnknownAndInvalidPositions() {
        let url = HomeFixtures.url("Synthetic.mkv")
        let cases: [(duration: Double, position: Double, watched: Bool, progress: Double, resumable: Bool)] = [
            (100, 25, false, 0.25, true),
            (100, 5, false, 0.05, false),
            (100, 92, false, 0.92, false),
            (100, 150, false, 1, false),
            (100, -2, false, 0, false),
            (100, .nan, false, 0, false),
            (0, 25, false, 0, true),
            (.infinity, 25, false, 0, true),
            (100, 0, true, 1, false),
            (100, 25, true, 0.25, true)
        ]
        for test in cases {
            let file = TitleDetailFile(id: 1, url: url, title: "Synthetic", duration: test.duration,
                                       resumePosition: test.position, watched: test.watched)
            let comment = Comment(rawValue: "duration \(test.duration), position \(test.position), watched \(test.watched)")
            #expect(file.progressFraction.isFinite && (0...1).contains(file.progressFraction), comment)
            #expect(file.progressFraction == test.progress, comment)
            #expect(file.isResumable == test.resumable, comment)
        }
    }

    @Test func olderVersionThreeLibraryGainsOptionalCountsWithoutChangingMediaRows() throws {
        let folder = try ArtworkTestSupport.scratchFolder("technical-migration")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("library.sqlite")
        let old = try SQLiteDatabase(path: url.path)
        try old.execute(MediaLibrary.baseSchema)
        try old.execute(MediaLibrary.v2Schema)
        try old.execute(ArtworkSchema.statements)
        old.userVersion = 3
        try old.run("INSERT INTO media (id, path, title, last_played) VALUES (1, '/fixture/Estuary.mkv', 'Estuary', 1800000000)")
        let original = try old.query("SELECT * FROM media")
        #expect(!old.tableExists("media_track_counts"))
        old.close()

        let library = MediaLibrary(databaseURL: url)
        let db = try #require(library.database)
        #expect(library.lastError == nil)
        #expect(db.userVersion == 3)
        #expect(db.tableExists("media_track_counts"))
        #expect(try db.query("SELECT * FROM media") == original)
        let title = HomeFixtures.title("Estuary.mkv")
        let reader = TitleDetailLocalReader(databaseURL: url, fileExists: { _ in true })
        #expect(reader.read(title: title, posterFile: nil).playbackFile?.technical.audioTrackCount == nil)
        try db.run("INSERT INTO media_track_counts VALUES (1, 0, NULL)")
        library.close()

        let reopened = MediaLibrary(databaseURL: url)
        defer { reopened.close() }
        #expect(reopened.lastError == nil)
        #expect(reader.read(title: title, posterFile: nil).playbackFile?.technical.audioTrackCount == 0)
        #expect(reader.read(title: title, posterFile: nil).playbackFile?.technical.subtitleTrackCount == nil)
        #expect(try reopened.database?.query("SELECT * FROM media") == original)
    }

    @Test func anUnavailableLibraryLeavesTheLocalWallFactsUsableForOtherTitles() throws {
        let folder = try ArtworkTestSupport.scratchFolder("missing-detail")
        defer { try? FileManager.default.removeItem(at: folder) }
        let missing = folder.appendingPathComponent("missing.sqlite")
        let title = HomeFixtures.title("IMG_1234.MOV", position: 18, duration: 60)
        let detail = TitleDetailLocalReader(databaseURL: missing, fileExists: { _ in true }).read(title: title, posterFile: nil)
        #expect(detail.kind == .other)
        #expect(detail.displayTitle == title.displayTitle)
        #expect(detail.playbackFile?.progressFraction == 0.3)
        #expect(detail.backdropSource == title.resumeItem.url)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
        try expectRequest(detail.continueRequest, url: title.resumeItem.url, startTime: 18)
    }

    @Test func readerHealsStaleNameIdentityAndRespectsLockedAndNFOIdentities() throws {
        let rig = try HomeLibraryRig(label: "reader-heal")
        defer { rig.finish() }
        let folder = rig.root.appendingPathComponent("动漫/（2007）晴空物语").path
        let ep1 = try rig.insert("【S01】【01】【起跑的少女】【HEVC 3840×2160 FLAC】.mkv", daysAgo: 2, duration: 1440, watched: true, folder: folder)
        let ep2 = try rig.insert("【S01】【02】【努力的结果】【HEVC 3840×2160 FLAC】.mkv", daysAgo: 1, duration: 1440, position: 400, folder: folder)
        let store = try #require(rig.library.artworkStore)
        var stale1 = ParsedMediaTitle(); stale1.title = "起跑的少女"; stale1.kind = .movie
        try store.saveIdentity(.init(mediaID: ep1.id, parsed: stale1, source: .name, identifiedAt: HomeFixtures.epoch))
        var stale2 = ParsedMediaTitle(); stale2.title = "努力的结果"; stale2.kind = .movie
        var stale2Record = MediaIdentityRecord(mediaID: ep2.id, parsed: stale2, source: .name, identifiedAt: HomeFixtures.epoch)
        stale2Record.seriesKey = "network-\(ep2.id)"
        try store.saveIdentity(stale2Record)

        let wall = HomeFixtures.builder.build(rows: HomeLibraryReader(databaseURL: rig.library.databaseURL).rows())
        let title = try #require(wall.allTitles.first)
        #expect(title.key == "晴空物语|2007")
        let detail = reader(rig).read(title: title, posterFile: nil)
        #expect(detail.kind == .series)
        #expect(detail.files.map(\.episode) == [1, 2])
        #expect(detail.files.map(\.season) == [1, 1])

        // Locking ep1's stale key keeps ep1 on its locked key instead of moving it.
        try store.lockMatch(key: "起跑的少女", provider: "tmdb", providerID: "99")
        let lockedWall = HomeFixtures.builder.build(rows: HomeLibraryReader(databaseURL: rig.library.databaseURL).rows())
        #expect(lockedWall.allTitles.count == 2)
        let lockedTitle = try #require(lockedWall.allTitles.first { $0.key == "起跑的少女" })
        let lockedDetail = reader(rig).read(title: lockedTitle, posterFile: nil)
        #expect(lockedDetail.kind == .film && lockedDetail.files.map(\.id) == [ep1.id])
    }

    @Test func episodeCopiesMergePrimarySelectionMergedStateAndNonMergeGuards() throws {
        let t1 = Date(timeIntervalSince1970: 1_800_000_000)
        let t2 = t1.addingTimeInterval(3_600)
        let t3 = t2.addingTimeInterval(3_600)
        let localURL = URL(fileURLWithPath: "/Volumes/Archive/Show/Starlight S01E01.mkv")
        let localOlderURL = URL(fileURLWithPath: "/Volumes/Backup/Show/Starlight S01E01.mkv")
        let driveURL = try #require(URL(string: "http://127.0.0.1:18688/Show/Starlight%20S01E01.mkv"))
        let rangeURL = URL(fileURLWithPath: "/Volumes/Archive/Show/Starlight S01E01-E02.mkv")
        let unnumberedA = URL(fileURLWithPath: "/Volumes/Archive/Show/Starlight Making Of A.mkv")
        let unnumberedB = URL(fileURLWithPath: "/Volumes/Archive/Show/Starlight Making Of B.mkv")

        let localFacts = TitleDetailTechnicalFacts(container: "mkv", videoCodec: "hevc", audioCodec: "flac",
                                                   resolution: .init(width: 3840, height: 2160), audioTrackCount: 2, subtitleTrackCount: 1)
        let driveFacts = TitleDetailTechnicalFacts(container: "mp4", videoCodec: "h264", audioCodec: "aac",
                                                   resolution: .init(width: 1920, height: 1080), audioTrackCount: 1, subtitleTrackCount: 0)

        // 1. Local present wins over drive; merged state takes watched/resume/lastPlayed appropriately; technical facts from primary.
        let localPresent = TitleDetailFile(id: 1, url: localURL, title: "Local Ep1", season: 1, episode: 1,
                                           duration: 1440, resumePosition: 0, watched: false, lastPlayed: nil, technical: localFacts)
        let driveResumed = TitleDetailFile(id: 2, url: driveURL, title: "Drive Ep1", season: 1, episode: 1,
                                           duration: 1440, resumePosition: 600, watched: false, lastPlayed: t2, technical: driveFacts)
        let presentDetail = TitleDetailLocal(titleKey: "starlight", displayTitle: "Starlight", kind: .series,
                                             files: [driveResumed, localPresent], preferredFileID: 2,
                                             fileExists: { $0 == localURL })
        #expect(presentDetail.files.count == 1)
        let merged = try #require(presentDetail.files.first)
        #expect(merged.id == 1 && merged.url == localURL, "existing local file becomes primary over drive")
        #expect(merged.alternateSources.map(\.url) == [driveURL])
        #expect(merged.allURLs == [localURL, driveURL])
        #expect(merged.resumePosition == 600 && merged.lastPlayed == t2, "resume and lastPlayed from most recently played copy")
        #expect(merged.technical == localFacts, "badges use primary copy technical facts")
        #expect(presentDetail.playbackFile?.id == 1, "preferredFileID of alternate still maps to the merged episode")

        // 2. When local file is missing, drive copy becomes primary.
        let missingDetail = TitleDetailLocal(titleKey: "starlight", displayTitle: "Starlight", kind: .series,
                                             files: [localPresent, driveResumed],
                                             fileExists: { _ in false })
        #expect(missingDetail.files.count == 1)
        #expect(missingDetail.files[0].id == 2 && missingDetail.files[0].url == driveURL)
        #expect(missingDetail.files[0].alternateSources.map(\.url) == [localURL])
        #expect(missingDetail.files[0].technical == driveFacts)

        // 3. Within the same kind (two existing local files), most recently played wins primary.
        let localOld = TitleDetailFile(id: 10, url: localOlderURL, title: "Old Local", season: 1, episode: 1,
                                       duration: 1440, watched: true, lastPlayed: t1)
        let localNew = TitleDetailFile(id: 11, url: localURL, title: "New Local", season: 1, episode: 1,
                                       duration: 1440, watched: false, lastPlayed: t3)
        let sameKind = TitleDetailLocal(titleKey: "starlight", displayTitle: "Starlight", kind: .series,
                                        files: [localOld, localNew], fileExists: { _ in true })
        #expect(sameKind.files.count == 1 && sameKind.files[0].id == 11)
        #expect(sameKind.files[0].watched, "watched if any copy is watched and newer copy is not part-way through")

        // 4. Watched overridden when a more recently played copy is part-way through.
        let watchedOld = TitleDetailFile(id: 20, url: localURL, title: "Local Ep1", season: 1, episode: 1,
                                         duration: 1440, resumePosition: 0, watched: true, lastPlayed: t1)
        let partialNew = TitleDetailFile(id: 21, url: driveURL, title: "Drive Ep1", season: 1, episode: 1,
                                         duration: 1440, resumePosition: 500, watched: false, lastPlayed: t2)
        let overridden = TitleDetailLocal(titleKey: "starlight", displayTitle: "Starlight", kind: .series,
                                          files: [watchedOld, partialNew], fileExists: { _ in true })
        #expect(!overridden.files[0].watched, "more recent partial playback overrides older watched copy")
        #expect(overridden.files[0].resumePosition == 500 && overridden.files[0].lastPlayed == t2)

        // 5. Two-episode range is NOT merged with single episode; unnumbered files are NOT merged; films are NOT merged.
        let rangeFile = TitleDetailFile(id: 30, url: rangeURL, title: "Ep1-2", season: 1, episode: 1, episodeEnd: 2)
        let extraA = TitleDetailFile(id: 31, url: unnumberedA, title: "Extra A", season: 1, episode: nil)
        let extraB = TitleDetailFile(id: 32, url: unnumberedB, title: "Extra B", season: 1, episode: nil)
        let guarded = TitleDetailLocal(titleKey: "starlight", displayTitle: "Starlight", kind: .series,
                                       files: [localPresent, driveResumed, rangeFile, extraA, extraB],
                                       fileExists: { _ in true })
        #expect(guarded.files.count == 4, "Ep1 merged, E01-E02 separate, two unnumbered separate")
        #expect(guarded.files.map(\.episode) == [1, 1, nil, nil])
        #expect(guarded.files[0].episodeEnd == nil && guarded.files[1].episodeEnd == 2)

        let filmMergedCheck = TitleDetailLocal(titleKey: "film", displayTitle: "Film", kind: .film,
                                               files: [localPresent, driveResumed], fileExists: { _ in true })
        #expect(filmMergedCheck.files.count == 2, "films are never merged")
    }

    @Test func mergedRowMarkWatchedAndRemoveFromRecentApplyToEveryCopyInDatabase() async throws {
        let rig = try HomeLibraryRig(label: "merged-actions")
        defer { rig.finish() }
        let dir = rig.root.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ep1Name = "Starlight S01E01.mkv"
        let ep2Name = "Starlight S01E02.mkv"
        let localEp1URL = dir.appendingPathComponent(ep1Name)
        let localEp2URL = dir.appendingPathComponent(ep2Name)
        try Data([0x00]).write(to: localEp1URL)
        try Data([0x00]).write(to: localEp2URL)

        let localEp1 = try rig.insert(ep1Name, daysAgo: 2, duration: 1440, position: 300, folder: dir.path)
        _ = try rig.insert(ep2Name, daysAgo: 3, duration: 1440, watched: true, folder: dir.path)

        let base = try #require(URL(string: "http://127.0.0.1:18689/"))
        let driveEp1URL = try #require(URL(string: "http://127.0.0.1:18689/Show/Starlight%20S01E01.mkv"))
        struct ActionFakeDrives: RemoteDriveResolving {
            let base: URL
            func owns(_ url: URL) -> Bool { WebDAVClient.isInside(url, base: base) }
            func driveID(of url: URL) -> String? { owns(url) ? "action-drive" : nil }
            func displayName(of url: URL) -> String? { owns(url) ? "测试云盘" : nil }
            func resolve(_ source: MediaSource) async throws -> MediaSource { source }
        }
        let drives = ActionFakeDrives(base: base)

        let db = try #require(rig.library.database)
        let playedAt = HomeFixtures.epoch.addingTimeInterval(-3_600).timeIntervalSince1970
        try db.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, play_count, duration, resume_position, watched)
            VALUES (?, 'Starlight S01E01', 'url', 'mkv', 1, ?, ?, 1, 1440, 600, 0)
            """, [.text(driveEp1URL.absoluteString), .real(playedAt), .real(playedAt)])
        let driveEp1ID = try #require(rig.library.item(for: driveEp1URL)?.id)

        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        let home = FlayerHomeService(
            library: rig.library, preferences: prefs, online: nil,
            builder: HomeModelBuilder(fileExists: { FileManager.default.fileExists(atPath: $0.path) }, acceptsRemote: { drives.owns($0) }),
            discoverer: TitleDetailFolderDiscoverer(drives: drives, acceptsRemote: { drives.owns($0) }),
            isPassive: true
        )
        await home.model.refreshAndWait()
        let title = try #require(home.model.model.allTitles.first)
        let model = TitleDetailModel(title: title, home: home)
        await model.run()
        #expect(model.local.files.count == 2)
        let mergedEp1 = try #require(model.local.files.first { $0.episode == 1 })
        #expect(mergedEp1.id == localEp1.id)
        #expect(mergedEp1.alternateSources.map(\.id) == [driveEp1ID])

        // Mark watched reaches BOTH rows in SQLite.
        let marked = await model.markWatchedAndReload(fileID: mergedEp1.id, watched: true, drives: drives)
        #expect(!marked.historyOff)
        #expect(rig.library.item(id: localEp1.id)?.watched == true)
        #expect(rig.library.item(id: driveEp1ID)?.watched == true)

        // Mark unwatched reaches BOTH rows in SQLite.
        _ = await model.markWatchedAndReload(fileID: mergedEp1.id, watched: false, drives: drives)
        #expect(rig.library.item(id: localEp1.id)?.watched == false)
        #expect(rig.library.item(id: driveEp1ID)?.watched == false)

        // Remove from recent clears BOTH rows in SQLite.
        await model.removeFromRecentAndReload(fileID: mergedEp1.id)
        #expect(rig.library.item(id: localEp1.id)?.lastPlayed == nil)
        #expect(rig.library.item(id: localEp1.id)?.playCount == 0)
        #expect(rig.library.item(id: driveEp1ID)?.lastPlayed == nil)
        #expect(rig.library.item(id: driveEp1ID)?.playCount == 0)
    }

    @Test func mergedRowContinueRequestAndPlayAlternateRespectCopyResumePositions() async throws {
        let t1 = Date(timeIntervalSince1970: 1_800_000_000)
        let t2 = t1.addingTimeInterval(3_600)
        let localURL = URL(fileURLWithPath: "/Volumes/Archive/Show/Starlight S01E01.mkv")
        let driveURL = try #require(URL(string: "http://127.0.0.1:18696/Show/Starlight%20S01E01.mkv"))

        // 1. Merged row shown as watched (drive watched at t2, local has stale resume 600 at t1) sends explicit startTime == 0.
        let staleLocal = TitleDetailFile(id: 1, url: localURL, title: "Local", season: 1, episode: 1,
                                         duration: 1440, resumePosition: 600, watched: false, lastPlayed: t1)
        let watchedDrive = TitleDetailFile(id: 2, url: driveURL, title: "Drive", season: 1, episode: 1,
                                           duration: 1440, resumePosition: 0, watched: true, lastPlayed: t2)
        let watchedMerged = TitleDetailLocal(titleKey: "starlight", displayTitle: "Starlight", kind: .series,
                                             files: [staleLocal, watchedDrive], fileExists: { $0 == localURL })
        try expectRequest(watchedMerged.files[0].continueRequest, url: localURL, startTime: 0)

        // 2. Resumable merged row where alternate (drive) is most recent and durations match within 2s -> uses merged position (600).
        let localSameDur = TitleDetailFile(id: 1, url: localURL, title: "Local", season: 1, episode: 1,
                                           duration: 1441.5, resumePosition: 120, watched: false, lastPlayed: t1)
        let driveRecent = TitleDetailFile(id: 2, url: driveURL, title: "Drive", season: 1, episode: 1,
                                          duration: 1440, resumePosition: 600, watched: false, lastPlayed: t2)
        let sameDurMerged = TitleDetailLocal(titleKey: "starlight", displayTitle: "Starlight", kind: .series,
                                             files: [localSameDur, driveRecent], fileExists: { $0 == localURL })
        try expectRequest(sameDurMerged.files[0].continueRequest, url: localURL, startTime: 600)

        // 3. Resumable merged row where durations differ by > 2s -> falls back to playing copy's own resume position (120, or 0 if unplayed).
        let localDiffDur = TitleDetailFile(id: 1, url: localURL, title: "Local", season: 1, episode: 1,
                                           duration: 1450, resumePosition: 120, watched: false, lastPlayed: t1)
        let diffDurMerged = TitleDetailLocal(titleKey: "starlight", displayTitle: "Starlight", kind: .series,
                                             files: [localDiffDur, driveRecent], fileExists: { $0 == localURL })
        try expectRequest(diffDurMerged.files[0].continueRequest, url: localURL, startTime: 120)

        let localUnplayedDiffDur = TitleDetailFile(id: 1, url: localURL, title: "Local", season: 1, episode: 1,
                                                   duration: 1450, resumePosition: 0, watched: false, lastPlayed: nil)
        let unplayedDiffMerged = TitleDetailLocal(titleKey: "starlight", displayTitle: "Starlight", kind: .series,
                                                  files: [localUnplayedDiffDur, driveRecent], fileExists: { $0 == localURL })
        try expectRequest(unplayedDiffMerged.files[0].continueRequest, url: localURL, startTime: 0)

        // 4. playAlternate uses the alternate copy's own resume position (never the primary copy's resume position).
        let rig = try HomeLibraryRig(label: "play-alternate-resume")
        defer { rig.finish() }
        let defaults = TemporaryDefaults.make()
        let playlist = PlaylistStore(fileURL: rig.root.appendingPathComponent("playlist.json"), defaults: defaults, persistHistory: false)
        let controller = PlaybackCoordinator(
            configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false, playbackRangeStorageURL: nil),
            playlist: playlist, library: rig.library, commandDefaults: defaults
        )
        let session = FlayerSession(controller: controller)
        var opened: [FlayerOpenRequest] = []
        session.home.opener = { opened.append($0) }

        let localRecent = TitleDetailFile(id: 1, url: localURL, title: "Local", season: 1, episode: 1,
                                          duration: 1440, resumePosition: 900, watched: false, lastPlayed: t2)
        let driveOwnResume = TitleDetailFile(id: 2, url: driveURL, title: "Drive", season: 1, episode: 1,
                                             duration: 1440, resumePosition: 350, watched: false, lastPlayed: t1)
        let mergedForAlt = TitleDetailLocal(titleKey: "starlight", displayTitle: "Starlight", kind: .series,
                                            files: [localRecent, driveOwnResume], fileExists: { $0 == localURL })
        let title = HomeFixtures.title("Starlight S01E01.mkv")
        let model = TitleDetailModel(title: title, home: session.home, fixture: TitleDetailFixture(local: mergedForAlt))
        model.playAlternate(url: driveURL, fileID: mergedForAlt.files[0].id, session: session)
        try expectRequest(opened.last, url: driveURL, startTime: 350)

        let driveWatchedAlt = TitleDetailFile(id: 2, url: driveURL, title: "Drive", season: 1, episode: 1,
                                              duration: 1440, resumePosition: 0, watched: true, lastPlayed: t1)
        let mergedWatchedAlt = TitleDetailLocal(titleKey: "starlight", displayTitle: "Starlight", kind: .series,
                                                files: [localRecent, driveWatchedAlt], fileExists: { $0 == localURL })
        let model2 = TitleDetailModel(title: title, home: session.home, fixture: TitleDetailFixture(local: mergedWatchedAlt))
        model2.playAlternate(url: driveURL, fileID: mergedWatchedAlt.files[0].id, session: session)
        try expectRequest(opened.last, url: driveURL, startTime: 0)
        await controller.shutdown()
    }

    @Test func actionsOnEntryWithDiscoveredInMemoryCopyReachBothCopies() async throws {
        let rig = try HomeLibraryRig(label: "discovered-copy-actions")
        defer { rig.finish() }
        let dir = rig.root.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ep1Name = "Starlight S01E01.mkv"
        let ep2Name = "Starlight S01E02.mkv"
        let localEp1URL = dir.appendingPathComponent(ep1Name)
        let localEp2URL = dir.appendingPathComponent(ep2Name)
        try Data([0x00]).write(to: localEp1URL)
        try Data([0x00]).write(to: localEp2URL)

        // Only local ep1 is in the database; ep2 on disk AND drive ep1 have NO database rows yet.
        let localEp1 = try rig.insert(ep1Name, daysAgo: 1, duration: 1440, position: 300, folder: dir.path)
        let base = try #require(URL(string: "http://127.0.0.1:18697/"))
        let driveEp1URL = try #require(URL(string: "http://127.0.0.1:18697/Show/Starlight%20S01E01.mkv"))
        let driveEp2URL = try #require(URL(string: "http://127.0.0.1:18697/Show/Starlight%20S01E02.mkv"))

        final class DiscoveredActionDrive: RemoteDriveProvider, @unchecked Sendable {
            let id = "disc-drive"
            let displayName = "云盘"
            let baseURL: URL
            let entries: [NetworkShareEntry]
            init(baseURL: URL, entries: [NetworkShareEntry]) {
                self.baseURL = WebDAVClient.directoryURL(baseURL)
                self.entries = entries
            }
            var rootFolder: RemoteDriveFolder { RemoteDriveFolder(url: baseURL) }
            func ownership(of url: URL) -> Int? { WebDAVClient.isInside(url, base: baseURL) ? 1 : nil }
            func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] { entries }
            func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]? { entries }
            func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { stableSource(for: entry) }
            func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw URLError(.resourceUnavailable) }
        }
        let drive = DiscoveredActionDrive(baseURL: base, entries: [
            NetworkShareEntry(url: driveEp1URL, name: ep1Name, kind: .media, size: nil, modified: nil),
            NetworkShareEntry(url: driveEp2URL, name: ep2Name, kind: .media, size: nil, modified: nil),
        ])
        let registry = RemoteDriveRegistry()
        registry.setProviders([drive], for: RemoteDriveGroup("disc-action-test"))

        // Also seed a drive ep2 in DB? No — keep drive ep1 discovered by injecting a local+drive discoverer
        // via a second played episode on the drive so both parent folders are discovered, while drive ep1 has NO DB row!
        let db = try #require(rig.library.database)
        let playedAt = HomeFixtures.epoch.addingTimeInterval(-7_200).timeIntervalSince1970
        let driveEp3URL = try #require(URL(string: "http://127.0.0.1:18697/Show/Starlight%20S01E03.mkv"))
        try db.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, play_count, duration)
            VALUES (?, 'Starlight S01E03', 'url', 'mkv', 1, ?, ?, 1, 1440)
            """, [.text(driveEp3URL.absoluteString), .real(playedAt), .real(playedAt)])

        #expect(rig.library.item(for: driveEp1URL) == nil, "drive ep1 has no DB row before actions")
        #expect(rig.library.item(for: localEp2URL) == nil, "local ep2 has no DB row before actions")

        let discoverer = TitleDetailFolderDiscoverer(
            drives: registry,
            acceptsRemote: { registry.owns($0) },
            readWatchStates: { [library = rig.library] paths in await library.watchStates(for: paths) },
            cacheLifetime: 0
        )
        let prefs = FlayerPreferencesStore(fileURL: rig.root.appendingPathComponent("prefs.json"))
        let home = FlayerHomeService(
            library: rig.library, preferences: prefs, online: nil,
            builder: HomeModelBuilder(fileExists: { FileManager.default.fileExists(atPath: $0.path) }, acceptsRemote: { registry.owns($0) }),
            discoverer: discoverer, drives: registry, isPassive: false
        )
        await home.model.refreshAndWait()
        let title = try #require(home.model.model.allTitles.first)
        let model = TitleDetailModel(title: title, home: home)
        await model.run()

        // Ep1 merged: primary local (id > 0) + discovered drive alternate (id < 0, no DB row).
        let ep1 = try #require(model.local.files.first { $0.episode == 1 })
        #expect(ep1.id == localEp1.id)
        #expect(ep1.alternateSources.count == 1 && ep1.alternateSources[0].id < 0 && ep1.alternateSources[0].url == driveEp1URL)

        // Mark watched reaches BOTH local ep1 and the previously-discovered drive ep1 (inserting its DB row).
        _ = await model.markWatchedAndReload(fileID: ep1.id, watched: true, drives: registry)
        await model.localReloadTask?.value
        #expect(rig.library.item(id: localEp1.id)?.watched == true)
        let createdDriveEp1 = try #require(rig.library.item(for: driveEp1URL))
        #expect(createdDriveEp1.watched == true)

        // Mark unwatched clears watched on BOTH rows.
        _ = await model.markWatchedAndReload(fileID: ep1.id, watched: false, drives: registry)
        await model.localReloadTask?.value
        #expect(rig.library.item(id: localEp1.id)?.watched == false)
        #expect(rig.library.item(for: driveEp1URL)?.watched == false)

        // Remove from recent clears BOTH rows (including the discovered copy whose ID was ephemeral on the row).
        await model.removeFromRecentAndReload(fileID: ep1.id)
        await model.localReloadTask?.value
        #expect(rig.library.item(id: localEp1.id)?.lastPlayed == nil && rig.library.item(id: localEp1.id)?.playCount == 0)
        #expect(rig.library.item(for: driveEp1URL)?.lastPlayed == nil && rig.library.item(for: driveEp1URL)?.watched == false)

        // Purely discovered ep2 (local id < 0 + drive alternate id < 0, neither in DB) also works end-to-end.
        let ep2 = try #require(model.local.files.first { $0.episode == 2 })
        #expect(ep2.id < 0 && ep2.alternateSources.first?.id ?? 0 < 0)
        _ = await model.markWatchedAndReload(fileID: ep2.id, watched: true, drives: registry)
        await model.localReloadTask?.value
        #expect(rig.library.item(for: localEp2URL)?.watched == true)
        #expect(rig.library.item(for: driveEp2URL)?.watched == true)
        _ = await model.markWatchedAndReload(fileID: ep2.id, watched: false, drives: registry)
        await model.localReloadTask?.value
        #expect(rig.library.item(for: localEp2URL)?.watched == false)
        #expect(rig.library.item(for: driveEp2URL)?.watched == false)
        await model.removeFromRecentAndReload(fileID: ep2.id)
        await model.localReloadTask?.value
        #expect(rig.library.item(for: localEp2URL)?.watched == false && rig.library.item(for: driveEp2URL)?.watched == false)
    }

    @Test func specialsGroupNumericFractionalSortSeasonOneIsolationAndNextUpGuard() throws {
        var files: [TitleDetailFile] = (1...25).map { ep in
            TitleDetailFile(
                id: Int64(ep),
                url: URL(fileURLWithPath: String(format: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【%02d】【章%02d】【HEVC】.mkv", ep, ep)),
                title: "Ep \(ep)", season: 1, episode: ep, watched: ep == 1
            )
        }
        let s00e01 = TitleDetailFile(id: 100, url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/Specials/01.mkv"),
                                     title: "01", season: 0, episode: 1, isSpecial: true)
        let f175 = TitleDetailFile(id: 101, url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【17.5】【面具 の 真相】【HEVC】.mkv"),
                                   title: "17.5", season: 0, episode: nil, episodeTitle: "面具 の 真相", isSpecial: true, fractionalEpisode: "17.5")
        let f875 = TitleDetailFile(id: 102, url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【8.75】【泳池】【HEVC】.mkv"),
                                   title: "8.75", season: 0, episode: nil, episodeTitle: "泳池", isSpecial: true, fractionalEpisode: "8.75")
        let f85 = TitleDetailFile(id: 103, url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【08.5】【面具 の 轨迹】【HEVC】.mkv"),
                                  title: "8.5", season: 0, episode: nil, episodeTitle: "面具 の 轨迹", isSpecial: true, fractionalEpisode: "8.5")
        let ovaEmpty = TitleDetailFile(id: 104, url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【OVA】【】【HEVC】.mkv"),
                                       title: "OVA empty", season: 0, episode: nil, isSpecial: true, specialTag: "OVA")
        let ovaTitled = TitleDetailFile(id: 105, url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【OVA】【星之梦境】【HEVC】星之梦境.mkv"),
                                        title: "OVA titled", season: 0, episode: nil, episodeTitle: "星之梦境", isSpecial: true, specialTag: "OVA")
        files.append(contentsOf: [ovaTitled, f175, ovaEmpty, f875, f85, s00e01])

        let local = TitleDetailLocal(titleKey: "星环战记|2006", displayTitle: "星环战记", year: 2006, kind: .series,
                                     files: files, fileExists: { _ in true })
        #expect(local.seasons.map(\.id) == [.specials, .numbered(1)])
        let s1 = try #require(local.seasons.first { $0.id == .numbered(1) })
        #expect(s1.episodes.map(\.episode) == Array(1...25))

        let specials = try #require(local.seasons.first { $0.id == .specials })
        #expect(specials.episodes.map(\.id).prefix(4) == [100, 103, 102, 101], "integer first, then numeric fractional 8.5 < 8.75 < 17.5")
        #expect(Set(specials.episodes.suffix(2).map(\.id)) == [104, 105], "unnumbered specials follow fractional entries")

        // Next-up never lands on a special while a regular episode is unwatched.
        #expect(local.nextUp?.id == 2 && local.nextUp?.season == 1 && local.nextUp?.episode == 2)
    }

    @Test func staleNameIdentityForFractionalRecapHealsEvenWhenPosterLockedWhileNfoStaysUntouched() async throws {
        let rig = try HomeLibraryRig(label: "heal-fractional-special")
        defer { rig.finish() }
        let artworkStore = try #require(rig.library.artworkStore)
        let folder = rig.root.appendingPathComponent("动漫/（2006）星环战记/S01", isDirectory: true).path

        let ep1 = try rig.insert("【S01】【01】【起点】【HEVC 3840×2160P FLAC】.mkv", daysAgo: 4, duration: 1_440, watched: true, folder: folder)
        let recapName = try rig.insert("【S01】【08.5】【面具 の 轨迹】【HEVC 3840×2160P FLAC】.mkv", daysAgo: 3, duration: 1_440, folder: folder)
        let recapNfo = try rig.insert("【S01】【17.5】【面具 の 真相】【HEVC 3840×2160P FLAC】.mkv", daysAgo: 2, duration: 1_440, folder: folder)

        // Seed stale `.name` identity for 08.5 (kind = episode, season = 1, episode = nil).
        var stale = ParsedMediaTitle(); stale.title = "星环战记"; stale.year = 2006; stale.season = 1; stale.episode = nil; stale.kind = .episode
        var nameRec = MediaIdentityRecord(mediaID: recapName.id, parsed: stale, source: .name)
        nameRec.seriesKey = "星环战记|2006"
        try artworkStore.saveIdentity(nameRec)

        // Seed `.nfo` identity for 17.5 (must NOT be overwritten).
        var nfoRec = MediaIdentityRecord(mediaID: recapNfo.id, parsed: stale, source: .nfo)
        nfoRec.seriesKey = "星环战记|2006"
        try artworkStore.saveIdentity(nfoRec)

        // Seed a poster-locked series with two stale `.name` recaps and an episode; only one recap will be passed
        // through ArtworkResolver later, yet both must agree in 特别篇 before and after resolution while keeping the lock.
        let lockedFolder = rig.root.appendingPathComponent("动漫/（2006）锁定剧集/S01", isDirectory: true).path
        let lockedEp1 = try rig.insert("【S01】【01】【开端】【HEVC】.mkv", daysAgo: 3, duration: 1_440, watched: true, folder: lockedFolder)
        let lockedRecap1 = try rig.insert("【S01】【08.5】【回顾上】【HEVC】.mkv", daysAgo: 1, duration: 1_440, position: 300, folder: lockedFolder)
        let lockedRecap2 = try rig.insert("【S01】【17.5】【回顾下】【HEVC】.mkv", daysAgo: 2, duration: 1_440, folder: lockedFolder)
        var lockedParsed = ParsedMediaTitle(); lockedParsed.title = "锁定剧集"; lockedParsed.year = 2006; lockedParsed.season = 1; lockedParsed.episode = nil; lockedParsed.kind = .episode
        for id in [lockedRecap1.id, lockedRecap2.id] {
            var lockedRec = MediaIdentityRecord(mediaID: id, parsed: lockedParsed, source: .name)
            lockedRec.seriesKey = "锁定剧集|2006"
            try artworkStore.saveIdentity(lockedRec)
        }
        try artworkStore.lockMatch(key: "锁定剧集|2006", provider: "tmdb", providerID: "999")

        // Before ArtworkResolver runs: unlocked .name heals, .nfo stays untouched, and locked .name heals while keeping its locked key.
        let rowsBefore = HomeLibraryReader(databaseURL: rig.library.databaseURL).rows()
        let wallBefore = HomeFixtures.builder.build(rows: rowsBefore)

        let seriesTitle = try #require(wallBefore.allTitles.first { $0.key == "星环战记|2006" })
        let local = reader(rig).read(title: seriesTitle, posterFile: nil)
        let healed = try #require(local.files.first { $0.id == recapName.id })
        #expect(healed.season == 0 && healed.isSpecial && healed.fractionalEpisode == "8.5" && healed.episode == nil)
        #expect(local.seasons.first { $0.id == .specials }?.episodes.contains { $0.id == recapName.id } == true)

        let keptNfo = try #require(local.files.first { $0.id == recapNfo.id })
        #expect(keptNfo.season == 1 && !keptNfo.isSpecial && keptNfo.fractionalEpisode == nil, ".nfo identity is never overwritten")
        #expect(local.seasons.first { $0.id == .numbered(1) }?.episodes.contains { $0.id == ep1.id } == true)
        #expect(local.seasons.first { $0.id == .numbered(1) }?.episodes.contains { $0.id == recapNfo.id } == true)

        let lockedTitleBefore = try #require(wallBefore.allTitles.first { $0.key == "锁定剧集|2006" })
        FlayerL10n.$override.withValue(.zhHans) { #expect(lockedTitleBefore.captionText == "特别篇 · 第 8.5 集") }
        let lockedLocalBefore = reader(rig).read(title: lockedTitleBefore, posterFile: nil)
        #expect(lockedLocalBefore.seasons.first { $0.id == .numbered(1) }?.episodes.map(\.id) == [lockedEp1.id])
        #expect(lockedLocalBefore.seasons.first { $0.id == .specials }?.episodes.map(\.id) == [lockedRecap1.id, lockedRecap2.id])

        // Run ArtworkResolver on only ONE of the locked title's recaps (simulating partial resolution after heal).
        let resolver = ArtworkResolver(store: artworkStore, producer: ArtworkProducer(sampleFrames: false))
        let outcome = await resolver.resolve(
            seriesKey: "锁定剧集|2006",
            items: [ArtworkItem(mediaID: lockedRecap1.id, url: lockedRecap1.url)],
            onlineAllowed: false
        )
        #expect(outcome.reusedExisting)
        #expect(artworkStore.record(forKey: "锁定剧集|2006")?.userLocked == true)
        #expect(artworkStore.record(forKey: "锁定剧集|2006")?.providerID == "999")
        #expect(artworkStore.identity(mediaID: lockedRecap1.id)?.kind == .special)
        #expect(artworkStore.identity(mediaID: lockedRecap1.id)?.season == 0)
        #expect(artworkStore.identity(mediaID: lockedRecap1.id)?.seriesKey == "锁定剧集|2006")
        // lockedRecap2 was not resolved yet, so its DB row is still the stale season-1 `.name` row.
        #expect(artworkStore.identity(mediaID: lockedRecap2.id)?.season == 1)

        // After ArtworkResolver runs: HomeModel and Reader agree with remember() — both recaps stay together in 特别篇.
        let rowsAfter = HomeLibraryReader(databaseURL: rig.library.databaseURL).rows()
        let wallAfter = HomeFixtures.builder.build(rows: rowsAfter)
        let lockedTitleAfter = try #require(wallAfter.allTitles.first { $0.key == "锁定剧集|2006" })
        #expect(lockedTitleAfter.items.count == 3)
        #expect(lockedTitleAfter.items.first { $0.id == lockedRecap1.id }?.season == 0)
        #expect(lockedTitleAfter.items.first { $0.id == lockedRecap2.id }?.season == 0)
        FlayerL10n.$override.withValue(.zhHans) { #expect(lockedTitleAfter.captionText == "特别篇 · 第 8.5 集") }

        let lockedLocalAfter = reader(rig).read(title: lockedTitleAfter, posterFile: nil)
        #expect(lockedLocalAfter.seasons.first { $0.id == .numbered(1) }?.episodes.map(\.id) == [lockedEp1.id])
        #expect(lockedLocalAfter.seasons.first { $0.id == .specials }?.episodes.map(\.id) == [lockedRecap1.id, lockedRecap2.id])
    }

    @Test func fractionalCopiesMergeOnlyWhenLabelAndNormalizedTitleAgreeAndUnnamedOVAsStaySeparate() throws {
        let localRecapURL = URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【08.5】【面具 の 轨迹】【HEVC】.mkv")
        let driveRecapURL = try #require(URL(string: "http://127.0.0.1:18688/S01/recap085.mkv"))
        let otherRecapURL = URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S02/【S02】【08.5】【另一章】【HEVC】.mkv")
        let ova1URL = URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【OVA】【】【HEVC】.mkv")
        let ova2URL = URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S02/【S02】【OVA】【】【HEVC】.mkv")

        let localRecap = TitleDetailFile(id: 1, url: localRecapURL, title: "Local 8.5", season: 0, episode: nil,
                                         episodeTitle: "面具 の 轨迹", isSpecial: true, fractionalEpisode: "8.5", specialTag: "总集篇")
        let driveRecap = TitleDetailFile(id: 2, url: driveRecapURL, title: "Drive 8.5", season: 0, episode: nil,
                                         episodeTitle: "面具の轨迹", isSpecial: true, fractionalEpisode: "8.5")
        let otherRecap = TitleDetailFile(id: 3, url: otherRecapURL, title: "S02 8.5", season: 0, episode: nil,
                                         episodeTitle: "另一章", isSpecial: true, fractionalEpisode: "8.5")
        let ova1 = TitleDetailFile(id: 4, url: ova1URL, title: "OVA 1", season: 0, episode: nil, isSpecial: true, specialTag: "OVA")
        let ova2 = TitleDetailFile(id: 5, url: ova2URL, title: "OVA 2", season: 0, episode: nil, isSpecial: true, specialTag: "OVA")

        let local = TitleDetailLocal(titleKey: "星环战记|2006", displayTitle: "星环战记", year: 2006, kind: .series,
                                     files: [localRecap, driveRecap, otherRecap, ova1, ova2],
                                     fileExists: { $0.isFileURL })
        let specials = try #require(local.seasons.first { $0.id == .specials })
        #expect(specials.episodes.count == 4, "same 8.5 copies merge; different-title 8.5 and unnamed OVAs stay separate")
        let merged = try #require(specials.episodes.first { $0.id == 1 })
        #expect(merged.fractionalEpisode == "8.5" && merged.specialTag == "总集篇" && merged.alternateSources.map(\.url) == [driveRecapURL])
        #expect(specials.episodes.contains { $0.id == 3 && $0.alternateSources.isEmpty })
        #expect(specials.episodes.contains { $0.id == 4 && $0.alternateSources.isEmpty })
        #expect(specials.episodes.contains { $0.id == 5 && $0.alternateSources.isEmpty })
    }

    @Test func specialsNumberedTagOriginAndUntitledFractionalMergeGuards() throws {
        // 1. 【S01】【OVA 1】 and 【S01】【SP 1】 must NOT merge; 【S01】【SP 1】 and 【S02】【SP 1】 must NOT merge.
        let s01OVA1 = TitleDetailFile(
            id: 1, url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【OVA 1】【1080P】.mkv"),
            title: "OVA 1", season: 0, episode: 1, isSpecial: true, specialTag: "OVA"
        )
        let s01SP1 = TitleDetailFile(
            id: 2, url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【SP 1】【1080P】.mkv"),
            title: "S01 SP 1", season: 0, episode: 1, isSpecial: true, specialTag: "SP"
        )
        let s02SP1 = TitleDetailFile(
            id: 3, url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S02/【S02】【SP 1】【1080P】.mkv"),
            title: "S02 SP 1", season: 0, episode: 1, isSpecial: true, specialTag: "SP"
        )
        let driveS01SP1URL = try #require(URL(string: "http://127.0.0.1:18688/S01/%E3%80%90S01%E3%80%91%E3%80%90SP%201%E3%80%91.mkv"))
        let driveS01SP1 = TitleDetailFile(
            id: 4, url: driveS01SP1URL, title: "Drive S01 SP 1", season: 0, episode: 1, isSpecial: true, specialTag: "SP"
        )
        let numberedLocal = TitleDetailLocal(
            titleKey: "星环战记|2006", displayTitle: "星环战记", year: 2006, kind: .series,
            files: [s01OVA1, s01SP1, s02SP1, driveS01SP1], fileExists: { $0.isFileURL }
        )
        let numberedSpecials = try #require(numberedLocal.seasons.first { $0.id == .specials })
        #expect(numberedSpecials.episodes.count == 3, "OVA 1, S01 SP 1 (+drive copy), and S02 SP 1 stay three distinct rows")
        #expect(numberedSpecials.episodes.first { $0.id == 1 }?.alternateSources.isEmpty == true)
        #expect(numberedSpecials.episodes.first { $0.id == 2 }?.alternateSources.map(\.url) == [driveS01SP1URL])
        #expect(numberedSpecials.episodes.first { $0.id == 3 }?.alternateSources.isEmpty == true)

        // 2. Empty-title fractional recaps: S01/08.5 and S02/08.5 (or two copies on the same source) do NOT merge;
        //    same untitled 08.5 across different sources (local vs drive, or two different volumes) DOES merge.
        let s01Empty = TitleDetailFile(
            id: 10, url: URL(fileURLWithPath: "/Volumes/Archive/Show/S01/【S01】【08.5】【】.mkv"),
            title: "S01 8.5", season: 0, episode: nil, episodeTitle: nil, isSpecial: true, fractionalEpisode: "8.5"
        )
        let s02Empty = TitleDetailFile(
            id: 11, url: URL(fileURLWithPath: "/Volumes/Archive/Show/S02/【S02】【08.5】【】.mkv"),
            title: "S02 8.5", season: 0, episode: nil, episodeTitle: nil, isSpecial: true, fractionalEpisode: "8.5"
        )
        let s01SameVolDup = TitleDetailFile(
            id: 12, url: URL(fileURLWithPath: "/Volumes/Archive/Show/S01/08.5-copy.mkv"),
            title: "S01 8.5 dup", season: 0, episode: nil, episodeTitle: nil, isSpecial: true, fractionalEpisode: "8.5"
        )
        let sameSourceLocal = TitleDetailLocal(
            titleKey: "show", displayTitle: "Show", kind: .series,
            files: [s01Empty, s02Empty, s01SameVolDup], fileExists: { _ in true }
        )
        #expect(sameSourceLocal.seasons.first { $0.id == .specials }?.episodes.count == 3,
                "empty-title fractional files on the same source never merge")

        let otherVolEmpty = TitleDetailFile(
            id: 13, url: URL(fileURLWithPath: "/Volumes/Backup/Show/S01/【S01】【08.5】【】.mkv"),
            title: "Backup S01 8.5", season: 0, episode: nil, episodeTitle: nil, isSpecial: true, fractionalEpisode: "8.5"
        )
        let driveEmptyURL = try #require(URL(string: "http://127.0.0.1:18688/Show/S01/08.5.mkv"))
        let driveEmpty = TitleDetailFile(
            id: 14, url: driveEmptyURL, title: "Drive S01 8.5", season: 0, episode: nil, episodeTitle: nil, isSpecial: true, fractionalEpisode: "8.5"
        )
        let crossSourceLocal = TitleDetailLocal(
            titleKey: "show", displayTitle: "Show", kind: .series,
            files: [s01Empty, otherVolEmpty, driveEmpty], fileExists: { $0.isFileURL }
        )
        let crossSpecials = try #require(crossSourceLocal.seasons.first { $0.id == .specials })
        #expect(crossSpecials.episodes.count == 1, "empty-title fractional copies on distinct sources merge into one row")
        #expect(crossSpecials.episodes[0].alternateSources.count == 2)
    }

    @Test func provisionalDetailPopulatesSpecialFractionalAndTagFields() throws {
        let s01 = "/private/fixture/动漫/（2006）星环战记/S01"
        let model = HomeFixtures.model([
            HomeFixtures.row(1, "【S01】【08.5】【面具 の 轨迹】【HEVC 3840×2160P FLAC】.mkv", daysAgo: 1, duration: 1_440, position: 300, folder: s01),
            HomeFixtures.row(2, "【S01】【OVA】【】【HEVC 3840×2160P FLAC】.mkv", daysAgo: 2, duration: 1_440, folder: s01),
            HomeFixtures.row(3, "【S01】【01】【起点】【HEVC 3840×2160P FLAC】.mkv", daysAgo: 3, duration: 1_440, folder: s01),
        ])
        let title = try #require(model.allTitles.first)
        let provisional = TitleDetailModel.provisional(title)
        let specials = try #require(provisional.seasons.first { $0.id == .specials })
        let f85 = try #require(specials.episodes.first { $0.id == 1 })
        let fOVA = try #require(specials.episodes.first { $0.id == 2 })
        #expect(f85.isSpecial && f85.fractionalEpisode == "8.5" && f85.episodeTitle == "面具 の 轨迹")
        #expect(fOVA.isSpecial && fOVA.fractionalEpisode == nil && fOVA.specialTag == "OVA")
    }

    @Test func queueSeparatesSpecialsFromRegularSeasons() throws {
        let s01Files: [TitleDetailFile] = (1...25).map { ep in
            TitleDetailFile(
                id: Int64(ep),
                url: URL(fileURLWithPath: String(format: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【%02d】【章%02d】【HEVC】.mkv", ep, ep)),
                title: "S01E\(ep)", season: 1, episode: ep
            )
        }
        let s02Files: [TitleDetailFile] = (1...2).map { ep in
            TitleDetailFile(
                id: Int64(100 + ep),
                url: URL(fileURLWithPath: String(format: "/private/fixture/动漫/（2006）星环战记/S02/【S02】【%02d】【章%02d】【HEVC】.mkv", ep, ep)),
                title: "S02E\(ep)", season: 2, episode: ep
            )
        }
        let recap85 = TitleDetailFile(
            id: 201,
            url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【08.5】【面具 の 轨迹】【HEVC】.mkv"),
            title: "8.5", season: 0, episode: nil, episodeTitle: "面具 の 轨迹", isSpecial: true, fractionalEpisode: "8.5"
        )
        let recap175 = TitleDetailFile(
            id: 202,
            url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【17.5】【面具 の 真相】【HEVC】.mkv"),
            title: "17.5", season: 0, episode: nil, episodeTitle: "面具 の 真相", isSpecial: true, fractionalEpisode: "17.5"
        )
        let ova = TitleDetailFile(
            id: 203,
            url: URL(fileURLWithPath: "/private/fixture/动漫/（2006）星环战记/S01/【S01】【OVA】【星之梦境】【HEVC】.mkv"),
            title: "OVA", season: 0, episode: nil, episodeTitle: "星之梦境", isSpecial: true, specialTag: "OVA"
        )

        let local = TitleDetailLocal(
            titleKey: "星环战记|2006", displayTitle: "星环战记", year: 2006, kind: .series,
            files: [ova, recap175, recap85] + s01Files + s02Files,
            fileExists: { _ in true }
        )

        // Regular episode target: queue contains S01E01..S01E25 then S02E01..S02E02 and NO specials.
        let ep1URL = s01Files[0].url
        let ep8URL = s01Files[7].url
        let ep9URL = s01Files[8].url
        let ep25URL = s01Files[24].url
        let s02e01URL = s02Files[0].url
        let episodeQueue = TitleDetailQueueBuilder.sources(for: local, targetURL: ep8URL)
        #expect(episodeQueue.count == 27)
        #expect(episodeQueue.first?.url == ep1URL, "previous from E1 is none, not the last special")
        let idx8 = try #require(episodeQueue.firstIndex { $0.url == ep8URL })
        #expect(episodeQueue[idx8 + 1].url == ep9URL, "E8 -> E9")
        let idx25 = try #require(episodeQueue.firstIndex { $0.url == ep25URL })
        #expect(episodeQueue[idx25 + 1].url == s02e01URL, "E25 -> S02E01")
        #expect(!episodeQueue.contains { [recap85.url, recap175.url, ova.url].contains($0.url) })

        // Special target: queue contains ONLY specials in order; last special ends the queue without autoplaying S01E01.
        let specialQueue = TitleDetailQueueBuilder.sources(for: local, targetURL: recap175.url)
        #expect(specialQueue.map(\.url) == [recap85.url, recap175.url, ova.url])
        let ovaIdx = try #require(specialQueue.firstIndex { $0.url == ova.url })
        #expect(ovaIdx == specialQueue.count - 1, "last special -> end of queue")

        // Default playback (targetURL == nil) respects playbackFile: a resumable special queues specials only.
        let resumingSpecial = TitleDetailLocal(
            titleKey: "星环战记|2006", displayTitle: "星环战记", year: 2006, kind: .series,
            files: [
                TitleDetailFile(id: 202, url: recap175.url, title: "17.5", season: 0, episode: nil,
                                episodeTitle: "面具 の 真相", isSpecial: true, fractionalEpisode: "17.5",
                                duration: 1_440, resumePosition: 300),
                recap85, ova,
            ] + s01Files,
            preferredFileID: 202,
            fileExists: { _ in true }
        )
        #expect(TitleDetailQueueBuilder.sources(for: resumingSpecial).map(\.url) == [recap85.url, recap175.url, ova.url])
    }

    private func reader(_ rig: HomeLibraryRig) -> TitleDetailLocalReader {
        TitleDetailLocalReader(databaseURL: rig.library.databaseURL, fileExists: HomeFixtures.builder.fileExists,
                               acceptsRemote: HomeFixtures.builder.acceptsRemote)
    }

    private func expectRequest(_ request: FlayerOpenRequest?, url: URL, startTime: Double?) throws {
        let request = try #require(request)
        guard case .url(let actualURL) = request.source else {
            Issue.record("Expected a request for one media URL")
            return
        }
        #expect(actualURL == url)
        #expect(request.startTime == startTime)
    }
}
