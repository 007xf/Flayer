import Foundation
import ImageIO
import Testing
@testable import Flayer

private let remoteFolder = DriveFolderRef(source: .remote(driveID: "webdav-home"), url: URL(string: "https://drive.example/dav/Show/")!)
private let shareFolder = DriveFolderRef(source: .share(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
                                         url: URL(fileURLWithPath: "/Volumes/Media/Show", isDirectory: true))

private func remoteEntry(_ name: String, kind: NetworkShareEntry.Kind = .media, size: Int64? = 1_000,
                         modified: Date? = Date(timeIntervalSince1970: 1_700_000_000)) -> NetworkShareEntry {
    NetworkShareEntry(url: remoteFolder.url.appendingPathComponent(name), name: name, kind: kind, size: size, modified: modified)
}

private func identity(_ name: String, source: DriveBrowserSource = .remote(driveID: "webdav-home")) -> DriveFileIdentity {
    DriveFileIdentity(source: source, libraryPath: "https://drive.example/dav/Show/" + name, size: 1_000,
                      modified: Date(timeIntervalSince1970: 1_700_000_000))
}

private func request(_ identity: DriveFileIdentity, isAudio: Bool = false) -> DrivePictureRequest {
    DrivePictureRequest(identity: identity, source: MediaSource(url: URL(string: identity.libraryPath)!, kind: .url), isAudio: isAudio)
}

private func collect<S: AsyncSequence & Sendable>(_ sequence: S) async throws -> [S.Element] where S.Element: Sendable {
    var values: [S.Element] = []
    for try await value in sequence { values.append(value) }
    return values
}

// MARK: - Value types

@Suite struct DriveBrowserSeamTests {
    @Test func cacheKeyIsAHashOfSourcePathSizeAndDateWithNothingInClear() {
        let base = identity("Deep Sea S01E03.mkv")
        #expect(base.cacheKey.count == 64 && base.cacheKey.allSatisfy(\.isHexDigit))
        #expect(base.cacheKey == identity("Deep Sea S01E03.mkv").cacheKey)
        var resized = base; resized.size = 2_000
        var touched = base; touched.modified = Date(timeIntervalSince1970: 1_700_000_100)
        var other = base; other.source = .remote(driveID: "pikpak")
        #expect(Set([base.cacheKey, resized.cacheKey, touched.cacheKey, other.cacheKey]).count == 4)
        for fragment in ["drive.example", "Deep", "webdav", "Show"] {
            #expect(!base.cacheKey.localizedCaseInsensitiveContains(fragment))
            #expect(!base.source.storageHash.localizedCaseInsensitiveContains(fragment))
        }
        // The listing and playback use one validator representation, including fractional mtime.
        var jitter = base; jitter.modified = Date(timeIntervalSince1970: 1_700_000_000.4)
        #expect(jitter.cacheKey != base.cacheKey)
        var unverified = base; unverified.modified = nil
        #expect(!unverified.mayReuseFileFrame)
        unverified.etag = "W/\"weak\""; #expect(!unverified.mayReuseFileFrame)
        unverified.etag = "\"strong\""; #expect(unverified.mayReuseFileFrame)
        var old = base; old.etag = "old"; var fresh = base; fresh.etag = "new"
        #expect(old.cacheKey != fresh.cacheKey)
        var same = old; same.modified = jitter.modified
        #expect(same.cacheKey == old.cacheKey)
    }

    @Test func libraryPathMatchesWhatPlaybackStores() {
        let file = MediaSource(url: URL(fileURLWithPath: "/Volumes/Media/Show/../Show/Episode 1.mkv"))
        #expect(DriveFileIdentity.libraryPath(for: file) == "/Volumes/Media/Show/Episode 1.mkv")
        let remote = MediaSource(url: URL(string: "https://drive.example/dav/Show/Episode%201.mkv")!, kind: .url)
        #expect(DriveFileIdentity.libraryPath(for: remote) == "https://drive.example/dav/Show/Episode%201.mkv")
    }

    @Test func stableSourcesComeFromTheListingAloneAndOnlyForMedia() throws {
        let listing = FakeDriveListing()
        let video = remoteEntry("Deep Sea S01E03.mkv")
        let stable = try #require(listing.stableSource(for: video, in: remoteFolder))
        #expect(stable.url == video.url && stable.driveID == "webdav-home" && stable.kind == .url && stable.title == "Deep Sea S01E03")
        #expect(listing.stableSource(for: remoteEntry("Extras", kind: .folder), in: remoteFolder) == nil)
        #expect(listing.stableSource(for: remoteEntry("Deep Sea S01E03.zh.srt", kind: .subtitle), in: remoteFolder) == nil)
        let local = NetworkShareEntry(url: shareFolder.url.appendingPathComponent("A.mkv"), name: "A.mkv", kind: .media, size: 3, modified: nil)
        let localStable = try #require(listing.stableSource(for: local, in: shareFolder))
        #expect(localStable.kind == .file && localStable.driveID == nil)
        let id = try #require(listing.identity(for: video, in: remoteFolder))
        #expect(id.libraryPath == video.url.absoluteString && id.size == video.size && id.source == remoteFolder.source)
        #expect(remoteFolder.child(remoteEntry("S02", kind: .folder)).source == remoteFolder.source)
    }

    @Test func watchPhaseFollowsTheHomeRules() {
        #expect(DriveWatchState.unplayed.phase == .unwatched)
        #expect(DriveWatchState(watched: true, position: 0, duration: 1_200).phase == .watched)
        #expect(DriveWatchState(watched: true, position: 600, duration: 1_200).phase == .inProgress)
        #expect(DriveWatchState(position: 600, duration: 1_200).phase == .inProgress)
        #expect(DriveWatchState(position: 3, duration: 1_200).phase == .unwatched)
        #expect(DriveWatchState(position: 1_196, duration: 1_200).phase == .unwatched)
        #expect(DriveWatchState(position: 600).phase == .inProgress)
    }

    @Test func lookupQueryKeepsOnlyTheCleanedTitleKindAndYear() throws {
        let parsed = MediaTitleParser.parse(name: "[Group] Deep Sea S01E03 1080p WEB-DL.mkv", parents: ["/Volumes/secret-host/Anime"])
        let query = try #require(DriveLookupQuery(parsed: parsed, kind: .series))
        #expect(query.kind == .series && query.title == parsed.title.trimmingCharacters(in: .whitespacesAndNewlines))
        for leak in ["[", "Group", "1080", "WEB", ".mkv", "/", "secret-host", "S01"] { #expect(!query.title.contains(leak)) }
        var blank = ParsedMediaTitle(); blank.title = "  "; blank.year = 2001
        #expect(DriveLookupQuery(parsed: blank, kind: .film) == nil)
        var padded = ParsedMediaTitle(); padded.title = " Film One "; padded.year = 2001
        #expect(DriveLookupQuery(parsed: padded, kind: .film)?.title == "Film One")
    }

    @Test func policyReadsFramesUnlessTheDriveIsSwitchedOffAndLooksUpOnlyWithBothSwitchesAndNoticeAck() {
        var preferences = FlayerPreferences()
        preferences.setReadsDriveFrames(false, driveID: "quarkfs")
        let unacknowledged = DrivePicturePolicy(preferences: preferences, networkMediaOpen: true)
        #expect(unacknowledged.networkMediaOpen && !unacknowledged.allowsOnlineLookup, "drive lookup waits until v2 notice is acknowledged")
        // A legacy v1 dismissal without v2 notice version does not count.
        preferences.onlinePosterNoticeDismissed = true
        #expect(!DrivePicturePolicy(preferences: preferences, networkMediaOpen: false).allowsOnlineLookup)
        preferences.onlinePosterNoticeVersion = FlayerPreferences.currentOnlinePosterNoticeVersion
        let policy = DrivePicturePolicy(preferences: preferences, networkMediaOpen: true)
        #expect(policy.networkMediaOpen && policy.allowsOnlineLookup)
        #expect(!policy.readsFrames(from: .remote(driveID: "quarkfs")))
        #expect(policy.readsFrames(from: .remote(driveID: "webdav-home")))
        #expect(policy.readsFrames(from: shareFolder.source) && policy.readsFrames(from: .volume(URL(fileURLWithPath: "/Volumes/NAS"))))
        #expect(!DrivePicturePolicy(persistHistory: false).allowsOnlineLookup)
        #expect(!DrivePicturePolicy(onlineMatching: false).allowsOnlineLookup)
        #expect(!DrivePicturePolicy(onlineNoticeAcknowledged: false).allowsOnlineLookup)
    }

    @Test func sessionStatusIsReadingOnlyWhileReadsAreOutstanding() {
        #expect(!DrivePictureSessionStatus().isReading)
        #expect(!DrivePictureSessionStatus().isPausedForSlowDrive("drive-a"))
        #expect(!DrivePictureSessionStatus().isPausedForSlowDrive(nil))
        #expect(DrivePictureSessionStatus().slowDrivePausedUntil.isEmpty)
        #expect(DrivePictureSessionStatus(driveReadsFinished: 4, driveReadsTotal: 12).isReading)
        #expect(!DrivePictureSessionStatus(driveReadsFinished: 12, driveReadsTotal: 12).isReading)
        let until = Date(timeIntervalSince1970: 1_800_000_030)
        let slowPaused = DrivePictureSessionStatus(slowDrivePausedUntil: ["drive-a": until])
        #expect(slowPaused.isPausedForSlowDrive("drive-a"))
        #expect(slowPaused.slowDrivePausedUntil(forDriveID: "drive-a") == until)
        #expect(!slowPaused.isPausedForSlowDrive("drive-b"))
        #expect(!slowPaused.isPausedForSlowDrive(nil))
        #expect(!DrivePictureState.loading.isFinal)
        #expect(!DrivePictureState.generated(.waitedTooLong).isFinal)
        #expect(DrivePictureState.noData.isFinal && DrivePictureState.generated(.notRead).isFinal)
        #expect(DrivePictureState.generated(.failed(.timedOut)).isFinal)
    }
}

// MARK: - Fakes

@Suite struct DriveBrowserFakeTests {
    @Test func generatedBlocksAreDeterministicDecodablePNGs() throws {
        let first = DriveFakePictures.block(seed: "Deep Sea", width: 32, height: 18)
        #expect(first == DriveFakePictures.block(seed: "Deep Sea", width: 32, height: 18))
        #expect(first != DriveFakePictures.block(seed: "Night Shift", width: 32, height: 18))
        let source = try #require(CGImageSourceCreateWithData(first as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 32 && image.height == 18)
    }

    @Test func listingReturnsScriptedFoldersAndFailures() async throws {
        let listing = FakeDriveListing(folders: [remoteFolder.url: [remoteEntry("A.mkv")]])
        #expect(try await listing.list(remoteFolder).map(\.name) == ["A.mkv"])
        #expect(try await listing.list(shareFolder).isEmpty)
        listing.setFailure(FlayerError(category: .network, message: "offline"), for: remoteFolder.url)
        await #expect(throws: FlayerError.self) { try await listing.list(remoteFolder) }
        #expect(listing.listed.count == 3)
    }

    @Test func unscriptedPicturesFollowThePolicy() async throws {
        let service = FakeDrivePictureService()
        let states = try await collect(service.pictureStates(for: request(identity("A.mkv"))))
        guard states.count == 1, case .picture(let picture) = states[0] else { Issue.record("got \(states)"); return }
        #expect(picture.kind == .driveFrame && !picture.imageData.isEmpty)
        #expect(service.cachedState(for: identity("A.mkv")) == states[0])

        #expect(try await collect(service.pictureStates(for: request(identity("song.flac"), isAudio: true))) == [.generated(.failed(.notVideo))])
        service.apply(DrivePicturePolicy(frameReading: ["webdav-home": false]))
        #expect(try await collect(service.pictureStates(for: request(identity("B.mkv")))) == [.generated(.frameReadingOff)])
        let local = DriveFileIdentity(source: shareFolder.source, libraryPath: "/Volumes/Media/Show/C.mkv", size: 1, modified: nil)
        let localStates = try await collect(service.pictureStates(for: DrivePictureRequest(identity: local, source: MediaSource(url: URL(fileURLWithPath: local.libraryPath)))))
        if case .picture(let picture)? = localStates.first { #expect(picture.kind == .shareFrame) } else { Issue.record("got \(localStates)") }
        #expect(service.requests.count == 4 && service.appliedPolicies.count == 1)
    }

    @Test func scriptedStatesAreFinalAtOnceAndAHeldRequestWaitsForResolve() async throws {
        let noData = identity("Big.mkv"), held = identity("Held.mkv")
        let service = FakeDrivePictureService(script: [noData: .noData, held: .loading])
        #expect(try await collect(service.pictureStates(for: request(noData))) == [.noData])
        #expect(service.cachedState(for: held) == .loading)

        let stream = service.pictureStates(for: request(held))
        let reader = Task { try await collect(stream) }
        service.resolve(held, with: .generated(.failed(.timedOut)))
        #expect(try await reader.value == [.loading, .generated(.failed(.timedOut))])
        #expect(service.cachedState(for: held) == .generated(.failed(.timedOut)))
        #expect(service.dropped.isEmpty)
    }

    @Test func aTileThatLeavesBeforeItsFinalStateIsDropped() async throws {
        let held = identity("Held.mkv")
        let service = FakeDrivePictureService(script: [held: .loading])
        let (seen, seenContinuation) = AsyncStream.makeStream(of: DrivePictureState.self)
        let tile = Task {
            for await state in service.pictureStates(for: request(held)) { seenContinuation.yield(state) }
        }
        var iterator = seen.makeAsyncIterator()
        #expect(await iterator.next() == .loading)
        tile.cancel()
        await tile.value
        #expect(service.dropped == [held])
        // A later resolve reaches nobody and does not crash.
        service.resolve(held, with: .noData)
        #expect(service.dropped == [held])
    }

    @Test func statusUpdatesStartWithTheCurrentValueAndTheSessionResets() async throws {
        let service = FakeDrivePictureService(status: DrivePictureSessionStatus(driveReadsFinished: 4, driveReadsTotal: 12, bytesRead: 9_600_000))
        var updates = service.statusUpdates().makeAsyncIterator()
        #expect(await updates.next()?.bytesRead == 9_600_000)
        service.allowMeteredReadsForSession()
        #expect(await updates.next()?.meteredReadsAllowed == true)
        service.apply(DrivePicturePolicy(networkMediaOpen: true))
        #expect(service.status.pausedForNetworkPlayback)

        let first = identity("A.mkv")
        _ = try await collect(service.pictureStates(for: request(first)))
        service.readAgain([first])
        #expect(service.readAgainCalls == [[first]] && service.cachedState(for: first) == nil)
        service.endSession()
        #expect(service.status == DrivePictureSessionStatus() && service.sessionsEnded == 1)
    }

    @Test func watchStoreMarksNeverPlayedFilesAndRefusesWithHistoryOff() async {
        let played = "https://drive.example/dav/Show/A.mkv", fresh = "https://drive.example/dav/Show/B.mkv"
        let store = FakeDriveWatchStore(rows: [played: DriveWatchState(position: 600, duration: 1_200)])
        #expect(await store.watchStates(for: [played, fresh]) == [played: DriveWatchState(position: 600, duration: 1_200)])

        var changes = await store.changes().makeAsyncIterator()
        let sources = [played, fresh].map { MediaSource(url: URL(string: $0)!, kind: .url) }
        let marked = await store.setWatched(sources, watched: true)
        #expect(marked == DriveMarkResult(marked: [played, fresh]))
        #expect(await changes.next() != nil)
        #expect(store.rows[played]?.phase == .watched && store.rows[played]?.position == nil && store.rows[fresh]?.phase == .watched)

        _ = await store.setWatched([sources[0]], watched: false)
        #expect(store.rows[played]?.phase == .unwatched && store.rows[played]?.watched == false)

        store.setHistoryOn(false)
        let before = store.rows
        #expect(await store.setWatched(sources, watched: true) == .refusedHistoryOff)
        #expect(store.rows == before && store.marks.count == 3)
    }

    @Test func lookupSendsNothingWithASwitchOffAndRecordsOnlyCleanQueries() async throws {
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Deep Sea", isFolder: true), kind: .series))
        let match = DriveLookupMatch(titleKey: MediaTitleParser.titleKey(title: "Deep Sea", year: nil), provider: "tmdb", providerID: "42",
                                     title: "Deep Sea", year: 2020, overview: nil, poster: DriveArtworkRef(provider: "tmdb", id: "p"),
                                     backdrop: nil, hasEpisodeStills: true)
        let lookup = FakeDriveOnlineLookup(outcomes: [query: .matched(match)])
        lookup.setEpisodes([DriveEpisodeStill(episode: 3, title: "Third", still: DriveArtworkRef(provider: "tmdb", id: "s3"))], providerID: "42", season: 1)

        #expect(await lookup.lookup(query, policy: DrivePicturePolicy(persistHistory: false)) == .notAllowed)
        #expect(await lookup.lookup(query, policy: DrivePicturePolicy(onlineMatching: false)) == .notAllowed)
        #expect(await lookup.imageData(DriveArtworkRef(provider: "tmdb", id: "p"), policy: DrivePicturePolicy(persistHistory: false)) == nil)
        #expect(lookup.sentQueries.isEmpty && lookup.fetchedImages.isEmpty)

        #expect(await lookup.lookup(query, policy: DrivePicturePolicy()) == .matched(match))
        #expect(await lookup.seasonEpisodes(of: match, season: 1, policy: DrivePicturePolicy()).map(\.episode) == [3])
        var noStills = match; noStills.hasEpisodeStills = false
        #expect(await lookup.seasonEpisodes(of: noStills, season: 1, policy: DrivePicturePolicy()).isEmpty)
        #expect(await lookup.imageData(DriveArtworkRef(provider: "tmdb", id: "p"), policy: DrivePicturePolicy()) != nil)
        #expect(lookup.sentQueries == [query] && lookup.sentSeasons.count == 1)
    }
}

// MARK: - Live adapter

private struct ListingOnlyProvider: RemoteDriveProvider {
    let id = "webdav-home"
    let displayName = "Home"
    let rootFolder = RemoteDriveFolder(url: URL(string: "https://drive.example/dav/")!)
    let entries: [NetworkShareEntry]
    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] { entries }
    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource { throw URLError(.notConnectedToInternet) }
    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL { throw URLError(.notConnectedToInternet) }
    func ownership(of url: URL) -> Int? { url.host == "drive.example" ? 1 : nil }
}

@MainActor private final class HistorySwitch { var on = true }

@MainActor @Suite struct DriveBrowserLiveAdapterTests {
    @Test func listingGoesThroughTheProviderAndStableSourcesNeedNoResolution() async throws {
        let provider = ListingOnlyProvider(entries: [remoteEntry("A.mkv")])
        let listing = LiveDriveListing(drives: { [provider] })
        #expect(try await listing.list(remoteFolder).map(\.name) == ["A.mkv"])
        // `playbackSource` would throw: the stable source is built without asking the provider to resolve anything.
        #expect(listing.stableSource(for: remoteEntry("A.mkv"), in: remoteFolder)?.driveID == "webdav-home")
        let gone = DriveFolderRef(source: .remote(driveID: "removed"), url: remoteFolder.url)
        #expect(listing.stableSource(for: remoteEntry("A.mkv"), in: gone) == nil)
        await #expect(throws: FlayerError.self) { try await listing.list(gone) }
    }

    @Test func listingReadsShareFoldersFromDisk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-DriveListing-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Season 1"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("Episode 2.mkv"))
        try Data([1]).write(to: root.appendingPathComponent("notes.txt"))
        let folder = DriveFolderRef(source: .volume(root), url: root)
        let entries = try await LiveDriveListing(drives: { [] }).list(folder)
        #expect(entries.map(\.name) == ["Season 1", "Episode 2.mkv"])
    }

    @Test func picturesAreGeneratedAndTheLookupSendsNothing() async throws {
        let pictures = GeneratedOnlyDrivePictureService()
        #expect(try await collect(pictures.pictureStates(for: request(identity("A.mkv")))) == [.generated(.notRead)])
        #expect(pictures.cachedState(for: identity("A.mkv")) == .generated(.notRead))
        #expect(pictures.status == DrivePictureSessionStatus())
        let lookup = NoDriveOnlineLookup()
        let query = try #require(DriveLookupQuery(parsed: MediaTitleParser.parse(name: "Deep Sea", isFolder: true), kind: .series))
        #expect(await lookup.lookup(query, policy: DrivePicturePolicy()) == .unavailable)
        #expect(await lookup.lookup(query, policy: DrivePicturePolicy(persistHistory: false)) == .notAllowed)
    }

    @Test func watchStoreReadsAndMarksPlayedAndNeverPlayedFilesAndNothingWithHistoryOff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-DriveWatch-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let played = root.appendingPathComponent("Played.mkv"), fresh = root.appendingPathComponent("Fresh.mkv")
        try Data([1, 2, 3]).write(to: played)
        try Data([1, 2, 3]).write(to: fresh)
        library.noteOpened(source: MediaSource(url: played))
        library.saveResumePosition(url: played, seconds: 100)

        let recording = HistorySwitch()
        let store = LiveDriveWatchStore(library: library, recordsHistory: { recording.on })
        let playedPath = DriveFileIdentity.libraryPath(for: MediaSource(url: played))
        let freshPath = DriveFileIdentity.libraryPath(for: MediaSource(url: fresh))
        let before = await store.watchStates(for: [playedPath, freshPath])
        #expect(before.keys.sorted() == [playedPath] && before[playedPath]?.position == 100 && before[playedPath]?.watched == false)

        var changes = await store.changes().makeAsyncIterator()
        let result = await store.setWatched([MediaSource(url: played), MediaSource(url: fresh)], watched: true)
        #expect(result == DriveMarkResult(marked: [playedPath, freshPath]))
        #expect(await changes.next() != nil)
        let after = await store.watchStates(for: [playedPath, freshPath])
        #expect(after[playedPath]?.phase == .watched && after[playedPath]?.position == nil)
        #expect(after[freshPath]?.phase == .watched && after[freshPath]?.position == nil)

        recording.on = false
        #expect(await store.setWatched([MediaSource(url: played)], watched: false) == .refusedHistoryOff)
        #expect(await store.watchStates(for: [playedPath])[playedPath]?.watched == true)
    }
}

// MARK: - Preferences (B12)

@Suite struct DriveBrowserPreferencesTests {
    @Test func defaultsAreGridNameAscendingNoSubtitlesAndFramesOn() {
        let preferences = FlayerPreferences()
        #expect(preferences.driveBrowserLayout == .grid)
        #expect(preferences.driveBrowserSort == DriveBrowserSort(field: .name, ascending: true))
        #expect(!preferences.driveBrowserShowsSubtitles)
        #expect(preferences.driveFrameReading.isEmpty && preferences.readsDriveFrames(driveID: "quarkfs"))
    }

    @Test func valuesRoundTripAndAnOlderFileKeepsTheDefaults() throws {
        var preferences = FlayerPreferences()
        preferences.driveBrowserLayout = .list
        preferences.driveBrowserSort = DriveBrowserSort(field: .modified, ascending: false)
        preferences.driveBrowserShowsSubtitles = true
        preferences.setReadsDriveFrames(false, driveID: "quarkfs")
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(decoded == preferences)
        #expect(!decoded.readsDriveFrames(driveID: "quarkfs") && decoded.readsDriveFrames(driveID: "pikpak"))

        let older = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"persistHistory": false}"#.utf8))
        #expect(older.driveBrowserLayout == .grid && older.driveBrowserSort == DriveBrowserSort() && older.driveFrameReading.isEmpty)
        #expect(!older.persistHistory)
    }

    @Test func unknownValuesFallBackWithoutLosingTheRest() throws {
        let json = #"""
        {"driveBrowserLayout": "mosaic", "driveBrowserSort": {"field": "colour", "ascending": false},
         "driveBrowserShowsSubtitles": "yes", "driveFrameReading": {"quarkfs": false}, "resumePlayback": false}
        """#
        let decoded = try JSONDecoder().decode(FlayerPreferences.self, from: Data(json.utf8))
        #expect(decoded.driveBrowserLayout == .grid)
        #expect(decoded.driveBrowserSort == DriveBrowserSort(field: .name, ascending: false))
        #expect(!decoded.driveBrowserShowsSubtitles)
        #expect(decoded.driveFrameReading == ["quarkfs": false] && !decoded.resumePlayback)
        let broken = try JSONDecoder().decode(FlayerPreferences.self, from: Data(#"{"driveFrameReading": {"quarkfs": "off"}}"#.utf8))
        #expect(broken.driveFrameReading.isEmpty && broken.readsDriveFrames(driveID: "quarkfs"))
    }
}
