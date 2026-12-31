import AppKit
import Combine
import Observation

/// Provenance and online decisions only. Never expose provider IDs, paths or URLs to observers.
struct PosterLookupFacts: Equatable, Codable, Sendable {
    private let rawSource: String
    var source: ArtworkSource? { ArtworkSource(rawValue: rawSource) }
    let provider: String
    let usedNFO: Bool
    let failedAt: Date?
    // A chosen provider match and an automatic result both have source .online.
    private let lockedMatch: Bool?
    var isUserDecision: Bool { source == .user || lockedMatch == true }

    init(source: ArtworkSource, provider: String, usedNFO: Bool = false,
         stamp: String = "", fetchedAt: Date? = nil, onlineResult: String = "none", userLocked: Bool = false) {
        self.rawSource = source.rawValue
        self.lockedMatch = source == .online && userLocked ? true : nil
        self.provider = source == .online ? provider.lowercased() : ""
        self.usedNFO = source == .sidecar && usedNFO
        // The producer records m(iss)/e(rror)/p(artial) + t(itle)/f(rame); n means not tried.
        let code = stamp.split(separator: "|").last.map(String.init) ?? ""
        let storedMiss = source == .miss || (source == .generated && stamp.hasPrefix("g")
            && ["mt", "mf", "et", "ef", "pt", "pf"].contains(code))
        self.failedAt = storedMiss || ["error", "miss", "partial"].contains(onlineResult) ? fetchedAt : nil
    }
}

@MainActor @Observable
private final class PosterLookupLedger {
    struct Live: Equatable {
        let value: PosterLookupFacts
        let invalidatedAt: UInt64
    }

    var facts: [String: Live] = [:]
    // A catalogue read that started before a decision cannot resurrect the old facts.
    @ObservationIgnored var revision: UInt64 = 0
    var invalidatedAllAt: UInt64 = 0
    var invalidatedKeys: [String: UInt64] = [:]
    var unitMembershipRevisions: [String: UInt64] = [:]

    func record(_ value: PosterLookupFacts, for key: String) {
        // The pending fence is consumed. Keep its boundary with the live value so
        // a stale sidecar cannot re-attach an old NFO flag to a fresh result.
        let boundary = invalidatedKeys.removeValue(forKey: key) ?? facts[key]?.invalidatedAt ?? 0
        let live = Live(value: value, invalidatedAt: boundary)
        if facts[key] != live { facts[key] = live }
    }

    func invalidateAll() {
        revision &+= 1
        invalidatedAllAt = revision
        invalidatedKeys.removeAll()
        unitMembershipRevisions.removeAll()
        facts.removeAll()
    }

    var gateRevision: UInt64 = 0
}

/// One picture a tile can show, and where it came from.
struct PosterUpdate: @unchecked Sendable {
    let image: NSImage
    let source: ArtworkSource
    /// Grows with every poster the title gets; a later update replaces an earlier one.
    let revision: Int
}

/// Hands decoded posters to the home screen. A view asks for the updates of a title at the pixel width it draws at and gets the
/// poster that is stored for it at once (if any), then the generated poster when it has been made, then a better one (a
/// side-car picture, an embedded cover, an online match) when it arrives: the view replaces what it shows each time.
///
/// - Decoding runs off the main actor and is shared between views; decoded images are kept under a byte limit, least recently used
///   out first.
/// - The poster resolver (side-car, embedded cover, generated poster, online match) runs at most `maximumConcurrentPipelines` titles
///   at a time. A title is queued only while some view still wants it: when its tile disappears before the run has started, the run
///   never starts; a run that has started finishes and its result stays in the poster cache.
/// - A cached poster or an offline placeholder appears before online matching or frame sampling. The next pass follows the
///   artwork source order, and a better result replaces the placeholder through the same stream.
/// - In a snapshot run the store is passive: it serves only the images that were seeded and starts no work.
@MainActor
final class FlayerPosterStore: ObservableObject {
    nonisolated static let defaultByteLimit = 96 * 1024 * 1024
    nonisolated static let defaultConcurrentPipelines = 3

    /// Follows 记录播放历史. With it off nothing is identified, generated or fetched; only a poster that is already stored is shown.
    var recordsHistory = true {
        didSet {
            if !recordsHistory { frameWakes.removeAll() }
            if oldValue != recordsHistory { lookups.gateRevision &+= 1 }
        }
    }
    /// Online matching is switched on and services are installed: titles whose poster is only generated are asked about once per session.
    var onlineActive = false {
        didSet { if oldValue != onlineActive { lookups.gateRevision &+= 1 } }
    }
    /// Serves seeded images only (snapshots).
    var isPassive: Bool {
        didSet { if oldValue != isPassive { lookups.gateRevision &+= 1 } }
    }
    private let lookups = PosterLookupLedger()
    /// How many times each title's poster was decided by hand (a chosen image, a chosen match, the automatic poster restored),
    /// by title key. The title page reloads its TMDB details when the number of its title changes, so a match chosen from the
    /// page shows its overview and cast without reopening the page.
    @Published private(set) var decisions: [String: Int] = [:]
    /// The key of a title that has got another poster file, for whoever keeps the posters of many titles without following each.
    let posterPublished = PassthroughSubject<String, Never>()
    /// Invoked when the automatic folder-season split pass commits new splits or reverts unlocked splits so Home can refresh (N10, N12).
    var onUnitDecisionsChanged: (@MainActor (AutoSplitPassResult) -> Void)?

    let cache: PosterImageCache
    let maximumConcurrentPipelines: Int
    private let artworkStore: ArtworkStore?
    private let resolver: ArtworkResolver?
    private let clock: @Sendable () -> Date

    private final class Subscriber {
        let pixelWidth: Int
        let continuation: AsyncStream<PosterUpdate>.Continuation
        var delivered = 0
        init(pixelWidth: Int, continuation: AsyncStream<PosterUpdate>.Continuation) {
            self.pixelWidth = pixelWidth
            self.continuation = continuation
        }
    }

    private struct PosterFile {
        let url: URL
        let source: ArtworkSource
        let revision: Int
    }

    private enum Phase { case idle, queued, running }

    private final class Entry {
        let key: String
        var title: HomeTitle
        var subscribers: [UUID: Subscriber] = [:]
        var latest: PosterFile?
        var phase = Phase.idle
        var task: Task<Void, Never>?
        var run = 0
        /// Playback may offer a frame while a run is suspended. Check that frame after the running pass finishes.
        var frameRefreshRequested = false
        var retryGate: (@MainActor () -> Bool)?
        var retryRunning = false
        init(title: HomeTitle) { key = title.key; self.title = title }
    }

    private var entries: [String: Entry] = [:]
    private var pending: [String] = []
    private var running = 0
    /// Unique across entries, including a new entry for a title whose old run is still finishing after a clear.
    private var nextRun = 0
    private var revision = 0
    private var seeded: [String: NSImage] = [:]
    /// The newest poster file published for a title, kept after its tile has gone, so that a tile built later (the other home page,
    /// a strip) can ask the memory cache for the picture synchronously (`cachedUpdate`).
    private var published: [String: PosterFile] = [:]
    private var inflight: [PosterImageKey: Task<DecodedPoster?, Never>] = [:]
    /// Keys the resolver has looked at in this session (a stored poster is checked against the files once, not at every appearance).
    private var checked = Set<String>()
    /// Keys the online pass has been run for in this session.
    private var askedOnline = Set<String>()
    /// Candidate signatures already checked by the automatic folder-season split pass, by anchor key.
    private var checkedAutoSplit: [String: Int] = [:]
    /// Cooldown after an incomplete auto-split pass (fetch failure / disallowed / unavailable) before retrying the same key and file set (C1).
    nonisolated static let incompleteAutoSplitRetryCooldown: TimeInterval = 10 * 60
    /// Per-key backoff timestamp for an incomplete pass on a given file-set signature (cleared on `onlineConfigurationChanged`, C1).
    private var incompleteAutoSplitRetryAfter: [String: (signature: Int, until: Date)] = [:]
    /// Maximum number of follow-up automatic split passes running concurrently across keys (N8, FIFO).
    nonisolated static let maxConcurrentAutoSplitPasses = 2
    private struct AutoSplitRequest {
        let title: HomeTitle
        let own: [HomeItem]
        let signature: Int
        let resolver: ArtworkResolver
    }
    /// Currently running follow-up automatic split tasks (capped at `maxConcurrentAutoSplitPasses`, removed only on task unwind).
    private var runningAutoSplitTasks: [String: (id: UUID, signature: Int, task: Task<Void, Never>)] = [:]
    /// FIFO queue of anchor keys waiting for a follow-up auto-split slot (N8).
    private var queuedAutoSplitOrder: [String] = []
    /// Latest queued follow-up auto-split request per key.
    private var queuedAutoSplitRequests: [String: AutoSplitRequest] = [:]
    /// Latest pending replacement request for a key whose older pass is still running or unwinding (N11).
    private var pendingAutoSplitReplacement: [String: AutoSplitRequest] = [:]
    /// Film keys already checked for collection membership in this session.
    private var checkedFilmCollections = Set<String>()
    /// Background follow-up film collection enrichment tasks running outside the poster pipeline's concurrency slots (070-decision §5).
    private var filmCollectionTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    /// Notified when film collection enrichment discovers and stores new collection membership so Home can refresh.
    var onFilmCollectionDiscovered: (@MainActor () -> Void)?
    private var seenGeneration: Int
    private var decodeGeneration = 0
    /// Playback can happen while the tile is absent. A play can bypass the sampling cooldown; an offered frame
    /// only asks the resolver to look again with its current sampling policy.
    private var frameWakes: [(url: URL, retrySampler: Bool)] = []

    /// Counters for tests.
    private(set) var pipelinesStarted = 0
    private(set) var decodes = 0
    private(set) var autoSplitPassesStarted = 0
    /// True when no poster pipeline is running or queued (read-only state for deterministic tests).
    var isIdle: Bool { running == 0 && pending.isEmpty }

    /// Waits until all follow-up automatic split tasks (running, queued, and pending replacements) have completed (for tests).
    func waitForAutoSplits() async {
        while !runningAutoSplitTasks.isEmpty || !queuedAutoSplitOrder.isEmpty || !pendingAutoSplitReplacement.isEmpty {
            if !runningAutoSplitTasks.isEmpty {
                let current = runningAutoSplitTasks.values.map(\.task)
                for task in current { await task.value }
            } else {
                pumpAutoSplits()
                if runningAutoSplitTasks.isEmpty { break }
            }
        }
    }

    /// Waits ONLY for the poster store's currently running follow-up split pass for `key` (never for unrelated wall keys, N7).
    /// Drops any not-yet-started queued DB-only pass for `key` because the detail page is about to evaluate the fuller file set.
    func waitForAutoSplit(key: String) async {
        queuedAutoSplitRequests.removeValue(forKey: key)
        queuedAutoSplitOrder.removeAll { $0 == key }
        pendingAutoSplitReplacement.removeValue(forKey: key)
        while let running = runningAutoSplitTasks[key] {
            await running.task.value
        }
    }

    /// Waits until all follow-up film collection enrichment tasks have completed (for tests).
    func waitForFilmCollectionEnrichments() async {
        while !filmCollectionTasks.isEmpty {
            let current = filmCollectionTasks.values.map(\.task)
            for task in current { await task.value }
        }
    }

    init(artworkStore: ArtworkStore?, resolver: ArtworkResolver?, byteLimit: Int = FlayerPosterStore.defaultByteLimit,
         maximumConcurrentPipelines: Int = FlayerPosterStore.defaultConcurrentPipelines, isPassive: Bool = FlayerSnapshotMode.isActive,
         clock: @escaping @Sendable () -> Date = { Date() }) {
        self.maximumConcurrentPipelines = max(1, maximumConcurrentPipelines)
        self.artworkStore = artworkStore
        self.resolver = resolver
        self.clock = clock
        self.cache = PosterImageCache(byteLimit: byteLimit)
        self.isPassive = isPassive
        self.seenGeneration = artworkStore?.currentGeneration ?? 0
    }

    // MARK: Asking for posters

    var lookupRevision: UInt64 { lookups.revision }

    /// Revision of the decisions that can change this title (including a split unit's anchor).
    /// The pending fence moves into the live fact when consumed; its value does not change.
    /// Read-only and independent of poster publication and unrelated tiles.
    func lookupRevision(forKeys keys: [String]) -> UInt64 {
        let scopes = keys + keys.compactMap { SeriesUnitScope.parse($0)?.anchorKey }
        return scopes.reduce(lookups.invalidatedAllAt) { boundary, key in
            max(boundary, lookups.invalidatedKeys[key] ?? lookups.facts[key]?.invalidatedAt ?? 0,
                lookups.unitMembershipRevisions[key] ?? 0)
        }
    }

    func lookupFacts(forKey key: String?, fallback: PosterLookupFacts? = nil, readAt: UInt64 = 0,
                     ownerAllowsRefresh: Bool = true) -> PosterLookupFacts? {
        guard let key else { return fallback }
        let live = lookups.facts[key]
        let boundary = lookups.invalidatedKeys[key] ?? live?.invalidatedAt ?? 0
        if readAt < lookups.invalidatedAllAt || readAt < boundary {
            if let live { return live.value }
            // No subscription, store lookup or network work here. A disabled
            // pipeline cannot replace the catalogue, so its provenance remains.
            return ownerAllowsRefresh && allowsOnlineLookup(forKey: key) ? nil : fallback
        }
        if live?.value.source == .sidecar && fallback?.source == .sidecar && fallback?.usedNFO == true {
            return fallback
        }
        return live?.value ?? fallback
    }

    var observedRecordsHistory: Bool {
        _ = lookups.gateRevision
        return recordsHistory
    }

    var allowsOnlineLookup: Bool {
        observedRecordsHistory && !isPassive && onlineActive && resolver != nil
    }

    func allowsOnlineLookup(forKey key: String) -> Bool {
        allowsOnlineLookup && !HomeModelBuilder.isNetworkKey(key)
    }

    /// An explicit user retry shares the normal concurrency cap and is never an automatic retry loop.
    /// Unlike a tile subscription it may finish when no tile is visible.
    func retryOnlineLookup(for title: HomeTitle, whileAllowed: @escaping @MainActor () -> Bool) {
        guard allowsOnlineLookup(forKey: title.key), whileAllowed() else { return }
        syncGeneration()
        let entry = entries[title.key] ?? Entry(title: title)
        guard entry.retryGate == nil, !entry.retryRunning else { return }
        entries[title.key] = entry
        entry.title = title
        entry.retryGate = whileAllowed
        if entry.phase == .idle { enqueue(entry) }
    }

    private func recordLookup(_ record: ArtworkRecord, report: PosterProductionReport? = nil) {
        let facts = PosterLookupFacts(source: record.source, provider: record.provider,
                                      usedNFO: report?.usedSidecarNFO ?? false,
                                      stamp: record.sourceStamp, fetchedAt: record.fetchedAt,
                                      onlineResult: report?.onlineState ?? "none", userLocked: record.userLocked)
        lookups.record(facts, for: record.titleKey)
    }

    private func publishOutcome(_ outcome: ArtworkOutcome, key: String) {
        if let record = outcome.record {
            recordLookup(record, report: outcome.report)
        } else if ["error", "miss", "partial"].contains(outcome.report.onlineState) {
            lookups.record(PosterLookupFacts(source: .miss, provider: "", fetchedAt: clock()), for: key)
        }
        if let url = outcome.fileURL { publish(key: key, url: url, source: outcome.source) }
    }

    /// The poster updates of a title, decoded at `pixelWidth` (the width of the tile in pixels). The stream ends when the task that
    /// reads it is cancelled, which is what releases the title: use it from `.task(id:)`.
    func updates(for title: HomeTitle, pixelWidth: Int) -> AsyncStream<PosterUpdate> {
        syncGeneration()
        let key = title.key
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let entry = entries[key] ?? { let made = Entry(title: title); entries[key] = made; return made }()
            entry.title = title
            let subscriber = Subscriber(pixelWidth: pixelWidth, continuation: continuation)
            entry.subscribers[id] = subscriber
            continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.unsubscribe(key: key, id: id) } }
            if let image = seeded[key] {
                continuation.yield(PosterUpdate(image: image, source: .generated, revision: 0))
            } else if let latest = entry.latest {
                deliver(latest, to: subscriber)
            }
            if !isPassive, entry.phase == .idle { enqueue(entry) }
        }
    }

    /// The poster of a title when it is already in memory (a seeded image, or a decoded poster in the cache), without any work: the
    /// first frame of a tile can show it at once. nil when the poster has to be read or made.
    func cachedUpdate(for title: HomeTitle, pixelWidth: Int) -> PosterUpdate? {
        syncGeneration()
        let key = title.key
        if let image = seeded[key] { return PosterUpdate(image: image, source: .generated, revision: 0) }
        guard let file = published[key], let image = cache.image(for: PosterImageKey(path: file.url.path, pixelWidth: pixelWidth)) else { return nil }
        return PosterUpdate(image: image, source: file.source, revision: file.revision)
    }

    /// The poster that is kept for a title, read from memory or from its file. No run is started for the title: nothing is identified,
    /// made or fetched, and nil means that there is none yet.
    func storedImage(for title: HomeTitle, pixelWidth: Int) async -> NSImage? {
        if let image = cachedUpdate(for: title, pixelWidth: pixelWidth)?.image { return image }
        guard !isPassive else { return nil }
        let known = publishedFile(for: title), store = artworkStore, key = title.key, generation = decodeGeneration
        let read = await Task.detached(priority: .userInitiated) { () -> (url: URL, poster: DecodedPoster)? in
            guard let url = known ?? store.flatMap({ store in store.record(forKey: key).flatMap { store.fileURL(for: $0) } }),
                  let poster = PosterDecoder.decode(fileAt: url, pixelWidth: pixelWidth) else { return nil }
            return (url, poster)
        }.value
        // A clear while the file was read: what it held must not come back.
        guard let read, generation == decodeGeneration else { return nil }
        return NSImage(cgImage: read.poster.image, size: NSSize(width: read.poster.image.width, height: read.poster.image.height))
    }

    /// The same poster file the wall last published, when it still exists.
    func publishedFile(for title: HomeTitle) -> URL? {
        syncGeneration()
        guard let file = published[title.key], FileManager.default.fileExists(atPath: file.url.path) else { return nil }
        return file.url
    }

    /// A ready-made image for a title (snapshots and tests): views get it at once and no work is started for the title.
    func seed(_ image: NSImage, forKey key: String) { seeded[key] = image }

    /// Clears all seeded snapshot/test images so later scenes start without leftover posters.
    func clearSeeded() { seeded.removeAll() }

    /// The picture bytes of a candidate (or any image data) decoded for a row of the match dialog.
    func decode(_ data: Data, pixelWidth: Int) async -> NSImage? {
        let decoded = await Task.detached(priority: .utility) { PosterDecoder.decode(data: data, pixelWidth: pixelWidth) }.value
        return decoded.map { NSImage(cgImage: $0.image, size: NSSize(width: $0.image.width, height: $0.image.height)) }
    }

    // MARK: Invalidation

    /// Everything decoded or checked is forgotten and the titles on screen are run again: after a clear, a changed key or a change of
    /// the online configuration.
    func invalidateAll() {
        dropDecodedImages()
        published.removeAll()
        lookups.invalidateAll()
        checked.removeAll()
        askedOnline.removeAll()
        checkedAutoSplit.removeAll()
        incompleteAutoSplitRetryAfter.removeAll()
        queuedAutoSplitOrder.removeAll()
        queuedAutoSplitRequests.removeAll()
        pendingAutoSplitReplacement.removeAll()
        for entry in runningAutoSplitTasks.values { entry.task.cancel() }
        checkedFilmCollections.removeAll()
        for entry in filmCollectionTasks.values { entry.task.cancel() }
        filmCollectionTasks.removeAll()
        seenGeneration = artworkStore?.currentGeneration ?? 0
        for entry in entries.values { restart(entry) }
    }

    /// A history clear removes the titles themselves. Old subscriptions must not repopulate the cleared cache
    /// before the fresh home model reaches the screen.
    func discardHistory() {
        dropDecodedImages()
        published.removeAll()
        lookups.invalidateAll()
        checked.removeAll()
        askedOnline.removeAll()
        checkedAutoSplit.removeAll()
        incompleteAutoSplitRetryAfter.removeAll()
        queuedAutoSplitOrder.removeAll()
        queuedAutoSplitRequests.removeAll()
        pendingAutoSplitReplacement.removeAll()
        for entry in runningAutoSplitTasks.values { entry.task.cancel() }
        checkedFilmCollections.removeAll()
        for entry in filmCollectionTasks.values { entry.task.cancel() }
        filmCollectionTasks.removeAll()
        frameWakes.removeAll()
        seenGeneration = artworkStore?.currentGeneration ?? 0
        pending.removeAll()
        for entry in entries.values {
            entry.task?.cancel()
            for subscriber in entry.subscribers.values { subscriber.continuation.finish() }
        }
        entries.removeAll()
    }

    private func dropDecodedImages() {
        decodeGeneration += 1
        cache.removeAll()
        for task in inflight.values { task.cancel() }
        inflight.removeAll()
    }

    /// One title decided differently (an image or a match was chosen, or the automatic poster restored): its run starts again.
    func invalidate(key: String) {
        decisions[key, default: 0] += 1
        published[key] = nil
        lookups.revision &+= 1
        lookups.invalidatedKeys[key] = lookups.revision
        lookups.facts[key] = nil
        checked.remove(key)
        askedOnline.remove(key)
        checkedAutoSplit.removeValue(forKey: key)
        incompleteAutoSplitRetryAfter.removeValue(forKey: key)
        queuedAutoSplitRequests.removeValue(forKey: key)
        queuedAutoSplitOrder.removeAll { $0 == key }
        pendingAutoSplitReplacement.removeValue(forKey: key)
        // Keep runningAutoSplitTasks[key] until its defer unwinds so any replacement scheduled by restart(entry)
        // waits in pendingAutoSplitReplacement[key] instead of racing against splitPassRunning (N11).
        runningAutoSplitTasks[key]?.task.cancel()
        checkedFilmCollections.remove(key)
        filmCollectionTasks.removeValue(forKey: key)?.task.cancel()
        if let entry = entries[key] { restart(entry) }
    }

    /// Records that an automatic split or revert changed an anchor's unit membership so any open detail page
    /// for `anchorKey` reloads (`decisions[anchorKey]` bumps), without erasing `checkedAutoSplit[anchorKey]`
    /// or restarting the anchor's already-valid poster pipeline (N23).
    func noteUnitMembershipChanged(anchorKey: String) {
        guard !anchorKey.isEmpty else { return }
        decisions[anchorKey, default: 0] += 1
        lookups.revision &+= 1
        lookups.unitMembershipRevisions[anchorKey] = lookups.revision
    }

    /// Invalidates every distinct non-empty key (e.g. a folded multi-key tile or a split unit and its anchor).
    func invalidate(keys: [String]) {
        var seen = Set<String>()
        for key in keys where !key.isEmpty && seen.insert(key).inserted {
            invalidate(key: key)
        }
    }

    /// Online matching was switched on or the services changed: titles that only have a generated poster are asked about again.
    func onlineConfigurationChanged() {
        askedOnline.removeAll()
        checkedAutoSplit.removeAll()
        incompleteAutoSplitRetryAfter.removeAll()
        queuedAutoSplitOrder.removeAll()
        queuedAutoSplitRequests.removeAll()
        pendingAutoSplitReplacement.removeAll()
        for entry in runningAutoSplitTasks.values { entry.task.cancel() }
        checkedFilmCollections.removeAll()
        for entry in filmCollectionTasks.values { entry.task.cancel() }
        filmCollectionTasks.removeAll()
        for entry in entries.values where !entry.subscribers.isEmpty { restart(entry) }
    }

    func playbackOpened(_ url: URL) {
        requestFrameCheck(for: url, retrySampler: true)
    }

    func playbackFrameAvailable(for url: URL) {
        requestFrameCheck(for: url, retrySampler: false)
    }

    private func requestFrameCheck(for url: URL, retrySampler: Bool) {
        guard recordsHistory, !isPassive else { return }
        syncGeneration()
        let url = Self.frameURL(url)
        let retry = retrySampler || frameWakes.contains { $0.url == url && $0.retrySampler }
        frameWakes.removeAll { $0.url == url }
        frameWakes.append((url, retry))
        if frameWakes.count > 64 { frameWakes.removeFirst() }
        for entry in entries.values where !entry.subscribers.isEmpty && entry.title.items.contains(where: { Self.frameURL($0.url) == url }) {
            switch entry.phase {
            case .idle: enqueue(entry)
            case .queued: break
            case .running: entry.frameRefreshRequested = true
            }
        }
    }

    private static func frameURL(_ url: URL) -> URL { url.isFileURL ? url.standardizedFileURL : url }

    private func restart(_ entry: Entry) {
        entry.retryGate = nil
        entry.retryRunning = false
        entry.latest = nil
        published[entry.key] = nil
        if entry.phase == .running { entry.task?.cancel(); entry.phase = .idle }
        if entry.phase == .queued { pending.removeAll { $0 == entry.key }; entry.phase = .idle }
        if !entry.subscribers.isEmpty, !isPassive { enqueue(entry) }
        else if entry.subscribers.isEmpty { entries[entry.key] = nil }
    }

    private func syncGeneration() {
        guard let artworkStore, artworkStore.currentGeneration != seenGeneration else { return }
        invalidateAll()
    }

    // MARK: Queue

    private func enqueue(_ entry: Entry) {
        guard entry.phase == .idle else { return }
        entry.phase = .queued
        pending.append(entry.key)
        pump()
    }

    private func pump() {
        while running < maximumConcurrentPipelines, let key = pending.popLast() {
            guard let entry = entries[key] else { continue }
            guard !entry.subscribers.isEmpty || entry.retryGate != nil else { entry.phase = .idle; entries[key] = nil; continue }
            running += 1
            entry.phase = .running
            nextRun += 1
            entry.run = nextRun
            entry.frameRefreshRequested = false
            let run = entry.run
            pipelinesStarted += 1
            entry.task = Task { [weak self] in
                let followUp = await self?.runPipeline(key: key)
                self?.pipelineFinished(key: key, run: run)
                if let followUp {
                    if followUp.kind == .series {
                        self?.scheduleAutoSplitIfEligible(for: followUp)
                    } else if followUp.kind == .film {
                        self?.scheduleFilmCollectionEnrichmentIfEligible(for: followUp)
                    }
                }
            }
        }
    }

    private func pipelineFinished(key: String, run: Int) {
        running -= 1
        if let entry = entries[key], entry.run == run {
            if entry.phase == .running { entry.phase = .idle }
            entry.task = nil
            entry.retryRunning = false
            if entry.retryGate != nil {
                enqueue(entry)
            } else if entry.subscribers.isEmpty {
                entries[key] = nil
            } else if entry.frameRefreshRequested {
                enqueue(entry)
            }
        }
        pump()
    }

    private func unsubscribe(key: String, id: UUID) {
        guard let entry = entries[key] else { return }
        entry.subscribers[id] = nil
        guard entry.subscribers.isEmpty, entry.retryGate == nil, !entry.retryRunning else { return }
        switch entry.phase {
        case .queued:
            pending.removeAll { $0 == key }
            entries[key] = nil
        case .running:
            entry.task?.cancel()   // the entry goes when the run ends
        case .idle:
            entries[key] = nil
        }
    }

    // MARK: One title

    private func runPipeline(key: String) async -> HomeTitle? {
        guard !Task.isCancelled, let entry = entries[key] else { return nil }
        let title = entry.title
        let items = title.artworkItems
        if let gate = entry.retryGate {
            entry.retryGate = nil
            entry.retryRunning = true
            guard allowsOnlineLookup, gate(), let resolver else { return nil }
            askedOnline.insert(key)
            let outcome = await resolver.resolve(seriesKey: key, items: items, force: true,
                                                 onlineAllowed: true, allowFrameSampling: false)
            guard !Task.isCancelled, allowsOnlineLookup, gate() else { return nil }
            publishOutcome(outcome, key: key)
            return nil
        }
        let urls = Set(items.map { Self.frameURL($0.url) })
        let wakes = frameWakes.filter { urls.contains($0.url) }
        frameWakes.removeAll { urls.contains($0.url) }
        if let store = artworkStore {
            let lookup = await Task.detached(priority: .userInitiated) { store.lookup(key: key) }.value
            guard !Task.isCancelled else { return nil }
            switch lookup {
            case .ready(let record, let url):
                recordLookup(record)
                publish(key: key, url: url, source: record.source)
            case .knownMiss(let record): recordLookup(record)
            case .expired, .missing: break
            }
        }
        guard !Task.isCancelled, !isPassive, recordsHistory, let resolver else { return nil }
        if !checked.contains(key) || entries[key]?.latest == nil {
            let outcome = await resolver.resolve(seriesKey: key, items: items, force: false, onlineAllowed: false, allowFrameSampling: false)
            guard !Task.isCancelled, recordsHistory else { return nil }
            checked.insert(key)
            publishOutcome(outcome, key: key)
        }
        let source = entries[key]?.latest?.source
        if source == nil || source == .generated || source == .miss {
            let askOnline = onlineActive && !askedOnline.contains(key) && !HomeModelBuilder.isNetworkKey(key)
            let retryDue = await resolver.frameRetryDue(forKey: key, items: items)
            if !Task.isCancelled, recordsHistory, askOnline || retryDue || !wakes.isEmpty {
                if askOnline { askedOnline.insert(key) }
                let outcome = await resolver.resolve(seriesKey: key, items: items, force: false, onlineAllowed: askOnline, retryFrames: wakes.contains { $0.retrySampler })
                guard !Task.isCancelled, recordsHistory else { return nil }
                publishOutcome(outcome, key: key)
            }
        }
        guard !Task.isCancelled, !isPassive, recordsHistory, onlineActive else { return nil }
        let current = entries[key]?.title ?? title
        guard !HomeModelBuilder.isNetworkKey(current.key) else { return nil }
        if current.kind == .series, !current.isSplitUnit { return current }
        if current.kind == .film, !current.isCollection { return current }
        return nil
    }

    /// Launches bounded, lowest-priority film collection enrichment outside the poster pipeline's concurrency slots
    /// (070-decision §5) once a film has resolved its poster.
    private func scheduleFilmCollectionEnrichmentIfEligible(for title: HomeTitle) {
        guard !isPassive, recordsHistory, onlineActive, let resolver,
              title.kind == .film, !title.isCollection,
              !HomeModelBuilder.isNetworkKey(title.key),
              !checkedFilmCollections.contains(title.key),
              filmCollectionTasks[title.key] == nil else { return }
        let key = title.key
        let memberKeys = title.memberKeys
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.filmCollectionTasks[key]?.id == taskID {
                    self.filmCollectionTasks.removeValue(forKey: key)
                }
            }
            guard let self, !Task.isCancelled, !self.isPassive, self.recordsHistory, self.onlineActive else { return }
            let outcome = await resolver.enrichFilmCollectionIfNeeded(forKey: key, memberKeys: memberKeys)
            guard !Task.isCancelled, self.recordsHistory else { return }
            switch outcome {
            case .storedCollection, .storedNoCollection, .skippedAlreadyFresh, .skippedIneligible:
                self.checkedFilmCollections.insert(key)
            case .skippedCapReached, .unknown:
                break
            }
            if outcome.didStoreCollection {
                self.onFilmCollectionDiscovered?()
            }
        }
        filmCollectionTasks[key] = (taskID, task)
    }

    /// Schedules the automatic folder-season split pass outside the poster pipeline's concurrency slots (T6),
    /// bounded to `maxConcurrentAutoSplitPasses` FIFO across keys (N8). If a newer file set arrives while a pass
    /// for the same key is still running or unwinding, remembers the latest pending request and runs it once the
    /// running pass finishes (N11; no polling, no timers).
    private func scheduleAutoSplitIfEligible(for title: HomeTitle) {
        guard !isPassive, recordsHistory, onlineActive, let resolver,
              title.kind == .series, !title.isSplitUnit, !HomeModelBuilder.isNetworkKey(title.key) else { return }
        let own = title.items.filter { $0.sourceKey.isEmpty || $0.sourceKey == title.key }
        // R7: compute signature before parsing items and bail immediately when unchanged.
        var hasher = Hasher()
        hasher.combine(own.count)
        for item in own {
            hasher.combine(item.id)
            hasher.combine(item.season)
        }
        let signature = hasher.finalize()
        let key = title.key
        guard checkedAutoSplit[key] != signature else { return }
        if let backoff = incompleteAutoSplitRetryAfter[key], backoff.signature == signature, clock() < backoff.until {
            return
        }
        let request = AutoSplitRequest(title: title, own: own, signature: signature, resolver: resolver)
        if let running = runningAutoSplitTasks[key] {
            if running.signature == signature && !running.task.isCancelled && pendingAutoSplitReplacement[key] == nil { return }
            pendingAutoSplitReplacement[key] = request
            running.task.cancel()
            return
        }
        queuedAutoSplitRequests[key] = request
        if !queuedAutoSplitOrder.contains(key) {
            queuedAutoSplitOrder.append(key)
        }
        pumpAutoSplits()
    }

    private func pumpAutoSplits() {
        while runningAutoSplitTasks.count < Self.maxConcurrentAutoSplitPasses, !queuedAutoSplitOrder.isEmpty {
            let key = queuedAutoSplitOrder.removeFirst()
            guard let request = queuedAutoSplitRequests.removeValue(forKey: key) else { continue }
            guard checkedAutoSplit[key] != request.signature else { continue }
            if let backoff = incompleteAutoSplitRetryAfter[key], backoff.signature == request.signature, clock() < backoff.until {
                continue
            }
            guard runningAutoSplitTasks[key] == nil else {
                pendingAutoSplitReplacement[key] = request
                continue
            }
            let taskID = UUID()
            let task = Task { @MainActor [weak self] in
                defer {
                    if let self, self.runningAutoSplitTasks[key]?.id == taskID {
                        self.runningAutoSplitTasks.removeValue(forKey: key)
                        if let replacement = self.pendingAutoSplitReplacement.removeValue(forKey: key),
                           self.checkedAutoSplit[key] != replacement.signature,
                           !self.isPassive, self.recordsHistory, self.onlineActive {
                            self.queuedAutoSplitRequests[key] = replacement
                            if !self.queuedAutoSplitOrder.contains(key) {
                                self.queuedAutoSplitOrder.append(key)
                            }
                        }
                        self.pumpAutoSplits()
                    }
                }
                await self?.evaluateAutoSplitsIfEligible(request)
            }
            runningAutoSplitTasks[key] = (taskID, request.signature, task)
        }
    }

    /// Runs the automatic folder-season split pass (decision 2) on Home's full row set (`title.items`, not the 16-file slice;
    /// for a tile folded from several keys only the files that carry this key) once the anchor has an online TMDB match,
    /// both when already cached and after a fresh online resolve. The pass itself adds the unplayed library rows of the
    /// season folders; a title whose season >= 2 comes only from a manual placement (not from a folder label) is skipped.
    private func evaluateAutoSplitsIfEligible(_ request: AutoSplitRequest) async {
        let title = request.title
        let own = request.own
        let signature = request.signature
        let resolver = request.resolver
        guard !Task.isCancelled, !isPassive, recordsHistory, onlineActive,
              checkedAutoSplit[title.key] != signature else { return }
        if let backoff = incompleteAutoSplitRetryAfter[title.key], backoff.signature == signature, clock() < backoff.until {
            return
        }
        // Fast local pre-check: skip series that have no folder-labelled season >= 2.
        let urls = own.map(\.url)
        let hasFolderSeason2Plus = await Task.detached(priority: .utility) {
            urls.contains { url in
                let parsed = MediaTitleParser.parse(url: url)
                return (parsed.season ?? 0) >= 2 && parsed.seasonFromFolder
            }
        }.value
        guard !Task.isCancelled else { return }
        guard hasFolderSeason2Plus else {
            checkedAutoSplit[title.key] = signature
            incompleteAutoSplitRetryAfter.removeValue(forKey: title.key)
            return
        }
        // Check that anchor is not user-locked (hand match or user image, A7) and has an online TMDB match before consuming a slot.
        if let store = artworkStore {
            enum AnchorEligibility { case eligible, lockedAnchor, unresolved }
            let key = title.key
            let eligibility = await Task.detached(priority: .utility) { () -> AnchorEligibility in
                if let rec = store.record(forKey: key), !rec.isPendingRescope {
                    if rec.userLocked { return .lockedAnchor }
                    if rec.provider == ArtworkService.tmdb.rawValue, !rec.providerID.isEmpty {
                        return .eligible
                    }
                }
                if let cached = store.onlineMatch(forKey: key, kind: "series"), !cached.isMiss,
                   cached.provider == ArtworkService.tmdb.rawValue, !cached.providerID.isEmpty {
                    return .eligible
                }
                return .unresolved
            }.value
            guard !Task.isCancelled, recordsHistory, onlineActive else { return }
            switch eligibility {
            case .lockedAnchor:
                checkedAutoSplit[title.key] = signature
                incompleteAutoSplitRetryAfter.removeValue(forKey: title.key)
                return
            case .unresolved:
                return
            case .eligible:
                break
            }
        }
        autoSplitPassesStarted += 1
        let fullItems = own.map { ArtworkItem(mediaID: $0.id, url: $0.url, libraryTitle: $0.title) }
        let result = await resolver.evaluateFolderSeasonSplits(anchorKey: title.key, items: fullItems)
        // R1/N9/C1: record signature on completion; back off for 10 minutes (or online config change) on incomplete fetch failure.
        if !Task.isCancelled, recordsHistory {
            if result.didRun {
                checkedAutoSplit[title.key] = signature
                incompleteAutoSplitRetryAfter.removeValue(forKey: title.key)
            } else if case .incomplete = result {
                incompleteAutoSplitRetryAfter[title.key] = (signature, clock().addingTimeInterval(Self.incompleteAutoSplitRetryCooldown))
            }
        }
        // N10/N12: announce any committed splits or reverts even if the task was cancelled while writing.
        if result.hasChanges {
            onUnitDecisionsChanged?(result)
        }
    }

    private func publish(key: String, url: URL, source: ArtworkSource) {
        guard !Task.isCancelled, let entry = entries[key], entry.latest?.url != url else { return }
        revision += 1
        let file = PosterFile(url: url, source: source, revision: revision)
        entry.latest = file
        published[key] = file
        for subscriber in entry.subscribers.values { deliver(file, to: subscriber) }
        posterPublished.send(key)
    }

    private func deliver(_ file: PosterFile, to subscriber: Subscriber) {
        let generation = decodeGeneration
        Task { @MainActor [weak self] in
            guard let self, generation == self.decodeGeneration,
                  let image = await self.image(at: file.url, pixelWidth: subscriber.pixelWidth),
                  generation == self.decodeGeneration, file.revision >= subscriber.delivered else { return }
            subscriber.delivered = file.revision
            subscriber.continuation.yield(PosterUpdate(image: image, source: file.source, revision: file.revision))
        }
    }

    // MARK: Decoding

    /// The poster file decoded at `pixelWidth`, from the cache when it is there. Concurrent callers share one decode.
    func image(at url: URL, pixelWidth: Int, cacheGeneration: Int? = nil) async -> NSImage? {
        let key = PosterImageKey(path: url.path, pixelWidth: pixelWidth, cacheGeneration: cacheGeneration)
        if let hit = cache.image(for: key) { return hit }
        let generation = decodeGeneration
        let task: Task<DecodedPoster?, Never>
        if let running = inflight[key] {
            task = running
        } else {
            decodes += 1
            task = Task.detached(priority: .userInitiated) { PosterDecoder.decode(fileAt: url, pixelWidth: pixelWidth) }
            inflight[key] = task
        }
        let decoded = await task.value
        guard generation == decodeGeneration else { return nil }
        inflight[key] = nil
        guard let decoded else { return nil }
        if let hit = cache.image(for: key) { return hit }
        let image = NSImage(cgImage: decoded.image, size: NSSize(width: decoded.image.width, height: decoded.image.height))
        cache.insert(image, cost: decoded.cost, for: key)
        return image
    }
}
