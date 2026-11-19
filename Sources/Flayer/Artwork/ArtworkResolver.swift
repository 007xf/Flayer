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
    private var inFlight: [String: Task<ArtworkOutcome, Never>] = [:]
    private var storedSinceTrim = 0
    private var recordsHistory = true
    private let maximumConcurrentRuns: Int
    private var activeRuns = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// `maximumConcurrentRuns` bounds how many pipelines (ffmpeg, frame sampling, drawing) run at once, so a wall
    /// of many tiles does not start one process chain per tile.
    public init(store: ArtworkStore, producer: ArtworkProducer = ArtworkProducer(), maximumConcurrentRuns: Int = 3,
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.producer = producer
        self.maximumConcurrentRuns = max(1, maximumConcurrentRuns)
        self.clock = clock
    }

    /// Follows 记录播放历史. With it off nothing new is identified, written or fetched: a title only gets the
    /// picture that is already stored for it, if any.
    public func setRecordsHistory(_ enabled: Bool) { recordsHistory = enabled }

    /// The privacy switch ("online poster matching"). With no provider installed this changes nothing. Installing
    /// `OnlineArtworkService.providers()` and following the preference is all the wiring the online stage needs.
    public func setOnlineEnabled(_ enabled: Bool) { producer.onlineEnabled = enabled }
    public func setProviders(_ providers: [any ArtworkProvider]) {
        let enabled = producer.onlineEnabled
        producer = ArtworkProducer(probe: producer.probe, tools: producer.tools, providers: providers, onlineEnabled: enabled, sampleFrames: producer.sampleFrames)
    }

    /// One media item: identify it (name, folders, NFO), remember what was identified for its row, resolve the
    /// poster of its title. `force` asks for a fresh decision (not for replacing a poster the user chose).
    /// `onlineAllowed: false` leaves the online step out of this run (a generated poster is made at once and is looked at
    /// again online by a later run), so a wall can show a poster without waiting for the network.
    public func resolve(_ item: ArtworkItem, force: Bool = false, onlineAllowed: Bool = true) async -> ArtworkOutcome {
        await resolve(items: [item], seriesKey: nil, force: force, onlineAllowed: onlineAllowed)
    }

    /// A series (or any title) by key, from the files that belong to it, most relevant first. The files are used
    /// in that order for side-car artwork, embedded covers and the frame.
    public func resolve(seriesKey: String, items: [ArtworkItem], force: Bool = false, onlineAllowed: Bool = true) async -> ArtworkOutcome {
        await resolve(items: items, seriesKey: seriesKey, force: force, onlineAllowed: onlineAllowed)
    }

    private func resolve(items: [ArtworkItem], seriesKey: String?, force: Bool, onlineAllowed: Bool) async -> ArtworkOutcome {
        // Read before any work starts: a clear of the history in the meantime makes every write of this run refuse.
        let generation = store.currentGeneration
        guard let title = await ArtworkIdentifier.prepare(items: items, key: seriesKey) else {
            return ArtworkOutcome(key: seriesKey ?? "", source: .miss, record: nil, fileURL: nil, reusedExisting: false, displayTitle: "",
                                  parsed: ParsedMediaTitle(), report: PosterProductionReport())
        }
        guard recordsHistory else {
            let url = store.lookup(key: title.key).readyURL
            let record = url == nil ? nil : store.record(forKey: title.key)
            return outcome(title, record: record, url: url, reused: record != nil, report: PosterProductionReport())
        }
        remember(title, generation: generation)
        let flight = title.key + "#g\(generation)" + (force ? "#force" : "") + (onlineAllowed ? "" : "#offline")
        if let running = inFlight[flight] {
            statistics.coalesced += 1
            return await running.value
        }
        let task = Task { await self.run(title, force: force, generation: generation, onlineAllowed: onlineAllowed) }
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
            try store.lockMatch(key: key, provider: candidate.service.rawValue, providerID: candidate.providerID)
            return try store.store(artwork, key: key, source: .online, provider: candidate.service.rawValue, providerID: candidate.providerID,
                                   expiresAt: fetched.expiresAt, sourceStamp: "on", contentFacts: fetched.contentFacts, ifGeneration: generation)
        } catch { throw ArtworkChoiceError.storeFailed }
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

    private func run(_ title: PreparedTitle, force: Bool, generation: Int, onlineAllowed: Bool) async -> ArtworkOutcome {
        await acquireSlot()
        defer { releaseSlot() }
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
        let result = await producer.produce(title, existing: current, force: force, skipOnline: skipOnline || !onlineAllowed, now: clock())
        statistics.networkRequests += result.report.networkRequests
        statistics.httpRequests += result.report.httpRequests

        if let kept = result.kept {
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
                                         contentFacts: production.contentFacts, ifGeneration: generation)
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
        for identified in title.items {
            guard let mediaID = identified.item.mediaID else { continue }
            var record = MediaIdentityRecord(mediaID: mediaID, parsed: identified.parsed, source: identified.usedNFO ? .nfo : .name,
                                             identifiedAt: clock(), fileSize: identified.fileSize, fileModified: identified.fileModified)
            record.seriesKey = title.key
            try? store.saveIdentity(record, ifGeneration: generation)
        }
    }
}

private extension ArtworkLookup {
    var readyURL: URL? { if case .ready(_, let url) = self { return url }; return nil }
}
