import AppKit

enum TitleDetailUnavailableReason: Equatable, Sendable {
    case matchingOff
    case historyOff
    case isolated
    case noMatch
}

enum TitleDetailFreshness: Equatable, Sendable {
    case fresh
    case refreshing
    case stale
}

enum TitleDetailEnrichment<Value: Equatable & Sendable>: Equatable, Sendable {
    case none(TitleDetailUnavailableReason)
    case loading
    case ready(Value, freshness: TitleDetailFreshness)
    case unavailable

    var message: String? {
        switch self {
        case .none(.matchingOff): return TitleDetailText.matchingOff
        case .none(.historyOff): return FL("记录播放历史已关闭")
        case .none(.isolated), .unavailable: return TitleDetailText.unavailable
        case .none(.noMatch): return TitleDetailText.noMatch
        case .loading: return TitleDetailText.loading
        case .ready(_, .fresh): return nil
        case .ready(_, .refreshing): return TitleDetailText.refreshing
        case .ready(_, .stale): return TitleDetailText.stale
        }
    }
}

/// Local files and playback are available independently of the finite streams of TMDB updates.
@MainActor
final class FlayerTitleDetailService {
    private struct Match: Equatable, Sendable {
        let id: String
        let media: TMDBMediaType
    }

    private struct Context: Sendable {
        let key: String
        let memberKeys: [String]
        let fallbackMedia: TMDBMediaType
        let match: Match
        let language: String
        let generation: Int

        var titleKey: String { "\(match.media.rawValue)/\(match.id)/\(language)" }
    }

    private struct WorkKey: Hashable {
        let key: String
        let generation: Int
    }

    /// Active loads are shared by simultaneous page requests for the same provider data.
    private final class Loads<Value: Sendable> {
        var tasks: [WorkKey: Task<Value?, Never>] = [:]
    }

    private let reader: TitleDetailLocalReader
    private let discoverer: TitleDetailFolderDiscoverer?
    private let store: ArtworkStore?
    private let posters: FlayerPosterStore
    private let online: OnlineArtworkService?
    private let allowsMatching: @MainActor () -> Bool
    private let recordsHistory: @MainActor () -> Bool
    private let now: @Sendable () -> Date
    private let isPassive: Bool

    private let titles = Loads<TMDBTitleDetails>()
    private let seasons = Loads<TMDBSeasonDetails>()
    private let images = Loads<URL>()

    init(reader: TitleDetailLocalReader, discoverer: TitleDetailFolderDiscoverer? = nil, store: ArtworkStore?,
         posters: FlayerPosterStore, online: OnlineArtworkService?,
         allowsMatching: @escaping @MainActor () -> Bool, recordsHistory: @escaping @MainActor () -> Bool,
         isPassive: Bool, now: @escaping @Sendable () -> Date = { Date() }) {
        self.reader = reader
        self.discoverer = discoverer
        self.store = store
        self.posters = posters
        self.online = online
        self.allowsMatching = allowsMatching
        self.recordsHistory = recordsHistory
        self.isPassive = isPassive
        self.now = now
    }

    func clearDiscoveryCache() {
        discoverer?.clearCache()
    }

    func localDetails(for title: HomeTitle) async -> TitleDetailLocal {
        let posterFile = posters.publishedFile(for: title)
        let reader = self.reader
        let store = self.store
        let work = Task.detached(priority: .userInitiated) {
            var file = posterFile
            if file == nil, let store, case .ready(_, let url) = store.lookup(key: title.key) {
                file = url
            }
            return reader.read(title: title, posterFile: file)
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    /// Returns the database result immediately, followed by the merged result once folder discovery finishes.
    /// Discovery is skipped completely when history is off or in passive mode, and cancelled on stream termination.
    func localDetailsUpdates(for title: HomeTitle) -> AsyncStream<TitleDetailLocal> {
        let posterFile = posters.publishedFile(for: title)
        let allowDiscovery = recordsHistory() && !isPassive && discoverer != nil
        let reader = self.reader
        let store = self.store
        let discoverer = self.discoverer
        let recordsHistory = self.recordsHistory
        return AsyncStream { continuation in
            let task = Task {
                defer { continuation.finish() }
                let readWork = Task.detached(priority: .userInitiated) {
                    var file = posterFile
                    if file == nil, let store, case .ready(_, let url) = store.lookup(key: title.key) {
                        file = url
                    }
                    return reader.readWithRawFiles(title: title, posterFile: file)
                }
                let rawRead = await withTaskCancellationHandler { await readWork.value } onCancel: { readWork.cancel() }
                guard !Task.isCancelled else { return }
                let initial = rawRead.local
                continuation.yield(initial)
                guard allowDiscovery, let discoverer, recordsHistory(), !Task.isCancelled else { return }
                let keys = Set(title.memberKeys + [title.key])
                let isSeries = initial.kind == .series
                let discoveryWork = Task.detached(priority: .userInitiated) {
                    let discovered = await discoverer.discover(existingFiles: rawRead.rawFiles, keys: keys, isSeries: isSeries)
                    guard !Task.isCancelled, !discovered.isEmpty else { return nil as TitleDetailLocal? }
                    return Self.merging(initial: initial, rawFiles: rawRead.rawFiles, discovered: discovered,
                                        preferredFileID: rawRead.preferredFileID ?? title.resumeItem.id,
                                        fileExists: reader.fileExists)
                }
                let merged = await withTaskCancellationHandler { await discoveryWork.value } onCancel: { discoveryWork.cancel() }
                guard !Task.isCancelled, recordsHistory(), let merged else { return }
                continuation.yield(merged)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Reads the database and completes folder discovery (when allowed), returning the final `TitleDetailLocal`.
    func localDetailsWithDiscovery(for title: HomeTitle) async -> TitleDetailLocal {
        var latest: TitleDetailLocal?
        for await detail in localDetailsUpdates(for: title) {
            latest = detail
        }
        if let latest { return latest }
        return await localDetails(for: title)
    }

    /// Reads the database, completes folder discovery, and builds the ordered playback queue off the main actor.
    func localDetailsAndQueue(for title: HomeTitle, playingURL: URL,
                              drives: any RemoteDriveResolving) async -> (detail: TitleDetailLocal, queue: [MediaSource]) {
        let detail = await localDetailsWithDiscovery(for: title)
        guard !Task.isCancelled else { return (detail, []) }
        let fileExists = reader.fileExists
        let work = Task.detached(priority: .userInitiated) {
            TitleDetailQueueBuilder.sources(for: detail, targetURL: playingURL, fileExists: fileExists, drives: drives)
        }
        let queue = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        return (detail, queue)
    }

    nonisolated static func merging(initial: TitleDetailLocal, rawFiles: [TitleDetailFile]? = nil,
                                    discovered: [TitleDetailFile], preferredFileID: Int64?,
                                    fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> TitleDetailLocal {
        let combined = (rawFiles ?? initial.files) + discovered
        let preferred = preferredFileID.flatMap { id in combined.contains { $0.contains(fileID: id) } ? id : nil }
        return TitleDetailLocal(
            titleKey: initial.titleKey,
            displayTitle: initial.displayTitle,
            year: initial.year,
            kind: initial.kind,
            posterFile: initial.posterFile,
            files: combined,
            preferredFileID: preferred,
            fileExists: fileExists
        )
    }

    func localBackdrop(for detail: TitleDetailLocal, pixelWidth: Int = 780) async -> NSImage? {
        if let file = detail.backdropFile, let image = await posters.image(at: file, pixelWidth: pixelWidth) {
            return image
        }
        guard !isPassive, let source = detail.backdropSource, !Task.isCancelled else { return nil }
        return await FlayerThumbnailCache.shared.image(for: source, width: pixelWidth)
    }

    func titleDetails(for title: HomeTitle, language: String = FlayerL10n.current.rawValue)
        -> AsyncStream<TitleDetailEnrichment<TMDBTitleDetails>> {
        updates(for: title, language: language, loads: titles, cacheKey: { $0.titleKey }) { context, client in
            try await self.fetchTitle(in: context, client: client)
        }
    }

    /// Call on selection of a numbered TV season. Season 0 is the specials season.
    func seasonDetails(for title: HomeTitle, seasonNumber: Int, originalLanguage: String? = nil,
                       language: String = FlayerL10n.current.rawValue) -> AsyncStream<TitleDetailEnrichment<TMDBSeasonDetails>> {
        updates(for: title, language: language, loads: seasons, cacheKey: { context in
            guard context.match.media == .tv, seasonNumber >= 0 else { return nil }
            return context.titleKey + "/season/\(seasonNumber)"
        }) { context, client in
            let lang: String?
            if let originalLanguage {
                lang = originalLanguage
            } else if let entry = await self.cached(TMDBTitleDetails.self, key: context.titleKey, context: context) {
                lang = entry.value.originalLanguage
            } else {
                let details = await self.refresh(key: context.titleKey, context: context, loads: self.titles, fetch: self.fetchTitle)
                lang = details?.originalLanguage
            }
            guard self.isCurrent(context) else { throw ArtworkOnlineError.disabled }
            return try await client.seasonDetails(providerID: context.match.id, seasonNumber: seasonNumber,
                                                  language: context.language, originalLanguage: lang,
                                                  isAllowed: { await self.isCurrent(context) })
        }
    }

    /// Pass an image returned in the TMDB payload. Uses the bounded artwork downloader and the shared poster decoder.
    func onlineImage(_ image: TMDBDetailImage, for title: HomeTitle, pixelWidth: Int,
                     language: String = FlayerL10n.current.rawValue) async -> NSImage? {
        guard unavailableReason == nil, let context = context(for: title, language: language),
              let cache = store?.detailCache, let address = image.url else { return nil }
        let key = context.titleKey + "/image/" + address.absoluteString
        let existing = await Task.detached(priority: .utility) { cache.imageFile(key: key, generation: context.generation) }.value
        guard isCurrent(context), !Task.isCancelled else { return nil }
        let file: URL?
        if let existing {
            file = existing
        } else {
            file = await load(key: key, context: context, loads: images) { client in
                let normalized = try await client.detailImage(image, isAllowed: { await self.isCurrent(context) })
                guard self.isCurrent(context), client.detailCacheDataIsSafe(normalized.data) else { return nil }
                return cache.write(normalized.data, key: key, extension: normalized.fileExtension, generation: context.generation)
            }
        }
        guard let file, isCurrent(context), !Task.isCancelled else { return nil }
        let decoded = await posters.image(at: file, pixelWidth: pixelWidth, cacheGeneration: context.generation)
        return isCurrent(context) && !Task.isCancelled ? decoded : nil
    }

    private var unavailableReason: TitleDetailUnavailableReason? {
        guard allowsMatching() else { return .matchingOff }
        guard recordsHistory() else { return .historyOff }
        guard !isPassive, let online, !online.isolated else { return .isolated }
        return online.isEnabled ? nil : .matchingOff
    }

    private func match(key: String, memberKeys: [String], fallback: TMDBMediaType) -> Match? {
        guard let store else { return nil }
        let records = store.records(forKeys: [key] + memberKeys)
        func matched(_ record: ArtworkRecord) -> Match? {
            guard record.source == .online, record.provider == ArtworkService.tmdb.rawValue,
                  TMDBClient.validDetailProviderID(record.providerID) else { return nil }
            return Match(id: record.providerID, media: record.contentFacts?.media ?? fallback)
        }
        if let canonical = records[key], canonical.source == .online || canonical.userLocked {
            return matched(canonical)
        }
        let aliasMatches = memberKeys.compactMap { records[$0].flatMap(matched) }
        guard let first = aliasMatches.first, aliasMatches.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    private func context(for title: HomeTitle, language: String) -> Context? {
        guard let generation = store?.currentGeneration else { return nil }
        let fallback: TMDBMediaType = title.kind == .series ? .tv : .movie
        guard let match = match(key: title.key, memberKeys: title.memberKeys, fallback: fallback) else { return nil }
        return Context(key: title.key, memberKeys: title.memberKeys, fallbackMedia: fallback, match: match,
                       language: TMDBDetailLanguage.interfaceCode(language), generation: generation)
    }

    private func isCurrent(_ context: Context) -> Bool {
        unavailableReason == nil && store?.currentGeneration == context.generation && hasMatch(context)
    }

    private func hasMatch(_ context: Context) -> Bool {
        match(key: context.key, memberKeys: context.memberKeys, fallback: context.fallbackMedia) == context.match
    }

    private func changedState<Value>() -> TitleDetailEnrichment<Value> where Value: Equatable & Sendable {
        if let reason = unavailableReason { return .none(reason) }
        return .unavailable
    }

    private func fetchTitle(in context: Context, client: TMDBClient) async throws -> TMDBTitleDetails {
        try await client.titleDetails(media: context.match.media, providerID: context.match.id, language: context.language,
                                      isAllowed: { await self.isCurrent(context) })
    }

    private func cached<Value: Codable & Sendable>(_ type: Value.Type, key: String, context: Context) async
        -> TitleDetailCache.Entry<Value>? {
        guard let cache = store?.detailCache else { return nil }
        return await Task.detached(priority: .utility) { cache.read(type, key: key, generation: context.generation) }.value
    }

    private func updates<Value: Codable & Equatable & Sendable>(
        for title: HomeTitle, language: String, loads: Loads<Value>, cacheKey: (Context) -> String?,
        fetch: @escaping @MainActor (Context, TMDBClient) async throws -> Value
    ) -> AsyncStream<TitleDetailEnrichment<Value>> {
        if let reason = unavailableReason {
            return AsyncStream { continuation in
                continuation.yield(.none(reason))
                continuation.finish()
            }
        }
        guard let context = context(for: title, language: language), let key = cacheKey(context) else {
            return AsyncStream { continuation in
                continuation.yield(.none(.noMatch))
                continuation.finish()
            }
        }
        return AsyncStream { continuation in
            let task = Task {
                defer { continuation.finish() }
                let entry = await cached(Value.self, key: key, context: context)
                guard !Task.isCancelled else { return }
                guard isCurrent(context) else {
                    continuation.yield(changedState())
                    return
                }
                if let entry, entry.expiresAt > now() {
                    continuation.yield(.ready(entry.value, freshness: .fresh))
                    return
                }
                continuation.yield(entry.map { .ready($0.value, freshness: .refreshing) } ?? .loading)
                let result = await refresh(key: key, context: context, loads: loads, fetch: fetch)
                guard !Task.isCancelled else { return }
                if !isCurrent(context) {
                    continuation.yield(changedState())
                } else if let result {
                    continuation.yield(.ready(result, freshness: .fresh))
                } else {
                    continuation.yield(entry.map { .ready($0.value, freshness: .stale) } ?? .unavailable)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func refresh<Value: Codable & Sendable>(
        key: String, context: Context, loads: Loads<Value>,
        fetch: @escaping @MainActor (Context, TMDBClient) async throws -> Value
    ) async -> Value? {
        await load(key: key, context: context, loads: loads) { client in
            let value = try await fetch(context, client)
            guard self.isCurrent(context) else { return nil }
            let entry = TitleDetailCache.Entry(value: value, expiresAt: self.now().addingTimeInterval(TitleDetailCache.lifetime))
            guard let data = try? JSONEncoder().encode(entry), client.detailCacheDataIsSafe(data) else { return nil }
            self.store?.detailCache.write(data, key: key, extension: "json", generation: context.generation)
            return value
        }
    }

    private func load<Value: Sendable>(key: String, context: Context, loads: Loads<Value>,
                                       operation: @escaping @MainActor (TMDBClient) async throws -> Value?) async -> Value? {
        let work = WorkKey(key: key, generation: context.generation)
        if let running = loads.tasks[work] { return await running.value }
        guard isCurrent(context), !Task.isCancelled, let client = online?.tmdbClient() else { return nil }
        let task = Task {
            defer { loads.tasks[work] = nil }
            guard isCurrent(context) else { return nil as Value? }
            return try? await operation(client)
        }
        loads.tasks[work] = task
        return await task.value
    }
}
