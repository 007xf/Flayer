import CoreServices
import Foundation
import Observation

// "Coming back": notices that a download finished, in a local folder the user chose or in a cloud folder after a cloud hand-off.
// Nothing here is written to disk (the list of arrivals is in memory) except the two folder choices in the preferences.

/// A finished video found by the watcher.
struct HandoffArrival: Identifiable, Equatable, Sendable {
    enum Place: Equatable, Sendable { case local, cloud }
    let id: UUID
    /// The file's name.
    let name: String
    let place: Place
    /// The name of the folder it was found in (for display).
    let folderName: String
    /// What `play(_:)` opens: a file URL, or the drive's stable URL for a cloud file.
    let url: URL
    let size: Int64?
    /// When the watcher reported it.
    let date: Date
}

/// A remote folder chosen as the place cloud downloads land in. Stored in the preferences.
struct HandoffCloudFolder: Codable, Equatable, Sendable {
    var driveID: String
    var url: String
    var itemID: String?

    init(driveID: String, url: String, itemID: String? = nil) { self.driveID = driveID; self.url = url; self.itemID = itemID }

    init?(_ folder: DriveFolderRef) {
        guard case .remote(let id) = folder.source else { return nil }
        self.init(driveID: id, url: folder.url.absoluteString, itemID: folder.itemID)
    }

    var folder: DriveFolderRef? {
        guard let url = URL(string: url) else { return nil }
        return DriveFolderRef(source: .remote(driveID: driveID), url: url, itemID: itemID)
    }
}

// MARK: - Folder monitoring seam

/// A running folder monitor. `stop()` releases the stream and is safe to call twice.
protocol HandoffMonitorToken: AnyObject {
    func stop()
}

protocol HandoffFolderMonitoring {
    /// Starts watching `folder`; `onChange` may be called on any thread. Nil when the stream could not be started.
    func start(folder: URL, onChange: @escaping @Sendable () -> Void) -> (any HandoffMonitorToken)?
}

/// FSEvents on a folder. The stream is stopped, invalidated and released by `stop()`.
final class FSEventsFolderMonitor: HandoffMonitorToken, @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "org.flayer.handoff.fsevents", qos: .utility)
    private static let queueKey = DispatchSpecificKey<Void>()
    private let handler: @Sendable () -> Void

    var isActive: Bool { stream != nil }

    init?(folder: URL, latency: TimeInterval = 1, handler: @escaping @Sendable () -> Void) {
        self.handler = handler
        queue.setSpecific(key: Self.queueKey, value: ())
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<FSEventsFolderMonitor>.fromOpaque(info).takeUnretainedValue().handler()
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let created = FSEventStreamCreate(nil, callback, &context, [folder.path] as CFArray,
                                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags) else { return nil }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return nil
        }
        stream = created
    }

    func stop() {
        guard let stream else { return }
        self.stream = nil
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        // The callback holds this object unretained: wait for one that was already queued before the object can go away.
        if DispatchQueue.getSpecific(key: Self.queueKey) == nil { queue.sync {} }
    }

    deinit { stop() }
}

struct LiveHandoffFolderMonitoring: HandoffFolderMonitoring {
    func start(folder: URL, onChange: @escaping @Sendable () -> Void) -> (any HandoffMonitorToken)? {
        FSEventsFolderMonitor(folder: folder, handler: onChange)
    }
}

// MARK: - Local folder: what counts as a finished video

/// One file seen in a scan.
struct HandoffFileFact: Equatable, Sendable {
    let directory: String
    let name: String
    let url: URL
    let size: Int64
    let modified: Date
    let created: Date
}

/// The result of reading a watched folder: its files down to two levels, and the names present in each directory.
struct HandoffFolderScan: Equatable, Sendable {
    var files: [HandoffFileFact] = []
    var namesByDirectory: [String: Set<String>] = [:]

    /// At most two directory levels: the folder itself and the folders directly inside it (a torrent often creates one).
    static let maximumDepth = 2
    static let maximumEntriesPerDirectory = 20_000
    /// Entries examined in one scan across all directories: a huge archive folder cannot make every rescan list millions of files.
    static let maximumEntriesPerScan = 20_000
    static let maximumSubfolders = 500

    /// Reads `root`. Blocking file system work: call it off the main actor.
    nonisolated static func read(_ root: URL, maximumEntries: Int = maximumEntriesPerScan) -> HandoffFolderScan {
        var scan = HandoffFolderScan()
        var subfolders: [URL] = []
        var examined = 0
        func list(_ directory: URL, depth: Int) {
            // Kind first (cheap); size and dates are read only for video files, the only ones that can be reported.
            let kindKeys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
            let factKeys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .creationDateKey]
            guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: kindKeys,
                                                                             options: [.skipsHiddenFiles]) else { return }
            var names = Set<String>()
            for entry in entries.prefix(maximumEntriesPerDirectory) {
                guard examined < maximumEntries else { break }
                examined += 1
                let name = entry.lastPathComponent
                names.insert(name.lowercased())
                guard let values = try? entry.resourceValues(forKeys: Set(kindKeys)), values.isSymbolicLink != true else { continue }
                if values.isDirectory == true {
                    // A folder a download tool is still filling (Safari's `name.mp4.download` holds `name.mp4` under its final name).
                    let lowered = name.lowercased()
                    if HandoffLocalTracker.partialSuffixes.contains(where: lowered.hasSuffix) { continue }
                    if depth < maximumDepth, subfolders.count < maximumSubfolders { subfolders.append(entry) }
                } else if values.isRegularFile == true, SubtitleLocator.isVideoFile(entry),
                          let facts = try? entry.resourceValues(forKeys: factKeys) {
                    let modified = facts.contentModificationDate ?? .distantPast
                    scan.files.append(HandoffFileFact(directory: directory.path, name: name, url: entry,
                                                      size: Int64(facts.fileSize ?? 0), modified: modified,
                                                      created: facts.creationDate ?? modified))
                }
            }
            scan.namesByDirectory[directory.path] = names
        }
        list(root, depth: 1)
        for folder in subfolders { list(folder, depth: 2) }
        return scan
    }
}

/// Decides, from successive scans, which files are finished videos that appeared after the watcher started.
struct HandoffLocalTracker: Sendable {
    /// A file counts as finished when its size and modification date are the same at two checks at least this far apart.
    static let stabilityInterval: TimeInterval = 10
    /// Name endings of files a download tool is still writing (lower-case).
    static let partialSuffixes = [".part", ".!qb", ".crdownload", ".download", ".aria2", ".tmp"]

    private struct Observation: Sendable { var size: Int64; var modified: Date; var since: Date }

    let startedAt: Date
    private var observations: [String: Observation] = [:]
    private var reported: Set<String> = []

    init(startedAt: Date) { self.startedAt = startedAt }

    /// True while some candidate has not yet been seen unchanged for the stability interval (the next check should come soon).
    private(set) var hasUnsettledCandidates = false
    var reportedCountForTesting: Int { reported.count }

    /// Files that became stable at `now`. A file is reported once.
    mutating func evaluate(_ scan: HandoffFolderScan, now: Date) -> [HandoffFileFact] {
        var finished: [HandoffFileFact] = [], present = Set<String>()
        hasUnsettledCandidates = false
        for file in scan.files {
            guard Self.isCandidate(file, among: scan.namesByDirectory[file.directory] ?? []),
                  file.modified >= startedAt || file.created >= startedAt else { continue }
            let key = file.url.path
            present.insert(key)
            if reported.contains(key) { continue }
            if let seen = observations[key], seen.size == file.size, seen.modified == file.modified {
                if now.timeIntervalSince(seen.since) >= Self.stabilityInterval {
                    reported.insert(key)
                    observations[key] = nil
                    finished.append(file)
                } else {
                    hasUnsettledCandidates = true
                }
            } else {
                observations[key] = Observation(size: file.size, modified: file.modified, since: now)
                hasUnsettledCandidates = true
            }
        }
        for key in observations.keys where !present.contains(key) { observations[key] = nil }
        // Only files still in the folder are remembered as reported: the set cannot grow for the life of the session.
        reported.formIntersection(present)
        return finished
    }

    /// A video file whose name carries no partial suffix and that has no partial sibling.
    static func isCandidate(_ file: HandoffFileFact, among names: Set<String>) -> Bool {
        let lowered = file.name.lowercased()
        guard SubtitleLocator.isVideoFile(file.url), !partialSuffixes.contains(where: lowered.hasSuffix) else { return false }
        let stem = (lowered as NSString).deletingPathExtension
        for suffix in partialSuffixes where names.contains(lowered + suffix) || names.contains(stem + suffix) { return false }
        return true
    }
}

// MARK: - The watcher

/// Reports videos that finished downloading. Owned by the session next to the coordinator.
///
/// Local: `setLocalFolder(_:)` stores the folder the user chose and watches it (FSEvents plus a slow rescan). Only files that
/// appeared or changed after the watcher started count; see `HandoffLocalTracker`.
/// Cloud: a cloud hand-off first tries to snapshot the chosen folder via `listIfReady`; only a successful hand-off
/// starts the 90-second, six-hour watch. This class never starts the helper or opens a connection of its own.
@MainActor
@Observable
public final class HandoffArrivalWatcher {
    static let maximumArrivals = 50
    static let cloudPollInterval: TimeInterval = 90
    static let cloudTimeLimit: TimeInterval = 6 * 60 * 60
    /// Not `let` only so that a test can shorten it.
    static var localFallbackInterval: TimeInterval = 30
    /// The least time between the end of one scan of the local folder and the start of one a file-system event asks for. An active
    /// download reports changes about once a second; the stability rule needs checks ten seconds apart, so more scans add nothing.
    static let localEventScanSpacing: TimeInterval = 5
    static let maximumCloudSubfolders = 20

    /// Newest first, at most `maximumArrivals`.
    private(set) var arrivals: [HandoffArrival] = []
    private(set) var localFolder: URL?
    private(set) var cloudFolder: DriveFolderRef?
    /// True while the cloud folder is being polled.
    private(set) var isWatchingCloud = false
    var isWatchingLocal: Bool { localToken != nil }

    @ObservationIgnored private let preferences: FlayerPreferencesStore
    @ObservationIgnored private let listing: any DriveBrowserListing
    @ObservationIgnored private let monitoring: any HandoffFolderMonitoring
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let opener: @MainActor (FlayerOpenRequest) -> Void
    @ObservationIgnored private let recordsHistory: @MainActor () -> Bool
    /// Adds a reported file to the local library when history recording is on. The live session leaves this unset: the library has
    /// no call that adds one loose file (see the hand-back notes), and `addFolder` would register the whole watched folder.
    @ObservationIgnored var addToLibrary: (@MainActor (HandoffArrival) async -> Void)?
    @ObservationIgnored private var localToken: (any HandoffMonitorToken)?
    @ObservationIgnored private var localTracker: HandoffLocalTracker?
    @ObservationIgnored private var localTask: Task<Void, Never>?
    /// The fallback loop of the local watcher (for the test that checks it ends with the watcher).
    var localTaskForTesting: Task<Void, Never>? { localTask }
    @ObservationIgnored private var isScanningLocal = false
    @ObservationIgnored private var lastLocalScanFinished: Date?
    /// The scan the events are waiting on; events that arrive while it waits or runs add nothing but one more round.
    @ObservationIgnored private var eventScanTask: Task<Void, Never>?
    @ObservationIgnored private var eventScanWanted = false
    /// The event scan in progress (for the test that waits for it) and how many scans of the local folder have run.
    var eventScanTaskForTesting: Task<Void, Never>? { eventScanTask }
    @ObservationIgnored private(set) var localScanCount = 0
    /// How the event scan waits out the spacing (a test replaces it).
    @ObservationIgnored var eventScanSleep: @MainActor (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
    @ObservationIgnored private var cloudTask: Task<Void, Never>?
    @ObservationIgnored private var cloudState: CloudState?

    /// Counts the cloud watches: bumped when one begins or stops, so a poll that was suspended across a restart can tell.
    private var cloudGeneration = 0

    /// No share URLs, extraction codes, query text or persistent identifiers are retained here.
    private struct PanSouRequest {
        let id: UUID
        // An ID re-registered after opt-out cannot inherit the prior in-flight listing.
        let registration = UUID()
        var candidates: Set<UUID> = []
        var selected: UUID?
    }

    private var panSouRequests: [PanSouRequest] = []

    private struct CloudState {
        var startedAt: Date
        var known: Set<String> = []
        var hasSnapshot = false
        var subfolders: [DriveFolderRef] = []
        var awaitingBaseline: Set<DriveFolderRef> = []
        /// Unlike the six-hour clock, this boundary must not move on a second hand-off.
        var missedSince: Date?

        @MainActor mutating func snapshotRoot(_ entries: [NetworkShareEntry], in folder: DriveFolderRef) {
            known = Set(entries.map { $0.url.absoluteString })
            hasSnapshot = true
            let directories = entries.filter { $0.kind == .folder }.sorted {
                ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast)
            }
            for entry in directories {
                let child = folder.child(entry)
                if awaitingBaseline.insert(child).inserted { subfolders.append(child) }
                if subfolders.count == HandoffArrivalWatcher.maximumCloudSubfolders { break }
            }
        }

        func newerThanHandOff(_ entry: NetworkShareEntry) -> Bool {
            guard let missedSince, let date = entry.modified else { return false }
            return date > missedSince
        }
    }

    /// The listing and the deadline finish on the main actor. Keep completed pages if a later page stalls.
    @MainActor private final class SnapshotRead {
        var state: CloudState
        var waiting: CheckedContinuation<Void, Never>?
        init(at date: Date) { state = CloudState(startedAt: date) }

        func finish() {
            let continuation = waiting
            waiting = nil
            continuation?.resume()
        }
    }

    init(preferences: FlayerPreferencesStore? = nil,
         listing: any DriveBrowserListing = LiveDriveListing(drives: { RemoteDriveRegistry.live.providers }),
         monitoring: any HandoffFolderMonitoring = LiveHandoffFolderMonitoring(),
         now: @escaping @MainActor () -> Date = { Date() },
         recordsHistory: @escaping @MainActor () -> Bool = { FlayerPreferencesStore.shared.value.persistHistory },
         opener: @escaping @MainActor (FlayerOpenRequest) -> Void) {
        self.preferences = preferences ?? FlayerPreferencesStore.shared
        self.listing = listing
        self.monitoring = monitoring
        self.now = now
        self.recordsHistory = recordsHistory
        self.opener = opener
        self.preferences.panSouWatchers.add(self)
    }

    // MARK: Choices

    /// Starts watching what the preferences hold (call once when the session starts). Cloud polling starts after a cloud hand-off only.
    func restoreFromPreferences() {
        let stored = preferences.value
        let restored = stored.handoffCloudWatchFolder?.folder
        if isWatchingCloud, restored != cloudFolder || !stored.handoffRemindsWhenDownloaded { stopCloud() }
        cloudFolder = restored
        if stored.handoffRemindsWhenDownloaded, let path = stored.handoffLocalWatchFolder {
            startLocal(URL(fileURLWithPath: path, isDirectory: true))
        }
    }

    /// The folder the user chose with the open panel, or nil to stop watching. Stored in the preferences.
    func setLocalFolder(_ folder: URL?) {
        preferences.value.handoffLocalWatchFolder = folder?.standardizedFileURL.path
        if let folder, preferences.value.handoffRemindsWhenDownloaded { startLocal(folder.standardizedFileURL) } else { stopLocal() }
    }

    /// The "remind me on the home screen" switch of the settings: off stops both watchers (the folders stay chosen), on starts the
    /// local one again.
    func setReminds(_ on: Bool) {
        preferences.value.handoffRemindsWhenDownloaded = on
        if on {
            if let path = preferences.value.handoffLocalWatchFolder { startLocal(URL(fileURLWithPath: path, isDirectory: true)) }
        } else {
            stopLocal()
            stopCloud()
        }
    }

    /// The remote folder the user chose in the drive browser, or nil to forget it. Stored in the preferences.
    func setCloudFolder(_ folder: DriveFolderRef?) {
        let stored = folder.flatMap(HandoffCloudFolder.init)
        preferences.value.handoffCloudWatchFolder = stored
        let previous = cloudFolder
        cloudFolder = stored?.folder
        // A running watch holds a snapshot of the old folder: against the new one every video in it would count as new.
        if cloudFolder == nil || cloudFolder != previous { stopCloud() }
    }

    // MARK: Actions

    /// Opens the arrival through the player and removes it from the list.
    func play(_ arrival: HandoffArrival) {
        opener(FlayerOpenRequest(source: .url(arrival.url)))
        dismiss(arrival)
    }

    /// Opens every arrival, in the order they were found: the first one plays and the rest join the playlist. Clears the list.
    /// Local files go as one request; arrivals in a cloud folder are opened one after the other.
    func playAll() { playAll(arrivals) }

    /// The ordinary notice may be next to a separate cloud-candidate notice. Take only its visible IDs, in the watcher's order,
    /// and resolve them again here: an evicted file must not play, nor may an arrival that came later be consumed.
    func playAll(_ subset: [HandoffArrival]) {
        let ids = Set(subset.map(\.id))
        let ordered = arrivals.reversed().filter { ids.contains($0.id) }
        guard let first = ordered.first else { return }
        if ordered.allSatisfy({ $0.url.isFileURL }) {
            opener(FlayerOpenRequest(source: .files(ordered.map(\.url))))
        } else {
            opener(FlayerOpenRequest(source: .url(first.url)))
            for next in ordered.dropFirst() {
                opener(FlayerOpenRequest(source: .url(next.url), autoplay: false, appendToPlaylist: true))
            }
        }
        arrivals.removeAll { ids.contains($0.id) }
    }

    func dismiss(_ arrival: HandoffArrival) { arrivals.removeAll { $0.id == arrival.id } }

    func dismissAll() { arrivals.removeAll() }

    /// Puts a fixed list in place of the arrivals (newest first). For the render samples only: nothing is watched or written.
    func seedForSnapshot(_ list: [HandoffArrival]) { arrivals = list }

    /// Stops both watchers and releases the FSEvents stream. The arrivals already reported stay.
    func stop() {
        stopLocal()
        stopCloud()
    }

    // MARK: Local

    private func startLocal(_ folder: URL) {
        stopLocal()
        localFolder = folder
        localTracker = HandoffLocalTracker(startedAt: now())
        localToken = monitoring.start(folder: folder) { [weak self] in
            Task { @MainActor [weak self] in self?.localFolderChanged() }
        }
        localTask = Task { [weak self] in
            while !Task.isCancelled {
                // The watcher is looked up again in every round: one that was dropped without `stop()` ends its loop here.
                guard let wait = self?.localWaitInterval else { return }
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard !Task.isCancelled, let watcher = self else { return }
                await watcher.scanLocal()
            }
        }
    }

    /// How long the local loop sleeps: a candidate waiting out its stability interval is checked soon; otherwise this is only a fallback.
    private var localWaitInterval: TimeInterval {
        (localTracker?.hasUnsettledCandidates ?? false) ? HandoffLocalTracker.stabilityInterval + 1 : Self.localFallbackInterval
    }

    private func stopLocal() {
        localTask?.cancel()
        localTask = nil
        eventScanTask?.cancel()
        eventScanTask = nil
        eventScanWanted = false
        lastLocalScanFinished = nil
        localToken?.stop()
        localToken = nil
        localTracker = nil
        localFolder = nil
    }

    /// The watched folder changed (a file-system event). Scans started by events are coalesced: none starts sooner than
    /// `localEventScanSpacing` after the previous scan ended, and any number of events in the meantime cause one scan afterwards.
    /// The fallback loop is not held back by this.
    func localFolderChanged() {
        guard localFolder != nil else { return }
        eventScanWanted = true
        guard eventScanTask == nil else { return }
        eventScanTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let watcher = self, watcher.eventScanWanted, watcher.localFolder != nil else { break }
                let wait = watcher.eventScanWait
                if wait > 0 { await watcher.eventScanSleep(wait); continue }
                watcher.eventScanWanted = false
                if !(await watcher.scanLocal()) {
                    // A scan of the fallback loop is running: look again after the spacing.
                    watcher.eventScanWanted = true
                    await watcher.eventScanSleep(Self.localEventScanSpacing)
                }
            }
            if !Task.isCancelled { self?.eventScanTask = nil }
        }
    }

    /// Seconds left before an event may start a scan.
    private var eventScanWait: TimeInterval {
        guard let finished = lastLocalScanFinished else { return 0 }
        return Self.localEventScanSpacing - now().timeIntervalSince(finished)
    }

    /// Reads the watched folder once and reports what finished. Called by the events, the timer and tests. False when it did not
    /// scan (nothing watched, or a scan is already running).
    @discardableResult
    func scanLocal() async -> Bool {
        guard let folder = localFolder, localTracker != nil, !isScanningLocal else { return false }
        isScanningLocal = true
        localScanCount += 1
        defer { isScanningLocal = false; lastLocalScanFinished = now() }
        let scan = await Task.detached(priority: .utility) { HandoffFolderScan.read(folder) }.value
        guard localFolder == folder, var tracker = localTracker else { return true }
        let finished = tracker.evaluate(scan, now: now())
        localTracker = tracker
        for file in finished {
            await report(name: file.name, place: .local, folderName: URL(fileURLWithPath: file.directory).lastPathComponent,
                         url: file.url, size: file.size)
        }
        return true
    }

    // MARK: Cloud

    func clearPanSouRequests() {
        if !panSouRequests.isEmpty { panSouRequests.removeAll() }
    }

    /// A dismissed request must not take another candidate, even from an in-flight poll.
    func cancelPanSouRequest(_ id: UUID) {
        panSouRequests.removeAll { $0.id == id }
    }

    private var canTrackPanSou: Bool {
        isWatchingCloud && preferences.value.handoffRemindsWhenDownloaded && preferences.value.allowsVod(.panSou)
    }

    /// E2 / R3: register only the UUIDs from didHandOffPanSou, on the active
    /// opt-in watch. Duplicate IDs do not reset choices. A hand-off is not a save receipt.
    public func registerPanSouRequests(_ ids: [UUID]) {
        guard canTrackPanSou else { return }
        var known = Set(panSouRequests.map(\.id))
        for id in ids.suffix(Self.maximumArrivals) where known.insert(id).inserted {
            panSouRequests.append(PanSouRequest(id: id))
        }
        if panSouRequests.count > Self.maximumArrivals {
            panSouRequests.removeFirst(panSouRequests.count - Self.maximumArrivals)
        }
    }

    /// Only new videos from this watch, newest first. Neither timing nor a matching name proves ownership.
    func cloudCandidates(for requestID: UUID) -> [HandoffArrival] {
        guard canTrackPanSou, let request = panSouRequests.first(where: { $0.id == requestID }),
              request.selected == nil else { return [] }
        return arrivals.filter { $0.place == .cloud && request.candidates.contains($0.id) }
    }

    /// Explicitly associate one visible video with one request. A duplicate or stale choice is rejected.
    @discardableResult
    func confirmCloudArrival(_ arrivalID: UUID, for requestID: UUID) -> Bool {
        guard cloudCandidates(for: requestID).contains(where: { $0.id == arrivalID }),
              let index = panSouRequests.firstIndex(where: { $0.id == requestID }) else { return false }
        var updated = panSouRequests
        for i in updated.indices { updated[i].candidates.remove(arrivalID) }
        updated[index].selected = arrivalID
        updated[index].candidates.removeAll()
        panSouRequests = updated
        return true
    }

    /// The confirmed item only, until it is played, dismissed, evicted, or the watch ends.
    func cloudArrival(for requestID: UUID) -> HandoffArrival? {
        guard canTrackPanSou, let selected = panSouRequests.first(where: { $0.id == requestID })?.selected else { return nil }
        return arrivals.first { $0.place == .cloud && $0.id == selected }
    }

    /// Read before copying/opening, but start or extend the watch only after the client accepts the hand-off.
    /// A task group would still wait on a provider ignoring cancellation. This deadline covers the whole snapshot.
    func prepareCloudWatch() async -> (@MainActor () -> Void)? {
        guard preferences.value.handoffRemindsWhenDownloaded, let folder = cloudFolder else { return nil }
        let generation = cloudGeneration
        var baseline: CloudState?
        if cloudState == nil {
            let read = SnapshotRead(at: now())
            await withCheckedContinuation { ready in
                read.waiting = ready
                let reader = Task { @MainActor [weak self, listing] in
                    defer { read.finish() }
                    guard !Task.isCancelled, self?.cloudGeneration == generation,
                          let root = await listing.listIfReady(folder), !Task.isCancelled,
                          self?.cloudGeneration == generation else { return }
                    read.state.snapshotRoot(root, in: folder)
                    for child in read.state.subfolders {
                        guard !Task.isCancelled, self?.cloudGeneration == generation else { return }
                        guard let page = await listing.listIfReady(child), !Task.isCancelled,
                              self?.cloudGeneration == generation else { continue }
                        read.state.known.formUnion(page.map { $0.url.absoluteString })
                        read.state.awaitingBaseline.remove(child)
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) {
                    guard read.waiting != nil else { return }
                    reader.cancel()
                    read.finish()
                }
            }
            baseline = read.state
            if !read.state.hasSnapshot || !read.state.awaitingBaseline.isEmpty { baseline?.missedSince = now() }
        }
        return { [weak self, baseline] in
            guard let self, self.cloudGeneration == generation, self.cloudFolder == folder else { return }
            self.startCloud(baseline: baseline)
        }
    }

    func startCloud() { startCloud(baseline: nil) }

    private func startCloud(baseline: CloudState?) {
        guard preferences.value.handoffRemindsWhenDownloaded, beginCloudWatch() else { return }
        if var baseline {
            baseline.startedAt = now()
            cloudState = baseline
        }
        let needsInitialPoll = baseline == nil
        cloudTask = Task { [weak self] in
            if needsInitialPoll { await self?.pollCloud() }
            while !Task.isCancelled, self?.isWatchingCloud == true {
                try? await Task.sleep(nanoseconds: UInt64(Self.cloudPollInterval * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await self?.pollCloud()
            }
        }
    }

    /// Marks the cloud folder as being watched from `time` (default: now) without starting the timer. True when a new watch began;
    /// false when none is chosen, or one is already running (its six hours start over).
    @discardableResult
    func beginCloudWatch(at time: Date? = nil) -> Bool {
        guard cloudFolder != nil else { return false }
        if cloudState != nil {
            cloudState?.startedAt = time ?? now()
            return false
        }
        cloudState = CloudState(startedAt: time ?? now())
        cloudGeneration += 1
        isWatchingCloud = true
        return true
    }

    private func stopCloud() {
        cloudTask?.cancel()
        cloudTask = nil
        cloudState = nil
        clearPanSouRequests()
        cloudGeneration += 1
        isWatchingCloud = false
    }

    /// Poll the root and at most twenty direct folders. An unavailable baseline reports only dated videos
    /// newer than the hand-off the first time that directory can be listed; after that, compare URLs.
    /// Returns false once the time limit has passed and the polling has been stopped.
    @discardableResult
    func pollCloud(at time: Date? = nil) async -> Bool {
        let time = time ?? now()
        guard let folder = cloudFolder, var state = cloudState else { return false }
        // A stop followed by a restart during an await is a different watch: its state must not be overwritten by this poll's copy.
        let generation = cloudGeneration
        guard time.timeIntervalSince(state.startedAt) <= Self.cloudTimeLimit else {
            stopCloud()
            return false
        }
        // A new hand-off while listIfReady is suspended must not claim results of this earlier poll.
        if !canTrackPanSou { clearPanSouRequests() }
        let eligible = Set(panSouRequests.compactMap { $0.selected == nil ? $0.registration : nil })
        let page = await listing.listIfReady(folder)
        guard cloudGeneration == generation, cloudState != nil, cloudFolder == folder else { return false }
        guard let entries = page else {
            if !state.hasSnapshot, state.missedSince == nil { cloudState?.missedSince = state.startedAt }
            return true
        }
        func key(_ entry: NetworkShareEntry) -> String { entry.url.absoluteString }
        var found: [(NetworkShareEntry, DriveFolderRef)] = []
        if !state.hasSnapshot {
            state.snapshotRoot(entries, in: folder)
            var late = Set<String>()
            for entry in entries where state.newerThanHandOff(entry) && Self.isVideoEntry(entry) {
                if late.insert(key(entry)).inserted { found.append((entry, folder)) }
            }
        } else {
            var newFolders: [DriveFolderRef] = []
            for entry in entries where state.known.insert(key(entry)).inserted {
                if entry.kind == .folder {
                    if newFolders.count < Self.maximumCloudSubfolders { newFolders.append(folder.child(entry)) }
                } else if Self.isVideoEntry(entry) {
                    found.append((entry, folder))
                }
            }
            // Leave room for genuinely new folders even if the pre-existing ones already fill the limit.
            if !newFolders.isEmpty {
                state.subfolders = Array((newFolders + state.subfolders).prefix(Self.maximumCloudSubfolders))
                state.awaitingBaseline.formIntersection(state.subfolders)
            }
        }
        for child in state.subfolders {
            let page = await listing.listIfReady(child)
            guard cloudGeneration == generation else { return false }
            guard let inner = page else { continue }
            let first = state.awaitingBaseline.remove(child) != nil
            for entry in inner where entry.kind != .folder && state.known.insert(key(entry)).inserted && Self.isVideoEntry(entry) {
                if !first || state.newerThanHandOff(entry) { found.append((entry, child)) }
            }
        }
        if !state.awaitingBaseline.isEmpty, state.missedSince == nil { state.missedSince = state.startedAt }
        // A hand-off that arrived during the listing restarted the six hours: keep its start time.
        guard cloudGeneration == generation, let live = cloudState else { return false }
        state.startedAt = live.startedAt
        cloudState = state
        for (entry, parent) in found {
            guard cloudGeneration == generation else { return false }
            let url = listing.stableSource(for: entry, in: parent)?.url ?? entry.url
            await report(name: entry.name, place: .cloud, folderName: parent.url.lastPathComponent,
                         url: url, size: entry.size, eligiblePanSou: eligible)
        }
        return true
    }

    private static func isVideoEntry(_ entry: NetworkShareEntry) -> Bool {
        entry.kind == .media && SubtitleLocator.isVideoFile(URL(fileURLWithPath: entry.name))
    }

    // MARK: Reporting

    private func report(name: String, place: HandoffArrival.Place, folderName: String, url: URL,
                        size: Int64?, eligiblePanSou: Set<UUID> = []) async {
        let arrival = HandoffArrival(id: UUID(), name: name, place: place, folderName: folderName, url: url, size: size, date: now())
        arrivals.insert(arrival, at: 0)
        if arrivals.count > Self.maximumArrivals { arrivals.removeLast(arrivals.count - Self.maximumArrivals) }
        if !eligiblePanSou.isEmpty, canTrackPanSou {
            let visible = Set(arrivals.map(\.id))
            var updated = panSouRequests
            for i in updated.indices where updated[i].selected == nil && eligiblePanSou.contains(updated[i].registration) {
                updated[i].candidates.formIntersection(visible)
                updated[i].candidates.insert(arrival.id)
            }
            panSouRequests = updated
        }
        // With history recording off nothing is written.
        if recordsHistory(), let addToLibrary { await addToLibrary(arrival) }
    }
}
