import AppKit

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
        didSet { if !recordsHistory { frameWakes.removeAll() } }
    }
    /// Online matching is switched on and services are installed: titles whose poster is only generated are asked about once per session.
    var onlineActive = false
    /// Serves seeded images only (snapshots).
    var isPassive: Bool
    /// How many times each title's poster was decided by hand (a chosen image, a chosen match, the automatic poster restored),
    /// by title key. The title page reloads its TMDB details when the number of its title changes, so a match chosen from the
    /// page shows its overview and cast without reopening the page.
    @Published private(set) var decisions: [String: Int] = [:]

    let cache: PosterImageCache
    let maximumConcurrentPipelines: Int
    private let artworkStore: ArtworkStore?
    private let resolver: ArtworkResolver?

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
    private var seenGeneration: Int
    private var decodeGeneration = 0
    /// Playback can happen while the tile is absent. A play can bypass the sampling cooldown; an offered frame
    /// only asks the resolver to look again with its current sampling policy.
    private var frameWakes: [(url: URL, retrySampler: Bool)] = []

    /// Counters for tests.
    private(set) var pipelinesStarted = 0
    private(set) var decodes = 0

    init(artworkStore: ArtworkStore?, resolver: ArtworkResolver?, byteLimit: Int = FlayerPosterStore.defaultByteLimit,
         maximumConcurrentPipelines: Int = FlayerPosterStore.defaultConcurrentPipelines, isPassive: Bool = FlayerSnapshotMode.isActive) {
        self.maximumConcurrentPipelines = max(1, maximumConcurrentPipelines)
        self.artworkStore = artworkStore
        self.resolver = resolver
        self.cache = PosterImageCache(byteLimit: byteLimit)
        self.isPassive = isPassive
        self.seenGeneration = artworkStore?.currentGeneration ?? 0
    }

    // MARK: Asking for posters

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
        checked.removeAll()
        askedOnline.removeAll()
        seenGeneration = artworkStore?.currentGeneration ?? 0
        for entry in entries.values { restart(entry) }
    }

    /// A history clear removes the titles themselves. Old subscriptions must not repopulate the cleared cache
    /// before the fresh home model reaches the screen.
    func discardHistory() {
        dropDecodedImages()
        published.removeAll()
        checked.removeAll()
        askedOnline.removeAll()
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
        checked.remove(key)
        askedOnline.remove(key)
        if let entry = entries[key] { restart(entry) }
    }

    /// Online matching was switched on or the services changed: titles that only have a generated poster are asked about again.
    func onlineConfigurationChanged() {
        askedOnline.removeAll()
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
        entry.latest = nil
        published[entry.key] = nil
        if entry.phase == .running { entry.task?.cancel(); entry.phase = .idle }
        if entry.phase == .queued { pending.removeAll { $0 == entry.key }; entry.phase = .idle }
        if !entry.subscribers.isEmpty, !isPassive { enqueue(entry) }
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
            guard !entry.subscribers.isEmpty else { entry.phase = .idle; entries[key] = nil; continue }
            running += 1
            entry.phase = .running
            nextRun += 1
            entry.run = nextRun
            entry.frameRefreshRequested = false
            let run = entry.run
            pipelinesStarted += 1
            entry.task = Task { [weak self] in
                await self?.runPipeline(key: key)
                self?.pipelineFinished(key: key, run: run)
            }
        }
    }

    private func pipelineFinished(key: String, run: Int) {
        running -= 1
        if let entry = entries[key], entry.run == run {
            if entry.phase == .running { entry.phase = .idle }
            entry.task = nil
            if entry.subscribers.isEmpty {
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
        guard entry.subscribers.isEmpty else { return }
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

    private func runPipeline(key: String) async {
        guard !Task.isCancelled, let entry = entries[key] else { return }
        let title = entry.title
        let items = title.artworkItems
        let urls = Set(items.map { Self.frameURL($0.url) })
        let wakes = frameWakes.filter { urls.contains($0.url) }
        frameWakes.removeAll { urls.contains($0.url) }
        if let store = artworkStore {
            let lookup = await Task.detached(priority: .userInitiated) { store.lookup(key: key) }.value
            if case .ready(let record, let url) = lookup { publish(key: key, url: url, source: record.source) }
        }
        guard !Task.isCancelled, !isPassive, recordsHistory, let resolver else { return }
        if !checked.contains(key) || entries[key]?.latest == nil {
            let outcome = await resolver.resolve(seriesKey: key, items: items, force: false, onlineAllowed: false, allowFrameSampling: false)
            guard !Task.isCancelled, recordsHistory else { return }
            checked.insert(key)
            if let url = outcome.fileURL { publish(key: key, url: url, source: outcome.source) }
        }
        let source = entries[key]?.latest?.source
        guard source == nil || source == .generated || source == .miss else { return }
        let askOnline = onlineActive && !askedOnline.contains(key)
        let retryDue = await resolver.frameRetryDue(forKey: key, items: items)
        guard !Task.isCancelled, recordsHistory, askOnline || retryDue || !wakes.isEmpty else { return }
        if askOnline { askedOnline.insert(key) }
        let outcome = await resolver.resolve(seriesKey: key, items: items, force: false, onlineAllowed: askOnline, retryFrames: wakes.contains { $0.retrySampler })
        guard !Task.isCancelled, recordsHistory else { return }
        if let url = outcome.fileURL { publish(key: key, url: url, source: outcome.source) }
    }

    private func publish(key: String, url: URL, source: ArtworkSource) {
        guard !Task.isCancelled, let entry = entries[key], entry.latest?.url != url else { return }
        revision += 1
        let file = PosterFile(url: url, source: source, revision: revision)
        entry.latest = file
        published[key] = file
        for subscriber in entry.subscribers.values { deliver(file, to: subscriber) }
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
