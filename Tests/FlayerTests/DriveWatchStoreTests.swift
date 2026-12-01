import Foundation
import Testing
@testable import Flayer

private struct CanonicalDriveProvider: RemoteDriveProvider {
    let id = "custom-drive"
    let displayName = "Custom Drive"
    let rootFolder = RemoteDriveFolder(url: URL(string: "https://drive.example/root/")!)

    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] { [] }

    func stableSource(for entry: NetworkShareEntry) -> MediaSource {
        let canonical = URL(string: "https://drive.example/items/" + (entry.itemID ?? entry.name))!
        var source = MediaSource(url: canonical, kind: .url, title: entry.url.deletingPathExtension().lastPathComponent)
        source.driveID = id
        return source
    }

    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
        throw URLError(.notConnectedToInternet)
    }

    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL {
        throw URLError(.notConnectedToInternet)
    }

    func ownership(of url: URL) -> Int? { url.host == "drive.example" ? 1 : nil }
}

private func isCurrentlyOnMainThread() -> Bool {
    Thread.isMainThread
}

@MainActor private final class HistorySwitchBox {
    var on = true
}

private final class StatRecorder: @unchecked Sendable {
    struct Call: Sendable {
        var url: URL
        var onMainThread: Bool
    }
    private let lock = NSLock()
    private var entries: [Call] = []

    func record(url: URL, onMainThread: Bool) {
        lock.lock()
        entries.append(Call(url: url, onMainThread: onMainThread))
        lock.unlock()
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

/// Awaits the first element of `stream`, failing cleanly after `timeout` instead of hanging if a yield is missing.
/// In the passing path the stream task completes immediately without waiting on `timeout`.
private func waitForYield(on stream: AsyncStream<Void>, timeout: Duration = .seconds(2)) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next() != nil
        }
        group.addTask {
            do { try await Task.sleep(for: timeout) } catch { return false }
            return false
        }
        let first = await group.next() ?? false
        group.cancelAll()
        return first
    }
}

@MainActor
private final class WatchChangeRecorder {
    private(set) var count = 0
    private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var task: Task<Void, Never>?

    init(stream: AsyncStream<Void>) {
        task = Task { @MainActor [weak self] in
            for await _ in stream {
                guard let self else { break }
                self.count += 1
                self.resumeWaiters()
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        let pending = waiters
        waiters.removeAll()
        for entry in pending { entry.continuation.resume() }
    }

    /// Waits until `count >= target`, returning `false` after `timeout` instead of hanging when a yield is missing.
    func waitForCount(_ target: Int, timeout: Duration = .seconds(2)) async -> Bool {
        if count >= target { return true }
        let (signal, signalContinuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let observer = Task { @MainActor in
            await withCheckedContinuation { continuation in
                if self.count >= target {
                    continuation.resume()
                } else {
                    self.waiters.append((target, continuation))
                }
            }
            signalContinuation.yield()
            signalContinuation.finish()
        }
        let ok = await waitForYield(on: signal, timeout: timeout)
        observer.cancel()
        return ok && count >= target
    }

    private func resumeWaiters() {
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for entry in waiters {
            if count >= entry.target {
                entry.continuation.resume()
            } else {
                remaining.append(entry)
            }
        }
        waiters = remaining
    }
}

@MainActor
private func makeTempLibrary() throws -> (root: URL, library: MediaLibrary) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("Flayer-DriveWatchStore-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
    return (root, library)
}

@MainActor
@Suite("Drive watch store and stable identity", .serialized)
struct DriveWatchStoreTests {

    // MARK: - B2: Stable identity equality

    @Test func webDAVIdentityLibraryPathMatchesPlaybackKeyWithoutNetwork() async throws {
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        let base = URL(string: "https://drive.example/dav/")!
        let provider = WebDAVDriveProvider(id: "webdav-home", displayName: "Home", baseURL: base, credentials: { nil })
        let listing = LiveDriveListing(drives: { [provider] })
        let folder = DriveFolderRef(source: .remote(driveID: provider.id), url: base.appendingPathComponent("Show/", isDirectory: true))
        let entry = NetworkShareEntry(
            url: URL(string: "https://drive.example/dav/Show/Episode%201.mkv")!,
            name: "Episode 1.mkv", kind: .media, size: 42_000,
            modified: Date(timeIntervalSince1970: 1_700_000_000))

        let stable = try #require(listing.stableSource(for: entry, in: folder))
        let identity = try #require(listing.identity(for: entry, in: folder))
        let played = try await provider.playbackSource(for: entry)
        #expect(stable.url == played.url)
        #expect(stable.kind == played.kind)
        #expect(stable.title == played.title)
        #expect(stable.driveID == played.driveID && stable.driveID == provider.id)
        #expect(stable.headers.isEmpty)

        // Follow the real playback write path (`MediaPersistence.resumeSource` -> `notePlaybackOpened` -> `saveResumePosition`).
        let saved = try #require(MediaPersistence.resumeSource(played))
        library.notePlaybackOpened(source: played, resumeSource: saved)
        library.saveResumePosition(source: saved, seconds: 185, duration: 1_440)

        let db = try #require(library.database)
        let dbPath = try #require(try db.scalarString("SELECT path FROM media LIMIT 1"))
        #expect(identity.libraryPath == MediaLibrary.playbackPath(for: saved))
        #expect(identity.libraryPath == dbPath)

        let store = LiveDriveWatchStore(library: library, recordsHistory: { true })
        let states = await store.watchStates(for: [identity.libraryPath])
        let state = try #require(states[identity.libraryPath])
        #expect(state.watched == false)
        #expect(state.position == 185)
        #expect(state.duration == 1_440)
        #expect(state.lastPlayed != nil)
    }

    @Test func mountedShareIdentityLibraryPathMatchesPlaybackKey() async throws {
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        let shareRoot = root.appendingPathComponent("MountedShare", isDirectory: true)
        let showDir = shareRoot.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(at: showDir, withIntermediateDirectories: true)
        let realFile = showDir.appendingPathComponent("Episode 2.mkv")
        try Data([1, 2, 3, 4]).write(to: realFile)
        // Non-standardized URL pointing at the same file tests standardized path matching.
        let unstandardizedURL = URL(fileURLWithPath: shareRoot.path + "/Show/../Show/Episode 2.mkv")

        let shareID = UUID(uuidString: "00000000-0000-0000-0000-000000000042")!
        let folder = DriveFolderRef(source: .share(shareID), url: showDir)
        let entry = NetworkShareEntry(url: unstandardizedURL, name: "Episode 2.mkv", kind: .media, size: 4, modified: nil)
        let listing = LiveDriveListing(drives: { [] })
        let identity = try #require(listing.identity(for: entry, in: folder))

        let played = MediaSource(url: realFile, kind: .file)
        let saved = try #require(MediaPersistence.resumeSource(played))
        library.notePlaybackOpened(source: played, resumeSource: saved)
        library.saveResumePosition(source: saved, seconds: 240)

        let db = try #require(library.database)
        let dbPath = try #require(try db.scalarString("SELECT path FROM media LIMIT 1"))
        #expect(identity.libraryPath == MediaLibrary.playbackPath(for: saved))
        #expect(identity.libraryPath == dbPath)

        let store = LiveDriveWatchStore(library: library, recordsHistory: { true })
        let states = await store.watchStates(for: [identity.libraryPath])
        let state = try #require(states[identity.libraryPath])
        #expect(state.position == 240)
        #expect(state.watched == false)
    }

    @Test func liveListingDelegatesToProviderStableSourceWithoutCallingPlaybackSource() throws {
        let provider = CanonicalDriveProvider()
        let listing = LiveDriveListing(drives: { [provider] })
        let folder = DriveFolderRef(source: .remote(driveID: provider.id), url: provider.rootFolder.url)
        let entry = NetworkShareEntry(
            url: URL(string: "https://drive.example/root/Listing%20Name.mkv")!,
            name: "Listing Name.mkv", kind: .media, size: 100, modified: nil, itemID: "opaque-99")

        let stable = try #require(listing.stableSource(for: entry, in: folder))
        #expect(stable.url.absoluteString == "https://drive.example/items/opaque-99")
        #expect(stable.driveID == provider.id)
        #expect(listing.identity(for: entry, in: folder)?.libraryPath == "https://drive.example/items/opaque-99")

        // Folders and subtitles still produce no stable source.
        #expect(listing.stableSource(for: NetworkShareEntry(url: entry.url, name: "Sub", kind: .folder, size: nil, modified: nil), in: folder) == nil)
        #expect(listing.stableSource(for: NetworkShareEntry(url: entry.url, name: "a.srt", kind: .subtitle, size: 1, modified: nil), in: folder) == nil)
    }

    // MARK: - B3 / B10: Batch watch state, off-main-actor execution, video size and track counts

    @Test func batchReadOf1200PathsRunsInThreeQueriesOffTheMainActorAndOmitsMissingPaths() async throws {
        #expect(isCurrentlyOnMainThread())
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        let db = try #require(library.database)
        let storedCount = 800
        let totalCount = 1_200
        let now = 1_700_000_000.0
        var paths: [String] = []
        paths.reserveCapacity(totalCount)

        try db.transaction {
            for index in 0..<totalCount {
                let path = String(format: "https://drive.example/dav/Batch/Ep%04d.mkv", index)
                paths.append(path)
                guard index < storedCount else { continue }
                let watched: Int64 = index.isMultiple(of: 3) ? 1 : 0
                let position: Double = watched == 1 ? 0 : Double((index % 5) * 60)
                let duration = 1_440.0
                let lastPlayed = now + Double(index)
                try db.run("""
                    INSERT INTO media (path, title, kind, container, duration, width, height, file_size,
                                       date_added, last_played, play_count, resume_position, watched)
                    VALUES (?, ?, 'url', 'mkv', ?, 1920, 1080, 1000, ?, ?, 1, ?, ?)
                    """, [.text(path), .text("Ep\(index)"), .real(duration), .real(now),
                         .real(lastPlayed), .real(position), .integer(watched)])
            }
        }

        let store = LiveDriveWatchStore(library: library, recordsHistory: { true })
        let queriesBefore = library.watchStateQueryCount
        let states = await store.watchStates(for: paths)
        let queriesDelta = library.watchStateQueryCount - queriesBefore

        #expect(queriesDelta == 3, "1 200 paths in batches of 500 must run 3 SQL queries (got \(queriesDelta))")
        #expect(library.watchStateMainThreadQueryCount == 0, "watchStates must never run SQL on the main thread")
        #expect(states.count == storedCount)

        for index in 0..<storedCount {
            let state = try #require(states[paths[index]], "missing stored path at \(index)")
            let expectedWatched = index.isMultiple(of: 3)
            let expectedPos = expectedWatched ? 0.0 : Double((index % 5) * 60)
            #expect(state.watched == expectedWatched)
            #expect(state.position == (expectedPos > 0 ? expectedPos : nil))
            #expect(state.duration == 1_440)
            #expect(state.lastPlayed == Date(timeIntervalSince1970: now + Double(index)))
            #expect(state.videoWidth == 1920 && state.videoHeight == 1080)
        }
        for index in storedCount..<totalCount {
            #expect(states[paths[index]] == nil, "missing path \(index) must be absent")
        }
    }

    @Test func batchReadReturnsVideoDimensionsAndAudioSubtitleTrackCounts() async throws {
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        let driveURL = URL(string: "https://drive.example/dav/Show/Ep01.mkv")!
        var driveSource = MediaSource(url: driveURL, kind: .url, title: "Ep01")
        driveSource.driveID = "webdav-home"
        let driveSaved = try #require(MediaPersistence.resumeSource(driveSource))
        library.notePlaybackOpened(source: driveSource, resumeSource: driveSaved)
        library.saveResumePosition(source: driveSaved, seconds: 320, duration: 1_500)

        // Store width/height (as metadata probe does) and record embedded track counts (ignoring external tracks).
        let db = try #require(library.database)
        let drivePath = MediaLibrary.playbackPath(for: driveSaved)
        try db.run("UPDATE media SET width = 3840, height = 2160 WHERE path = ?", [.text(drivePath)])
        let tracks: [FlayerTrack] = [
            FlayerTrack(id: .init(kind: .video, raw: "1"), title: "HEVC"),
            FlayerTrack(id: .init(kind: .audio, raw: "1"), title: "Japanese"),
            FlayerTrack(id: .init(kind: .audio, raw: "2"), title: "English"),
            FlayerTrack(id: .init(kind: .subtitle, raw: "1"), title: "zh-Hans"),
            FlayerTrack(id: .init(kind: .subtitle, raw: "2"), title: "English"),
            FlayerTrack(id: .init(kind: .subtitle, raw: "3"), title: "Japanese"),
            FlayerTrack(id: .init(kind: .subtitle, raw: "4"), title: "External", isExternal: true),
        ]
        library.recordTrackCounts(for: driveSource, tracks: tracks)

        // Second file: probed with 1 audio and 0 subtitle tracks.
        let zeroSubURL = URL(string: "https://drive.example/dav/Show/Ep02.mkv")!
        var zeroSubSource = MediaSource(url: zeroSubURL, kind: .url, title: "Ep02")
        zeroSubSource.driveID = "webdav-home"
        let zeroSubSaved = try #require(MediaPersistence.resumeSource(zeroSubSource))
        library.notePlaybackOpened(source: zeroSubSource, resumeSource: zeroSubSaved)
        library.recordTrackCounts(for: zeroSubSource, tracks: [FlayerTrack(id: .init(kind: .audio, raw: "1"), title: "Stereo")])
        let zeroSubPath = MediaLibrary.playbackPath(for: zeroSubSaved)

        // Third file: never probed (no row in media_track_counts, width/height = 0).
        let unprobedURL = URL(string: "https://drive.example/dav/Show/Ep03.mkv")!
        var unprobedSource = MediaSource(url: unprobedURL, kind: .url, title: "Ep03")
        unprobedSource.driveID = "webdav-home"
        let unprobedSaved = try #require(MediaPersistence.resumeSource(unprobedSource))
        library.notePlaybackOpened(source: unprobedSource, resumeSource: unprobedSaved)
        let unprobedPath = MediaLibrary.playbackPath(for: unprobedSaved)

        let states = await library.watchStates(for: [drivePath, zeroSubPath, unprobedPath])
        let first = try #require(states[drivePath])
        #expect(first.videoWidth == 3840 && first.videoHeight == 2160)
        #expect(first.audioTrackCount == 2 && first.subtitleTrackCount == 3)
        #expect(first.position == 320 && first.duration == 1_500)

        let second = try #require(states[zeroSubPath])
        #expect(second.audioTrackCount == 1 && second.subtitleTrackCount == 0)
        #expect(second.videoWidth == nil && second.videoHeight == nil)

        let third = try #require(states[unprobedPath])
        #expect(third.audioTrackCount == nil && third.subtitleTrackCount == nil)
        #expect(third.videoWidth == nil && third.videoHeight == nil)
    }

    @Test func batchReadsStaySafeConcurrentlyWithPlaybackWrites() async throws {
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        var sources: [MediaSource] = []
        var paths: [String] = []
        for index in 0..<20 {
            var source = MediaSource(url: URL(string: "https://drive.example/dav/Concurrent/Ep\(index).mkv")!, kind: .url, title: "Ep\(index)")
            source.driveID = "webdav-home"
            sources.append(source)
            paths.append(MediaLibrary.playbackPath(for: source))
        }

        let readerTask = Task.detached { () -> Int in
            var reads = 0
            for _ in 0..<25 {
                _ = await library.watchStates(for: paths)
                reads += 1
            }
            return reads
        }

        for (index, source) in sources.enumerated() {
            let saved = try #require(MediaPersistence.resumeSource(source))
            library.notePlaybackOpened(source: source, resumeSource: saved)
            library.saveResumePosition(source: saved, seconds: Double(index * 15 + 10), duration: 1_200)
        }

        #expect(await readerTask.value == 25)
        #expect(library.watchStateMainThreadQueryCount == 0)
        let final = await library.watchStates(for: paths)
        #expect(final.count == sources.count)
        #expect(final[paths[10]]?.position == 160)
    }

    // MARK: - B4: Batch marking, never-played rows, history off, transaction atomicity

    @Test func markingInsertsNeverPlayedDriveFilesAndUnmarkingClearsPosition() async throws {
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        var freshA = MediaSource(url: URL(string: "https://drive.example/dav/Show/Fresh%20A.mkv")!, kind: .url, title: "Fresh A")
        freshA.driveID = "webdav-home"
        var freshB = MediaSource(url: URL(string: "https://drive.example/dav/Show/Fresh%20B.mp4")!, kind: .url, title: "Fresh B")
        freshB.driveID = "webdav-home"
        var played = MediaSource(url: URL(string: "https://drive.example/dav/Show/Played.mkv")!, kind: .url, title: "Played")
        played.driveID = "webdav-home"

        let savedPlayed = try #require(MediaPersistence.resumeSource(played))
        library.notePlaybackOpened(source: played, resumeSource: savedPlayed)
        library.saveResumePosition(source: savedPlayed, seconds: 420, duration: 1_200)
        let db = try #require(library.database)
        let playedPath = MediaLibrary.playbackPath(for: played)
        try db.run("UPDATE media SET width = 1920, height = 1080 WHERE path = ?", [.text(playedPath)])
        library.recordTrackCounts(for: played, tracks: [
            FlayerTrack(id: .init(kind: .audio, raw: "1"), title: "AAC"),
            FlayerTrack(id: .init(kind: .subtitle, raw: "1"), title: "SRT"),
        ])

        let freshAPath = MediaLibrary.playbackPath(for: freshA)
        let freshBPath = MediaLibrary.playbackPath(for: freshB)
        let store = LiveDriveWatchStore(library: library, recordsHistory: { true })

        // Mark never-played files as watched: rows are inserted with title/kind/container and read back watched.
        let markResult = await store.setWatched([freshA, freshB], watched: true)
        #expect(markResult == DriveMarkResult(marked: [freshAPath, freshBPath]))
        let afterMark = await store.watchStates(for: [freshAPath, freshBPath])
        #expect(afterMark[freshAPath]?.watched == true && afterMark[freshAPath]?.position == nil && afterMark[freshAPath]?.phase == .watched)
        #expect(afterMark[freshBPath]?.watched == true && afterMark[freshBPath]?.position == nil && afterMark[freshBPath]?.phase == .watched)

        let freshRow = try #require(try db.query("SELECT title, kind, container, last_played, play_count FROM media WHERE path = ?", [.text(freshBPath)]).first)
        #expect(freshRow["title"]?.stringValue == "Fresh B")
        #expect(freshRow["kind"]?.stringValue == "url")
        #expect(freshRow["container"]?.stringValue == "mp4")
        #expect(freshRow["last_played"] == .null)
        #expect(freshRow["play_count"]?.intValue == 0)

        // Unmarking an in-progress file clears BOTH watched and resume_position, while preserving duration, size and track counts.
        let unmarkResult = await store.setWatched([played, freshA], watched: false)
        #expect(unmarkResult == DriveMarkResult(marked: [playedPath, freshAPath]))
        let afterUnmark = await store.watchStates(for: [playedPath, freshAPath])
        let unmarkedPlayed = try #require(afterUnmark[playedPath])
        #expect(unmarkedPlayed.watched == false && unmarkedPlayed.position == nil && unmarkedPlayed.phase == .unwatched)
        #expect(unmarkedPlayed.duration == 1_200 && unmarkedPlayed.videoWidth == 1920 && unmarkedPlayed.videoHeight == 1080)
        #expect(unmarkedPlayed.audioTrackCount == 1 && unmarkedPlayed.subtitleTrackCount == 1)
        #expect(afterUnmark[freshAPath]?.watched == false && afterUnmark[freshAPath]?.position == nil)

        // Existing `markWatched(url:watched:)` keeps its legacy behaviour (keeps resume_position when unmarking).
        let legacyFile = root.appendingPathComponent("Legacy.mkv")
        try Data([1, 2, 3]).write(to: legacyFile)
        library.noteOpened(source: MediaSource(url: legacyFile))
        library.saveResumePosition(url: legacyFile, seconds: 250)
        library.markWatched(url: legacyFile, watched: false)
        #expect(library.resumePosition(for: legacyFile) == 250)
    }

    @Test func historyOffWritesNothingAndReturnsRefusal() async throws {
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        let db = try #require(library.database)
        var existing = MediaSource(url: URL(string: "https://drive.example/dav/Show/Existing.mkv")!, kind: .url, title: "Existing")
        existing.driveID = "webdav-home"
        let savedExisting = try #require(MediaPersistence.resumeSource(existing))
        library.notePlaybackOpened(source: existing, resumeSource: savedExisting)
        library.saveResumePosition(source: savedExisting, seconds: 150, duration: 900)

        var fresh = MediaSource(url: URL(string: "https://drive.example/dav/Show/NeverPlayed.mkv")!, kind: .url, title: "NeverPlayed")
        fresh.driveID = "webdav-home"

        let rowsBefore = try db.scalarInt("SELECT COUNT(*) FROM media")
        #expect(rowsBefore == 1)

        // Direct MediaLibrary call with persistHistory == false.
        #expect(library.setWatched([existing, fresh], watched: true, persistHistory: false) == .refusedHistoryOff)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == rowsBefore)

        // LiveDriveWatchStore with recordsHistory == false.
        let history = HistorySwitchBox()
        history.on = false
        let store = LiveDriveWatchStore(library: library, recordsHistory: { history.on })
        #expect(await store.setWatched([existing, fresh], watched: true) == .refusedHistoryOff)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == rowsBefore)

        let states = await store.watchStates(for: [MediaLibrary.playbackPath(for: existing), MediaLibrary.playbackPath(for: fresh)])
        #expect(states.count == 1)
        #expect(states[MediaLibrary.playbackPath(for: existing)]?.watched == false)
        #expect(states[MediaLibrary.playbackPath(for: existing)]?.position == 150)
    }

    @Test func setWatchedIsOneTransactionSoMidBatchFailureLeavesNothing() async throws {
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        var existing = MediaSource(url: URL(string: "https://drive.example/dav/Txn/01.mkv")!, kind: .url, title: "01")
        existing.driveID = "webdav-home"
        let savedExisting = try #require(MediaPersistence.resumeSource(existing))
        library.notePlaybackOpened(source: existing, resumeSource: savedExisting)
        library.saveResumePosition(source: savedExisting, seconds: 120, duration: 900)

        var freshFirst = MediaSource(url: URL(string: "https://drive.example/dav/Txn/02.mkv")!, kind: .url, title: "02")
        freshFirst.driveID = "webdav-home"
        var freshFailing = MediaSource(url: URL(string: "https://drive.example/dav/Txn/03-fail.mkv")!, kind: .url, title: "03-fail")
        freshFailing.driveID = "webdav-home"

        let existingPath = MediaLibrary.playbackPath(for: existing)
        let freshFirstPath = MediaLibrary.playbackPath(for: freshFirst)
        let freshFailingPath = MediaLibrary.playbackPath(for: freshFailing)

        let db = try #require(library.database)
        try db.execute("""
            CREATE TRIGGER abort_mid_batch BEFORE INSERT ON media
            WHEN NEW.path = '\(freshFailingPath)'
            BEGIN
                SELECT RAISE(ABORT, 'injected mid-batch failure');
            END;
            """)

        let result = library.setWatched([existing, freshFirst, freshFailing], watched: true, persistHistory: true)
        #expect(result.marked.isEmpty)
        #expect(result.notMarked == [existingPath, freshFirstPath, freshFailingPath])

        // The entire transaction rolled back: existing row is unchanged and neither new row was inserted.
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == 1)
        let states = await library.watchStates(for: [existingPath, freshFirstPath, freshFailingPath])
        #expect(states.keys.sorted() == [existingPath])
        #expect(states[existingPath]?.watched == false)
        #expect(states[existingPath]?.position == 120)
    }

    @Test func setWatchedRefusesVirtualAndCredentialedSources() async throws {
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        let virtualSource = MediaSource(url: URL(string: "https://server.example/stream.mkv")!, kind: .virtual, title: "Stream")
        var credentialed = MediaSource(url: URL(string: "https://drive.example/dav/Show/Ep1.mkv?token=fixture-secret")!, kind: .url, title: "Ep1")
        credentialed.driveID = "webdav-home"

        let result = library.setWatched([virtualSource, credentialed], watched: true, persistHistory: true)
        #expect(result.marked.isEmpty)
        #expect(result.notMarked.count == 2)
        let db = try #require(library.database)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == 0)
    }

    @Test func markingShareFilesNeverStatsDiskAndInsertsZeroSizeAndNullDateForNewRows() async throws {
        #expect(isCurrentlyOnMainThread())
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        let existingFile = root.appendingPathComponent("AlreadyInLibrary.mkv")
        try Data([1, 2, 3, 4]).write(to: existingFile)
        library.noteOpened(source: MediaSource(url: existingFile))

        let newFile = root.appendingPathComponent("NewOnShare.mkv")
        try Data([1, 2, 3, 4, 5, 6, 7]).write(to: newFile)

        // A share file path that does not exist on disk at all.
        let missingShareFile = root.appendingPathComponent("OfflineShare/MissingEpisode.mkv")

        let existingPath = MediaLibrary.playbackPath(for: MediaSource(url: existingFile))
        let newPath = MediaLibrary.playbackPath(for: MediaSource(url: newFile))
        let missingPath = MediaLibrary.playbackPath(for: MediaSource(url: missingShareFile))

        let db = try #require(library.database)
        let existingBefore = try #require(try db.query("SELECT file_size, date_modified FROM media WHERE path = ?", [.text(existingPath)]).first)

        let history = HistorySwitchBox()
        let store = LiveDriveWatchStore(library: library, recordsHistory: { history.on })

        // With history off, nothing is written.
        history.on = false
        #expect(await store.setWatched([MediaSource(url: newFile), MediaSource(url: missingShareFile)], watched: true) == .refusedHistoryOff)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM media") == 1)

        // With history on, marking never stats files on disk: new rows get size 0 and NULL date (probe or scan fills them later),
        // while existing rows keep their stored attributes untouched.
        history.on = true
        let result = await store.setWatched([
            MediaSource(url: existingFile),
            MediaSource(url: newFile),
            MediaSource(url: missingShareFile),
        ], watched: true)
        #expect(result == DriveMarkResult(marked: [existingPath, newPath, missingPath]))

        let existingAfter = try #require(try db.query("SELECT file_size, date_modified, watched FROM media WHERE path = ?", [.text(existingPath)]).first)
        #expect(existingAfter["file_size"] == existingBefore["file_size"])
        #expect(existingAfter["date_modified"] == existingBefore["date_modified"])
        #expect(existingAfter["watched"]?.intValue == 1)

        let newRow = try #require(try db.query("SELECT file_size, date_modified, watched, resume_position FROM media WHERE path = ?", [.text(newPath)]).first)
        #expect(newRow["file_size"]?.intValue == 0)
        #expect(newRow["date_modified"] == .null)
        #expect(newRow["watched"]?.intValue == 1)
        #expect(newRow["resume_position"]?.doubleValue == 0)

        let missingRow = try #require(try db.query("SELECT file_size, date_modified, watched, resume_position FROM media WHERE path = ?", [.text(missingPath)]).first)
        #expect(missingRow["file_size"]?.intValue == 0)
        #expect(missingRow["date_modified"] == .null)
        #expect(missingRow["watched"]?.intValue == 1)
        #expect(missingRow["resume_position"]?.doubleValue == 0)

        let states = await store.watchStates(for: [existingPath, newPath, missingPath])
        #expect(states[existingPath]?.phase == .watched)
        #expect(states[newPath]?.phase == .watched)
        #expect(states[missingPath]?.phase == .watched)
    }

    @Test func failedBatchReadRetriesOncePreservesPreviousStatesAndYieldsOnceForRecovery() async throws {
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        var sourceA = MediaSource(url: URL(string: "https://drive.example/dav/Failover/A.mkv")!, kind: .url, title: "A")
        sourceA.driveID = "webdav-home"
        var sourceB = MediaSource(url: URL(string: "https://drive.example/dav/Failover/B.mkv")!, kind: .url, title: "B")
        sourceB.driveID = "webdav-home"

        let savedB = try #require(MediaPersistence.resumeSource(sourceB))
        library.notePlaybackOpened(source: sourceB, resumeSource: savedB)
        library.saveResumePosition(source: savedB, seconds: 240, duration: 1_200)
        _ = library.setWatched([sourceA], watched: true, persistHistory: true)

        let pathA = MediaLibrary.playbackPath(for: sourceA)
        let pathB = MediaLibrary.playbackPath(for: sourceB)
        let store = LiveDriveWatchStore(library: library, recordsHistory: { true })

        let baseline = await store.watchStates(for: [pathA, pathB])
        #expect(baseline[pathA]?.phase == .watched)
        #expect(baseline[pathB]?.phase == .inProgress && baseline[pathB]?.position == 240)

        // Break the table so the read-only batch query fails on both attempt 1 and its single retry.
        let db = try #require(library.database)
        try db.execute("ALTER TABLE media RENAME TO media_broken")

        let recoveryChanges = await store.changes()
        let queriesBefore = library.watchStateQueryCount
        let duringFailure = await store.watchStates(for: [pathA, pathB])
        #expect(library.watchStateQueryCount - queriesBefore == 2, "failed batch must retry once")
        #expect(duringFailure == baseline, "failed batch must preserve previous states instead of flipping to unwatched")
        #expect(await waitForYield(on: recoveryChanges), "failed batch read must yield once so the browser retries")

        // A second consecutive failure must NOT yield again (prevents an infinite retry loop on a broken database).
        let notificationsBeforeSecondFail = library.watchStateNotificationCount
        let duringSecondFailure = await store.watchStates(for: [pathA, pathB])
        #expect(duringSecondFailure == baseline)
        // Drain main-actor tasks that an erroneous yield would have enqueued.
        await MainActor.run {}
        #expect(library.watchStateNotificationCount == notificationsBeforeSecondFail, "consecutive failure must not loop yields")

        // Restore the table, mutate A, and verify reads recover cleanly with fresh state (and reset failure-yield guard).
        try db.execute("ALTER TABLE media_broken RENAME TO media")
        _ = await store.setWatched([sourceA], watched: false)
        let recovered = await store.watchStates(for: [pathA, pathB])
        #expect(recovered[pathA]?.phase == .unwatched && recovered[pathA]?.watched == false)
        #expect(recovered[pathB]?.phase == .inProgress && recovered[pathB]?.position == 240)
    }

    // MARK: - Changes stream

    @Test func changesYieldsForMarkingResumePositionNinetyFivePercentRuleAndClearHistory() async throws {
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        let store = LiveDriveWatchStore(library: library, recordsHistory: { true })
        var source = MediaSource(url: URL(string: "https://drive.example/dav/Changes/Ep1.mkv")!, kind: .url, title: "Ep1")
        source.driveID = "webdav-home"
        let path = MediaLibrary.playbackPath(for: source)

        // 1. Marking via setWatched yields to every active listener.
        let markChanges = await store.changes()
        let secondListener = await store.changes()
        _ = await store.setWatched([source], watched: true)
        #expect(await waitForYield(on: markChanges))
        #expect(await waitForYield(on: secondListener))

        // Prepare a played file for resume-position checks.
        var played = MediaSource(url: URL(string: "https://drive.example/dav/Changes/Ep2.mkv")!, kind: .url, title: "Ep2")
        played.driveID = "webdav-home"
        let savedPlayed = try #require(MediaPersistence.resumeSource(played))
        let playedPath = MediaLibrary.playbackPath(for: savedPlayed)
        library.notePlaybackOpened(source: played, resumeSource: savedPlayed)

        // 2. Saving a resume position that moves by >= 1 s yields a change.
        let resumeChanges = await store.changes()
        library.saveResumePosition(source: savedPlayed, seconds: 120, duration: 600)
        #expect(await waitForYield(on: resumeChanges))
        let midState = try #require(await store.watchStates(for: [playedPath])[playedPath])
        #expect(midState.position == 120 && midState.watched == false)

        // 3. Automatic 95% watched rule yields even when stored position stays 0 (proving watched-flip alone yields).
        var freshForAutoWatch = MediaSource(url: URL(string: "https://drive.example/dav/Changes/Ep3.mkv")!, kind: .url, title: "Ep3")
        freshForAutoWatch.driveID = "webdav-home"
        let savedAuto = try #require(MediaPersistence.resumeSource(freshForAutoWatch))
        let autoPath = MediaLibrary.playbackPath(for: savedAuto)
        library.notePlaybackOpened(source: freshForAutoWatch, resumeSource: savedAuto)

        let autoWatchedChanges = await store.changes()
        library.saveResumePosition(source: savedAuto, seconds: 575, duration: 600)
        #expect(await waitForYield(on: autoWatchedChanges))
        let doneState = try #require(await store.watchStates(for: [autoPath])[autoPath])
        #expect(doneState.watched == true && doneState.position == nil && doneState.phase == .watched)

        // 4. clearHistory resets marks and yields a change.
        let clearChanges = await store.changes()
        library.clearHistory()
        #expect(await waitForYield(on: clearChanges))
        let clearedStates = await store.watchStates(for: [path, playedPath, autoPath])
        #expect(clearedStates.isEmpty)
    }

    @Test func saveResumePositionYieldsOnlyOnWatchedFlipDurationKnownOrOneSecondAccumulatedMove() async throws {
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        var source = MediaSource(url: URL(string: "https://drive.example/dav/Throttle/Ep1.mkv")!, kind: .url, title: "Ep1")
        source.driveID = "webdav-home"
        let saved = try #require(MediaPersistence.resumeSource(source))
        library.notePlaybackOpened(source: source, resumeSource: saved)

        let store = LiveDriveWatchStore(library: library, recordsHistory: { true })
        let recorder = WatchChangeRecorder(stream: await store.changes())
        defer { recorder.stop() }
        // Let the @MainActor consumer task start awaiting the stream.
        for _ in 0..<5 { await Task.yield() }

        // First save before 1 s when duration becomes known (NULL/0 -> 600): yields.
        let count0 = library.watchStateNotificationCount
        library.saveResumePosition(source: saved, seconds: 0.4, duration: 600)
        #expect(library.watchStateNotificationCount == count0 + 1)
        #expect(await recorder.waitForCount(1))

        // Move 0.4 -> 120.0 s (>= 1 s): yields.
        library.saveResumePosition(source: saved, seconds: 120.0, duration: 600)
        #expect(library.watchStateNotificationCount == count0 + 2)
        #expect(await recorder.waitForCount(2))

        // Idle/paused save (same 120.0 s) and sub-second saves below 1 s total drift (120.4, 120.8):
        // synchronously assert zero notifications (cannot pass late!).
        let countAt120 = library.watchStateNotificationCount
        library.saveResumePosition(source: saved, seconds: 120.0, duration: 600)
        library.saveResumePosition(source: saved, seconds: 120.4, duration: 600)
        library.saveResumePosition(source: saved, seconds: 120.8, duration: 600)
        #expect(library.watchStateNotificationCount == countAt120, "idle and sub-second saves under 1 s drift must not yield")

        // Next sub-second save pushes accumulated drift from last yielded position (120.0 -> 121.2 = 1.2 s >= 1 s): yields!
        library.saveResumePosition(source: saved, seconds: 121.2, duration: 600)
        #expect(library.watchStateNotificationCount == countAt120 + 1)
        #expect(await recorder.waitForCount(3))

        // Second file at position 0 -> 95% rule flips watched without changing stored position (0 -> 0): yields.
        var source2 = MediaSource(url: URL(string: "https://drive.example/dav/Throttle/Ep2.mkv")!, kind: .url, title: "Ep2")
        source2.driveID = "webdav-home"
        let saved2 = try #require(MediaPersistence.resumeSource(source2))
        library.notePlaybackOpened(source: source2, resumeSource: saved2)
        #expect(await recorder.waitForCount(4))

        let beforeAuto = library.watchStateNotificationCount
        library.saveResumePosition(source: saved2, seconds: 575.0, duration: 600)
        #expect(library.watchStateNotificationCount == beforeAuto + 1)
        #expect(await recorder.waitForCount(5))

        // Repeated save past 95% once already watched (watched stays true, position stays 0, duration already known):
        // synchronously assert zero notifications (cannot pass late!).
        let countAfterAuto = library.watchStateNotificationCount
        library.saveResumePosition(source: saved2, seconds: 585.0, duration: 600)
        #expect(library.watchStateNotificationCount == countAfterAuto, "repeated save on already-watched item must not yield")
    }

    @Test func subSecondResumeSavesAccumulateFromColdPathWithoutPriorYield() async throws {
        // groups:S2: starting from a cold path (no earlier yield in memory, e.g. fresh MediaLibrary after relaunch),
        // the first sub-second save records `previousPosition` as the baseline so subsequent sub-second saves
        // accumulate to >= 1.0 s and yield instead of comparing only to the immediately preceding save.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlayerColdAccumulate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = root.appendingPathComponent("library.sqlite")

        var source = MediaSource(url: URL(string: "https://drive.example/dav/Cold/Ep1.mkv")!, kind: .url, title: "Ep1")
        source.driveID = "webdav-home"
        let saved = try #require(MediaPersistence.resumeSource(source))

        // Session 1 seeds a known-duration row at resume_position = 10.0 s, then closes.
        let first = MediaLibrary(databaseURL: dbURL)
        first.notePlaybackOpened(source: source, resumeSource: saved)
        first.saveResumePosition(source: saved, seconds: 10.0, duration: 600)
        first.close()

        // Session 2 opens cold with an empty in-memory baseline map.
        let cold = MediaLibrary(databaseURL: dbURL)
        defer { cold.close() }

        let store = LiveDriveWatchStore(library: cold, recordsHistory: { true })
        let recorder = WatchChangeRecorder(stream: await store.changes())
        defer { recorder.stop() }
        for _ in 0..<5 { await Task.yield() }

        let baselineCount = cold.watchStateNotificationCount
        // Each step is < 1 s, starting from stored 10.0 s with no prior yield in memory:
        cold.saveResumePosition(source: saved, seconds: 10.4, duration: 600)
        cold.saveResumePosition(source: saved, seconds: 10.8, duration: 600)
        #expect(cold.watchStateNotificationCount == baselineCount, "sub-second drift < 1 s from cold baseline must not yield")

        // 11.1 s is only 0.3 s past 10.8 s, but 1.1 s past the cold baseline 10.0 s -> must yield!
        cold.saveResumePosition(source: saved, seconds: 11.1, duration: 600)
        #expect(cold.watchStateNotificationCount == baselineCount + 1)
        #expect(await recorder.waitForCount(1))

        // After yielding at 11.1 s, the baseline resets to 11.1 s: 11.5 s does not yield, 12.1 s (1.0 s later) yields.
        cold.saveResumePosition(source: saved, seconds: 11.5, duration: 600)
        #expect(cold.watchStateNotificationCount == baselineCount + 1)
        cold.saveResumePosition(source: saved, seconds: 12.1, duration: 600)
        #expect(cold.watchStateNotificationCount == baselineCount + 2)
        #expect(await recorder.waitForCount(2))
    }

    @Test func playbackMetadataProbeAndSingleFolderScanYieldWatchStateChanges() async throws {
        let (root, library) = try makeTempLibrary()
        defer { library.close(); try? FileManager.default.removeItem(at: root) }

        let store = LiveDriveWatchStore(library: library, recordsHistory: { true })

        // 1. Playback metadata probe (needsMetadata == true: writes duration, dimensions and track counts).
        let probeFile = root.appendingPathComponent("ProbedOnOpen.mkv")
        try Data([1, 2, 3, 4]).write(to: probeFile)
        let probePath = MediaLibrary.playbackPath(for: MediaSource(url: probeFile))

        let (gate, releaseGate) = AsyncStream.makeStream(of: Void.self)
        library.metadataProbe = { _ in
            var it = gate.makeAsyncIterator()
            _ = await it.next()
            var meta = MediaMetadata()
            meta.duration = 321
            meta.container = "mkv"
            meta.fileSize = 4
            meta.videoTracks = [MediaTrack(id: 1, kind: .video, codec: "hevc", width: 1920, height: 1080)]
            return (meta, 2, 1)
        }

        library.noteOpened(source: MediaSource(url: probeFile))
        // Attach stream AFTER noteOpened so only the async probe completion can trigger it.
        let probeStream = await store.changes()
        releaseGate.yield()
        releaseGate.finish()
        #expect(await waitForYield(on: probeStream))

        let probedState = try #require(await store.watchStates(for: [probePath])[probePath])
        #expect(probedState.duration == 321)
        #expect(probedState.videoWidth == 1920 && probedState.videoHeight == 1080)
        #expect(probedState.audioTrackCount == 2 && probedState.subtitleTrackCount == 1)

        // 2. Playback metadata probe (needsMetadata == false: existing duration, backfills track counts only).
        let backfillFile = root.appendingPathComponent("BackfillCounts.mkv")
        try Data([1, 2, 3]).write(to: backfillFile)
        let backfillPath = MediaLibrary.playbackPath(for: MediaSource(url: backfillFile))
        let db = try #require(library.database)
        try db.run("""
            INSERT INTO media (path, title, kind, container, duration, date_added)
            VALUES (?, 'BackfillCounts', 'file', 'mkv', 400, 1700000000)
            """, [.text(backfillPath)])

        let (gate2, releaseGate2) = AsyncStream.makeStream(of: Void.self)
        library.metadataProbe = { _ in
            var it = gate2.makeAsyncIterator()
            _ = await it.next()
            var meta = MediaMetadata()
            meta.duration = 400
            return (meta, 3, 2)
        }

        library.noteOpened(source: MediaSource(url: backfillFile))
        let backfillStream = await store.changes()
        releaseGate2.yield()
        releaseGate2.finish()
        #expect(await waitForYield(on: backfillStream))

        let backfilled = try #require(await store.watchStates(for: [backfillPath])[backfillPath])
        #expect(backfilled.audioTrackCount == 3 && backfilled.subtitleTrackCount == 2)

        // 3. Single-folder scan yields after writing scanned media metadata.
        let scanDir = root.appendingPathComponent("ScanFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: scanDir, withIntermediateDirectories: true)
        let scannedFile = scanDir.appendingPathComponent("ScannedClip.mkv")
        try Data([1, 2, 3, 4, 5]).write(to: scannedFile)
        let scannedPath = MediaLibrary.playbackPath(for: MediaSource(url: scannedFile))

        library.metadataProbe = { _ in
            var meta = MediaMetadata()
            meta.duration = 600
            meta.container = "mkv"
            meta.fileSize = 5
            meta.videoTracks = [MediaTrack(id: 1, kind: .video, codec: "h264", width: 1280, height: 720)]
            return (meta, 1, 1)
        }

        let folder = try #require(library.addFolder(scanDir))
        let scanStream = await store.changes()
        await library.scanFolder(folder)
        #expect(await waitForYield(on: scanStream))

        let scannedState = try #require(await store.watchStates(for: [scannedPath])[scannedPath])
        #expect(scannedState.duration == 600)
        #expect(scannedState.videoWidth == 1280 && scannedState.videoHeight == 720)
        #expect(scannedState.audioTrackCount == 1 && scannedState.subtitleTrackCount == 1)
    }

    @Test func waitForYieldFailsBoundedInsteadOfHangingWhenNoYieldArrives() async {
        let (silentStream, continuation) = AsyncStream.makeStream(of: Void.self)
        defer { continuation.finish() }
        #expect(await waitForYield(on: silentStream, timeout: .milliseconds(50)) == false)
    }
}
