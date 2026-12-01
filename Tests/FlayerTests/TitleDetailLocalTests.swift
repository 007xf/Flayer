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
        let defaults = FlayerFixtureDefaults()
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
            try store.saveIdentity(.init(mediaID: entry.id, parsed: parsed, identifiedAt: HomeFixtures.epoch))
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
            try store.saveIdentity(.init(mediaID: entry.id, parsed: parsed, identifiedAt: HomeFixtures.epoch))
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
