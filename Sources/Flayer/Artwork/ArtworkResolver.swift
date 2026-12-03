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
    private let maximumConcurrentRuns: Int
    private var activeRuns = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// `maximumConcurrentRuns` bounds how many pipelines (ffmpeg, frame sampling, drawing) run at once, so a wall
    /// of many tiles does not start one process chain per tile.
    public init(store: ArtworkStore, producer: ArtworkProducer = ArtworkProducer(), maximumConcurrentRuns: Int = 3,
                drives: any RemoteDriveResolving = RemoteDriveRegistry.live,
                remoteFrameSampler: @escaping @Sendable (MediaSource, any RemoteDriveResolving, EmbeddedCoverTools) async -> PosterFrameOutcome = {
                    await PosterFrameSampler.chooseRemote(from: $0, drives: $1, tools: $2)
                },
                clock: @escaping @Sendable () -> Date = { Date() }) {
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
        guard recordsHistory else { throw ArtworkChoiceError.historyOff }
        guard !key.isEmpty, producer.onlineEnabled, let searcher = producer.providers[candidate.service.rawValue] as? any ArtworkCandidateSearching,
              searcher.isAvailable else { throw ArtworkChoiceError.matchingOff }
        let generation = store.currentGeneration
        let tally = ArtworkRequestTally()
        let fetched: ProviderPoster?
        do { fetched = try await ArtworkRequestTally.$current.withValue(tally) { try await searcher.poster(for: candidate) } } catch is CancellationError { throw CancellationError() } catch { throw ArtworkChoiceError.noPicture }
        statistics.httpRequests += tally.total
        guard let fetched else { throw ArtworkChoiceError.noPicture }
        guard let artwork = await Task.detached(priority: .utility, operation: { try? ArtworkImageNormalizer.normalize(fetched.data) }).value else { throw ArtworkChoiceError.unusablePicture }
        do {
            if store.record(forKey: key)?.source == .user { try store.revertUserChoice(key: key) }
            try store.lockMatch(key: key, provider: candidate.service.rawValue, providerID: candidate.providerID,
                                contentFacts: candidate.contentFacts, matchedTitle: candidate.title, matchedYear: candidate.year)
            return try store.store(artwork, key: key, source: .online, provider: candidate.service.rawValue, providerID: candidate.providerID,
                                   expiresAt: fetched.expiresAt, sourceStamp: "on",
                                   contentFacts: fetched.contentFacts ?? candidate.contentFacts,
                                   matchedTitle: fetched.title ?? candidate.title,
                                   matchedYear: fetched.year ?? candidate.year,
                                   ifGeneration: generation)
        } catch { throw ArtworkChoiceError.storeFailed }
    }

    /// Ensures every media row of a manually matched/linked title has a `media_identity` row pointing at `key`,
    /// so `HomeLibraryReader`'s `LEFT JOIN artwork` finds the locked match even if `resolve` had not yet run.
    public func ensureIdentities(for items: [ArtworkItem], key: String) async {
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
        let artwork = try await Task.detached(priority: .utility) { try ArtworkImageNormalizer.normalize(fileAt: fileURL) }.value
        return try store.setUserImage(artwork, key: key)
    }

    /// Back to the automatic poster: the user's image or chosen match and the lock are removed; the next resolve follows the
    /// source order again.
    public func restoreAutomatic(forKey key: String) throws {
        try store.revertUserChoice(key: key)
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

        // 1. A picture the user chose, or a match the user chose, is never replaced by automatic work.
        if let existing, existing.userLocked {
            let url = store.lookup(key: key).readyURL
            return outcome(title, record: existing, url: url, reused: true, report: PosterProductionReport())
        }

        var current: ArtworkRecord?
        var skipOnline = false
        switch store.lookup(key: key) {
        case .ready(let record, _): current = record
        case .knownMiss: skipOnline = true
        case .expired, .missing: break
        }
        let cacheKind = title.isSeries ? "series" : "film"
        let altCacheKind = title.isSeries ? "film" : "series"
        let representative = title.representative.parsed
        let enrichedComposite = CompositeTitleContext.enriched(for: representative, store: store)
        let cachedOnlineMatch: OnlineMatchCacheRecord? = (!force && onlineAllowed && !skipOnline && producer.canAskOnline)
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
            if recordsHistory && producer.onlineEnabled {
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
            let record = store.record(forKey: key)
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
        let overrideLocked = store.record(forKey: title.key)?.userLocked == true
        for identified in title.items {
            guard let mediaID = identified.item.mediaID else { continue }
            var record = MediaIdentityRecord(mediaID: mediaID, parsed: identified.parsed, source: identified.usedNFO ? .nfo : .name,
                                             identifiedAt: clock(), fileSize: identified.fileSize, fileModified: identified.fileModified)
            let nameKey = identified.nameParsed.titleKey
            if overrideLocked || !identified.hasNameTitle || nameKey.isEmpty
                || HomeModelBuilder.isLegitimateSeriesKeyAlias(storedKey: title.key, parsed: identified.nameParsed) {
                record.seriesKey = title.key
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
