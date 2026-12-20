import Foundation

/// The result of resolving one title.
public struct ArtworkOutcome: Sendable {
    public var key: String
    public var source: ArtworkSource
    public var record: ArtworkRecord?
    public var fileURL: URL?
    /// The existing record was still right and no picture was made.
    public var reusedExisting: Bool
    public var displayTitle: String
    public var parsed: ParsedMediaTitle
    public var report: PosterProductionReport
}

/// Outcome of one automatic folder-season split pass (`ArtworkResolver.evaluateFolderSeasonSplits`).
/// Callers only record a file-set signature as checked when `didRun` is true (`.ran`), so a pass skipped
/// due to concurrency, history off, online matching off, missing TMDB key, an unresolved anchor, or a
/// failed/disallowed fetch (`.incomplete`, N9) is retried later. Both splits and automatic reverts (N10) are reported.
public enum AutoSplitPassResult: Equatable, Sendable {
    case ran(splits: [SeriesUnitDecision], reverted: [SeriesUnitScope] = [])
    case incomplete(splits: [SeriesUnitDecision] = [], reverted: [SeriesUnitScope] = [])
    case skipped

    public var didRun: Bool {
        if case .ran = self { return true }
        return false
    }

    public var splits: [SeriesUnitDecision] {
        switch self {
        case .ran(let splits, _), .incomplete(let splits, _): return splits
        case .skipped: return []
        }
    }

    public var reverted: [SeriesUnitScope] {
        switch self {
        case .ran(_, let reverted), .incomplete(_, let reverted): return reverted
        case .skipped: return []
        }
    }

    public var hasChanges: Bool { !splits.isEmpty || !reverted.isEmpty }

    public var affectedAnchorKeys: [String] {
        var result: [String] = []
        var seen = Set<String>()
        for key in splits.map(\.anchorKey) + reverted.map(\.anchorKey) where !key.isEmpty && seen.insert(key).inserted {
            result.append(key)
        }
        return result
    }

    public var affectedUnitKeys: [String] {
        var result: [String] = []
        var seen = Set<String>()
        for key in splits.map(\.unitKey) + reverted.map(\.unitKey) where !key.isEmpty && seen.insert(key).inserted {
            result.append(key)
        }
        return result
    }
}

/// Outcome of one bounded film collection enrichment pass (`ArtworkResolver.enrichFilmCollectionIfNeeded` / `enrichFilmCollection`).
public enum FilmCollectionEnrichmentOutcome: Equatable, Sendable {
    case storedCollection(collectionID: String, partCount: Int)
    case storedNoCollection
    case skippedAlreadyFresh
    case skippedIneligible
    case skippedCapReached
    case unknown

    public var didStoreCollection: Bool {
        if case .storedCollection = self { return true }
        return false
    }
}

/// Decides and stores the poster of a title (or of a series, by key): the user's image, then side-car,
/// embedded, online, generated. Everything runs off the main actor. Requests for the same title that overlap
/// share one run. Online matching is off and has no provider unless the owner of this object installs them, so
/// by default nothing here can make a network request.
public actor ArtworkResolver {
    public struct Statistics: Equatable, Sendable {
        /// Pipelines that actually ran (a coalesced request does not count).
        public var runs = 0
        public var coalesced = 0
        public var stored = 0
        public var reused = 0
        /// Provider lookups made (one or more HTTP requests each).
        public var networkRequests = 0
        /// HTTP requests that really went out.
        public var httpRequests = 0
    }

    public private(set) var statistics = Statistics()
    private let store: ArtworkStore
    private var producer: ArtworkProducer
    private let clock: @Sendable () -> Date
    private let drives: any RemoteDriveResolving
    private var inFlight: [String: Task<ArtworkOutcome, Never>] = [:]
    private var storedSinceTrim = 0
    private var recordsHistory = true
    /// The per-drive "read video frames" switch by drive id; a missing id means on.
    private var driveFrameReading: [String: Bool] = [:]
    private let remoteFrameSampler: @Sendable (MediaSource, any RemoteDriveResolving, EmbeddedCoverTools) async -> PosterFrameOutcome
    private var historyRevision = 0
    private let loadChosenImage: @Sendable (URL) async throws -> NormalizedArtwork

    private func startChoice() throws -> (ArtworkStore.ChoicePermit, Int) {
        try Task.checkCancellation()
        guard recordsHistory else { throw ArtworkChoiceError.historyOff }
        return (try store.choicePermit(), historyRevision)
    }

    private func validateChoice(_ revision: Int) throws {
        try Task.checkCancellation()
        guard recordsHistory, historyRevision == revision else { throw ArtworkChoiceError.historyOff }
    }

    private let maximumConcurrentRuns: Int
    private var activeRuns = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var splitPassRunning = Set<String>()
    /// Default per-launch cap for lowest-priority film collection enrichments (070-decision §5).
    public static let defaultFilmCollectionEnrichmentCap = 20
    private var filmCollectionEnrichmentCap = ArtworkResolver.defaultFilmCollectionEnrichmentCap
    private var filmCollectionEnrichmentsRun = 0
    private var filmCollectionRunning = Set<String>()

    /// `maximumConcurrentRuns` bounds how many pipelines (ffmpeg, frame sampling, drawing) run at once, so a wall
    /// of many tiles does not start one process chain per tile.
    public init(store: ArtworkStore, producer: ArtworkProducer = ArtworkProducer(), maximumConcurrentRuns: Int = 3,
                drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
                remoteFrameSampler: @escaping @Sendable (MediaSource, any RemoteDriveResolving, EmbeddedCoverTools) async -> PosterFrameOutcome = {
                    await PosterFrameSampler.chooseRemote(from: $0, drives: $1, tools: $2)
                },
                chosenImageLoader: @escaping @Sendable (URL) async throws -> NormalizedArtwork = { url in
                    try await Task.detached(priority: .utility) { try ArtworkImageNormalizer.normalize(fileAt: url) }.value
                },
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.loadChosenImage = chosenImageLoader
        self.remoteFrameSampler = remoteFrameSampler
        self.store = store
        self.producer = producer
        self.maximumConcurrentRuns = max(1, maximumConcurrentRuns)
        self.clock = clock
        self.drives = drives
    }

    /// Follows 记录播放历史. With it off nothing new is identified, written or fetched: a title only gets the
    /// picture that is already stored for it, if any.
    public func setRecordsHistory(_ enabled: Bool) {
        guard recordsHistory != enabled else { return }
        recordsHistory = enabled
        historyRevision &+= 1
        if !enabled { for task in inFlight.values { task.cancel() } }
    }

    /// Follows the per-drive switch for reading video frames (by drive id; a missing id means on). With a drive's
    /// switch off no frame is read from it to make a poster; the title keeps the poster it would get when sampling fails.
    public func setDriveFrameReading(_ reading: [String: Bool]) { driveFrameReading = reading }

    func readsFrames(fromDrive driveID: String) -> Bool { driveFrameReading[driveID] ?? true }

    var canSampleFrames: Bool { producer.sampleFrames }

    func frameRetryDue(forKey key: String, items: [ArtworkItem] = []) -> Bool {
        guard recordsHistory, let record = store.record(forKey: key), ArtworkFrameAttempt.isTitleOnly(record) else { return false }
        if producer.sampleFrames, ArtworkFrameAttempt.isDue(record, at: clock()) { return true }
        return items.prefix(ArtworkIdentifier.maximumItems).contains {
            guard let url = MediaPersistence.source(forURL: $0.url, drives: drives)?.url else { return false }
            return store.hasPlaybackFrame(for: url)
        }
    }

    /// Intake for a video frame the running engine has already decoded. The caller's generation belongs
    /// to the playback open, so a late capture cannot bring back data after a clear.
    func offerPlaybackFrame(_ frame: RGBFrame, for url: URL, generation: Int, frameToken: Int? = nil) -> Bool {
        guard recordsHistory, generation == store.currentGeneration, let token = store.frameWorkToken,
              frameToken == nil || frameToken == token,
              let stableURL = MediaPersistence.source(forURL: url, drives: drives)?.url else { return false }
        let cropped = frame.croppingBlackBars()
        guard cropped.width >= 64, cropped.height >= 36, PosterFrameScorer.score(cropped).isAcceptable else { return false }
        return store.savePlaybackFrame(cropped, for: stableURL, generation: generation, frameToken: token)
    }

    /// The privacy switch ("online poster matching"). With no provider installed this changes nothing. Installing
    /// `OnlineArtworkService.providers()` and following the preference is all the wiring the online stage needs.
    public func setOnlineEnabled(_ enabled: Bool) { producer.onlineEnabled = enabled }
    public func setProviders(_ providers: [any ArtworkProvider]) {
        let enabled = producer.onlineEnabled
        producer.providers = Dictionary(providers.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        producer.onlineEnabled = enabled
    }

    /// One media item: identify it (name, folders, NFO), remember what was identified for its row, resolve the
    /// poster of its title. `force` asks for a fresh decision (not for replacing a poster the user chose).
    /// `onlineAllowed: false` leaves the online step out of this run (a generated poster is made at once and is looked at
    /// again online by a later run), so a wall can show a poster without waiting for the network.
    public func resolve(_ item: ArtworkItem, force: Bool = false, onlineAllowed: Bool = true) async -> ArtworkOutcome {
        await resolve(items: [item], seriesKey: nil, force: force, onlineAllowed: onlineAllowed, allowFrameSampling: true, retryFrames: false)
    }

    /// A series (or any title) by key, from the files that belong to it, most relevant first. The files are used
    /// in that order for side-car artwork, embedded covers and the frame.
    public func resolve(seriesKey: String, items: [ArtworkItem], force: Bool = false, onlineAllowed: Bool = true,
                        allowFrameSampling: Bool = true, retryFrames: Bool = false) async -> ArtworkOutcome {
        await resolve(items: items, seriesKey: seriesKey, force: force, onlineAllowed: onlineAllowed,
                      allowFrameSampling: allowFrameSampling, retryFrames: retryFrames)
    }

    private func resolve(items: [ArtworkItem], seriesKey: String?, force: Bool, onlineAllowed: Bool,
                         allowFrameSampling: Bool, retryFrames: Bool) async -> ArtworkOutcome {
        // Read before any work starts: a clear of the history in the meantime makes every write of this run refuse.
        let generation = store.currentGeneration
        let frameToken = store.frameWorkToken
        let revision = historyRevision
        guard let title = await ArtworkIdentifier.prepare(items: items, key: seriesKey) else {
            return ArtworkOutcome(key: seriesKey ?? "", source: .miss, record: nil, fileURL: nil, reusedExisting: false, displayTitle: "",
                                  parsed: ParsedMediaTitle(), report: PosterProductionReport())
        }
        guard generation == store.currentGeneration else {
            return outcome(title, record: nil, url: nil, reused: false, report: PosterProductionReport())
        }
        guard recordsHistory, let frameToken, frameToken == store.frameWorkToken, revision == historyRevision else {
            let url = store.lookup(key: title.key).readyURL
            let record = url == nil ? nil : store.record(forKey: title.key)
            return outcome(title, record: record, url: url, reused: record != nil, report: PosterProductionReport())
        }
        remember(title, generation: generation)
        let flight = title.key + "#g\(generation)#h\(revision)#f\(frameToken)"
            + (force ? "#force" : "") + (onlineAllowed ? "" : "#offline")
            + (allowFrameSampling ? "" : "#placeholder") + (retryFrames ? "#retryFrame" : "")
        if let running = inFlight[flight] {
            statistics.coalesced += 1
            return await running.value
        }
        let task = Task {
            await self.run(title, force: force, generation: generation, frameToken: frameToken, historyRevision: revision,
                           onlineAllowed: onlineAllowed, allowFrameSampling: allowFrameSampling, retryFrames: retryFrames)
        }
        inFlight[flight] = task
        let outcome = await task.value
        inFlight[flight] = nil
        return outcome
    }

    // MARK: What the user decides

    /// Whether online matching is switched on and at least one provider is installed.
    public var canAskOnline: Bool { producer.canAskOnline }
    public var onlineEnabled: Bool { producer.onlineEnabled }

    /// Lists what the installed services find for a title the user edited (title, year and kind: nothing else is sent), for
    /// the match dialog. With online matching off nothing is asked.
    public func searchCandidates(_ query: ArtworkQuery) async -> ArtworkCandidateSearch {
        guard recordsHistory else { return ArtworkCandidateSearch(state: .historyOff, candidates: [], failedServices: []) }
        guard producer.onlineEnabled else { return ArtworkCandidateSearch(state: .matchingOff, candidates: [], failedServices: []) }
        let searchers = ArtworkProviderChain.order(for: query.kind).compactMap { producer.providers[$0] as? any ArtworkCandidateSearching }.filter(\.isAvailable)
        guard !searchers.isEmpty else { return ArtworkCandidateSearch(state: .noServices, candidates: [], failedServices: []) }
        var found: [ArtworkSearchCandidate] = []
        var failed: [ArtworkService] = []
        let tally = ArtworkRequestTally()
        for searcher in searchers {
            if Task.isCancelled { break }
            statistics.networkRequests += 1
            do {
                let list = try await ArtworkRequestTally.$current.withValue(tally) { try await searcher.candidates(for: query) }
                for candidate in list where !found.contains(where: { $0.id == candidate.id }) { found.append(candidate) }
            } catch is CancellationError {
                break
            } catch let error as ArtworkOnlineError where error == .unavailable || error == .disabled {
                continue
            } catch {
                if let service = ArtworkService(rawValue: searcher.identifier) { failed.append(service) }
            }
        }
        statistics.httpRequests += tally.total
        return ArtworkCandidateSearch(state: .searched, candidates: found, failedServices: failed)
    }

    /// The poster of a listed candidate, for its row in the dialog (nil when it cannot be fetched).
    public func previewData(for candidate: ArtworkSearchCandidate) async -> Data? {
        guard recordsHistory, producer.onlineEnabled, let searcher = producer.providers[candidate.service.rawValue] as? any ArtworkCandidateSearching,
              searcher.isAvailable else { return nil }
        let tally = ArtworkRequestTally()
        let poster = try? await ArtworkRequestTally.$current.withValue(tally) { try await searcher.poster(for: candidate) }
        statistics.httpRequests += tally.total
        return poster?.data
    }

    /// The user chose a candidate for the title: its picture is fetched, checked and stored, and the title is locked to it
    /// (automatic work no longer changes it; an image the user chose before is replaced). Nothing changes when the picture
    /// cannot be fetched or is not a usable image.
    @discardableResult
    public func choose(_ candidate: ArtworkSearchCandidate, forKey key: String) async throws -> ArtworkRecord {
        guard !key.isEmpty else { throw ArtworkChoiceError.matchingOff }
        return try await chooseMatch(candidate, keys: [key])[0]
    }

    /// Ensures every media row of a manually matched/linked title has a `media_identity` row pointing at `key`,
    /// so `HomeLibraryReader`'s `LEFT JOIN artwork` finds the locked match even if `resolve` had not yet run.
    public func ensureIdentities(for items: [ArtworkItem], key: String) async {
        // A unit key is derived and never stored on a file: the anchor's key is written instead.
        let key = SeriesUnitScope.anchorKey(of: key)
        guard recordsHistory, !key.isEmpty, !HomeModelBuilder.isNetworkKey(key) else { return }
        let generation = store.currentGeneration
        guard let title = await ArtworkIdentifier.prepare(items: items, key: key) else { return }
        guard recordsHistory, generation == store.currentGeneration else { return }
        remember(title, generation: generation)
    }

    /// The user chose an image file for the title: it is validated like every other picture (type, size, dimensions), scaled and
    /// stored in Application Support, and the title is locked to it. Throws `ArtworkImageError` for a file that is not a usable image.
    @discardableResult
    public func chooseImage(at fileURL: URL, forKey key: String) async throws -> ArtworkRecord {
        guard !key.isEmpty else { throw ArtworkStoreError.unsupported }
        return try await chooseLocalImage(fileURL, keys: [key])[0]
    }

    private func chooseLocalImage(_ fileURL: URL, keys: [String]) async throws -> [ArtworkRecord] {
        guard fileURL.isFileURL else { throw ArtworkImageError.unreadable }
        try Task.checkCancellation()
        let revision = historyRevision
        let permit = try store.manualLocalImagePermit(recording: recordsHistory)
        let artwork = try await loadChosenImage(fileURL)
        try Task.checkCancellation()
        guard historyRevision == revision else { throw ArtworkChoiceError.historyOff }
        return try store.commitExplicitLocalImage(artwork, keys: keys, permit: permit)
    }

    /// The user chose an image file for a split unit (`K#sN`): stores the image in Application Support under `scope.unitKey`
    /// and atomically locks any existing `series_unit_decision` row for `scope` so automatic passes never revert it.
    @discardableResult
    public func chooseImage(at fileURL: URL, forUnit scope: SeriesUnitScope) async throws -> ArtworkRecord {
        try await chooseLocalImage(fileURL, keys: [scope.unitKey])[0]
    }

    /// Back to the automatic poster: the user's image or chosen match and the lock are removed; the next resolve follows the
    /// source order again.
    public func restoreAutomatic(forKey key: String) throws {
        try store.revertUserChoice(key: key)
    }

    /// Fetches the candidate's poster once and normalizes it; shared by every hand-match entry point.
    private func fetchChosenPoster(_ candidate: ArtworkSearchCandidate) async throws -> (poster: ProviderPoster, artwork: NormalizedArtwork) {
        guard !Task.isCancelled else { throw CancellationError() }
        guard producer.onlineEnabled, let searcher = producer.providers[candidate.service.rawValue] as? any ArtworkCandidateSearching,
              searcher.isAvailable else { throw ArtworkChoiceError.matchingOff }
        let tally = ArtworkRequestTally()
        let fetched: ProviderPoster?
        do { fetched = try await ArtworkRequestTally.$current.withValue(tally) { try await searcher.poster(for: candidate) } } catch is CancellationError { throw CancellationError() } catch { throw ArtworkChoiceError.noPicture }
        statistics.httpRequests += tally.total
        guard let fetched else { throw ArtworkChoiceError.noPicture }
        guard let artwork = await Task.detached(priority: .utility, operation: { try? ArtworkImageNormalizer.normalize(fetched.data) }).value else { throw ArtworkChoiceError.unusablePicture }
        return (fetched, artwork)
    }

    private func chooseMatch(_ candidate: ArtworkSearchCandidate, keys: [String]) async throws -> [ArtworkRecord] {
        let (permit, revision) = try startChoice()
        guard !keys.isEmpty else { throw ArtworkChoiceError.matchingOff }
        let (fetched, artwork) = try await fetchChosenPoster(candidate)
        try validateChoice(revision)
        let match = ArtworkStore.ManualMatch(provider: candidate.service.rawValue, id: candidate.providerID,
            expires: fetched.expiresAt, facts: fetched.contentFacts ?? candidate.contentFacts,
            title: fetched.title ?? candidate.title, year: fetched.year ?? candidate.year)
        do { return try store.commitManualImage(artwork, keys: keys, match: match, permit: permit) }
        catch let error as ArtworkStoreError where error == .cleared || error == .historyOff { throw error }
        catch { throw ArtworkChoiceError.storeFailed }
    }

    /// Resolves once and replaces every member in one transaction.
    public func choose(_ candidate: ArtworkSearchCandidate, forKeys keys: [String]) async throws {
        _ = try await chooseMatch(candidate, keys: Self.uniqueWritableKeys(keys))
    }

    /// The user chose an image file for a tile folded from several keys: the same image is stored for every key.
    public func chooseImage(at fileURL: URL, forKeys keys: [String]) async throws {
        let targets = Self.uniqueWritableKeys(keys)
        guard !targets.isEmpty else { throw ArtworkStoreError.unsupported }
        _ = try await chooseLocalImage(fileURL, keys: targets)
    }

    /// Back to the automatic poster for every key of a folded tile.
    public func restoreAutomatic(forKeys keys: [String]) throws {
        for key in Self.uniqueWritableKeys(keys) { try store.revertUserChoice(key: key) }
    }

    /// The user matched one season folder ("匹配本季…"): atomically writes a locked `K#sN` artwork row and a locked `split`
    /// decision in one SQLite transaction. Never touches `K`'s own row and never writes the unit key onto a file.
    public func choose(_ candidate: ArtworkSearchCandidate, forUnit scope: SeriesUnitScope) async throws {
        let (permit, revision) = try startChoice()
        guard producer.onlineEnabled, let searcher = producer.providers[candidate.service.rawValue] as? any ArtworkCandidateSearching,
              searcher.isAvailable else { throw ArtworkChoiceError.matchingOff }
        let (fetched, artwork) = try await fetchChosenPoster(candidate)
        try validateChoice(revision)
        do {
            try store.commitUnitMatch(
                artwork,
                scope: scope,
                provider: candidate.service.rawValue,
                providerID: candidate.providerID,
                expiresAt: fetched.expiresAt,
                sourceStamp: "on",
                contentFacts: fetched.contentFacts ?? candidate.contentFacts,
                matchedTitle: fetched.title ?? candidate.title,
                matchedYear: fetched.year ?? candidate.year,
                persistHistory: recordsHistory,
                ifGeneration: permit.generation, ifFrameToken: permit.epoch
            )
        } catch let error as ArtworkStoreError where error == .cleared || error == .historyOff { throw error }
          catch { throw ArtworkChoiceError.storeFailed }
    }

    /// The user said the season belongs to its anchor: atomically writes a locked `merge` decision and removes any `K#sN` lock.
    public func mergeUnit(_ scope: SeriesUnitScope) throws {
        guard recordsHistory else { throw ArtworkChoiceError.historyOff }
        do {
            try store.commitUnitMerge(scope: scope, persistHistory: recordsHistory, ifGeneration: store.currentGeneration)
        } catch { throw ArtworkChoiceError.storeFailed }
    }

    /// Back to automatic for one unit: the `K#sN` lock and the decision row (locked or unlocked) are deleted atomically.
    /// Allowed with history off.
    public func restoreAutomatic(forUnit scope: SeriesUnitScope) throws {
        try store.restoreUnit(scope: scope)
    }

    /// Returns the number of film collection enrichments executed since launch (for tests).
    public func filmCollectionEnrichmentsUsed() -> Int { filmCollectionEnrichmentsRun }

    /// Overrides the per-launch cap for film collection enrichments (for tests).
    public func setFilmCollectionEnrichmentCap(_ cap: Int) {
        filmCollectionEnrichmentCap = max(0, cap)
    }

    // MARK: Bounded film collection enrichment (070-decision §5, F4, TMDB only)

    /// Bounded, lowest-priority enrichment step that runs AFTER a film has a TMDB movie match (outside `ArtworkProducer.produce`).
    /// Never asks Bangumi, TVmaze, TV matches, or `network-` keys. Stores "checked, no collection" for 30 days;
    /// offline, no key, or a failed fetch returns `.unknown` and stores nothing.
    @discardableResult
    public func enrichFilmCollectionIfNeeded(
        forKey titleKey: String,
        memberKeys: [String] = [],
        language: String = FlayerL10n.current.rawValue
    ) async -> FilmCollectionEnrichmentOutcome {
        guard !titleKey.isEmpty,
              !HomeModelBuilder.isNetworkKey(titleKey),
              !SeriesUnitScope.isUnitKey(titleKey),
              recordsHistory, producer.onlineEnabled else { return .skippedIneligible }
        guard let movieID = resolveTMDBMovieID(forKey: titleKey, memberKeys: memberKeys) else {
            return .skippedIneligible
        }
        return await enrichFilmCollection(movieID: movieID, preloadedDetails: nil, language: language)
    }

    /// Enriches a specific TMDB movie ID into `film_collection_member`.
    /// When `preloadedDetails` is provided (detail-page write-through), skips `/3/movie/{id}` and bypasses the background launch cap.
    @discardableResult
    public func enrichFilmCollection(
        movieID: String,
        preloadedDetails: TMDBTitleDetails? = nil,
        language: String = FlayerL10n.current.rawValue
    ) async -> FilmCollectionEnrichmentOutcome {
        guard TMDBClient.validDetailProviderID(movieID), recordsHistory, producer.onlineEnabled else {
            return .skippedIneligible
        }
        if let existing = store.filmCollectionMember(provider: ArtworkService.tmdb.rawValue, media: TMDBMediaType.movie.rawValue, memberID: movieID) {
            let ttl = existing.hasCollection ? ArtworkStore.filmCollectionPositiveTTL : ArtworkStore.filmCollectionNoCollectionTTL
            if existing.checkedAt.addingTimeInterval(ttl) > clock() {
                return .skippedAlreadyFresh
            }
        }
        guard !filmCollectionRunning.contains(movieID) else { return .skippedAlreadyFresh }
        guard let tmdb = producer.providers[ArtworkService.tmdb.rawValue] as? TMDBClient, tmdb.isAvailable else {
            return .unknown
        }
        let isBackgroundEnrichment = (preloadedDetails == nil)
        if isBackgroundEnrichment, filmCollectionEnrichmentsRun >= filmCollectionEnrichmentCap {
            return .skippedCapReached
        }
        filmCollectionRunning.insert(movieID)
        defer { filmCollectionRunning.remove(movieID) }

        let generation = store.currentGeneration
        let revision = historyRevision
        let lang = TMDBDetailLanguage.interfaceCode(language)
        let allowed: @Sendable () async -> Bool = { [weak self] in
            await self?.passIsCurrent(generation: generation, revision: revision) ?? false
        }

        let collectionID: String?
        let refCollectionName: String?
        let movieReleaseDate: String?
        var consumedCap = false

        if let preloaded = preloadedDetails {
            collectionID = preloaded.collectionID
            refCollectionName = preloaded.collectionName
            movieReleaseDate = preloaded.releaseDate
        } else if let cached = store.detailCache.read(TMDBTitleDetails.self, key: "movie/\(movieID)/\(lang)", generation: generation),
                  cached.expiresAt > clock() {
            collectionID = cached.value.collectionID
            refCollectionName = cached.value.collectionName
            movieReleaseDate = cached.value.releaseDate
        } else {
            filmCollectionEnrichmentsRun += 1
            consumedCap = true
            let tally = ArtworkRequestTally()
            let fetched: TMDBMovieCollectionRef?
            do {
                fetched = try await ArtworkRequestLane.$current.withValue(.lowest) {
                    try await ArtworkRequestTally.$current.withValue(tally) {
                        try await tmdb.movieCollectionReference(movieID: movieID, language: lang, isAllowed: allowed)
                    }
                }
            } catch {
                statistics.httpRequests += tally.total
                return .unknown
            }
            statistics.httpRequests += tally.total
            guard passIsCurrent(generation: generation, revision: revision), let ref = fetched else { return .unknown }
            collectionID = ref.collectionID
            refCollectionName = ref.collectionName
            movieReleaseDate = ref.releaseDate
        }

        guard passIsCurrent(generation: generation, revision: revision) else { return .unknown }
        guard let cid = collectionID, TMDBClient.validDetailProviderID(cid) else {
            do {
                try store.saveFilmNoCollection(memberID: movieID, checkedAt: clock(), persistHistory: recordsHistory, ifGeneration: generation)
                return .storedNoCollection
            } catch {
                return .unknown
            }
        }

        let collectionCacheKey = "tmdb/collection/v2/\(cid)/\(lang)"
        let collection: TMDBCollectionDetails
        if let cached = store.detailCache.read(TMDBCollectionDetails.self, key: collectionCacheKey, generation: generation),
           cached.expiresAt > clock() {
            collection = cached.value
        } else {
            if isBackgroundEnrichment && !consumedCap {
                guard filmCollectionEnrichmentsRun < filmCollectionEnrichmentCap else { return .skippedCapReached }
                filmCollectionEnrichmentsRun += 1
            }
            let tally = ArtworkRequestTally()
            let fetchedCollection: TMDBCollectionDetails?
            do {
                fetchedCollection = try await ArtworkRequestLane.$current.withValue(.lowest) {
                    try await ArtworkRequestTally.$current.withValue(tally) {
                        try await tmdb.collectionDetails(collectionID: cid, language: lang, isAllowed: allowed)
                    }
                }
            } catch {
                statistics.httpRequests += tally.total
                return .unknown
            }
            statistics.httpRequests += tally.total
            guard passIsCurrent(generation: generation, revision: revision), let loaded = fetchedCollection else { return .unknown }
            let entry = TitleDetailCache.Entry(value: loaded, expiresAt: clock().addingTimeInterval(TitleDetailCache.lifetime))
            if let data = try? JSONEncoder().encode(entry), tmdb.detailCacheDataIsSafe(data) {
                store.detailCache.write(data, key: collectionCacheKey, extension: "json", generation: generation)
            }
            collection = loaded
        }

        guard passIsCurrent(generation: generation, revision: revision) else { return .unknown }
        let records = Self.collectionMemberRecords(
            from: collection,
            fallbackMovieID: movieID,
            fallbackCollectionName: refCollectionName,
            fallbackReleaseDate: movieReleaseDate,
            checkedAt: clock()
        )
        do {
            try store.saveFilmCollectionMembers(records, persistHistory: recordsHistory, ifGeneration: generation)
            return .storedCollection(collectionID: cid, partCount: records.count)
        } catch {
            return .unknown
        }
    }

    /// Shared write-through helper used by detail-page TMDB movie fetches (Home and Drive).
    /// - When `details.collectionID == nil`, immediately writes a "checked, no collection" row (0 extra HTTP requests).
    /// - When `details.collectionID != nil`, checks the 7-day `tmdb/collection/v2/` cache first and otherwise fetches
    ///   `/3/collection/{id}` at `.lowest` priority, writing all parts into `film_collection_member`.
    /// - Failed/offline collection fetches store nothing. Respects `persistHistory` and `generation`.
    static func writeThroughFilmCollection(
        movieID: String,
        details: TMDBTitleDetails,
        tmdb: TMDBClient,
        store: ArtworkStore,
        language: String,
        generation: Int,
        persistHistory: @escaping @Sendable () async -> Bool,
        isAllowed: @escaping @Sendable () async -> Bool,
        now: @escaping @Sendable () -> Date
    ) async -> Bool {
        guard TMDBClient.validDetailProviderID(movieID), await persistHistory(), store.currentGeneration == generation else {
            return false
        }
        guard let cid = details.collectionID, TMDBClient.validDetailProviderID(cid) else {
            _ = try? store.saveFilmNoCollection(memberID: movieID, checkedAt: now(), persistHistory: true, ifGeneration: generation)
            return false
        }
        let lang = TMDBDetailLanguage.interfaceCode(language)
        if let existing = store.filmCollectionMember(provider: ArtworkService.tmdb.rawValue, media: TMDBMediaType.movie.rawValue, memberID: movieID),
           existing.collectionID == cid, !existing.collectionName.isEmpty,
           existing.checkedAt.addingTimeInterval(ArtworkStore.filmCollectionPositiveTTL) > now() {
            return false
        }
        let cacheKey = "tmdb/collection/v2/\(cid)/\(lang)"
        let collection: TMDBCollectionDetails
        if let cached = store.detailCache.read(TMDBCollectionDetails.self, key: cacheKey, generation: generation),
           cached.expiresAt > now() {
            collection = cached.value
        } else {
            guard tmdb.isAvailable, await isAllowed() else { return false }
            guard let loaded = try? await ArtworkRequestLane.$current.withValue(.lowest, operation: {
                try await tmdb.collectionDetails(collectionID: cid, language: lang, isAllowed: isAllowed)
            }) else { return false }
            guard await persistHistory(), await isAllowed(), store.currentGeneration == generation else { return false }
            let entry = TitleDetailCache.Entry(value: loaded, expiresAt: now().addingTimeInterval(TitleDetailCache.lifetime))
            if let data = try? JSONEncoder().encode(entry), tmdb.detailCacheDataIsSafe(data) {
                store.detailCache.write(data, key: cacheKey, extension: "json", generation: generation)
            }
            collection = loaded
        }
        guard await persistHistory(), store.currentGeneration == generation else { return false }
        let records = Self.collectionMemberRecords(
            from: collection,
            fallbackMovieID: movieID,
            fallbackCollectionName: details.collectionName,
            fallbackReleaseDate: details.releaseDate,
            checkedAt: now()
        )
        do {
            try store.saveFilmCollectionMembers(records, persistHistory: true, ifGeneration: generation)
            return true
        } catch {
            return false
        }
    }

    private static func collectionMemberRecords(
        from collection: TMDBCollectionDetails,
        fallbackMovieID: String,
        fallbackCollectionName: String?,
        fallbackReleaseDate: String?,
        checkedAt: Date
    ) -> [FilmCollectionMemberRecord] {
        let resolvedName = collection.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (fallbackCollectionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            : collection.name
        var byID: [String: FilmCollectionMemberRecord] = [:]
        for part in collection.parts where TMDBClient.validDetailProviderID(part.id) {
            byID[part.id] = FilmCollectionMemberRecord(
                provider: ArtworkService.tmdb.rawValue,
                media: TMDBMediaType.movie.rawValue,
                memberID: part.id,
                collectionID: collection.id,
                collectionName: resolvedName,
                releaseDate: part.releaseDate ?? "",
                checkedAt: checkedAt
            )
        }
        if byID[fallbackMovieID] == nil, TMDBClient.validDetailProviderID(fallbackMovieID) {
            byID[fallbackMovieID] = FilmCollectionMemberRecord(
                provider: ArtworkService.tmdb.rawValue,
                media: TMDBMediaType.movie.rawValue,
                memberID: fallbackMovieID,
                collectionID: collection.id,
                collectionName: resolvedName,
                releaseDate: fallbackReleaseDate ?? "",
                checkedAt: checkedAt
            )
        }
        return byID.values.sorted { $0.memberID < $1.memberID }
    }

    private func resolveTMDBMovieID(forKey titleKey: String, memberKeys: [String]) -> String? {
        let keys = [titleKey] + memberKeys.filter { $0 != titleKey && !$0.isEmpty }
        let records = store.records(forKeys: keys)
        for key in keys {
            if let rec = records[key], !rec.isPendingRescope, rec.userLocked || !rec.isExpired(at: clock()) {
                if rec.source == .user {
                    guard let fold = store.boundFoldEntry(forKey: key), fold.provider == ArtworkService.tmdb.rawValue,
                          fold.media == .movie, TMDBClient.validDetailProviderID(fold.providerID) else { return nil }
                    return fold.providerID
                }
                guard rec.source == .online, rec.provider == ArtworkService.tmdb.rawValue,
                      rec.contentFacts?.media != .tv, TMDBClient.validDetailProviderID(rec.providerID) else { return nil }
                return rec.providerID
            }
            if let cached = store.onlineMatch(forKey: key, kind: "film"), !cached.isMiss {
                guard cached.provider == ArtworkService.tmdb.rawValue,
                      cached.contentFacts?.media != .tv, TMDBClient.validDetailProviderID(cached.providerID) else { return nil }
                return cached.providerID
            }
        }
        return nil
    }

    // MARK: Automatic folder-season split (070-decision §2, F1)

    /// The automatic folder-season pass for one anchor `K` over every file of its units: Home's played rows, the
    /// unplayed library rows that lie in the same season folders, and the files a detail page discovered.
    ///
    /// Rules of decision section 2, in this order (the pure rules live in `SeriesUnitResolver.resolveFolderSeasonUnits`):
    /// - "A locked decision row wins."
    /// - "The anchor must be matched on TMDB and its season list actually fetched. If the list contains N: keep season N."
    ///   Bangumi, TVmaze, no key, a failed fetch or offline mean unknown: change nothing.
    /// - Local signals: the unit's episode numbers restart (at least two numbered files, lowest <= 2) and either the
    ///   files' own title ends in N or the episode count fits.
    /// - Online: only "anchor title N", the cleaned alternate title and ids earlier answers returned are sent; the
    ///   candidate year must be >= anchor year - 1; distinct episode numbers (extras ignored) with a small tolerance.
    /// - "Accepted: write split. Otherwise nothing is written."
    /// - Sticky: "unknown never reverts it. Only a user action, or a fresh positive contrary answer for an unlocked row,
    ///   changes it."
    ///
    /// Writes only with history on. Returns `.ran(splits:)` when the pass actually evaluated this file set, or `.skipped`
    /// when it could not run (already running, history/online off, TMDB unavailable, anchor not yet matched, or invalidated).
    public func evaluateFolderSeasonSplits(anchorKey: String, items: [ArtworkItem]) async -> AutoSplitPassResult {
        guard recordsHistory, producer.onlineEnabled, !anchorKey.isEmpty, !items.isEmpty,
              !SeriesUnitScope.isUnitKey(anchorKey), !HomeModelBuilder.isNetworkKey(anchorKey),
              !anchorKey.hasSuffix(HomeModelBuilder.filmKeySuffix),
              let tmdb = producer.providers[ArtworkService.tmdb.rawValue] as? TMDBClient, tmdb.isAvailable,
              !splitPassRunning.contains(anchorKey) else { return .skipped }
        splitPassRunning.insert(anchorKey)
        defer { splitPassRunning.remove(anchorKey) }
        let generation = store.currentGeneration
        let revision = historyRevision
        let store = self.store

        // The unit's files: the given items that belong to K, then the library rows in the folders of the folder-labelled units.
        struct Seen { var url: URL; var parsed: ParsedMediaTitle }
        func normalized(_ url: URL) -> String { url.isFileURL ? url.standardizedFileURL.path : url.absoluteString }
        func isVideo(_ url: URL) -> Bool { PlaylistStore.isMediaFile(url) && !PlaylistStore.isAudioFile(url) && !PlaylistStore.isPlaylistFile(url) }
        let identities = store.identities(mediaIDs: items.compactMap(\.mediaID))
        var files: [Seen] = []
        var paths = Set<String>()
        for item in items where isVideo(item.url) {
            guard paths.insert(normalized(item.url)).inserted else { continue }
            let parsed = MediaTitleParser.parse(url: item.url)
            let storedKey = item.mediaID.flatMap { identities[$0]?.seriesKey }
            guard parsed.titleKey == anchorKey || storedKey == anchorKey else { continue }
            files.append(Seen(url: item.url, parsed: parsed))
        }
        let folders = files.filter { ($0.parsed.season ?? 0) >= 2 && $0.parsed.seasonFromFolder }.map { $0.url.deletingLastPathComponent() }
        if !folders.isEmpty {
            for url in store.libraryMediaURLs(inParentFolders: folders) where isVideo(url) {
                guard paths.insert(normalized(url)).inserted else { continue }
                let parsed = MediaTitleParser.parse(url: url)
                guard parsed.titleKey == anchorKey else { continue }
                files.append(Seen(url: url, parsed: parsed))
            }
        }

        var bySeason: [Int: [ParsedMediaTitle]] = [:]
        var unit1Alternates: [String] = []
        for file in files {
            let season = file.parsed.season ?? 1
            if season >= 2 { bySeason[season, default: []].append(file.parsed) }
            else if season == 1, let alternate = file.parsed.alternateTitle, !alternate.isEmpty { unit1Alternates.append(alternate) }
        }
        var existingDecisionsBySeason: [Int: SeriesUnitDecision] = [:]
        let candidates = bySeason.keys.sorted().map { season -> SeriesUnitResolver.FolderSeasonUnitCandidate in
            let existing = store.unitDecision(anchorKey: anchorKey, season: season)
            if let existing { existingDecisionsBySeason[season] = existing }
            return SeriesUnitResolver.FolderSeasonUnitCandidate(
                anchorKey: anchorKey, season: season,
                files: (bySeason[season] ?? []).map { SeriesUnitResolver.FolderSeasonUnitFile(parsed: $0) },
                unit1AlternateTitles: unit1Alternates,
                existingDecision: existing)
        }
        // Nothing here can be decided: no request, no read of the anchor.
        guard candidates.contains(where: { $0.existingDecision != nil || $0.files.contains(where: \.seasonFromFolder) }) else {
            return .ran(splits: [])
        }

        // The anchor, from local data only (ignore any pending-rescope row completely).
        let language = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let record = store.record(forKey: anchorKey).flatMap { $0.isPendingRescope ? nil : $0 }
        let cached = store.onlineMatch(forKey: anchorKey, kind: "series").flatMap { $0.isMiss ? nil : $0 }
        let anchorIsLocked = record?.userLocked == true
        var provider: String?
        var providerID: String?
        var matchedTitle: String?
        var matchedYear: Int?
        if let record, record.source == .online || record.userLocked,
           !record.provider.isEmpty, !record.providerID.isEmpty {
            provider = record.provider
            providerID = record.providerID
            matchedTitle = record.matchedTitle
            matchedYear = record.matchedYear
        } else if !anchorIsLocked, let cached, !cached.provider.isEmpty, !cached.providerID.isEmpty {
            provider = cached.provider
            providerID = cached.providerID
        }
        // A7: a user-locked anchor without a provider on its row (e.g. a `.user` image) never splits automatically;
        // existing decision rows stay honoured without touching online_match_cache or the network.
        if anchorIsLocked && (provider == nil || providerID == nil) { return .ran(splits: []) }
        guard let provider, let providerID else { return .skipped }
        if provider == ArtworkService.tmdb.rawValue, !TMDBClient.validDetailProviderID(providerID) { return .ran(splits: []) }
        let anchorMedia = record?.contentFacts?.media ?? cached?.contentFacts?.media ?? .tv
        if anchorMedia == .movie { return .ran(splits: []) }
        var details: TMDBTitleDetails?
        if provider == ArtworkService.tmdb.rawValue,
           let entry = store.detailCache.read(TMDBTitleDetails.self, key: "tv/\(providerID)/\(language)", generation: generation),
           entry.expiresAt > clock() {
            details = entry.value
        }
        let named = files.first { $0.parsed.season == nil || $0.parsed.season == 1 } ?? files.first
        let anchor = SeriesUnitResolver.AnchorContext(
            seriesKey: anchorKey,
            folderTitle: named?.parsed.title ?? "",
            folderYear: named?.parsed.year,
            tmdbTitle: matchedTitle ?? (cached.flatMap { $0.matchedTitle.isEmpty ? nil : $0.matchedTitle }) ?? details?.title,
            tmdbOriginalTitle: cached?.originalTitle ?? details?.originalTitle,
            tmdbYear: matchedYear ?? cached?.matchedYear ?? Self.year(ofDate: details?.releaseDate),
            tmdbSeasons: details?.seasons ?? [],
            anchorMedia: anchorMedia,
            provider: provider,
            tmdbID: provider == ArtworkService.tmdb.rawValue ? providerID : nil,
            bangumiSubjectID: provider == ArtworkService.bangumi.rawValue ? providerID : nil,
            genreIDs: details?.genres.map(\.id) ?? record?.contentFacts?.genreIDs ?? cached?.contentFacts?.genreIDs ?? [])
        let claimed = Set(store.allUnitDecisions().filter { $0.isSplit && $0.anchorKey != anchorKey }.compactMap(\.providerID))

        let fetchers = UnitResolverFetchers.live(
            tmdb: tmdb, bangumi: nil, store: store, language: FlayerL10n.current.rawValue, generation: generation,
            persistHistory: recordsHistory,
            isAllowed: { [weak self] in await self?.passIsCurrent(generation: generation, revision: revision) ?? false },
            now: clock)
        let budget = UnitResolutionBudget()
        let tally = ArtworkRequestTally()
        let output = await ArtworkRequestTally.$current.withValue(tally) {
            await SeriesUnitResolver.resolveFolderSeasonUnits(anchor: anchor, anchorIsUserLocked: anchorIsLocked, candidates: candidates,
                                                              claimedTVIDs: claimed, fetchers: fetchers, budget: budget)
        }
        statistics.httpRequests += tally.total
        statistics.networkRequests += budget.requestsSent
        guard passIsCurrent(generation: generation, revision: revision) else { return .skipped }

        var written: [SeriesUnitDecision] = []
        var reverted: [SeriesUnitScope] = []
        for season in output.outcomes.keys.sorted() {
            guard let outcome = output.outcomes[season], let scope = SeriesUnitScope(anchorKey: anchorKey, season: season) else { continue }
            switch outcome {
            case .split(let match):
                let decision = SeriesUnitDecision(anchorKey: anchorKey, season: season, decision: .split, provider: match.provider,
                                                  providerID: match.providerID, media: .tv, matchedTitle: match.matchedTitle,
                                                  matchedYear: match.matchedYear, userLocked: false, decidedAt: clock())
                guard let saved = try? store.saveUnitDecision(decision, persistHistory: recordsHistory, ifGeneration: generation) else { continue }
                written.append(saved)
                // The poster comes from the entry's own id, never from a name search; a failed fetch keeps the decision.
                if let posterPath = match.posterPath, let posterURL = TMDBDetailImage(kind: .poster, path: posterPath)?.url {
                    let facts = PosterContentFacts(media: .tv, genreIDs: match.genreIDs)
                    let candidate = ArtworkSearchCandidate(service: .tmdb, providerID: match.providerID, title: match.matchedTitle,
                                                           year: match.matchedYear, kind: .series, posterURL: posterURL, contentFacts: facts)
                    _ = await storeUnitPoster(candidate, key: scope.unitKey, generation: generation)
                }
            case .revertUnlockedSplit:
                guard let snapshot = existingDecisionsBySeason[season], !snapshot.userLocked else { continue }
                if (try? store.removeUnlockedUnitDecisionIfUnchanged(
                    anchorKey: anchorKey, season: season, expectedDecidedAt: snapshot.decidedAt)) == true {
                    reverted.append(scope)
                }
            case .keepExisting, .unchanged:
                break
            }
        }
        if output.incomplete {
            return .incomplete(splits: written, reverted: reverted)
        }
        return .ran(splits: written, reverted: reverted)
    }

    private static func year(ofDate date: String?) -> Int? {
        guard let date, date.count >= 4, let year = Int(date.prefix(4)), year > 0 else { return nil }
        return year
    }

    /// The pass or a poster fetch of the unit may still write: same history switch, same clear generation, online on.
    private func passIsCurrent(generation: Int, revision: Int) -> Bool {
        recordsHistory && producer.onlineEnabled && revision == historyRevision && generation == store.currentGeneration
    }

    /// Fetches the candidate's poster and stores it under `key` as an automatic online row (no lock, no `online_match_cache` row).
    @discardableResult
    private func storeUnitPoster(_ candidate: ArtworkSearchCandidate, key: String, generation: Int) async -> ArtworkRecord? {
        guard recordsHistory, generation == store.currentGeneration, let fetched = try? await fetchChosenPoster(candidate),
              recordsHistory, generation == store.currentGeneration else { return nil }
        return try? store.store(fetched.artwork, key: key, source: .online, provider: candidate.service.rawValue,
                                providerID: candidate.providerID, expiresAt: fetched.poster.expiresAt, sourceStamp: "on",
                                contentFacts: candidate.contentFacts ?? fetched.poster.contentFacts,
                                matchedTitle: candidate.title, matchedYear: candidate.year, ifGeneration: generation)
    }

    /// A `K#sN` tile with a `split` decision: the poster of the decision's own TMDB id (the TV details of that id give
    /// the poster path). No name is searched, nothing is written to `online_match_cache`. Nil when it cannot be fetched.
    private func fetchUnitPosterByID(_ scope: SeriesUnitScope, generation: Int, revision: Int) async -> ArtworkRecord? {
        guard let decision = store.unitDecision(anchorKey: scope.anchorKey, season: scope.season), decision.isSplit,
              decision.provider == ArtworkService.tmdb.rawValue, let id = decision.providerID,
              TMDBClient.validDetailProviderID(id), passIsCurrent(generation: generation, revision: revision),
              let tmdb = producer.providers[ArtworkService.tmdb.rawValue] as? TMDBClient, tmdb.isAvailable else { return nil }
        let language = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let cacheKey = "tv/\(id)/\(language)"
        var details: TMDBTitleDetails?
        if let entry = store.detailCache.read(TMDBTitleDetails.self, key: cacheKey, generation: generation), entry.expiresAt > clock() {
            details = entry.value
        } else {
            let tally = ArtworkRequestTally()
            let allowed: @Sendable () async -> Bool = { [weak self] in await self?.passIsCurrent(generation: generation, revision: revision) ?? false }
            do {
                details = try await ArtworkRequestTally.$current.withValue(tally) {
                    try await tmdb.titleDetails(media: .tv, providerID: id, language: language, isAllowed: allowed)
                }
            } catch {
                statistics.httpRequests += tally.total
                return nil
            }
            statistics.httpRequests += tally.total
            statistics.networkRequests += 1
            if let details, passIsCurrent(generation: generation, revision: revision) {
                let entry = TitleDetailCache.Entry(value: details, expiresAt: clock().addingTimeInterval(TitleDetailCache.lifetime))
                if let data = try? JSONEncoder().encode(entry), tmdb.detailCacheDataIsSafe(data) {
                    store.detailCache.write(data, key: cacheKey, extension: "json", generation: generation)
                }
            }
        }
        guard let posterURL = details?.poster?.url else { return nil }
        let candidate = ArtworkSearchCandidate(service: .tmdb, providerID: id, title: decision.matchedTitle ?? details?.title ?? "",
                                               year: decision.matchedYear ?? Self.year(ofDate: details?.releaseDate),
                                               kind: .series, posterURL: posterURL,
                                               contentFacts: PosterContentFacts(media: .tv, genreIDs: details?.genres.map(\.id) ?? []))
        return await storeUnitPoster(candidate, key: scope.unitKey, generation: generation)
    }

    private static func uniqueWritableKeys(_ keys: [String]) -> [String] {
        var seen = Set<String>()
        return keys.filter { !$0.isEmpty && !HomeModelBuilder.isNetworkKey($0) && seen.insert($0).inserted }
    }

    // MARK: Pipeline

    private func acquireSlot() async {
        if activeRuns < maximumConcurrentRuns { activeRuns += 1; return }
        await withCheckedContinuation { waiting.append($0) }   // the slot is handed over by releaseSlot
    }

    private func releaseSlot() {
        if waiting.isEmpty { activeRuns -= 1 } else { waiting.removeFirst().resume() }
    }

    private func run(_ title: PreparedTitle, force: Bool, generation: Int, frameToken: Int, historyRevision revision: Int,
                     onlineAllowed: Bool, allowFrameSampling: Bool, retryFrames: Bool) async -> ArtworkOutcome {
        await acquireSlot()
        defer { releaseSlot() }
        guard !Task.isCancelled, recordsHistory, revision == historyRevision,
              generation == store.currentGeneration, frameToken == store.frameWorkToken else {
            return outcome(title, record: nil, url: nil, reused: false, report: PosterProductionReport())
        }
        statistics.runs += 1
        let key = title.key
        let existing = store.record(forKey: key)

        // Web history entries may reuse a previously cached picture, but opening their detail page
        // must not identify them, generate a title-only poster, or persist a miss.
        if HomeModelBuilder.isNetworkKey(key) {
            let url = store.lookup(key: key).readyURL
            return outcome(title, record: existing, url: url, reused: url != nil, report: PosterProductionReport())
        }
        // 1. A picture the user chose, or a match the user chose, is never replaced by automatic work.
        if let existing, existing.userLocked {
            let url = store.lookup(key: key).readyURL
            return outcome(title, record: existing, url: url, reused: true, report: PosterProductionReport())
        }

        var current: ArtworkRecord?
        var skipOnline = false
        // A `K#sN` key is derived from its decision. Its picture comes from the decision's own id (or a frame, or is
        // generated); it is never searched by name: the files' title is the anchor's, and a name search would show the
        // anchor's own poster. No `online_match_cache` row and no `K` row are written for it.
        let isUnitKey = SeriesUnitScope.parse(key) != nil
        let isNetworkKey = HomeModelBuilder.isNetworkKey(key)
        if isNetworkKey { skipOnline = true }
        let lookedUp = store.lookup(key: key)
        switch lookedUp {
        case .ready(let record, _): current = record
        case .knownMiss: skipOnline = !force // Explicit retries bypass negative caching, never user locks.
        case .expired, .missing: break
        }
        if let scope = SeriesUnitScope.parse(key) {
            if case .ready(let record, let url) = lookedUp, record.source != .generated, record.source != .miss {
                statistics.reused += 1
                store.markUsed(keys: [key])
                return outcome(title, record: record, url: url, reused: true, report: PosterProductionReport())
            }
            if onlineAllowed, let fetched = await fetchUnitPosterByID(scope, generation: generation, revision: revision) {
                statistics.stored += 1
                return outcome(title, record: fetched, url: store.fileURL(for: fetched), reused: false, report: PosterProductionReport())
            }
            skipOnline = true
            guard !Task.isCancelled, recordsHistory, revision == historyRevision, generation == store.currentGeneration,
                  frameToken == store.frameWorkToken else {
                return outcome(title, record: nil, url: nil, reused: false, report: PosterProductionReport())
            }
        }
        let cacheKind = title.isSeries ? "series" : "film"
        let altCacheKind = title.isSeries ? "film" : "series"
        let representative = title.representative.parsed
        let enrichedComposite = (isUnitKey || isNetworkKey) ? nil : CompositeTitleContext.enriched(for: representative, store: store)
        let cachedOnlineMatch: OnlineMatchCacheRecord? = (!force && onlineAllowed && !skipOnline && !isNetworkKey && producer.canAskOnline && existing?.isPendingRescope != true)
            ? (store.onlineMatch(forKey: key, kind: cacheKind)
                ?? (enrichedComposite != nil ? store.onlineMatch(forKey: key, kind: altCacheKind) : nil))
            : nil
        let store = self.store, drives = self.drives, tools = producer.tools, sampler = remoteFrameSampler
        let clock = self.clock
        let tmdbClient = producer.providers[ArtworkService.tmdb.rawValue] as? TMDBClient
        let bangumiClient = producer.providers[ArtworkService.bangumi.rawValue] as? BangumiClient
        let resolveCompositeUnit: (@Sendable () async -> ArtworkProducer.CompositeUnitOnlineResult)?
        if let composite = enrichedComposite, (tmdbClient != nil || bangumiClient != nil) {
            let folderURL = title.representative.item.url.deletingLastPathComponent()
            let displayTitle = title.displayTitle
            let isSeries = title.isSeries
            resolveCompositeUnit = {
                await Self.resolveHomeCompositeUnit(
                    composite: composite,
                    titleKey: key,
                    displayTitle: displayTitle,
                    folderURL: folderURL,
                    isSeries: isSeries,
                    cacheKind: cacheKind,
                    store: store,
                    tmdbClient: tmdbClient,
                    bangumiClient: bangumiClient,
                    generation: generation,
                    clock: clock
                )
            }
        } else {
            resolveCompositeUnit = nil
        }
        let canResolveComposite = resolveCompositeUnit != nil
        let result = await producer.produce(title, existing: current, force: force, skipOnline: skipOnline || !onlineAllowed,
                                            now: clock(), allowFrameSampling: allowFrameSampling, retryFrames: retryFrames,
                                            cachedOnlineMatch: cachedOnlineMatch,
                                            enrichedComposite: enrichedComposite,
                                            resolveCompositeUnit: resolveCompositeUnit,
                                            remoteFrame: { url in
            guard let driveID = drives.driveID(of: url), await self.readsFrames(fromDrive: driveID) else { return nil }
            return await store.sampleRemote(url, generation: generation, frameToken: frameToken) {
                var source = MediaSource(url: url, kind: .url)
                source.driveID = driveID
                return await sampler(source, drives, tools)
            }
        }, playbackFrame: {
            for identified in title.items {
                guard let stable = MediaPersistence.source(forURL: identified.item.url, drives: drives)?.url else { continue }
                if let frame = store.playbackFrame(for: stable, generation: generation, frameToken: frameToken) { return frame }
            }
            return nil
        })
        statistics.networkRequests += result.report.networkRequests
        statistics.httpRequests += result.report.httpRequests

        guard !Task.isCancelled, recordsHistory, revision == historyRevision,
              generation == store.currentGeneration, frameToken == store.frameWorkToken else {
            return outcome(title, record: nil, url: nil, reused: false, report: result.report)
        }
        if var kept = result.kept {
            if let stamp = result.retainedStamp {
                kept = store.refreshGeneratedStamp(kept, stamp: stamp, renewedOnlineAttempt: result.renewedOnlineAttempt,
                                                   generation: generation, frameToken: frameToken) ?? kept
            }
            statistics.reused += 1
            store.markUsed(keys: [key])
            return outcome(title, record: kept, url: store.fileURL(for: kept), reused: true, report: result.report)
        }
        guard let production = result.production else {
            return outcome(title, record: nil, url: nil, reused: false, report: result.report)
        }
        do {
            let record = try store.store(production.artwork, key: key, source: production.source, provider: production.provider,
                                         providerID: production.providerID, expiresAt: production.expiresAt, sourceStamp: production.stamp,
                                         contentFacts: production.contentFacts,
                                         matchedTitle: production.matchedTitle, matchedYear: production.matchedYear,
                                         ifGeneration: generation, ifFrameToken: frameToken)
            // D5.2: mirror automatic online matches and genuine misses into shared `online_match_cache`.
            // B1 + S5: never overwrite an unexpired shared cache row (which may carry a series-page `unit_role`),
            // and let `SeriesUnitResolver` own cache writes for composite unit titles.
            if recordsHistory && producer.onlineEnabled && !isUnitKey && !isNetworkKey {
                let now = clock()
                let reusedSharedCache = (cachedOnlineMatch != nil
                    && !cachedOnlineMatch!.isExpired(at: now)
                    && !cachedOnlineMatch!.isMiss
                    && cachedOnlineMatch!.provider == production.provider
                    && cachedOnlineMatch!.providerID == production.providerID)
                if production.source == .online && !production.provider.isEmpty && !production.providerID.isEmpty {
                    if !reusedSharedCache && !canResolveComposite {
                        let cached = OnlineMatchCacheRecord(
                            titleKey: key,
                            kind: cacheKind,
                            provider: production.provider,
                            providerID: production.providerID,
                            matchedTitle: production.matchedTitle ?? title.displayTitle,
                            matchedYear: production.matchedYear ?? title.representative.parsed.year,
                            contentFacts: production.contentFacts,
                            posterPath: production.posterPath,
                            backdropPath: production.backdropPath,
                            overview: production.overview,
                            originalLanguage: production.originalLanguage,
                            isMiss: false,
                            fetchedAt: now,
                            expiresAt: now.addingTimeInterval(TitleDetailCache.lifetime)
                        )
                        try? store.saveOnlineMatch(cached, ifGeneration: generation)
                    }
                } else if result.report.onlineState == "miss" && cachedOnlineMatch == nil && !canResolveComposite {
                    try? store.saveOnlineMatch(.miss(titleKey: key, kind: cacheKind, now: now), ifGeneration: generation)
                }
            }
            statistics.stored += 1
            storedSinceTrim += 1
            if storedSinceTrim >= 25 { storedSinceTrim = 0; store.trimCache() }
            return outcome(title, record: record, url: store.fileURL(for: record), reused: false, report: result.report)
        } catch ArtworkStoreError.cleared {
            // The history was cleared while this ran: nothing is stored, nothing is shown.
            return outcome(title, record: nil, url: nil, reused: false, report: result.report)
        } catch {
            // Locked by the user in the meantime, or the file could not be written: show what is stored.
            let record = store.record(forKey: key).flatMap { $0.isPendingRescope ? nil : $0 }
            return outcome(title, record: record, url: record.flatMap { store.fileURL(for: $0) }, reused: record != nil, report: result.report)
        }
    }

    private func outcome(_ title: PreparedTitle, record: ArtworkRecord?, url: URL?, reused: Bool, report: PosterProductionReport) -> ArtworkOutcome {
        ArtworkOutcome(key: title.key, source: record?.source ?? .miss, record: record, fileURL: url, reusedExisting: reused,
                       displayTitle: title.displayTitle, parsed: title.representative.parsed, report: report)
    }

    /// Writes what was identified for each media row that has an id.
    private func remember(_ title: PreparedTitle, generation: Int) {
        guard !HomeModelBuilder.isNetworkKey(title.key) else { return }
        // A unit key (`K#sN`) is derived; what is written onto a file is always the anchor's key.
        let writeKey = SeriesUnitScope.anchorKey(of: title.key)
        let overrideLocked = store.record(forKey: title.key)?.userLocked == true
        for identified in title.items {
            guard let mediaID = identified.item.mediaID else { continue }
            var record = MediaIdentityRecord(mediaID: mediaID, parsed: identified.parsed, source: identified.usedNFO ? .nfo : .name,
                                             identifiedAt: clock(), fileSize: identified.fileSize, fileModified: identified.fileModified)
            let nameKey = identified.nameParsed.titleKey
            if overrideLocked || !identified.hasNameTitle || nameKey.isEmpty
                || HomeModelBuilder.isLegitimateSeriesKeyAlias(storedKey: writeKey, parsed: identified.nameParsed) {
                record.seriesKey = writeKey
            } else {
                record.seriesKey = nameKey
            }
            guard !HomeModelBuilder.isNetworkKey(record.seriesKey) else { continue }
            try? store.saveIdentity(record, ifGeneration: generation)
        }
    }

    private nonisolated static func resolveHomeCompositeUnit(
        composite: CompositeTitleContext,
        titleKey: String,
        displayTitle: String,
        folderURL: URL,
        isSeries: Bool,
        cacheKind: String,
        store: ArtworkStore,
        tmdbClient: TMDBClient?,
        bangumiClient: BangumiClient?,
        generation: Int,
        clock: @escaping @Sendable () -> Date
    ) async -> ArtworkProducer.CompositeUnitOnlineResult {
        let folderAnchor = composite.anchorTitles.first ?? ""
        let storedAnchor = store.storedAnchorMatch(enclosingTitle: folderAnchor, enclosingYear: composite.anchorYear)
        let lang = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        var cachedAnchorDetails: TMDBTitleDetails?
        if storedAnchor?.provider == ArtworkService.tmdb.rawValue,
           let anchorID = storedAnchor?.providerID, TMDBClient.validDetailProviderID(anchorID) {
            let media: TMDBMediaType = storedAnchor?.contentFacts?.media ?? .tv
            let detailKey = "\(media.rawValue)/\(anchorID)/\(lang)"
            if let entry = store.detailCache.read(TMDBTitleDetails.self, key: detailKey, generation: generation),
               entry.expiresAt > clock() {
                cachedAnchorDetails = entry.value
            }
        }
        let detailGenreIDs = cachedAnchorDetails?.genres.map(\.id) ?? []
        let anchorGenreIDs = detailGenreIDs.isEmpty ? (storedAnchor?.contentFacts?.genreIDs ?? []) : detailGenreIDs
        let anchor = SeriesUnitResolver.AnchorContext(
            seriesKey: MediaTitleParser.titleKey(title: folderAnchor, year: composite.anchorYear),
            folderTitle: folderAnchor,
            folderYear: composite.anchorYear,
            tmdbTitle: cachedAnchorDetails?.title ?? storedAnchor?.title,
            tmdbOriginalTitle: cachedAnchorDetails?.originalTitle ?? storedAnchor?.originalTitle,
            tmdbYear: TitleDetailFormat.year(of: cachedAnchorDetails?.releaseDate) ?? storedAnchor?.year,
            tmdbSeasons: cachedAnchorDetails?.seasons ?? [],
            anchorMedia: storedAnchor?.contentFacts?.media ?? .tv,
            provider: storedAnchor?.provider,
            tmdbID: storedAnchor?.provider == ArtworkService.tmdb.rawValue ? storedAnchor?.providerID : nil,
            bangumiSubjectID: storedAnchor?.provider == ArtworkService.bangumi.rawValue ? storedAnchor?.providerID : nil,
            genreIDs: anchorGenreIDs,
            collectionID: cachedAnchorDetails?.collectionID
        )
        let identity = MediaTitleParser.unitCompositeIdentity(
            enclosingTitle: folderAnchor,
            enclosingYear: composite.anchorYear,
            subfolderName: composite.unitTitle
        )
        let unit = TitleDetailDiscoveredUnit(
            key: identity?.unitTitle ?? composite.unitTitle,
            folderName: identity?.unitTitle ?? composite.unitTitle,
            folderURL: folderURL,
            isWeakUnit: identity?.isWeakUnit ?? (MediaTitleParser.weakUnitFolderLabel(composite.unitTitle) != nil),
            compositeTitle: identity?.compositeTitle ?? displayTitle,
            compositeKey: titleKey,
            anchorTitle: folderAnchor,
            anchorYear: composite.anchorYear,
            roleWord: identity?.roleWord ?? UnitRoleWord.classify(composite.unitTitle),
            files: [],
            classification: isSeries ? .episodeLike : .filmLike
        )
        let fetchers = UnitResolverFetchers.live(
            tmdb: tmdbClient,
            bangumi: bangumiClient,
            store: store,
            language: lang,
            generation: generation,
            persistHistory: true,
            preserveUnitRoleIfUnchangedProvider: true,
            isAllowed: { store.currentGeneration == generation },
            now: clock
        )
        let result = await SeriesUnitResolver.resolveSingleUnit(
            unit: unit,
            anchor: anchor,
            fetchers: fetchers,
            classificationKnown: false
        )
        let now = clock()
        switch result.resolution {
        case .relatedTV(let prov, let id, let matchedTitle, let year, let poster, let backdrop, let overview, _):
            return .matched(OnlineMatchCacheRecord(
                titleKey: titleKey, kind: cacheKind, provider: prov, providerID: id,
                matchedTitle: matchedTitle, matchedYear: year,
                contentFacts: PosterContentFacts(media: .tv, genreIDs: anchor.genreIDs),
                posterPath: poster, backdropPath: backdrop, overview: overview,
                unitRole: nil, isMiss: false, fetchedAt: now,
                expiresAt: now.addingTimeInterval(SeriesUnitResolver.positiveCacheTTL)
            ))
        case .filmMovie(let prov, let id, let matchedTitle, let year, let poster, let backdrop, let overview, _):
            return .matched(OnlineMatchCacheRecord(
                titleKey: titleKey, kind: cacheKind, provider: prov, providerID: id,
                matchedTitle: matchedTitle, matchedYear: year,
                contentFacts: PosterContentFacts(media: .movie, genreIDs: anchor.genreIDs),
                posterPath: poster, backdropPath: backdrop, overview: overview,
                unitRole: nil, isMiss: false, fetchedAt: now,
                expiresAt: now.addingTimeInterval(SeriesUnitResolver.positiveCacheTTL)
            ))
        case .filmTV(let prov, let id, let matchedTitle, let year, let poster, let backdrop, let overview, _):
            return .matched(OnlineMatchCacheRecord(
                titleKey: titleKey, kind: cacheKind, provider: prov, providerID: id,
                matchedTitle: matchedTitle, matchedYear: year,
                contentFacts: PosterContentFacts(media: .tv, genreIDs: anchor.genreIDs),
                posterPath: poster, backdropPath: backdrop, overview: overview,
                unitRole: nil, isMiss: false, fetchedAt: now,
                expiresAt: now.addingTimeInterval(SeriesUnitResolver.positiveCacheTTL)
            ))
        case .anchorSeason:
            return .anchorSeason
        case .anchorSpecial, .excludedStandalone, .unmatched:
            return .miss
        }
    }
}

private extension ArtworkLookup {
    var readyURL: URL? { if case .ready(_, let url) = self { return url }; return nil }
}
