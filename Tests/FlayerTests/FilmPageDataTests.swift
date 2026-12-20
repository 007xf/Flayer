import AppKit
import Foundation
import Testing
@testable import Flayer

@Suite("Film Page Data & Watched Predicate (BE3 Part 2)")
struct FilmPageDataTests {
    private static let epoch = Date(timeIntervalSince1970: 1_760_000_000)

    private struct FakeFilmDrives: RemoteDriveResolving {
        let host: String
        let id: String
        let name: String

        func owns(_ url: URL) -> Bool { url.host == host }
        func driveID(of url: URL) -> String? { owns(url) ? id : nil }
        func displayName(of url: URL) -> String? { owns(url) ? name : nil }
        func resolve(_ source: MediaSource) async throws -> MediaSource { source }
    }

    private func makeTestImage(color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 16, height: 9))
        image.lockFocus()
        color.setFill()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: 16, height: 9))
        image.unlockFocus()
        return image
    }

    private func makeTempFile(in dir: URL, name: String, bytes: Int = 2048, modifiedAt: Date) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        return url
    }

    // MARK: 1. Local saveResumePosition accepts runtime duration (F5)

    @Test @MainActor func localFileSaveResumePositionAcceptsRuntimeDurationAndMarksWatchedAt95Percent() throws {
        let root = try ArtworkTestSupport.scratchFolder("film-local-resume-duration")
        defer { try? FileManager.default.removeItem(at: root) }

        let filmURL = try makeTempFile(in: root, name: "雾港的回声 (1995).mkv", modifiedAt: Self.epoch.addingTimeInterval(-120))
        let midURL = try makeTempFile(in: root, name: "灯塔的约定 (2004).mkv", modifiedAt: Self.epoch.addingTimeInterval(-120))
        let shortURL = try makeTempFile(in: root, name: "归航预览.mkv", modifiedAt: Self.epoch.addingTimeInterval(-120))

        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        library.metadataProbe = { _ in throw CancellationError() }
        defer { library.close() }

        // F5 shape: local row opens with duration == 0, playback reports runtime duration 6065 s at 6034 s (>= 95 %).
        let filmSrc = MediaSource(url: filmURL, kind: .file, title: "雾港的回声")
        library.noteOpened(source: filmSrc)
        #expect(library.item(for: filmURL)?.duration == 0)
        library.saveResumePosition(source: filmSrc, seconds: 6_034, duration: 6_065)
        let done = try #require(library.item(for: filmURL))
        #expect(done.duration == 6_065)
        #expect(done.watched == true)
        #expect(done.resumePosition == 0)

        // Halfway save records duration and stays resumable, not watched.
        let midSrc = MediaSource(url: midURL, kind: .file, title: "灯塔的约定")
        library.noteOpened(source: midSrc)
        library.saveResumePosition(source: midSrc, seconds: 3_000, duration: 6_000)
        let half = try #require(library.item(for: midURL))
        #expect(half.duration == 6_000)
        #expect(half.watched == false)
        #expect(half.resumePosition == 3_000)
        #expect(HomeRules.isResumable(position: half.resumePosition, duration: half.duration))

        // Clips <= 30 s still obey the `total > 30` boundary and are not marked watched at 95 %.
        let shortSrc = MediaSource(url: shortURL, kind: .file, title: "归航预览")
        library.noteOpened(source: shortSrc)
        library.saveResumePosition(source: shortSrc, seconds: 29, duration: 30)
        let short = try #require(library.item(for: shortURL))
        #expect(short.duration == 30)
        #expect(short.watched == false)
    }

    // MARK: 2. Metadata probe runs when duration == 0 while track counts stay guarded

    @Test @MainActor func metadataProbeRunsWhenDurationIsZeroEvenAfterTracksWereProbedWithoutOverwritingTrackCounts() async throws {
        let root = try ArtworkTestSupport.scratchFolder("film-probe-duration-zero")
        defer { try? FileManager.default.removeItem(at: root) }

        let filmURL = try makeTempFile(in: root, name: "Harbor Echo (1995).mkv", modifiedAt: Self.epoch.addingTimeInterval(-120))
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let db = try #require(library.database)
        defer { library.close() }

        let stamp = Self.epoch.timeIntervalSince1970
        let storedPath = filmURL.standardizedFileURL.path
        try db.run("""
            INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, play_count, duration, resume_position, watched)
            VALUES (?, 'Harbor Echo', 'file', 'mkv', 2048, ?, ?, 1, 0, 1200, 0)
            """, [.text(storedPath), .real(stamp), .real(stamp)])
        let mediaID = db.lastInsertRowID
        // Pre-populate track counts so `tracksWereProbed` is already true while `duration` is still 0.
        try db.run(
            "INSERT INTO media_track_counts (media_id, audio_count, subtitle_count) VALUES (?, 3, 4)",
            [.integer(mediaID)]
        )

        var probeCalls = 0
        library.metadataProbe = { _ in
            probeCalls += 1
            var meta = MediaMetadata()
            meta.title = "雾港的回声"
            meta.container = "mkv"
            meta.duration = 6_065
            meta.fileSize = 2_048
            return (meta, 9, 8)
        }

        let source = MediaSource(url: filmURL, kind: .file, title: "Harbor Echo")
        library.noteOpened(source: source)
        await library.waitForPendingPlaybackMetadataProbes()

        #expect(probeCalls == 1, "probe must run when stored duration is 0 even though tracks were already probed")
        let updated = try #require(library.item(for: filmURL))
        #expect(updated.duration == 6_065)

        // Guarded track counts must NOT be overwritten when they were already probed.
        let trackRow = try #require(try db.query("SELECT audio_count, subtitle_count FROM media_track_counts WHERE media_id = ?", [.integer(mediaID)]).first)
        #expect(trackRow["audio_count"]?.intValue == 3)
        #expect(trackRow["subtitle_count"]?.intValue == 4)

        // Opening again once both duration > 0 and tracks are probed must not probe again.
        library.noteOpened(source: source)
        await library.waitForPendingPlaybackMetadataProbes()
        #expect(probeCalls == 1)
    }

    // MARK: 3. Lazy duration-0 repair on page open + growing-file protection

    @Test @MainActor func lazyRepairFixesSettledLocalRowsAndRefusesGrowingFilesOrHistoryOff() async throws {
        let root = try ArtworkTestSupport.scratchFolder("film-lazy-repair")
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Self.epoch
        let settledTime = now.addingTimeInterval(-120)
        let recentTime = now.addingTimeInterval(-2)

        let finishedURL = try makeTempFile(in: root, name: "雾港的回声 (1995).mkv", bytes: 4096, modifiedAt: settledTime)
        let halfURL = try makeTempFile(in: root, name: "灯塔的约定 (2004).mkv", bytes: 4096, modifiedAt: settledTime)
        let growingSizeURL = try makeTempFile(in: root, name: "归航 (2013).mkv", bytes: 4096, modifiedAt: settledTime)
        let recentMtimeURL = try makeTempFile(in: root, name: "晴空物语 (2009).mkv", bytes: 4096, modifiedAt: recentTime)
        let ariaSidecarTargetURL = try makeTempFile(in: root, name: "星环战记 (2012).mkv", bytes: 4096, modifiedAt: settledTime)
        _ = try makeTempFile(in: root, name: "星环战记 (2012).mkv.aria2", bytes: 64, modifiedAt: settledTime)
        let partFileURL = try makeTempFile(in: root, name: "时轨之门 (2011).mkv.part", bytes: 4096, modifiedAt: settledTime)
        let historyOffURL = try makeTempFile(in: root, name: "静默星图 (2014).mkv", bytes: 4096, modifiedAt: settledTime)

        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let db = try #require(library.database)
        let store = try #require(library.artworkStore)
        let stamp = now.timeIntervalSince1970

        func insertZeroDuration(_ url: URL, title: String, position: Double, offset: Double) throws -> Int64 {
            try db.run("""
                INSERT INTO media (path, title, kind, container, file_size, date_added, last_played, play_count, duration, resume_position, watched)
                VALUES (?, ?, 'file', 'mkv', 4096, ?, ?, 1, 0, ?, 0)
                """, [.text(url.standardizedFileURL.path), .text(title), .real(stamp - offset), .real(stamp - offset), .real(position)])
            return db.lastInsertRowID
        }

        _ = try insertZeroDuration(finishedURL, title: "雾港的回声", position: 6_034, offset: 1)
        _ = try insertZeroDuration(halfURL, title: "灯塔的约定", position: 3_000, offset: 2)
        _ = try insertZeroDuration(growingSizeURL, title: "归航", position: 6_034, offset: 3)
        _ = try insertZeroDuration(recentMtimeURL, title: "晴空物语", position: 6_034, offset: 4)
        _ = try insertZeroDuration(ariaSidecarTargetURL, title: "星环战记", position: 6_034, offset: 5)
        _ = try insertZeroDuration(partFileURL, title: "时轨之门", position: 6_034, offset: 6)
        _ = try insertZeroDuration(historyOffURL, title: "静默星图", position: 6_034, offset: 7)

        let preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"))
        preferences.value.persistHistory = true
        preferences.value.onlinePosterMatching = false

        let probeThreadLock = NSLock()
        var probedOnMainThread = false
        var probedURLs: [URL] = []

        let growingPath = growingSizeURL.standardizedFileURL.path
        let home = FlayerHomeService(
            library: library,
            preferences: preferences,
            online: nil,
            builder: HomeModelBuilder(fileExists: { FileManager.default.fileExists(atPath: $0.path) }, acceptsRemote: { _ in false }),
            discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0),
            isPassive: false,
            probeDuration: { url in
                probeThreadLock.withLock {
                    if Thread.isMainThread { probedOnMainThread = true }
                    probedURLs.append(url)
                }
                if url.standardizedFileURL.path == growingPath {
                    // Simulate bytes arriving while ffprobe runs (pre-probe size != post-probe size).
                    let fh = try? FileHandle(forWritingTo: url)
                    _ = try? fh?.seekToEnd()
                    try? fh?.write(contentsOf: Data(repeating: 0x55, count: 1024))
                    try? fh?.close()
                    try? FileManager.default.setAttributes([.modificationDate: settledTime], ofItemAtPath: url.path)
                    return 6_065
                }
                if url.standardizedFileURL.path == halfURL.standardizedFileURL.path {
                    return 6_000
                }
                return 6_065
            },
            growthCheck: MediaLibrary.LocalFileGrowthCheck(quietWindow: 10, now: { now })
        )
        defer {
            home.model.reader.close()
            store.close()
            library.close()
        }
        await home.model.refreshAndWait()

        func openAndWaitRepair(for url: URL) async throws -> TitleDetailModel {
            let targetPath = url.standardizedFileURL.path
            let tile = try #require(home.model.model.allTitles.first { $0.items.contains { $0.url.standardizedFileURL.path == targetPath } })
            let model = TitleDetailModel(title: tile, home: home)
            await model.run()
            await model.localDurationRepairTask?.value
            return model
        }

        // (a) Settled local file at 6034 / 6065 s (>= 95 %): repaired and marked watched.
        let finishedModel = try await openAndWaitRepair(for: finishedURL)
        let repairedFinished = try #require(library.item(for: finishedURL))
        #expect(repairedFinished.duration == 6_065)
        #expect(repairedFinished.watched == true)
        #expect(repairedFinished.resumePosition == 0)
        #expect(finishedModel.local.playbackFile?.isWatched == true)
        #expect(finishedModel.local.playbackFile?.isResumable == false)
        let refreshedFinishedTile = try #require(home.model.model.allTitles.first { $0.items.contains { $0.url.standardizedFileURL.path == finishedURL.standardizedFileURL.path } })
        #expect(refreshedFinishedTile.isFinished && !refreshedFinishedTile.isUnfinished)

        // (b) Settled local file at 3000 / 6000 s (50 %): duration filled, stays unwatched & resumable.
        let halfModel = try await openAndWaitRepair(for: halfURL)
        let repairedHalf = try #require(library.item(for: halfURL))
        #expect(repairedHalf.duration == 6_000)
        #expect(repairedHalf.watched == false)
        #expect(repairedHalf.resumePosition == 3_000)
        let halfRow = try #require(TitleDetailFiles.rows(local: halfModel.local, missing: []).first)
        #expect(!halfRow.isWatched && halfRow.isResumable && halfRow.progress == 0.5)
        if case .remaining = halfRow.status {} else { Issue.record("Expected remaining status after 50 % duration repair") }

        // (c) File growing in size during probe: NOT marked watched and duration stays 0.
        _ = try await openAndWaitRepair(for: growingSizeURL)
        let stillGrowingSize = try #require(library.item(for: growingSizeURL))
        #expect(stillGrowingSize.duration == 0 && !stillGrowingSize.watched && stillGrowingSize.resumePosition == 6_034)

        // (d) File modified within quiet window (2 s ago < 10 s): skipped before probing, NOT marked watched.
        _ = try await openAndWaitRepair(for: recentMtimeURL)
        let stillRecent = try #require(library.item(for: recentMtimeURL))
        #expect(stillRecent.duration == 0 && !stillRecent.watched && stillRecent.resumePosition == 6_034)

        // (e) File with sibling `.aria2` download marker: skipped, NOT marked watched.
        _ = try await openAndWaitRepair(for: ariaSidecarTargetURL)
        let stillAria = try #require(library.item(for: ariaSidecarTargetURL))
        #expect(stillAria.duration == 0 && !stillAria.watched && stillAria.resumePosition == 6_034)

        // (f) File with `.part` suffix: skipped, NOT marked watched.
        _ = try await openAndWaitRepair(for: partFileURL)
        let stillPart = try #require(library.item(for: partFileURL))
        #expect(stillPart.duration == 0 && !stillPart.watched && stillPart.resumePosition == 6_034)

        // (g) History off: writes nothing and runs no repair probe.
        preferences.value.persistHistory = false
        let probedCountBeforeOff = probeThreadLock.withLock { probedURLs.count }
        _ = try await openAndWaitRepair(for: historyOffURL)
        let untouched = try #require(library.item(for: historyOffURL))
        #expect(untouched.duration == 0 && !untouched.watched && untouched.resumePosition == 6_034)
        #expect(probeThreadLock.withLock { probedURLs.count } == probedCountBeforeOff)
        #expect(probeThreadLock.withLock { probedOnMainThread } == false, "duration repair probe must stay off the main thread")
    }

    // MARK: 4. Single watched predicate agrees everywhere

    @Test func singleWatchedPredicateAgreesAcrossHomeHeaderFileRowEpisodeRowFilmsAndDrive() {
        struct CaseRow {
            let name: String
            let watched: Bool
            let position: Double
            let duration: Double
            let expectedWatched: Bool
            let expectedResumable: Bool
            let expectedDrivePhase: DriveWatchState.Phase
        }

        let cases: [CaseRow] = [
            .init(name: "unwatched-fresh", watched: false, position: 0, duration: 6_000,
                  expectedWatched: false, expectedResumable: false, expectedDrivePhase: .unwatched),
            .init(name: "in-progress", watched: false, position: 1_200, duration: 6_000,
                  expectedWatched: false, expectedResumable: true, expectedDrivePhase: .inProgress),
            .init(name: "watched-clean", watched: true, position: 0, duration: 6_000,
                  expectedWatched: true, expectedResumable: false, expectedDrivePhase: .watched),
            .init(name: "rewatching-watched-row", watched: true, position: 1_200, duration: 6_000,
                  expectedWatched: false, expectedResumable: true, expectedDrivePhase: .inProgress),
            .init(name: "duration-zero-with-position-and-watched", watched: true, position: 6_034, duration: 0,
                  expectedWatched: false, expectedResumable: true, expectedDrivePhase: .inProgress),
            .init(name: "duration-zero-watched-at-zero", watched: true, position: 0, duration: 0,
                  expectedWatched: true, expectedResumable: false, expectedDrivePhase: .watched),
        ]

        let builder = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in true })
        for c in cases {
            #expect(HomeRules.isResumable(position: c.position, duration: c.duration) == c.expectedResumable, "\(c.name)")
            #expect(HomeRules.isWatched(watched: c.watched, position: c.position, duration: c.duration) == c.expectedWatched, "\(c.name)")

            // HomeItem & HomeTitle
            let url = URL(fileURLWithPath: "/Volumes/Archive/雾港的回声 (1995).mkv")
            let homeRow = HomeMediaRow(
                mediaID: 1, url: url, libraryTitle: "雾港的回声",
                duration: c.duration, lastPlayed: Self.epoch, resumePosition: c.position, watched: c.watched
            )
            let homeTitle = builder.build(rows: [homeRow]).allTitles[0]
            #expect(homeTitle.items[0].isWatched == c.expectedWatched, "\(c.name) HomeItem")
            #expect(homeTitle.isFinished == c.expectedWatched, "\(c.name) HomeTitle.isFinished")
            #expect(homeTitle.isUnfinished == c.expectedResumable, "\(c.name) HomeTitle.isUnfinished")

            // TitleDetailFile, header button predicate, and TitleDetailFiles.Row
            let file = TitleDetailFile(
                id: 1, url: url, title: "雾港的回声",
                duration: c.duration, resumePosition: c.position, watched: c.watched, lastPlayed: Self.epoch
            )
            #expect(file.isWatched == c.expectedWatched, "\(c.name) TitleDetailFile")
            #expect(TitleDetailCard.isHeaderWatched(file: file) == c.expectedWatched, "\(c.name) header")
            let localFilm = TitleDetailLocal(titleKey: "雾港的回声|1995", displayTitle: "雾港的回声", year: 1995, kind: .film, files: [file])
            let fileRow = TitleDetailFiles.rows(local: localFilm, missing: [])[0]
            #expect(fileRow.isWatched == c.expectedWatched, "\(c.name) TitleDetailFiles.Row.isWatched")
            #expect((fileRow.status == .watched) == c.expectedWatched, "\(c.name) TitleDetailFiles.Row.status")

            // TitleDetailEpisodes.Row
            let epFile = TitleDetailFile(
                id: 2, url: URL(fileURLWithPath: "/Volumes/Archive/晴空物语 S01E01.mkv"), title: "晴空物语 S01E01",
                season: 1, episode: 1, duration: c.duration, resumePosition: c.position, watched: c.watched, lastPlayed: Self.epoch
            )
            let localSeries = TitleDetailLocal(titleKey: "晴空物语|2009", displayTitle: "晴空物语", year: 2009, kind: .series, files: [epFile])
            let epRow = TitleDetailEpisodes.rows(group: localSeries.seasons[0], local: localSeries, season: nil, tmdbReady: false, missing: [])[0]
            #expect(epRow.isWatched == c.expectedWatched, "\(c.name) episode row")

            // TitleDetailFilms summary & metrics
            let memberFilm = TitleDetailMemberFilm(id: "film-1", file: file)
            #expect(memberFilm.isWatched == c.expectedWatched, "\(c.name) memberFilm")
            #expect(TitleDetailFilms.multiPartMetrics(for: memberFilm, missing: []).isAllWatched == c.expectedWatched, "\(c.name) multiPartMetrics")
            let expectedSummaryCount = c.expectedWatched ? 1 : 0
            #expect(TitleDetailFilms.summary(films: [memberFilm]) == FL("\(1) 部 · 已看 \(expectedSummaryCount) 部"), "\(c.name) film summary")

            // DriveWatchState
            let driveState = DriveWatchState(watched: c.watched, position: c.position > 0 ? c.position : nil, duration: c.duration > 0 ? c.duration : nil)
            #expect(driveState.isWatched == c.expectedWatched, "\(c.name) DriveWatchState.isWatched")
            #expect(driveState.phase == c.expectedDrivePhase, "\(c.name) DriveWatchState.phase")
        }
    }

    // MARK: 5. Film row fields, picture priority order, and two-copy row ordering

    @Test @MainActor func filmRowsPopulateFieldsFollowPicturePriorityAndOrderTwoCopies() throws {
        let drives = FakeFilmDrives(host: "drive.example.invalid", id: "drive-1", name: "演示云盘")
        let localURL = URL(fileURLWithPath: "/Volumes/Media/电影/雾港的回声 (1995)/Harbor Echo.mkv")
        let driveURL = try #require(URL(string: "https://drive.example.invalid/movies/HarborEcho.mkv"))
        let extraLocalURL = URL(fileURLWithPath: "/Volumes/Archive/电影/Harbor Echo.mkv")

        let driveCopy = TitleDetailFile(
            id: 10, url: driveURL, title: "雾港的回声.mkv",
            duration: 6_000, resumePosition: 0, watched: true, lastPlayed: Self.epoch.addingTimeInterval(-300),
            technical: .init(container: "mkv")
        )
        let localCopy = TitleDetailFile(
            id: 20, url: localURL, title: "Harbor Echo",
            duration: 6_000, resumePosition: 2_400, watched: false, lastPlayed: Self.epoch.addingTimeInterval(-600),
            technical: .init(container: "mkv")
        )
        let zeroDurationCopy = TitleDetailFile(
            id: 30, url: extraLocalURL, title: "Harbor Echo (raw)",
            duration: 0, resumePosition: 5_000, watched: false, lastPlayed: Self.epoch.addingTimeInterval(-100),
            technical: .init(container: "mkv")
        )

        // playbackFile is localCopy (id 20) even though zeroDurationCopy was played more recently.
        let local = TitleDetailLocal(
            titleKey: "雾港的回声|1995", displayTitle: "雾港的回声", year: 1995, kind: .film,
            files: [driveCopy, zeroDurationCopy, localCopy], preferredFileID: 20
        )
        let backdrop = try #require(TMDBDetailImage(kind: .backdrop, path: "/harbor-bg.jpg"))
        var tmdb = TMDBTitleDetails()
        tmdb.title = "雾港的回声"
        tmdb.backdrop = backdrop

        let rows = TitleDetailFiles.rows(local: local, tmdb: tmdb, missing: [], drives: drives)
        // Order: playbackFile (20) first, then lastPlayed desc (30 at -100 s, then 10 at -300 s).
        #expect(rows.map(\.id) == [20, 30, 10])
        #expect(rows.map(\.order) == [0, 1, 2])

        // Row 0: local in-progress copy (40 % progress, remaining status, localFrame = file URL, caption = folder).
        #expect(rows[0].still == backdrop)
        #expect(rows[0].localFrame == localURL)
        #expect(rows[0].isResumable && !rows[0].isWatched)
        #expect(abs((rows[0].progress ?? 0) - 0.4) < 1e-9)
        if case .remaining = rows[0].status {} else { Issue.record("Expected remaining status for in-progress film row") }
        #expect(rows[0].caption == TitleDetailFormat.folder(of: localURL))

        // Row 1: duration 0 with resume position -> no bar, no status text (reuses existing nothing).
        #expect(rows[1].isResumable && !rows[1].isWatched)
        #expect(rows[1].progress == nil)
        #expect(rows[1].status == .none)

        // Row 2: drive copy -> watched, no progress bar, caption = drive name, localFrame = nil.
        #expect(rows[2].isWatched && !rows[2].isResumable)
        #expect(rows[2].progress == nil)
        #expect(rows[2].status == .watched)
        #expect(rows[2].caption == "演示云盘")
        #expect(rows[2].localFrame == nil)

        // Pure picture priority order: backdrop -> extracted frame -> poster -> none.
        #expect(TitleDetailFiles.pictureSource(for: rows[0], hasBackdropImage: true, hasDrivePicture: false, hasLocalFrameImage: true, hasPosterImage: true) == .backdrop(backdrop))
        #expect(TitleDetailFiles.pictureSource(for: rows[0], hasBackdropImage: false, hasDrivePicture: false, hasLocalFrameImage: true, hasPosterImage: true) == .localFrame(localURL))
        #expect(TitleDetailFiles.pictureSource(for: rows[0], hasBackdropImage: false, hasDrivePicture: false, hasLocalFrameImage: false, hasPosterImage: true) == .poster)
        #expect(TitleDetailFiles.pictureSource(for: rows[0], hasBackdropImage: false, hasDrivePicture: false, hasLocalFrameImage: false, hasPosterImage: false) == .none)

        // Drive row picture priority: backdrop -> drivePicture -> poster -> none (never localFrame).
        let driveLocal = TitleDetailLocal(
            titleKey: "drive-film", displayTitle: "雾港的回声", year: 1995, kind: .film,
            files: [driveCopy], preferredFileID: 10, pinnedFileID: 10, isDrive: true
        )
        let driveRow = TitleDetailFiles.rows(local: driveLocal, tmdb: tmdb, missing: [], drives: drives, driveName: "演示云盘")[0]
        #expect(driveRow.isDrive && driveRow.localFrame == nil && driveRow.caption == "演示云盘")
        #expect(TitleDetailFiles.pictureSource(for: driveRow, hasBackdropImage: true, hasDrivePicture: true, hasLocalFrameImage: true, hasPosterImage: true) == .backdrop(backdrop))
        #expect(TitleDetailFiles.pictureSource(for: driveRow, hasBackdropImage: false, hasDrivePicture: true, hasLocalFrameImage: true, hasPosterImage: true) == .drivePicture(fileID: 10, order: 0))
        #expect(TitleDetailFiles.pictureSource(for: driveRow, hasBackdropImage: false, hasDrivePicture: false, hasLocalFrameImage: true, hasPosterImage: true) == .poster)
        #expect(TitleDetailFiles.pictureSource(for: driveRow, hasBackdropImage: false, hasDrivePicture: false, hasLocalFrameImage: true, hasPosterImage: false) == .none)

        // Model helper `fileRowImage(for:)` resolves the exact same order.
        let bgImg = makeTestImage(color: .systemRed)
        let frameImg = makeTestImage(color: .systemGreen)
        let posterImg = makeTestImage(color: .systemBlue)
        let homeTitle = HomeTitle(
            key: local.titleKey, memberKeys: [local.titleKey], displayTitle: local.displayTitle,
            kind: .film, guess: .film, year: 1995,
            items: [HomeItem(id: 20, url: localURL, title: "Harbor Echo", season: nil, episode: nil, duration: 6000, resumePosition: 2400, watched: false, lastPlayed: Self.epoch)],
            resumeItem: HomeItem(id: 20, url: localURL, title: "Harbor Echo", season: nil, episode: nil, duration: 6000, resumePosition: 2400, watched: false, lastPlayed: Self.epoch),
            lastPlayed: Self.epoch, progress: 0.4, isFinished: false, isUnfinished: true, remainingSeconds: 3600, caption: .year(1995), canReveal: true
        )
        let modelAll = TitleDetailModel(title: homeTitle, home: nil, fixture: TitleDetailFixture(
            local: local, images: [backdrop: bgImg], frames: [localURL: frameImg], poster: posterImg
        ))
        #expect(modelAll.fileRowImage(for: rows[0]) === bgImg)
        let modelNoBg = TitleDetailModel(title: homeTitle, home: nil, fixture: TitleDetailFixture(
            local: local, images: [:], frames: [localURL: frameImg], poster: posterImg
        ))
        #expect(modelNoBg.fileRowImage(for: rows[0]) === frameImg)
        let modelPosterOnly = TitleDetailModel(title: homeTitle, home: nil, fixture: TitleDetailFixture(
            local: local, images: [:], frames: [:], poster: posterImg
        ))
        #expect(modelPosterOnly.fileRowImage(for: rows[0]) === posterImg)
        let modelNone = TitleDetailModel(title: homeTitle, home: nil, fixture: TitleDetailFixture(
            local: local, images: [:], frames: [:], hidesPoster: true
        ))
        #expect(modelNone.fileRowImage(for: rows[0]) == nil)

        // Tie-breaking by path ascending when lastPlayed is equal/nil.
        let pathB = URL(fileURLWithPath: "/Volumes/Z/Harbor Echo.mkv")
        let pathA = URL(fileURLWithPath: "/Volumes/A/Harbor Echo.mkv")
        let fileB = TitleDetailFile(id: 2, url: pathB, title: "B")
        let fileA = TitleDetailFile(id: 3, url: pathA, title: "A")
        let fileHead = TitleDetailFile(id: 1, url: URL(fileURLWithPath: "/Volumes/M/Harbor Echo.mkv"), title: "Head")
        let tieLocal = TitleDetailLocal(titleKey: "k", displayTitle: "雾港的回声", kind: .film, files: [fileB, fileHead, fileA], preferredFileID: 1)
        #expect(TitleDetailFiles.rows(local: tieLocal, missing: []).map(\.id) == [1, 3, 2])
    }

    // MARK: 6. Home film header marks all copies both ways

    @Test @MainActor func homeFilmHeaderMarkAppliesToAllCopiesBothWays() async throws {
        let root = try ArtworkTestSupport.scratchFolder("film-mark-all-copies")
        defer { try? FileManager.default.removeItem(at: root) }

        let drives = FakeFilmDrives(host: "drive.example.invalid", id: "drive-1", name: "演示云盘")
        let localURL = try makeTempFile(in: root, name: "Harbor Echo (1995).mkv", modifiedAt: Self.epoch.addingTimeInterval(-120))
        let driveURL = try #require(URL(string: "https://drive.example.invalid/movies/Harbor%20Echo%20(1995).mkv"))

        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"), drives: drives)
        let store = try #require(library.artworkStore)
        let db = try #require(library.database)

        let stamp = Self.epoch.timeIntervalSince1970
        let localSrc = MediaSource(url: localURL, kind: .file, title: "Harbor Echo (1995)")
        var driveSrc = MediaSource(url: driveURL, kind: .url, title: "Harbor Echo (1995)")
        driveSrc.driveID = "drive-1"
        _ = library.setWatched([localSrc], watched: false, persistHistory: true)
        library.saveResumePosition(source: localSrc, seconds: 1_800, duration: 6_000)
        _ = library.setWatched([driveSrc], watched: false, persistHistory: true)
        library.saveResumePosition(source: driveSrc, seconds: 600, duration: 6_000)

        let localID = try #require(library.item(for: localURL)?.id)
        let driveRow = try #require(try db.query("SELECT id FROM media WHERE path = ?", [.text(MediaLibrary.playbackPath(for: driveSrc))]).first)
        let driveID = try #require(driveRow["id"]?.intValue)
        let key = "harborecho|1995"
        try store.saveIdentity(MediaIdentityRecord(mediaID: localID, parsed: MediaTitleParser.parse(url: localURL), identifiedAt: Self.epoch))
        try store.saveIdentity(MediaIdentityRecord(mediaID: driveID, parsed: MediaTitleParser.parse(path: driveURL.path), identifiedAt: Self.epoch))
        _ = stamp

        let preferences = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"))
        preferences.value.persistHistory = true
        preferences.value.onlinePosterMatching = false

        let home = FlayerHomeService(
            library: library,
            preferences: preferences,
            online: nil,
            builder: HomeModelBuilder(fileExists: { FileManager.default.fileExists(atPath: $0.path) }, acceptsRemote: { drives.owns($0) }),
            discoverer: TitleDetailFolderDiscoverer(cacheLifetime: 0),
            drives: drives,
            isPassive: false
        )
        defer {
            home.model.reader.close()
            store.close()
            library.close()
        }
        await home.model.refreshAndWait()

        let tile = try #require(home.model.model.allTitles.first(where: { $0.key == key }))
        #expect(tile.items.count == 2)

        let model = TitleDetailModel(title: tile, home: home)
        await model.run()
        #expect(model.local.files.count == 2)
        #expect(!TitleDetailCard.isHeaderWatched(file: model.local.playbackFile))

        // Mark watched -> BOTH copies become watched with resume_position = 0.
        let watchedRes = await model.markFilmWatchedAndReload(true)
        #expect(watchedRes.marked.count == 2)
        #expect(model.local.files.allSatisfy { $0.isWatched && !$0.isResumable })
        #expect(TitleDetailCard.isHeaderWatched(file: model.local.playbackFile))
        let homeAfterWatch = try #require(home.model.model.allTitles.first(where: { $0.key == key }))
        #expect(homeAfterWatch.isFinished && !homeAfterWatch.isUnfinished)

        // Toggle back to unwatched -> BOTH copies become unwatched with resume_position = 0.
        let unwatchedRes = await model.markFilmWatchedAndReload(false)
        #expect(unwatchedRes.marked.count == 2)
        #expect(model.local.files.allSatisfy { !$0.isWatched && !$0.isResumable && !$0.watched })
        #expect(!TitleDetailCard.isHeaderWatched(file: model.local.playbackFile))
        let homeAfterUnwatch = try #require(home.model.model.allTitles.first(where: { $0.key == key }))
        #expect(!homeAfterUnwatch.isFinished && !homeAfterUnwatch.isUnfinished)
    }

    // MARK: 7. NASBrowserState.markDetailEntry uses captured folder and reports all refusals

    @Test @MainActor func markDetailEntryUsesCapturedFolderAndReportsEveryRefusalInsteadOfSilentReturn() async throws {
        final class RecordingWatchStore: DriveWatchStateStore, @unchecked Sendable {
            private let lock = NSLock()
            var nextResult: DriveMarkResult?
            var markedCalls: [(paths: [String], watched: Bool)] = []
            var rows: [String: DriveWatchState] = [:]

            func watchStates(for paths: [String]) async -> [String: DriveWatchState] {
                lock.withLock {
                    var out: [String: DriveWatchState] = [:]
                    for p in paths { if let s = rows[p] { out[p] = s } }
                    return out
                }
            }

            func setWatched(_ sources: [MediaSource], watched: Bool) async -> DriveMarkResult {
                lock.withLock {
                    let paths = sources.map(\.url.absoluteString)
                    markedCalls.append((paths, watched))
                    if let fixed = nextResult { return fixed }
                    for p in paths { rows[p] = DriveWatchState(watched: watched) }
                    return DriveMarkResult(marked: paths, notMarked: [], historyOff: false)
                }
            }

            func changes() async -> AsyncStream<Void> {
                AsyncStream { $0.finish() }
            }
        }

        final class UnresolvableListing: DriveBrowserListing, @unchecked Sendable {
            var resolveSource = true
            func list(_ folder: DriveFolderRef) async throws -> [NetworkShareEntry] { [] }
            func stableSource(for entry: NetworkShareEntry, in folder: DriveFolderRef) -> MediaSource? {
                guard resolveSource else { return nil }
                var src = MediaSource(url: entry.url, kind: .url, title: entry.name)
                src.driveID = "drive-1"
                return src
            }
        }

        let dir = try ArtworkTestSupport.scratchFolder("drive-mark-detail-entry")
        defer { try? FileManager.default.removeItem(at: dir) }

        let env = NASBrowserEnvironment(
            mounter: NetFSShareMounter(), playlist: PlaylistStore(fileURL: dir.appendingPathComponent("queue.json")),
            open: { _ in }, openItem: { _, _ in }, loadSubtitle: { _ in },
            makeClient: { MediaServerClient(account: $0, tokens: MemoryMediaServerTokenStore(), deviceID: "test") },
            probe: { _ in throw CancellationError() }, dismiss: {}, mountedVolumes: { [] }, drives: { [] }
        )
        let listing = UnresolvableListing()
        let watch = RecordingWatchStore()
        let state = NASBrowserState(
            environment: env,
            services: DriveBrowserServices(listing: listing, watch: watch, pictures: FakeDrivePictureService(), lookup: FakeDriveOnlineLookup())
        )
        let base = "https://drive.example/dav/Movies/"
        let filmEntry = NetworkShareEntry(url: URL(string: base + "HarborEcho.mkv")!, name: "HarborEcho.mkv", kind: .media, size: 1_000_000, modified: nil)
        let folderEntry = NetworkShareEntry(url: URL(string: base + "Sub/")!, name: "Sub", kind: .folder, size: nil, modified: nil)
        let root = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
        state.seedForSnapshot(
            selection: .drive("webdav-home"),
            path: [
                .init(title: "Home", target: .remote(root)),
                .init(title: "Movies", target: .remote(RemoteDriveFolder(url: URL(string: base)!)))
            ],
            files: [filmEntry]
        )
        state.recordsHistory = { true }
        var refusedCount = 0
        state.onMarkRefused = { refusedCount += 1 }

        // Open detail while in Movies folder; binding captures `folder`.
        state.showDetail(filmEntry)
        let binding = try #require(state.detail?.binding)
        let pinnedFile = try #require(binding.local.playbackFile)

        // Now clear `path` so `currentFolderRef` becomes `nil` (root / after navigation).
        state.seedForSnapshot(selection: nil, path: [], files: [])
        #expect(state.currentFolderRef == nil)

        // Marking via the binding still succeeds using the captured folder!
        binding.setWatched(pinnedFile, true)
        for _ in 0..<40 {
            if watch.markedCalls.count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(watch.markedCalls.count == 1)
        #expect(watch.markedCalls[0].watched == true)
        #expect(refusedCount == 0)

        // Refusal 1: history off -> fires `onMarkRefused` (no silent return).
        state.recordsHistory = { false }
        state.markDetailEntry(filmEntry, in: nil, stableSource: nil, watched: true)
        #expect(refusedCount == 1)
        state.recordsHistory = { true }

        // Refusal 2: services == nil -> fires `onMarkRefused`.
        let noServicesState = NASBrowserState(environment: env, services: nil)
        noServicesState.recordsHistory = { true }
        noServicesState.onMarkRefused = { refusedCount += 1 }
        noServicesState.markDetailEntry(filmEntry, in: nil, stableSource: nil, watched: true)
        #expect(refusedCount == 2)

        // Refusal 3: non-markable entry (folder) -> fires `onMarkRefused`.
        state.markDetailEntry(folderEntry, in: nil, stableSource: nil, watched: true)
        #expect(refusedCount == 3)

        // Refusal 4: `stableSource` cannot be resolved (`folder == nil` and `stableSource == nil`) -> fires `onMarkRefused`.
        state.markDetailEntry(filmEntry, in: nil, stableSource: nil, watched: true)
        #expect(refusedCount == 4)

        // Refusal 5: store returns empty `marked` with empty `notMarked` -> fires `onMarkRefused`.
        watch.nextResult = DriveMarkResult(marked: [], notMarked: [], historyOff: false)
        var explicitSource = MediaSource(url: filmEntry.url, kind: .url, title: filmEntry.name)
        explicitSource.driveID = "drive-1"
        state.markDetailEntry(filmEntry, in: nil, stableSource: explicitSource, watched: true)
        for _ in 0..<40 {
            if refusedCount == 5 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(refusedCount == 5)
    }
    @Test @MainActor func truncatedProbeCannotErasePreviouslyReachedPosition() throws {
        let root = try ArtworkTestSupport.scratchFolder("film-short-probe")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let db = try #require(library.database)
        let url = root.appendingPathComponent("归航.mkv")
        try db.run("""
          INSERT INTO media(path,title,kind,date_added,last_played,play_count,duration,resume_position,watched)
          VALUES(?,'归航','file',1,1,1,0,6034,0)
          """, [.text(url.standardizedFileURL.path)])
        #expect(!library.repairLocalDuration(url: url, duration: 1600, persistHistory: true))
        let before = try #require(library.item(for: url))
        #expect(!before.watched && before.duration == 0 && before.resumePosition == 6034)
        #expect(library.repairLocalDuration(url: url, duration: 6065, persistHistory: true))
        #expect(library.item(for: url)?.watched == true)
    }

}
