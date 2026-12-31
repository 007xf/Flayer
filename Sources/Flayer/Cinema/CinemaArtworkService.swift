import AppKit
import Foundation
import Observation

enum CinemaArtworkOrigin: Equatable, Sendable {
    case localNFO, localImage, tmdb, none
}

enum CinemaOnlineLookupState: Equatable, Sendable {
    case notTried, found, failed(Date), disabled
}

extension PosterLookupFacts {
    var cinemaOrigin: CinemaArtworkOrigin? {
        switch source {
        case .sidecar: return usedNFO ? .localNFO : .localImage
        case .user, .embedded: return .localImage
        case .online: return provider == ArtworkService.tmdb.rawValue ? .tmdb : nil
        case .generated, .miss: return CinemaArtworkOrigin.none
        case nil: return nil
        }
    }

    var cinemaOnlineState: CinemaOnlineLookupState {
        if source == .online { return .found }
        if source == .user { return .notTried }
        return failedAt.map(CinemaOnlineLookupState.failed) ?? .notTried
    }
}

/// Deterministic, offline-safe fallback poster specification for titles without artwork
/// (e.g. Creator RSS videos, freshly added files before matching, or offline volumes without cached art).
struct CinemaPosterPlaceholder: Equatable, Sendable {
    let monogram: String
    let subtitle: String?
    let symbolName: String
    let paletteIndex: Int
}

/// Bridges `CinemaTitle` artwork loading to Flayer's existing poster wall pipeline (`FlayerPosterStore`,
/// `HomeArt`, `HomeBackdrop`) while also supporting:
/// - Offline USB titles that keep their already-cached local poster files even when unplugged, and
/// - Curated VOD titles with sanitized remote poster URLs via a bounded, SSRF-checked, memory-capped fetcher.
///
/// Privacy & safety:
/// - Respects `isPassive` (snapshot/UI tests never fetch network images).
/// - Respects `allowsOnlineEnrichment()` (gated by `persistHistory && onlinePosterMatching && cinema.onlineEnrichment`).
/// - Rejects loopback/link-local/downgrade redirects via `VodProbe.isAllowedFetchURL`.
/// - Caps remote poster payloads at 8 MB and decodes off the main actor via `PosterDecoder`.
@MainActor
@Observable
final class CinemaArtworkService {
    private nonisolated static let maximumRemoteBytes = 8 * 1024 * 1024
    private static let remoteMemoryCostLimit = 24 * 1024 * 1024

    let posters: FlayerPosterStore
    private let allowsOnlineEnrichment: @MainActor () -> Bool
    private let isPassive: Bool
    private let remoteFetcher: @Sendable (URL) async -> Data?
    private let remoteCache: NSCache<NSString, NSImage>
    private let artworkDirectories: ArtworkDirectories
    private var cacheGeneration: UInt64 = 0
    @ObservationIgnored private var inflightRemote: [String: Task<NSImage?, Never>] = [:]
    @ObservationIgnored private var retryTasks: [CinemaTitle.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var requestedWidths: [CinemaTitle.ID: Int] = [:]
    @ObservationIgnored var ownerAllowsLookup: @MainActor (Bool, Bool) -> Bool = { _, _ in true }
    private var titles: [CinemaTitle.ID: CinemaTitle] = [:]
    private var storedRevisions: [CinemaTitle.ID: UInt64] = [:]
    private var homeKeys: [CinemaTitle.ID: String] = [:]
    private var directLookups: [CinemaTitle.ID: CinemaOnlineLookupState] = [:]
    private var directOrigins: [CinemaTitle.ID: CinemaArtworkOrigin] = [:]

    init(
        posters: FlayerPosterStore,
        allowsOnlineEnrichment: @escaping @MainActor () -> Bool,
        isPassive: Bool = FlayerSnapshotMode.isActive,
        artworkDirectories: ArtworkDirectories = .standard(),
        remoteFetcher: (@Sendable (URL) async -> Data?)? = nil
    ) {
        self.posters = posters
        self.allowsOnlineEnrichment = allowsOnlineEnrichment
        self.isPassive = isPassive
        self.artworkDirectories = artworkDirectories
        self.remoteFetcher = remoteFetcher ?? { @Sendable url in await Self.defaultRemoteFetcher(url) }
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        cache.totalCostLimit = Self.remoteMemoryCostLimit
        self.remoteCache = cache
    }

    /// Keep only the current snapshot and on-screen requests. Reading a fact never probes
    /// a file, contacts a provider, loads an image or starts a poster subscription.
    func replaceCatalog(_ catalog: [CinemaTitle], readAt: UInt64? = nil) {
        let next = Dictionary(catalog.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let revision = readAt ?? posters.lookupRevision
        var revisions: [CinemaTitle.ID: UInt64] = [:]
        for (id, title) in next {
            revisions[id] = storedRevision(for: title, readAt: revision)
        }
        storedRevisions = revisions
        for (id, previous) in titles where !sameRequest(previous, next[id]) { forgetRequest(for: id) }
        titles = next
    }

    private func storedRevision(for title: CinemaTitle, readAt: UInt64) -> UInt64? {
        guard let facts = storedFacts(for: title) else { return nil }
        if let previous = titles[title.id], storedFacts(for: previous) == facts,
           !facts.isUserDecision || previous.posterURL == title.posterURL {
            // A pin, watch event or repeated registration is not fresh artwork.
            return storedRevisions[title.id]
        }
        // A refresh can observe a newly chosen image or locked match after it
        // started. Do not promote an older automatic result or miss this way.
        return facts.isUserDecision ? posters.lookupRevision : readAt
    }

    func register(_ title: CinemaTitle) {
        guard titles[title.id] != title else { return }
        storedRevisions[title.id] = storedRevision(for: title, readAt: posters.lookupRevision)
        if !sameRequest(title, titles[title.id]) { forgetRequest(for: title.id) }
        titles[title.id] = title
    }

    /// A watch-progress, pin or category edit does not change artwork identity.
    /// An actual source change must still invalidate in-flight results and retries.
    private func sameRequest(_ title: CinemaTitle, _ other: CinemaTitle?) -> Bool {
        guard let other, title.id == other.id, title.posterURL == other.posterURL else { return false }
        let lhs = title.primaryEntry, rhs = other.primaryEntry
        return lhs?.id == rhs?.id && lhs?.identityKey == rhs?.identityKey
            && lhs?.stableURL == rhs?.stableURL && lhs?.availability == rhs?.availability
            && title.entries.contains(where: { $0.vod != nil }) == other.entries.contains(where: { $0.vod != nil })
    }

    private func forgetRequest(for id: CinemaTitle.ID) {
        retryTasks.removeValue(forKey: id)?.cancel()
        requestedWidths[id] = nil
        homeKeys[id] = nil
        directLookups[id] = nil
        directOrigins[id] = nil
    }

    private func storedFacts(for title: CinemaTitle) -> PosterLookupFacts? {
        let entry = title.entries.first { $0.posterURL == title.posterURL && $0.storedPosterFacts != nil }
        return entry?.storedPosterFacts ?? title.primaryEntry?.storedPosterFacts
    }

    // Derive the same identity as retry even before a tile subscribes. asHomeTitle is a
    // pure value projection; it does not resolve a source, instantiate a store or load art.
    private func homeKey(for title: CinemaTitle) -> String? {
        // A collection can lose its last usable member without its primary
        // entry changing. A prior subscription is not proof of a current route.
        title.asHomeTitle()?.key
    }

    private func facts(for title: CinemaTitle, homeKey: String?, ownerAllowed: Bool? = nil) -> PosterLookupFacts? {
        let stored = storedFacts(for: title)
        // Unavailable entries have no Home pipeline. A curated title's identity
        // may even coincide with a Home key; it is not a subscription to it.
        guard let homeKey else { return stored }
        return posters.lookupFacts(forKey: homeKey, fallback: stored, readAt: storedRevisions[title.id] ?? 0,
                                   ownerAllowsRefresh: ownerAllowed ?? allowsLookup(for: title))
    }

    func artworkOrigin(for id: CinemaTitle.ID) -> CinemaArtworkOrigin? {
        guard let title = titles[id] else { return nil }
        if let direct = directOrigins[id] { return direct }
        if let facts = facts(for: title, homeKey: homeKey(for: title)) { return facts.cinemaOrigin }
        return title.posterURL == nil ? CinemaArtworkOrigin.none : nil
    }

    /// Common authorization for a file-backed title, including when the read-only folder
    /// lookup has not opened the cinema facade. Curated routes still need their owner below.
    static func allowsFileLookup(isPassive: Bool, recordsHistory: Bool, enrichment: () -> Bool) -> Bool {
        !isPassive && recordsHistory && enrichment()
    }

    func allowsLookup(for title: CinemaTitle?, startingRequest: Bool = false) -> Bool {
        // Cinema owns direct URL requests. A passive Home resolver can still
        // supply its decoder without granting or denying those requests.
        guard Self.allowsFileLookup(isPassive: isPassive, recordsHistory: posters.observedRecordsHistory,
                                    enrichment: allowsOnlineEnrichment) else { return false }
        // A refreshed URL may differ from the curated snapshot. Never infer permission
        // from URL equality: direct VOD requests always require their owner to be enabled.
        let vod = title.map { homeKey(for: $0) == nil && $0.entries.contains { $0.vod != nil } } ?? false
        return ownerAllowsLookup(vod, startingRequest)
    }

    func onlineLookupState(for id: CinemaTitle.ID) -> CinemaOnlineLookupState {
        let title = titles[id]
        guard allowsLookup(for: title) else { return .disabled }
        guard let title else { return .notTried }
        let key = homeKey(for: title)
        if let key, !posters.allowsOnlineLookup(forKey: key) { return .disabled }
        let state = directLookups[id] ?? facts(for: title, homeKey: key, ownerAllowed: true)?.cinemaOnlineState ?? .notTried
        if case .failed = state, key == nil {
            guard !posters.isPassive, directLookups[id] != nil, let url = title.posterURL, !url.isFileURL,
                  isAllowedRemote(url) else { return .disabled }
        }
        return state
    }

    /// Only a real failed lookup can be retried. Prefer the existing bounded resolver,
    /// or re-fetch the already approved VOD URL. A direct URL never proves TMDB origin.
    func retryOnlineLookup(for id: CinemaTitle.ID) {
        guard let title = titles[id], case .failed = onlineLookupState(for: id),
              retryTasks[id] == nil, !posters.isPassive, allowsLookup(for: title, startingRequest: true) else { return }
        let generation = cacheGeneration
        if let home = title.asHomeTitle() {
            homeKeys[id] = home.key
            posters.retryOnlineLookup(for: home) { [weak self] in
                guard let self, self.cacheGeneration == generation, self.homeKeys[id] == home.key,
                      let current = self.titles[id] else { return false }
                return self.allowsLookup(for: current, startingRequest: true)
            }
            return
        }
        guard let url = title.posterURL, !url.isFileURL, isAllowedRemote(url) else { return }
        let width = requestedWidths[id] ?? FlayerMetrics.posterPixelWidth
        retryTasks[id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.retryTasks[id] = nil } }
            guard !Task.isCancelled, self.cacheGeneration == generation, self.allowsLookup(for: title, startingRequest: true) else { return }
            let image = await self.loadRemotePoster(url, pixelWidth: width, title: title)
            guard !Task.isCancelled, self.cacheGeneration == generation, self.titles[id]?.posterURL == url,
                  self.allowsLookup(for: title, startingRequest: true) else { return }
            self.directLookups[id] = image == nil ? .failed(Date()) : .found
            self.directOrigins[id] = image == nil ? CinemaArtworkOrigin.none : nil
        }
    }

    func waitForRemoteRetries() async {
        for task in retryTasks.values { await task.value }
    }

    /// Synchronous first-frame art lookup (zero work, zero flicker when already cached in memory).
    func start(for title: CinemaTitle, pixelWidth: Int = FlayerMetrics.posterPixelWidth) -> HomeArt.Start {
        if let home = title.asHomeTitle() {
            return HomeArt.start(for: home, posters: posters, pixelWidth: pixelWidth)
        }
        if let url = title.posterURL,
           let cached = remoteCache.object(forKey: cacheKey(for: url, pixelWidth: pixelWidth)) {
            let source: ArtworkSource = url.isFileURL ? .user : .online
            return HomeArt.Start(
                art: HomeArt(image: cached, source: source),
                showsPlaceholder: false,
                transitions: false
            )
        }
        return HomeArt.Start(art: HomeArt(), showsPlaceholder: true, transitions: true)
    }

    /// Synchronous cached hero art (poster + graded backdrop already in memory) for instant hero swaps.
    func cachedHero(for title: CinemaTitle?, pixelWidth: Int = FlayerMetrics.posterPixelWidth) -> HomeArt? {
        guard let title else { return nil }
        if let home = title.asHomeTitle() {
            return HomeArt.cachedHero(home, posters: posters, pixelWidth: pixelWidth)
        }
        guard let url = title.posterURL,
              let cached = remoteCache.object(forKey: cacheKey(for: url, pixelWidth: pixelWidth)),
              let graded = HomeBackdrop.cachedResult(for: cached) else {
            return nil
        }
        return HomeArt(
            image: cached,
            backdrop: graded.image,
            exposure: HomeBackdrop.artExposure(forGain: graded.gain),
            source: url.isFileURL ? .user : .online
        )
    }

    /// A displayed wall, hero or detail keeps its subscription until the view leaves. A denied
    /// single read can finish without an image; that is not a terminal outcome for a mounted title.
    /// Updates at an explicit pixel width remain finite reads with the existing semantics.
    func updates(for title: CinemaTitle, includeBackdrop: Bool) -> AsyncStream<HomeArt> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let observation = Task { @MainActor [weak self] in
                guard let self else { continuation.finish(); return }
                var lastPermission: Bool?
                var reader: Task<Void, Never>?
                defer { reader?.cancel(); continuation.finish() }
                while !Task.isCancelled {
                    let allowed = self.allowsLookup(for: title)
                    if allowed != lastPermission {
                        let initial = lastPermission == nil
                        lastPermission = allowed
                        reader?.cancel()
                        // A revocation must not replace an already displayed poster or launch a request.
                        if initial || allowed {
                            let frames = self.updates(for: title, pixelWidth: FlayerMetrics.posterPixelWidth, includeBackdrop: includeBackdrop)
                            reader = Task { @MainActor in
                                for await frame in frames {
                                    guard !Task.isCancelled, self.allowsLookup(for: title) == allowed else { break }
                                    continuation.yield(frame)
                                }
                            }
                        }
                    }
                    await FlayerObservation.nextChange { _ = self.allowsLookup(for: title) }
                }
            }
            continuation.onTermination = { _ in observation.cancel() }
        }
    }

    /// Streams artwork updates (and optional graded `HomeBackdrop` for the Netflix/Apple TV hero wash)
    /// for any `CinemaTitle` — local, USB (including offline cached art), remote drive, VOD, or Creator.
    func updates(
        for title: CinemaTitle,
        pixelWidth: Int = FlayerMetrics.posterPixelWidth,
        includeBackdrop: Bool = false
    ) -> AsyncStream<HomeArt> {
        register(title)
        requestedWidths[title.id] = pixelWidth
        let home = title.asHomeTitle()
        if homeKeys[title.id] != home?.key { homeKeys[title.id] = home?.key }
        // A shared Home resolver may have online matching enabled even when
        // Cinema opted out. A memory hit or stored file does not need that resolver.
        if let home, allowsLookup(for: title, startingRequest: true) {
            let stream = posters.updates(for: home, pixelWidth: pixelWidth)
            return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
                let task = Task { @MainActor in
                    for await update in stream {
                        if Task.isCancelled { break }
                        if includeBackdrop {
                            let graded = await HomeBackdrop.prepareOffMain(update.image)
                            if Task.isCancelled { break }
                            continuation.yield(HomeArt(
                                image: update.image,
                                backdrop: graded?.image,
                                exposure: graded.map { HomeBackdrop.artExposure(forGain: $0.gain) } ?? 1,
                                source: update.source
                            ))
                        } else {
                            continuation.yield(HomeArt(image: update.image, source: update.source))
                        }
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        if let home, let hit = posters.cachedUpdate(for: home, pixelWidth: pixelWidth) {
            return AsyncStream { continuation in
                let task = Task { @MainActor in
                    defer { continuation.finish() }
                    let graded = includeBackdrop ? await HomeBackdrop.prepareOffMain(hit.image) : nil
                    guard !Task.isCancelled else { return }
                    continuation.yield(HomeArt(
                        image: hit.image, backdrop: graded?.image,
                        exposure: graded.map { HomeBackdrop.artExposure(forGain: $0.gain) } ?? 1,
                        source: hit.source
                    ))
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
        guard let url = title.posterURL ?? home.flatMap({ posters.publishedFile(for: $0) }) else {
            return AsyncStream { $0.finish() }
        }

        let generation = cacheGeneration
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task { @MainActor [weak self] in
                guard let self, generation == self.cacheGeneration else { continuation.finish(); return }
                let image: NSImage?
                let source: ArtworkSource
                if url.isFileURL {
                    source = .user
                    image = await self.loadCachedLocalPoster(url, pixelWidth: pixelWidth)
                } else {
                    source = .online
                    image = await self.loadRemotePoster(url, pixelWidth: pixelWidth, title: title)
                }
                guard !Task.isCancelled, generation == self.cacheGeneration, self.sameRequest(title, self.titles[title.id]) else {
                    continuation.finish()
                    return
                }
                if url.isFileURL {
                    if image != nil, self.facts(for: title, homeKey: home?.key) == nil,
                       CatalogDisk.relative(url, to: self.artworkDirectories.userImages)?.count == 1 {
                        self.directOrigins[title.id] = .localImage
                    }
                } else if self.allowsLookup(for: title, startingRequest: true), self.isAllowedRemote(url) {
                    self.directLookups[title.id] = image == nil ? .failed(Date()) : .found
                    self.directOrigins[title.id] = image == nil ? CinemaArtworkOrigin.none : nil
                }
                guard let image else {
                    continuation.finish()
                    return
                }
                if includeBackdrop {
                    let graded = await HomeBackdrop.prepareOffMain(image)
                    guard !Task.isCancelled, generation == self.cacheGeneration else { continuation.finish(); return }
                    continuation.yield(HomeArt(
                        image: image,
                        backdrop: graded?.image,
                        exposure: graded.map { HomeBackdrop.artExposure(forGain: $0.gain) } ?? 1,
                        source: source
                    ))
                } else {
                    continuation.yield(HomeArt(image: image, source: source))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Clears decoded remote/offline Cinema poster images (invoked on thumbnail cache clear or history clear).
    func clearRemoteCache() {
        cacheGeneration &+= 1
        for task in retryTasks.values { task.cancel() }
        retryTasks.removeAll()
        requestedWidths.removeAll()
        storedRevisions.removeAll()
        directOrigins.removeAll()
        directLookups.removeAll()
        homeKeys.removeAll()
        titles.removeAll()
        remoteCache.removeAllObjects()
        for task in inflightRemote.values { task.cancel() }
        inflightRemote.removeAll()
    }

    /// Deterministic neutral placeholder descriptor when a title has no poster yet.
    nonisolated static func placeholder(for title: CinemaTitle) -> CinemaPosterPlaceholder {
        let trimmed = title.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let monogram = trimmed.first.map { String($0).uppercased() } ?? "F"
        let symbol: String
        switch title.category {
        case .movie: symbol = "film"
        case .series: symbol = "tv"
        case .anime: symbol = "sparkles.tv"
        case .collection: symbol = "square.stack.3d.up"
        case .documentary: symbol = "globe"
        case .creatorVideo: symbol = "play.rectangle.on.rectangle"
        case .other: symbol = "video"
        }
        let subtitle: String?
        if let year = title.year {
            subtitle = String(year)
        } else if let feedName = title.entries.first?.creator?.feedName, !feedName.isEmpty {
            subtitle = feedName
        } else if let sourceName = title.entries.first?.vod?.preferredSourceName, !sourceName.isEmpty {
            subtitle = sourceName
        } else {
            subtitle = nil
        }
        let hash = CinemaMetadata.key("palette", title.id)
        let bucket = Int(UInt64(hash.prefix(4), radix: 16) ?? 0) % 6
        return CinemaPosterPlaceholder(
            monogram: monogram,
            subtitle: subtitle,
            symbolName: symbol,
            paletteIndex: bucket
        )
    }

    // MARK: Private decoding & bounded fetch

    private func cacheKey(for url: URL, pixelWidth: Int) -> NSString {
        "\(url.absoluteString)#\(pixelWidth)" as NSString
    }

    private func loadCachedLocalPoster(_ url: URL, pixelWidth: Int) async -> NSImage? {
        let key = cacheKey(for: url, pixelWidth: pixelWidth)
        if let cached = remoteCache.object(forKey: key) { return cached }
        let keyString = key as String
        if let existing = inflightRemote[keyString] { return await existing.value }

        let generation = cacheGeneration
        let roots = [artworkDirectories.cache, artworkDirectories.userImages]
        guard let root = roots.first(where: { CatalogDisk.relative(url, to: $0)?.count == 1 }) else { return nil }
        let task = Task<NSImage?, Never> { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.cacheGeneration == generation else { return nil }
            defer {
                if self.cacheGeneration == generation { self.inflightRemote.removeValue(forKey: keyString) }
            }
            let data: Data? = await Task.detached(priority: .utility) {
                CatalogDisk.Sidecars(root: root)?.read(url, limit: Self.maximumRemoteBytes)
            }.value
            guard !Task.isCancelled, let data,
                  let image = await self.posters.decode(data, pixelWidth: pixelWidth),
                  !Task.isCancelled, self.cacheGeneration == generation else {
                return nil
            }
            self.remoteCache.setObject(image, forKey: key, cost: Self.estimatedByteCost(of: image))
            return image
        }
        inflightRemote[keyString] = task
        return await task.value
    }

    private func isAllowedRemote(_ url: URL) -> Bool {
        CinemaMetadata.poster(url) == url && VodProbe.isAllowedFetchURL(url, initialURL: url)
    }

    private func loadRemotePoster(_ url: URL, pixelWidth: Int, title: CinemaTitle) async -> NSImage? {
        let key = cacheKey(for: url, pixelWidth: pixelWidth)
        if let cached = remoteCache.object(forKey: key) { return cached }
        guard allowsLookup(for: title, startingRequest: true), isAllowedRemote(url) else { return nil }
        let keyString = key as String
        if let existing = inflightRemote[keyString] { return await existing.value }

        let fetcher = self.remoteFetcher
        let generation = cacheGeneration
        let task = Task<NSImage?, Never> { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.cacheGeneration == generation else { return nil }
            defer {
                if self.cacheGeneration == generation { self.inflightRemote.removeValue(forKey: keyString) }
            }
            guard self.allowsLookup(for: title, startingRequest: true) else { return nil }
            let data = await fetcher(url)
            guard !Task.isCancelled, let data, !data.isEmpty, data.count <= Self.maximumRemoteBytes,
                  let image = await self.posters.decode(data, pixelWidth: pixelWidth),
                  !Task.isCancelled, self.cacheGeneration == generation, self.allowsLookup(for: title, startingRequest: true) else {
                return nil
            }
            self.remoteCache.setObject(image, forKey: key, cost: Self.estimatedByteCost(of: image))
            return image
        }
        inflightRemote[keyString] = task
        return await task.value
    }

    private static func estimatedByteCost(of image: NSImage) -> Int {
        let width = max(1, Int(image.size.width.rounded(.up)))
        let height = max(1, Int(image.size.height.rounded(.up)))
        return max(4096, width * height * 4)
    }

    private final class SafeRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let initialURL: URL
        init(initialURL: URL) { self.initialURL = initialURL }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let next = request.url,
                  VodProbe.isAllowedFetchURL(next, initialURL: initialURL, previousURL: task.currentRequest?.url) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    private nonisolated static func defaultRemoteFetcher(_ url: URL) async -> Data? {
        guard !ArtworkOnlineEnvironment.isIsolated,
              VodProbe.isAllowedFetchURL(url, initialURL: url) else {
            return nil
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .returnCacheDataElseLoad
        let delegate = SafeRedirectDelegate(initialURL: url)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            if http.expectedContentLength > Int64(maximumRemoteBytes) { return nil }
            var data = Data()
            data.reserveCapacity(min(262_144, max(0, Int(http.expectedContentLength))))
            for try await chunk in bytes {
                if Task.isCancelled { return nil }
                data.append(chunk)
                if data.count > maximumRemoteBytes { return nil }
            }
            return data.isEmpty ? nil : data
        } catch {
            return nil
        }
    }
}
