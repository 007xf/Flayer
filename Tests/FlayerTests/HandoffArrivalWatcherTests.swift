import Foundation
import Testing
@testable import Flayer

/// Videos that finished downloading: the local folder (a real temporary folder, scanned directly) and the cloud folder (a fake listing).
@Suite("Hand-off arrival watcher", .serialized)
@MainActor
struct HandoffArrivalWatcherTests {
    final class Clock: @unchecked Sendable {
        var date: Date
        init(_ date: Date) { self.date = date }
        func advance(_ seconds: TimeInterval) { date = date.addingTimeInterval(seconds) }
    }

    final class FakeMonitoring: HandoffFolderMonitoring {
        final class Token: HandoffMonitorToken {
            weak var owner: FakeMonitoring?
            var stopped = false
            func stop() { if !stopped { stopped = true; owner?.active -= 1 } }
        }
        var active = 0
        var started: [URL] = []
        var handlers: [@Sendable () -> Void] = []
        func start(folder: URL, onChange: @escaping @Sendable () -> Void) -> (any HandoffMonitorToken)? {
            handlers.append(onChange)
            let token = Token()
            token.owner = self
            active += 1
            started.append(folder)
            return token
        }
    }

    /// A listing the test controls. `list` (which would start the drive) must never be called.
    final class FakeListing: DriveBrowserListing, @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String: [NetworkShareEntry]?] = [:]
        private(set) var readyCalls: [String] = []
        private(set) var plainListCalls = 0
        /// Runs on the main actor while a listing is in flight (a hand-off that arrives during a poll).
        var duringListing: (@MainActor @Sendable () -> Void)?
        var holdListing: (@MainActor @Sendable () async -> Void)?

        func set(_ folder: DriveFolderRef, _ entries: [NetworkShareEntry]?) { lock.withLock { answers[folder.url.absoluteString] = .some(entries) } }
        func list(_ folder: DriveFolderRef) async throws -> [NetworkShareEntry] {
            lock.withLock { plainListCalls += 1 }
            throw FlayerError(category: .network, message: "must not be called")
        }
        func listIfReady(_ folder: DriveFolderRef) async -> [NetworkShareEntry]? {
            if let hook = lock.withLock({ duringListing }) { await MainActor.run { hook() } }
            if let hold = lock.withLock({ holdListing }) { await hold() }
            return lock.withLock {
                readyCalls.append(folder.url.absoluteString)
                return answers[folder.url.absoluteString] ?? nil
            }
        }
        func stableSource(for entry: NetworkShareEntry, in folder: DriveFolderRef) -> MediaSource? {
            entry.kind == .media ? MediaSource(url: entry.url, kind: .url, title: entry.name) : nil
        }
    }

    @MainActor struct Setup {
        let folder: URL
        let clock: Clock
        let monitoring = FakeMonitoring()
        let listing = FakeListing()
        let store: FlayerPreferencesStore
        let watcher: HandoffArrivalWatcher
        let opened = Opened()
        let library = LibraryCalls()

        init(history: Bool = true) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-arrivals-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let time = Clock(Date())
            clock = time
            let preferences = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("preferences.json"))
            store = preferences
            let recorder = opened, calls = library, fake = monitoring, list = listing
            let w = HandoffArrivalWatcher(preferences: preferences, listing: list, monitoring: fake, now: { time.date },
                                          recordsHistory: { history }, opener: { recorder.requests.append($0) })
            w.addToLibrary = { calls.added.append($0) }
            watcher = w
        }

        /// The watched folder is a subfolder so that the preferences file next to it is not in it.
        var watched: URL { folder.appendingPathComponent("watched", isDirectory: true) }

        func remove() { watcher.stop(); try? FileManager.default.removeItem(at: folder) }

        @discardableResult
        func write(_ relative: String, size: Int = 100, age: TimeInterval = 1) throws -> URL {
            let url = watched.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x41, count: size).write(to: url)
            // `age` seconds after the watcher's start (negative: before it).
            try stamp(url, clock.date.addingTimeInterval(age))
            return url
        }

        func stamp(_ url: URL, _ date: Date) throws {
            try FileManager.default.setAttributes([.modificationDate: date, .creationDate: date], ofItemAtPath: url.path)
        }

        /// One scan at the clock's current time, then the clock moves on by `seconds`.
        func scan(then seconds: TimeInterval = 0) async {
            await watcher.scanLocal()
            clock.advance(seconds)
        }
    }

    @MainActor final class Opened { var requests: [FlayerOpenRequest] = [] }
    @MainActor final class LibraryCalls { var added: [HandoffArrival] = [] }

    // MARK: Local folder

    @Test func partialFilesAreNeverReported() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        s.watcher.setLocalFolder(s.watched)
        for name in ["时轨之门.mkv.part", "星环战记.mkv.!qB", "晴空物语.mp4.crdownload", "雾港的回声.mkv.download", "a.mkv.aria2", "b.mp4.tmp", "c.MKV.PART"] {
            try s.write(name)
        }
        for _ in 0..<4 { await s.scan(then: 11) }
        #expect(s.watcher.arrivals.isEmpty)
    }

    @Test func aFileWithAPartialSiblingWaitsForTheSiblingToGo() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        s.watcher.setLocalFolder(s.watched)
        try s.write("时轨之门.mkv")
        let sibling = try s.write("时轨之门.mkv.!qB")
        for _ in 0..<3 { await s.scan(then: 11) }
        #expect(s.watcher.arrivals.isEmpty, "the download tool is still writing")
        try FileManager.default.removeItem(at: sibling)
        await s.scan(then: 11)       // first sighting
        #expect(s.watcher.arrivals.isEmpty)
        await s.scan(then: 11)       // unchanged for 11 s
        #expect(s.watcher.arrivals.map(\.name) == ["时轨之门.mkv"])
        // Videos by a sibling named after the stem alone (`.part` without the video extension) also wait.
        try s.write("星环战记.mkv")
        try s.write("星环战记.part")
        for _ in 0..<3 { await s.scan(then: 11) }
        #expect(s.watcher.arrivals.map(\.name) == ["时轨之门.mkv"])
    }

    @Test func aGrowingFileIsNotReportedUntilItsSizeAndDateHoldStill() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        s.watcher.setLocalFolder(s.watched)
        let file = try s.write("晴空物语.mkv", size: 100)
        await s.scan(then: 4)                                   // first sighting
        await s.scan(then: 4)                                   // unchanged, but only 4 s
        #expect(s.watcher.arrivals.isEmpty, "two checks less than 10 s apart are not enough")
        try Data(repeating: 0x41, count: 200).write(to: file)   // it grew
        try s.stamp(file, s.clock.date.addingTimeInterval(-1))
        await s.scan(then: 4)                                   // changed: starts over
        await s.scan(then: 4)
        #expect(s.watcher.arrivals.isEmpty)
        await s.scan(then: 4)                                   // 8 s of stillness
        #expect(s.watcher.arrivals.isEmpty)
        await s.scan(then: 4)                                   // 12 s
        #expect(s.watcher.arrivals.map(\.name) == ["晴空物语.mkv"])
        #expect(s.watcher.arrivals.first?.size == 200)
        for _ in 0..<3 { await s.scan(then: 11) }
        #expect(s.watcher.arrivals.count == 1, "reported once")
    }

    @Test func filesFromBeforeTheWatcherStartedAreNotReportedButChangedOnesAre() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        let old = try s.write("old.mkv", age: -3600)
        let touched = try s.write("touched.mkv", age: -3600)
        s.watcher.setLocalFolder(s.watched)
        s.clock.advance(1)
        for _ in 0..<3 { await s.scan(then: 11) }
        #expect(s.watcher.arrivals.isEmpty, "old files stay quiet however often they are scanned")
        try s.stamp(touched, s.clock.date)                      // modified after the start (the creation date stays old)
        try FileManager.default.setAttributes([.modificationDate: s.clock.date], ofItemAtPath: touched.path)
        for _ in 0..<3 { await s.scan(then: 11) }
        #expect(s.watcher.arrivals.map(\.name) == ["touched.mkv"])
        #expect(FileManager.default.fileExists(atPath: old.path))
    }

    @Test func onlyVideoFilesAreReported() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        s.watcher.setLocalFolder(s.watched)
        for name in ["a.txt", "b.jpg", "c.srt", "d.mp3", "e.m3u8", "f.torrent", "g.zip", ".h.mkv"] { try s.write(name) }
        try s.write("video.MP4")
        for _ in 0..<3 { await s.scan(then: 11) }
        #expect(s.watcher.arrivals.map(\.name) == ["video.MP4"])
    }

    @Test func onlyTwoDirectoryLevelsAreLookedAt() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        s.watcher.setLocalFolder(s.watched)
        try s.write("one.mkv")
        try s.write("torrent folder/two.mkv")
        try s.write("torrent folder/deeper/three.mkv")
        try s.write("torrent folder/deeper/deepest/four.mkv")
        for _ in 0..<3 { await s.scan(then: 11) }
        #expect(Set(s.watcher.arrivals.map(\.name)) == ["one.mkv", "two.mkv"])
        #expect(s.watcher.arrivals.first { $0.name == "two.mkv" }?.folderName == "torrent folder")
    }

    @Test func aScanLooksAtOnlySoManyEntriesAndReadsDatesOnlyForVideos() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        for index in 0..<12 { try s.write("clip\(index).mkv"); try s.write("note\(index).txt") }
        try s.write("sub/inner.mkv")
        let all = HandoffFolderScan.read(s.watched)
        #expect(all.files.count == 13, "only the videos are listed as files")
        #expect(all.files.allSatisfy { $0.name.hasSuffix(".mkv") })
        let capped = HandoffFolderScan.read(s.watched, maximumEntries: 5)
        #expect(capped.files.count <= 5, "no more than the cap is examined across both levels")
        #expect(capped.namesByDirectory.values.reduce(0) { $0 + $1.count } <= 5)
    }

    @Test func theReportedSetForgetsFilesThatAreGone() throws {
        let start = Date()
        var tracker = HandoffLocalTracker(startedAt: start)
        let url = URL(fileURLWithPath: "/Fixture/watched/时轨之门.mkv")
        let fact = HandoffFileFact(directory: "/Fixture/watched", name: "时轨之门.mkv", url: url, size: 10, modified: start.addingTimeInterval(1), created: start.addingTimeInterval(1))
        var scan = HandoffFolderScan()
        scan.files = [fact]
        scan.namesByDirectory["/Fixture/watched"] = ["时轨之门.mkv"]
        var now = start.addingTimeInterval(2)
        #expect(tracker.evaluate(scan, now: now).isEmpty)
        now = now.addingTimeInterval(11)
        #expect(tracker.evaluate(scan, now: now).count == 1)
        #expect(tracker.evaluate(scan, now: now.addingTimeInterval(11)).isEmpty, "reported once")
        // The file leaves the folder: it is forgotten, so the set does not grow for the life of the session.
        #expect(tracker.evaluate(HandoffFolderScan(), now: now.addingTimeInterval(12)).isEmpty)
        #expect(tracker.reportedCountForTesting == 0)
    }

    @Test func atMostFiftyArrivalsAreKeptNewestFirst() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        s.watcher.setLocalFolder(s.watched)
        for index in 0..<60 { try s.write(String(format: "ep%02d.mkv", index)) }
        await s.scan(then: 11)
        await s.scan(then: 11)
        #expect(s.watcher.arrivals.count == HandoffArrivalWatcher.maximumArrivals)
        #expect(HandoffArrivalWatcher.maximumArrivals == 50)
        // A later arrival comes first.
        try s.write("late.mkv")
        await s.scan(then: 11)
        await s.scan(then: 11)
        #expect(s.watcher.arrivals.first?.name == "late.mkv")
        #expect(s.watcher.arrivals.count == 50)
    }

    @Test func eventsAreCoalescedIntoOneScanAtLeastFiveSecondsAfterThePreviousOne() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        s.watcher.setLocalFolder(s.watched)
        let clock = s.clock
        var waits: [TimeInterval] = []
        s.watcher.eventScanSleep = { seconds in waits.append(seconds); clock.advance(seconds) }
        let handler = try #require(s.monitoring.handlers.last)
        #expect(s.watcher.localScanCount == 0)
        // The first event finds nothing before it and scans at once.
        s.watcher.localFolderChanged()
        await s.watcher.eventScanTaskForTesting?.value
        #expect(s.watcher.localScanCount == 1 && waits.isEmpty)
        // A burst (about one event a second for a while) right after it: one scan, five seconds after the last one ended.
        clock.advance(1)
        for _ in 0..<8 { s.watcher.localFolderChanged() }
        await s.watcher.eventScanTaskForTesting?.value
        #expect(s.watcher.localScanCount == 2, "eight events cause one scan")
        #expect(waits.count == 1 && abs(waits[0] - 4) < 0.001, "it waited out the rest of the five seconds")
        // Events after the spacing has passed scan at once; the stream's own callback leads to the same path.
        clock.advance(HandoffArrivalWatcher.localEventScanSpacing)
        handler()
        for _ in 0..<50 where s.watcher.localScanCount < 3 { try await Task.sleep(nanoseconds: 20_000_000) }
        await s.watcher.eventScanTaskForTesting?.value
        #expect(s.watcher.localScanCount == 3 && waits.count == 1)
        // Stopping ends a waiting event scan without another scan.
        clock.advance(1)
        s.watcher.localFolderChanged()
        s.watcher.stop()
        #expect(s.watcher.eventScanTaskForTesting == nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(s.watcher.localScanCount == 3)
    }

    @Test func stoppingReleasesTheStream() throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        #expect(s.monitoring.active == 0)
        s.watcher.setLocalFolder(s.watched)
        #expect(s.monitoring.active == 1)
        #expect(s.watcher.isWatchingLocal)
        s.watcher.setLocalFolder(s.watched)
        #expect(s.monitoring.active == 1, "a second start replaces the first stream")
        s.watcher.stop()
        #expect(s.monitoring.active == 0)
        #expect(!s.watcher.isWatchingLocal)
        s.watcher.stop()
        #expect(s.monitoring.active == 0)
        s.watcher.setLocalFolder(s.watched)
        s.watcher.setLocalFolder(nil)
        #expect(s.monitoring.active == 0)
        #expect(s.store.value.handoffLocalWatchFolder == nil)
    }

    @Test func theRealFSEventsStreamStartsAndStops() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-fsevents-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let monitor = try #require(FSEventsFolderMonitor(folder: folder, handler: {}))
        #expect(monitor.isActive)
        monitor.stop()
        #expect(!monitor.isActive, "the stream is stopped, invalidated and released")
        monitor.stop()
        #expect(!monitor.isActive)
        // Dropping a running monitor releases it too.
        var second: FSEventsFolderMonitor? = FSEventsFolderMonitor(folder: folder, handler: {})
        #expect(second?.isActive == true)
        second = nil
        #expect(second == nil)
    }

    @Test func theChosenFoldersAreStoredAndRestored() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        s.watcher.setLocalFolder(s.watched)
        let cloud = DriveFolderRef(source: .remote(driveID: "fixture-drive"), url: URL(string: "fixture-drive://root/%E4%B8%8B%E8%BD%BD")!, itemID: "f1")
        s.watcher.setCloudFolder(cloud)
        #expect(s.store.value.handoffLocalWatchFolder == s.watched.standardizedFileURL.path)
        #expect(s.store.value.handoffCloudWatchFolder == HandoffCloudFolder(driveID: "fixture-drive", url: cloud.url.absoluteString, itemID: "f1"))
        // A second watcher on the same preferences picks both up.
        let again = HandoffArrivalWatcher(preferences: s.store, listing: s.listing, monitoring: s.monitoring, now: { s.clock.date }, opener: { _ in })
        again.restoreFromPreferences()
        defer { again.stop() }
        #expect(again.localFolder == s.watched.standardizedFileURL)
        #expect(again.cloudFolder == cloud)
        #expect(s.monitoring.active == 2)
        // A folder of a share or a volume is not a cloud folder.
        #expect(HandoffCloudFolder(DriveFolderRef(source: .volume(s.watched), url: s.watched)) == nil)
    }

    // MARK: Play, dismiss, the library

    @Test func playOpensThroughTheOpenerAndDismissRemoves() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        s.watcher.setLocalFolder(s.watched)
        let first = try s.write("时轨之门.mkv"), second = try s.write("星环战记.mkv")
        await s.scan(then: 11); await s.scan(then: 11)
        #expect(s.watcher.arrivals.count == 2)
        let arrival = try #require(s.watcher.arrivals.first { $0.name == "时轨之门.mkv" })
        s.watcher.play(arrival)
        guard case .url(let url)? = s.opened.requests.first?.source else { Issue.record("not opened as a URL"); return }
        #expect(url.standardizedFileURL == first.standardizedFileURL)
        #expect(s.watcher.arrivals.map(\.name) == ["星环战记.mkv"], "playing removes the notice")
        s.watcher.dismiss(try #require(s.watcher.arrivals.first))
        #expect(s.watcher.arrivals.isEmpty)
        #expect(s.opened.requests.count == 1)
        #expect(FileManager.default.fileExists(atPath: second.path), "dismissing touches no file")
    }

    @Test func playAllOpensTheLocalFilesInTheOrderTheyWereFoundAndClearsTheList() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        s.watcher.setLocalFolder(s.watched)
        let first = try s.write("时轨之门.mkv")
        await s.scan(then: 11); await s.scan(then: 11)
        let second = try s.write("星环战记.mkv", age: 30)
        s.clock.advance(20)
        await s.scan(then: 11); await s.scan(then: 11)
        #expect(s.watcher.arrivals.map(\.name) == ["星环战记.mkv", "时轨之门.mkv"], "the newest is listed first")
        s.watcher.playAll()
        #expect(s.opened.requests.count == 1)
        guard case .files(let urls)? = s.opened.requests.first?.source else { Issue.record("not opened as files"); return }
        #expect(urls.map(\.standardizedFileURL) == [first, second].map(\.standardizedFileURL), "the file found first plays first")
        #expect(s.watcher.arrivals.isEmpty)
        s.watcher.playAll()
        #expect(s.opened.requests.count == 1, "nothing to play: nothing opened")
    }

    @Test func theReminderSwitchStopsAndRestartsTheWatching() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        s.watcher.setLocalFolder(s.watched)
        #expect(s.monitoring.active == 1)
        s.watcher.setReminds(false)
        #expect(s.monitoring.active == 0, "off releases the stream")
        #expect(s.store.value.handoffRemindsWhenDownloaded == false)
        #expect(s.store.value.handoffLocalWatchFolder == s.watched.standardizedFileURL.path, "the folder stays chosen")
        // A folder chosen while the reminders are off is stored but not watched.
        s.watcher.setLocalFolder(s.watched)
        #expect(s.monitoring.active == 0)
        s.watcher.setReminds(true)
        #expect(s.monitoring.active == 1)
        // The cloud polling does not start while the reminders are off.
        s.watcher.setCloudFolder(Self.cloudFolder)
        s.watcher.setReminds(false)
        s.watcher.startCloud()
        #expect(!s.watcher.isWatchingCloud)
    }

    @Test func theLibraryHookRunsOnlyWithHistoryRecordingOn() async throws {
        let on = try Setup(history: true); defer { on.remove() }
        try FileManager.default.createDirectory(at: on.watched, withIntermediateDirectories: true)
        on.watcher.setLocalFolder(on.watched)
        try on.write("a.mkv")
        await on.scan(then: 11); await on.scan(then: 11)
        #expect(on.library.added.map(\.name) == ["a.mkv"])
        let off = try Setup(history: false); defer { off.remove() }
        try FileManager.default.createDirectory(at: off.watched, withIntermediateDirectories: true)
        off.watcher.setLocalFolder(off.watched)
        try off.write("a.mkv")
        await off.scan(then: 11); await off.scan(then: 11)
        #expect(off.watcher.arrivals.map(\.name) == ["a.mkv"], "the notice is still shown")
        #expect(off.library.added.isEmpty, "nothing is written")
    }

    // MARK: Cloud folder

    static let cloudFolder = DriveFolderRef(source: .remote(driveID: "fixture-drive"), url: URL(string: "fixture-drive://root/downloads")!)

    static func entry(_ name: String, in folder: String = "downloads", kind: NetworkShareEntry.Kind = .media, size: Int64? = 1_000) -> NetworkShareEntry {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        let suffix = kind == .folder ? "/" : ""
        return NetworkShareEntry(url: URL(string: "fixture-drive://root/\(folder)/\(encoded)\(suffix)")!, name: name, kind: kind, size: size, modified: nil)
    }

    @Test func cloudPollingTakesASnapshotThenReportsNewVideosOnce() async throws {
        let s = try Setup(); defer { s.remove() }
        s.watcher.setCloudFolder(Self.cloudFolder)
        let start = s.clock.date
        #expect(s.watcher.beginCloudWatch(at: start))
        #expect(s.watcher.isWatchingCloud)
        let old = Self.entry("时轨之门.mkv")
        // The drive is not connected yet: nothing happens and no snapshot is taken.
        s.listing.set(Self.cloudFolder, nil)
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(1)))
        #expect(s.watcher.arrivals.isEmpty)
        // Connected: the first listing is the snapshot, whatever it holds.
        s.listing.set(Self.cloudFolder, [old])
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(91)))
        #expect(s.watcher.arrivals.isEmpty)
        // A new video, a subtitle, a song and a folder-less non-video: only the video is reported.
        let new = Self.entry("星环战记.mp4")
        s.listing.set(Self.cloudFolder, [old, new, Self.entry("星环战记.srt", kind: .subtitle), Self.entry("晴空物语.mp3")])
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(181)))
        #expect(s.watcher.arrivals.map(\.name) == ["星环战记.mp4"])
        #expect(s.watcher.arrivals.first?.place == .cloud)
        #expect(s.watcher.arrivals.first?.url == new.url)
        #expect(s.watcher.arrivals.first?.size == 1_000)
        // Reported once.
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(271)))
        #expect(s.watcher.arrivals.count == 1)
        // A listing that fails changes nothing and does not forget what was known.
        s.listing.set(Self.cloudFolder, nil)
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(361)))
        s.listing.set(Self.cloudFolder, [old, new])
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(451)))
        #expect(s.watcher.arrivals.count == 1)
        #expect(s.listing.plainListCalls == 0, "only listIfReady is used: the drive is never started")
        // Playing it opens the stable URL.
        s.watcher.play(try #require(s.watcher.arrivals.first))
        guard case .url(let url)? = s.opened.requests.first?.source else { Issue.record("not opened"); return }
        #expect(url == new.url)
    }

    @Test func filesOfANewFolderAreReportedAsTheyAppear() async throws {
        let s = try Setup(); defer { s.remove() }
        s.watcher.setCloudFolder(Self.cloudFolder)
        let start = s.clock.date
        s.watcher.beginCloudWatch(at: start)
        let oldFolder = Self.entry("旧的", kind: .folder)
        s.listing.set(Self.cloudFolder, [oldFolder])
        let oldRef = Self.cloudFolder.child(oldFolder)
        let previous = Self.entry("时轨之门.mkv", in: "downloads/旧的")
        s.listing.set(oldRef, [previous])
        _ = await s.watcher.pollCloud(at: start)
        #expect(s.watcher.arrivals.isEmpty)
        let newFolder = Self.entry("晴空物语", kind: .folder)
        let newRef = Self.cloudFolder.child(newFolder)
        s.listing.set(Self.cloudFolder, [oldFolder, newFolder])
        s.listing.set(newRef, [])
        _ = await s.watcher.pollCloud(at: start.addingTimeInterval(90))
        #expect(s.watcher.arrivals.isEmpty)
        s.listing.set(newRef, [Self.entry("第1集.mkv", in: "downloads/晴空物语")])
        _ = await s.watcher.pollCloud(at: start.addingTimeInterval(180))
        #expect(s.watcher.arrivals.map(\.name) == ["第1集.mkv"])
        #expect(s.watcher.arrivals.first?.folderName == newRef.url.lastPathComponent)
        s.listing.set(newRef, [Self.entry("第1集.mkv", in: "downloads/晴空物语"), Self.entry("第2集.mkv", in: "downloads/晴空物语")])
        _ = await s.watcher.pollCloud(at: start.addingTimeInterval(270))
        #expect(s.watcher.arrivals.map(\.name) == ["第2集.mkv", "第1集.mkv"])
        #expect(s.listing.readyCalls.contains(oldRef.url.absoluteString), "the existing folder is watched too")
        let later = Self.entry("星环战记.mkv", in: "downloads/旧的")
        s.listing.set(oldRef, [previous, later])
        _ = await s.watcher.pollCloud(at: start.addingTimeInterval(360))
        #expect(s.watcher.arrivals.first?.url == later.url)
        #expect(s.watcher.arrivals.count == 3)
        #expect(!s.watcher.arrivals.contains { $0.url == previous.url })
    }

    private func dated(_ entry: NetworkShareEntry, _ date: Date) -> NetworkShareEntry {
        NetworkShareEntry(url: entry.url, name: entry.name, kind: entry.kind, size: entry.size, modified: date)
    }

    @Test func snapshotReadsOnlyTwentyRecentDirectFoldersAndBaselinesTheirVideos() async throws {
        let s = try Setup(history: false); defer { s.remove() }
        let root = Self.cloudFolder, start = s.clock.date
        s.watcher.setCloudFolder(root)
        let folders = (0..<22).map { index in
            dated(Self.entry("晴空物语\(index)", kind: .folder), start.addingTimeInterval(Double(index)))
        }
        let newest = try #require(folders.last)
        let child = root.child(newest)
        let previous = Self.entry("时轨之门.mkv", in: "downloads/晴空物语21")
        let nested = Self.entry("雾港的回声", in: "downloads/晴空物语21", kind: .folder)
        s.listing.set(root, [Self.entry("星环战记", kind: .folder)] + folders)
        s.listing.set(child, [previous, nested])
        #expect(s.watcher.beginCloudWatch(at: start))
        _ = await s.watcher.pollCloud(at: start)
        let expected = Set(folders.suffix(20).map { root.child($0).url.absoluteString })
        #expect(Set(s.listing.readyCalls.dropFirst()) == expected)
        #expect(s.listing.readyCalls.count == 21)
        #expect(s.watcher.arrivals.isEmpty)
        let later = Self.entry("星环战记.mkv", in: "downloads/晴空物语21")
        s.listing.set(child, [previous, nested, later])
        _ = await s.watcher.pollCloud(at: start.addingTimeInterval(90))
        _ = await s.watcher.pollCloud(at: start.addingTimeInterval(180))
        #expect(s.watcher.arrivals.map(\.url) == [later.url])
        #expect(s.listing.readyCalls.count == 63)
        #expect(s.listing.plainListCalls == 0 && s.opened.requests.isEmpty)
    }

    @Test func firstReadyListingAfterAnUnavailableDriveUsesTheHandOffDate() async throws {
        let s = try Setup(history: false); defer { s.remove() }
        let root = Self.cloudFolder, start = s.clock.date
        s.watcher.setCloudFolder(root)
        #expect(s.watcher.beginCloudWatch(at: start))
        s.listing.set(root, nil)
        _ = await s.watcher.pollCloud(at: start)
        let old = dated(Self.entry("时轨之门.mkv"), start.addingTimeInterval(-1))
        let same = dated(Self.entry("晴空物语.mkv"), start)
        let undated = Self.entry("星环战记.mkv")
        let new = dated(Self.entry("雾港的回声.mp4"), start.addingTimeInterval(1))
        let folder = Self.entry("晴空物语", kind: .folder)
        let child = dated(Self.entry("星环战记.mp4", in: "downloads/晴空物语"), start.addingTimeInterval(2))
        s.listing.set(root, [old, same, undated, new, folder])
        s.listing.set(root.child(folder), [child, Self.entry("时轨之门.mp4", in: "downloads/晴空物语")])
        _ = await s.watcher.pollCloud(at: start.addingTimeInterval(90))
        _ = await s.watcher.pollCloud(at: start.addingTimeInterval(180))
        #expect(Set(s.watcher.arrivals.map(\.url)) == Set([new.url, child.url]))
        #expect(s.watcher.arrivals.count == 2)
        #expect(s.listing.plainListCalls == 0 && s.opened.requests.isEmpty)
    }

    @Test func aChildMissingFromTheSnapshotUsesTheOriginalHandOffBoundary() async throws {
        let s = try Setup(history: false); defer { s.remove() }
        let root = Self.cloudFolder, start = s.clock.date
        let folder = Self.entry("晴空物语", kind: .folder), child = root.child(folder)
        s.watcher.setCloudFolder(root)
        s.listing.set(root, [folder])
        s.listing.set(child, nil)
        #expect(s.watcher.beginCloudWatch(at: start))
        _ = await s.watcher.pollCloud(at: start)
        #expect(!s.watcher.beginCloudWatch(at: start.addingTimeInterval(30)))
        let saved = dated(Self.entry("时轨之门.mkv", in: "downloads/晴空物语"), start.addingTimeInterval(2))
        let old = Self.entry("星环战记.mkv", in: "downloads/晴空物语")
        s.listing.set(child, [old, saved])
        _ = await s.watcher.pollCloud(at: start.addingTimeInterval(90))
        let newer = Self.entry("雾港的回声.mp4", in: "downloads/晴空物语")
        s.listing.set(child, [old, saved, newer])
        _ = await s.watcher.pollCloud(at: start.addingTimeInterval(180))
        #expect(s.watcher.arrivals.map(\.url) == [newer.url, saved.url])
        #expect(s.listing.plainListCalls == 0 && s.opened.requests.isEmpty)
    }

    @Test func cloudPollingStopsAfterSixHoursAndTheClockIsInjected() async throws {
        let s = try Setup(); defer { s.remove() }
        s.watcher.setCloudFolder(Self.cloudFolder)
        let start = s.clock.date
        s.watcher.beginCloudWatch(at: start)
        s.listing.set(Self.cloudFolder, [])
        #expect(await s.watcher.pollCloud(at: start))
        let limit = HandoffArrivalWatcher.cloudTimeLimit
        #expect(limit == 6 * 3600)
        #expect(HandoffArrivalWatcher.cloudPollInterval == 90)
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(limit)), "exactly six hours is still inside")
        let before = s.listing.readyCalls.count
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(limit + 1)) == false)
        #expect(!s.watcher.isWatchingCloud)
        s.listing.set(Self.cloudFolder, [Self.entry("太晚.mkv")])
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(limit + 91)) == false)
        #expect(s.listing.readyCalls.count == before, "no listing after the limit")
        #expect(s.watcher.arrivals.isEmpty)
    }

    @Test func aSecondHandOffExtendsTheWatchAndNoFolderMeansNoWatch() async throws {
        let s = try Setup(); defer { s.remove() }
        #expect(!s.watcher.beginCloudWatch(at: s.clock.date), "no cloud folder chosen")
        #expect(!s.watcher.isWatchingCloud)
        #expect(await s.watcher.pollCloud(at: s.clock.date) == false)
        s.watcher.setCloudFolder(Self.cloudFolder)
        let start = s.clock.date
        #expect(s.watcher.beginCloudWatch(at: start))
        #expect(!s.watcher.beginCloudWatch(at: start.addingTimeInterval(5 * 3600)), "already watching: the six hours start over")
        s.listing.set(Self.cloudFolder, [])
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(7 * 3600)))
        // Forgetting the folder stops the watch.
        s.watcher.setCloudFolder(nil)
        #expect(!s.watcher.isWatchingCloud)
        #expect(s.store.value.handoffCloudWatchFolder == nil)
    }

    @Test func choosingAnotherCloudFolderWhilePollingStartsNoWatchOnTheOldSnapshot() async throws {
        let s = try Setup(); defer { s.remove() }
        let other = DriveFolderRef(source: .remote(driveID: "fixture-drive"), url: URL(string: "fixture-drive://root/other")!)
        s.watcher.setCloudFolder(Self.cloudFolder)
        let start = s.clock.date
        #expect(s.watcher.beginCloudWatch(at: start))
        s.listing.set(Self.cloudFolder, [Self.entry("时轨之门.mkv")])
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(1)))   // the snapshot of folder A
        // The same folder chosen again changes nothing.
        s.watcher.setCloudFolder(Self.cloudFolder)
        #expect(s.watcher.isWatchingCloud)
        // Folder B already holds videos: they are not new.
        s.listing.set(other, [Self.entry("星环战记.mp4", in: "other"), Self.entry("晴空物语.mkv", in: "other")])
        s.watcher.setCloudFolder(other)
        #expect(!s.watcher.isWatchingCloud, "the watch of the old folder ended")
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(91)) == false)
        #expect(s.watcher.arrivals.isEmpty, "nothing in the new folder counts as new")
        // A later hand-off starts a fresh watch whose first listing is the snapshot.
        #expect(s.watcher.beginCloudWatch(at: start.addingTimeInterval(100)))
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(101)))
        #expect(s.watcher.arrivals.isEmpty)
    }

    @Test func aFolderThatIsStillBeingFilledIsNotLookedInto() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        s.watcher.setLocalFolder(s.watched)
        // Safari keeps an unfinished download as a folder that holds the file under its final name.
        try s.write("时轨之门.mp4.download/时轨之门.mp4")
        try s.write("星环战记.mkv.part/星环战记.mkv")
        try s.write("雾港的回声.mkv")
        for _ in 0..<4 { await s.scan(then: 11) }
        #expect(s.watcher.arrivals.map(\.name) == ["雾港的回声.mkv"])
    }

    @Test func aHandOffDuringAPollKeepsTheRestartedSixHours() async throws {
        let s = try Setup(); defer { s.remove() }
        s.watcher.setCloudFolder(Self.cloudFolder)
        let start = s.clock.date
        #expect(s.watcher.beginCloudWatch(at: start))
        s.listing.set(Self.cloudFolder, [])
        let watcher = s.watcher
        // A second hand-off arrives while the poll is listing: the six hours start over from there.
        s.listing.duringListing = { _ = watcher.beginCloudWatch(at: start.addingTimeInterval(5 * 3600)) }
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(3600)))
        s.listing.duringListing = nil
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(7 * 3600)), "seven hours after the first, but only two after the second")
        #expect(s.watcher.isWatchingCloud)
    }

    @Test func aStopAndRestartDuringAPollLeavesTheNewWatchItsOwnSnapshot() async throws {
        let s = try Setup(); defer { s.remove() }
        s.watcher.setCloudFolder(Self.cloudFolder)
        let start = s.clock.date
        #expect(s.watcher.beginCloudWatch(at: start))
        s.listing.set(Self.cloudFolder, [Self.entry("时轨之门.mkv")])
        let watcher = s.watcher, listing = s.listing
        // The reminder is switched off and a hand-off restarts the watch while the first poll is listing.
        listing.duringListing = {
            listing.duringListing = nil
            watcher.setReminds(false)
            _ = watcher.beginCloudWatch(at: start.addingTimeInterval(5))
        }
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(1)) == false, "the old poll gives up")
        // The new watch has not taken its snapshot yet: its first listing is the snapshot, so nothing in it is new.
        s.listing.set(Self.cloudFolder, [Self.entry("时轨之门.mkv"), Self.entry("星环战记.mp4")])
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(10)))
        #expect(s.watcher.arrivals.isEmpty, "the old poll's stale state did not replace the new watch's")
        s.listing.set(Self.cloudFolder, [Self.entry("时轨之门.mkv"), Self.entry("星环战记.mp4"), Self.entry("晴空物语.mkv")])
        #expect(await s.watcher.pollCloud(at: start.addingTimeInterval(100)))
        #expect(s.watcher.arrivals.map(\.name) == ["晴空物语.mkv"], "reported once")
    }

    @Test func arrivalsAreNeverWrittenToDisk() async throws {
        let s = try Setup(); defer { s.remove() }
        try FileManager.default.createDirectory(at: s.watched, withIntermediateDirectories: true)
        s.watcher.setLocalFolder(s.watched)
        try s.write("雾港的回声.mkv")
        await s.scan(then: 11); await s.scan(then: 11)
        #expect(s.watcher.arrivals.count == 1)
        let stored = try Data(contentsOf: s.folder.appendingPathComponent("preferences.json"))
        #expect(stored.range(of: Data("雾港的回声".utf8)) == nil)
    }
}
