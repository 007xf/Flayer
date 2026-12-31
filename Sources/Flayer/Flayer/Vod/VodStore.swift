import Foundation
import Observation

/// Live test status of one configured VOD source in the source manager.
public enum VodSourceTestState: Equatable, Sendable {
    case idle
    case testing
    case finished(VodSourceTestResult)
}

/// Watch summary of a VOD title read from `MediaLibrary` for poster badges and episode buttons.
public struct VodTitleWatchSummary: Equatable, Sendable {
    /// 1-based episode numbers marked watched.
    public var watchedEpisodes: Set<Int>
    /// 0...1 watch progress by 1-based episode number (0 for a film).
    public var progressByEpisode: [Int: Double]
    /// Most recently played resumable episode number (nil if nothing is in progress; 0 for a film).
    public var resumeEpisode: Int?
    /// Saved resume position in seconds for `resumeEpisode`, when resumable.
    public var resumePosition: Double?
    /// 0...1 progress of the title's resume item (for poster card progress bars).
    public var cardProgress: Double?
    /// True when the film (or latest episode) was finished and there is no in-progress resume point.
    public var isFinished: Bool

    public static let empty = VodTitleWatchSummary(
        watchedEpisodes: [],
        progressByEpisode: [:],
        resumeEpisode: nil,
        resumePosition: nil,
        cardProgress: nil,
        isFinished: false
    )
}

/// The source a remembered item (a row of the side table) came from, as the detail layer says it when that source can no longer serve it.
public struct VodRememberedOrigin: Equatable, Sendable {
    public var sourceID: UUID
    /// The name the source had when it was last seen in this session; a generic name when it never was.
    public var sourceName: String

    public init(sourceID: UUID, sourceName: String) {
        self.sourceID = sourceID
        self.sourceName = sourceName
    }
}

/// View-facing façade for the VOD section, owned by `FlayerSession`.
///
/// Views bind to the observable properties here and call the intent methods; all networking,
/// merging, probing, persistence gating, and `RemoteDriveRegistry` registration stay encapsulated.
@MainActor
@Observable
public final class VodStore {
    public enum SearchPhase: Equatable, Sendable {
        case idle
        case searching
        case loaded
    }

    /// Snapshot of currently configured sources (safe for off-main reads by `VodDriveProvider`).
    private final class SourcesBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: [VodSource] = []

        func set(_ sources: [VodSource]) {
            lock.lock(); current = sources; lock.unlock()
        }

        func get() -> [VodSource] {
            lock.lock(); defer { lock.unlock() }; return current
        }
    }

    // MARK: Observable state

    /// Current text in the search field.
    public var query: String = ""
    /// Last query submitted via `search(_:)`.
    public private(set) var lastSubmittedQuery: String = ""
    /// Current search lifecycle phase.
    public private(set) var searchPhase: SearchPhase = .idle
    /// Merged search result cards in configured source order.
    public private(set) var results: [VodTitle] = []
    /// Non-fatal per-source failures from the latest search.
    public private(set) var searchFailures: [VodSourceFailure] = []
    /// Number of enabled sources queried in the latest search.
    public private(set) var queriedSourceCount: Int = 0
    /// Replies in this batch (first page, next page or retry). Empty responses and failures count.
    public private(set) var answeredSourceCount: Int = 0
    /// Outstanding sources in the running batch, zero after completion or cancellation.
    public private(set) var searchingSourceCount: Int = 0
    /// Latest loaded page number (1-based).
    public private(set) var currentPage: Int = 1
    /// True when at least one source reported another page (`page < pageCount`).
    public private(set) var hasMoreResults: Bool = false
    /// True while `loadMore()` is fetching the next page.
    public private(set) var isLoadingMore: Bool = false

    /// Currently opened detail title, if any.
    public private(set) var selectedTitle: VodTitle?
    /// True while `ac=detail` is filling missing play lists for `selectedTitle`.
    public private(set) var isLoadingDetail: Bool = false
    /// Per-source failures encountered while loading detail for `selectedTitle`.
    public private(set) var detailFailures: [VodSourceFailure] = []
    /// True while searching other enabled sources for additional lines on `selectedTitle`.
    public private(set) var isFindingMoreSources: Bool = false
    /// True while lines of `selectedTitle` are being probed.
    public private(set) var isProbingLines: Bool = false
    /// True while switching line and reopening active playback.
    public private(set) var isSwitchingLine: Bool = false
    /// The title last handed to playback through `playbackSource`, kept while it plays so that the player's line menu can list its lines
    /// after the detail layer has been left. It follows the same clean-up as `selectedTitle` (a removed or disabled source drops its offers).
    public private(set) var playingTitle: VodTitle?
    /// Set when the detail layer was opened from a remembered item (`openRemembered`): the source the item came from. The layer tells the
    /// user when that source can no longer serve the title.
    public private(set) var rememberedOrigin: VodRememberedOrigin?

    /// Latest probe results keyed by `titleKey`, then `VodLineSelection`.
    public private(set) var probeResultsByTitleKey: [String: [VodLineSelection: VodLineProbeResult]] = [:]
    /// Hand-picked line per `titleKey` (`nil` = automatic selection).
    public private(set) var manualSelections: [String: VodLineSelection] = [:]
    /// Latest connectivity test state per source id.
    public private(set) var sourceTestStates: [UUID: VodSourceTestState] = [:]

    @ObservationIgnored var supplyTask: Task<Void, Never>?
    @ObservationIgnored var supplyEpoch: UInt64 = 0
    @ObservationIgnored var refreshingFeedIDs = Set<UUID>()
    @ObservationIgnored var playbackHealthEpisode: (titleKey: String, number: Int)?
    @ObservationIgnored var playbackFaultSources = Set<UUID>()
    @ObservationIgnored var playbackHasRoute: () -> Bool = VodPlaybackRoute.available
    var testingHealthIDs = Set<UUID>()
    private var draftProbes: [UUID: UUID] = [:]
    /// Additional detail for failed saved-policy tests; never stores a URL or request data.
    public private(set) var sourceTestPolicyErrors: [UUID: VodNetworkPolicyError] = [:]
    public var probingSourceIDs: Set<UUID> {
        guard isEnabled else { return [] }
        var ids = Set(sourceTestStates.compactMap { $0.value == .testing ? $0.key : nil })
        if supplyOptions.healthEnabled { ids.formUnion(testingHealthIDs) }
        if preferencesProvider().value.allowsVod(.networkPolicy) { ids.formUnion(draftProbes.values) }
        return ids.intersection(sources.map(\.id))
    }
    @ObservationIgnored var supplyRequests: [UUID: @Sendable () -> Void] = [:]
    @ObservationIgnored var automaticMaintenance = true
    @ObservationIgnored var supplyMaintenanceRunning = false
    @ObservationIgnored var supplyTaxonomy: [UUID:(URL,Set<Int>)] = [:]

    /// Value snapshot; category IDs are only meaningful for their original source and endpoint.
    var supplyCatalogSnapshot: VodCatalog {
        var value = catalog
        value.hiddenCategoriesBySource = supplyOptions.hideAdult ? supplyTaxonomy : [:]
        return value
    }

    // MARK: Dependencies

    @ObservationIgnored let preferencesProvider: @MainActor () -> FlayerPreferencesStore
    @ObservationIgnored private let library: MediaLibrary
    @ObservationIgnored public let itemStore: VodItemStore
    @ObservationIgnored let client: VodCMSClient
    @ObservationIgnored private let catalog: VodCatalog
    @ObservationIgnored private let probe: VodProbe
    @ObservationIgnored private var discoveryStorage: VodDiscoveryCenter?
    @ObservationIgnored private var pendingPromotion: VodLinePromotionAttempt?
    /// Proof for a unique numbered entry reached by following, switching lines or advancing.
    @ObservationIgnored private var mappedFollowRoute: (url: URL, line: VodLineSelection, logical: Int)?
    @ObservationIgnored private var discoveryRead: (@MainActor (VodFollowFeature) -> Bool)?
    @ObservationIgnored private var discoveryWrite: (@MainActor (VodFollowFeature, Bool) throws -> Void)?
    @ObservationIgnored private var discoveryTMDBAllowed: (@MainActor () -> Bool)?
    @ObservationIgnored var chartQueue: ArtworkRequestQueue?
    @ObservationIgnored var chartKeyLookup: MetadataKeyLookup
    /// Subscription and chart façade; constructing it does not contact a provider or create an empty database.
    public var discovery: VodDiscoveryCenter {
        if let discoveryStorage { return discoveryStorage }
        let probe = self.probe, defaultQueue = ArtworkRequestQueue()
        let tmdbAllowed = discoveryTMDBAllowed ?? { [weak self] in
            self?.preferencesProvider().value.allowsOnlinePosterMatching == true
        }
        let center = VodDiscoveryCenter(
            file: library.databaseURL.appendingPathExtension("vod-follow.sqlite"),
            master: { [weak self] in self?.isEnabled == true && self?.discoveryStorage != nil },
            lookup: { [weak self] record, quality, allowed in
                guard let self, allowed() else { throw VodFollowError.stale }
                return try await VodFollowCatalog.lookup(
                    record, sources: self.enabledSources, catalog: self.supplyCatalogSnapshot, probe: probe, quality: quality,
                    options: self.supplyOptions, onPage: { [weak self] result, attempted in
                        self?.recordSearchHealth(result, attempted: attempted)
                    }, allowed: allowed)
            }, charts: { [weak self] kind, allowed in
                let (queue, keys) = await MainActor.run { (self?.chartQueue ?? defaultQueue, self?.chartKeyLookup ?? MetadataKeyLookup()) }
                return try await VodBangumiCharts.fetch(kind, queue: queue, keyLookup: keys, permitted: allowed)
            },
            allowsTMDBCharts: tmdbAllowed)
        discoveryStorage = center
        if let discoveryRead, let discoveryWrite { center.installPolicy(read: discoveryRead, write: discoveryWrite) }
        else { center.configurationChanged() }
        return center
    }
    func installDiscoveryTMDBPolicy(_ allowed: @escaping @MainActor () -> Bool) {
        discoveryTMDBAllowed = allowed
        discoveryStorage?.installTMDBChartsPolicy(allowed)
    }
    func clearTMDBChartsIfLoaded() {
        discoveryStorage?.clearTMDBCharts()
    }
    public func installDiscoveryPolicy(
        read: @escaping @MainActor (VodFollowFeature) -> Bool,
        write: @escaping @MainActor (VodFollowFeature, Bool) throws -> Void
    ) {
        discoveryRead = read; discoveryWrite = write
        if let discoveryStorage { discoveryStorage.installPolicy(read: read, write: write) }
        else if isEnabled && VodFollowFeature.appCases.contains(where: read) { _ = discovery }
    }
    public func syncDiscoveryConfiguration() {
        if discoveryStorage == nil, isEnabled, let discoveryRead, VodFollowFeature.appCases.contains(where: discoveryRead) { _ = discovery }
        discoveryStorage?.configurationChanged()
        if !permitsPassiveDiscovery(.subscriptions) || !permitsPassiveDiscovery(.upgrades) {
            pendingPromotion = nil
        }
    }
    /// A normal playback/decision callback is not a request to open the user's subscription database.
    /// Consult the injected permission before even constructing the discovery center (its init reads SQLite).
    func permitsPassiveDiscovery(_ feature: VodFollowFeature) -> Bool {
        guard isEnabled else { return false }
        if let discoveryRead { return discoveryRead(feature) }
        return discoveryStorage?.isOn(feature) == true
    }
    public func subscriptionLine(for title: VodTitle, episode: Int) -> VodLineSelection? {
        guard permitsPassiveDiscovery(.subscriptions),
              permitsPassiveDiscovery(.preferences) || permitsPassiveDiscovery(.upgrades) else { return nil }
        let order = decisions(for: title, episode: episode, honorManual: false).compactMap { $0.eligible ? $0.line : nil }
        return subscriptionRecommendation(for: title, episode: episode, order: order)?.line
    }
    private var playbackFaultSourceIDs: Set<UUID> {
        Set(sourceHealth.compactMap { ($0.value.playback?.count ?? 0) > 0 ? $0.key : nil })
    }
    func subscriptionRecommendation(
        for title: VodTitle, episode: Int,
        order: [VodLineSelection]? = nil,
        playbackFaults: [UUID: Int]? = nil
    ) -> (line: VodLineSelection, isUpgrade: Bool)? {
        guard permitsPassiveDiscovery(.subscriptions),
              permitsPassiveDiscovery(.preferences) || permitsPassiveDiscovery(.upgrades) else { return nil }
        let faultIDs: Set<UUID> = if let playbackFaults {
            Set(playbackFaults.compactMap { $0.value > 0 ? $0.key : nil })
        } else {
            playbackFaultSourceIDs
        }
        return discovery.recommendation(for: title, episode: episode, probes: probeResultsByTitleKey[title.titleKey] ?? [:],
                                        order: order, playbackFaultSourceIDs: faultIDs)
    }
    /// Preparing a source is not playback. Bind this candidate to just one resolution/open attempt.
    func beginLinePromotion(for url: URL) -> VodLinePromotionAttempt? {
        guard let attempt = pendingPromotion, !attempt.claimed, attempt.url == url,
              permitsPassiveDiscovery(.subscriptions), permitsPassiveDiscovery(.upgrades) else {
            pendingPromotion = nil
            return nil
        }
        attempt.claimed = true
        return attempt
    }

    func confirmedLinePromotion(_ attempt: VodLinePromotionAttempt, observedHeight: Int?) -> VodLinePromotion? {
        guard pendingPromotion === attempt, attempt.claimed else { return nil }
        defer { pendingPromotion = nil }
        guard attempt.verified, permitsPassiveDiscovery(.subscriptions), permitsPassiveDiscovery(.upgrades),
              let title = playingTitle, let identity = VodURLCodec.decode(attempt.url),
              identity.titleKey == title.titleKey, identity.episodeNumber == attempt.episode,
              manualSelections[title.titleKey] == nil,
              let row = storedItem(for: attempt.url), row.titleKey == title.titleKey,
              row.sourceID == attempt.selection.sourceID, row.vodID == attempt.selection.vodID,
              row.line == attempt.selection.lineName, row.episode == attempt.episode,
              enabledSources.contains(where: { $0.id == row.sourceID }) else { return nil }
        let order = decisions(for: title, episode: attempt.episode, honorManual: false).compactMap { $0.eligible ? $0.line : nil }
        return discoveryStorage?.confirmedPromotion(
            for: title, episode: attempt.episode, line: attempt.selection,
            probes: probeResultsByTitleKey[title.titleKey] ?? [:], observedHeight: observedHeight,
            order: order, playbackFaultSourceIDs: playbackFaultSourceIDs)
    }

    func allowsLinePromotion(_ signal: VodLinePromotion) -> Bool {
        guard permitsPassiveDiscovery(.subscriptions), permitsPassiveDiscovery(.upgrades),
              let title = playingTitle, title.titleKey == signal.titleKey, manualSelections[title.titleKey] == nil,
              enabledSources.contains(where: { $0.id == signal.sourceID }) else { return false }
        return discoveryStorage?.allowsPromotion(for: title) == true
    }

    /// Only call at confirmed open/EOF. A persisted row or session route must prove the same logical episode.
    public func recordSubscriptionPlayback(for stableURL: URL, finished: Bool, observedHeight: Int? = nil) {
        guard preferencesProvider().value.persistHistory, permitsPassiveDiscovery(.subscriptions),
            let identity = VodURLCodec.decode(stableURL), let row = storedItem(for: stableURL), discovery.isOn(.subscriptions),
            identity.titleKey == row.titleKey, identity.episodeNumber == row.episode
        else { return }
        let active = playingTitle.flatMap { $0.titleKey == row.titleKey ? $0 : nil }
        let title = active ?? VodTitle(id: row.titleKey, titleKey: row.titleKey, title: row.title, year: row.year, offers: [])
        let confirmedLine = active?.offers.first { $0.source.id == row.sourceID && $0.vodID == row.vodID }?
            .lines.first { $0.name == row.line }
        let confirmed = confirmedLine?.episodes.first { $0.hasSourceLabel && $0.label == row.episodeLabel }
            ?? confirmedLine?.episodes.first { $0.number == row.episode }
        let selected = VodLineSelection(sourceID: row.sourceID, vodID: row.vodID, lineName: row.line,
                                        lineIndex: confirmedLine?.index ?? 0)
        let episode: Int
        if row.episode == 0 {
            episode = 1
        } else {
            let season = title.season ?? VodNormalizedTitle.parse(title.title).season
            guard confirmed?.hasSourceLabel != false,
                  let logical = VodFollowCatalog.recordedNumber(row, season: season, in: confirmedLine) else { return }
            if logical != row.episode {
                guard let route = mappedFollowRoute, route.url == stableURL, route.line == selected,
                      route.logical == logical, confirmed?.label == row.episodeLabel else { return }
            }
            episode = logical
        }
        discovery.playback(title: title, episode: episode, selection: selected, height: observedHeight, finished: finished)
    }
    @discardableResult public func searchChartEntry(_ entry: VodChartEntry, from kind: VodChartKind) throws -> Task<Void, Never> {
        search(try discovery.searchTitle(for: entry, from: kind))
    }

    @ObservationIgnored private let sourcesBox = SourcesBox()
    @ObservationIgnored private weak var registeredRegistry: RemoteDriveRegistry?
    @ObservationIgnored private let currentPlaybackURLProvider: @MainActor () -> URL?
    @ObservationIgnored private let currentPlaybackPositionProvider: @MainActor () -> Double?
    @ObservationIgnored private let reopenOutcome: @MainActor (URL) -> Bool?
    @ObservationIgnored private let reopenHandler: @MainActor (URL, Double?) -> Task<Void, Never>

    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var switchLineTask: Task<Void, Never>?
    @ObservationIgnored private var sourceTestTasks: [UUID: Task<VodSourceTestResult?, Never>] = [:]
    @ObservationIgnored private var sourceTestOwners: [UUID:UUID] = [:]
    @ObservationIgnored private var testAllTask: Task<Void, Never>?
    @ObservationIgnored private var failedSearchPage: Int = 1
    @ObservationIgnored private var searchGeneration: UInt64 = 0
    @ObservationIgnored private var detailGeneration: UInt64 = 0
    @ObservationIgnored private var probeGeneration: UInt64 = 0
    @ObservationIgnored private var switchLineGeneration: UInt64 = 0
    @ObservationIgnored private var knownSourceIDs: Set<UUID> = []
    @ObservationIgnored private var knownEnabledSourceIDs: Set<UUID> = []
    @ObservationIgnored private var sessionAutoTitleKeys: Set<String> = []
    /// Names of the sources seen in this session, so that the name of a source that was deleted can still be said.
    @ObservationIgnored private var sourceNamesSeen: [UUID: String] = [:]
    @ObservationIgnored private var rememberedTask: Task<Void, Never>?
    @ObservationIgnored private var findMoreSourcesTask: Task<Void, Never>?
    @ObservationIgnored private var findMoreSourcesGeneration: UInt64 = 0

    init(
        preferences: @escaping @MainActor () -> FlayerPreferencesStore = { .shared },
        library: MediaLibrary,
        itemStore: VodItemStore? = nil,
        client: VodCMSClient = VodCMSClient(),
        catalog: VodCatalog? = nil,
        probe: VodProbe = VodProbe(),
        chartQueue: ArtworkRequestQueue? = nil,
        metadataKeys: MetadataKeyLookup = MetadataKeyLookup(),
        automaticSourceMaintenance: Bool = true,
        currentPlaybackURL: @escaping @MainActor () -> URL? = { nil },
        currentPlaybackPosition: @escaping @MainActor () -> Double? = { nil },
        reopenOutcome: @escaping @MainActor (URL) -> Bool? = { _ in true },
        reopen: @escaping @MainActor (URL, Double?) -> Task<Void, Never> = { _, _ in Task {} }
    ) {
        self.preferencesProvider = preferences
        self.library = library
        let store = itemStore ?? VodItemStore(databaseURL: library.databaseURL)
        self.itemStore = store
        var boundClient = client
        boundClient.sourceEpoch = { await MainActor.run { preferences().vodNetworkRevision } }
        boundClient.sourcePolicy = { source in try await MainActor.run {
            let state = preferences().value
            guard let active = state.vodSources.first(where: { $0.id == source.id }),
                  active.apiEndpointURL == source.apiEndpointURL, active.publicNetworkOnly == source.publicNetworkOnly
            else { throw VodNetworkPolicyError.sourceChanged }
            return try state.networkPolicy(for: source)
        } }
        self.client = boundClient
        self.catalog = catalog ?? VodCatalog(client: boundClient)
        self.probe = probe
        self.chartQueue = chartQueue
        self.chartKeyLookup = metadataKeys
        self.automaticMaintenance = automaticSourceMaintenance
        self.currentPlaybackURLProvider = currentPlaybackURL
        self.currentPlaybackPositionProvider = currentPlaybackPosition
        self.reopenHandler = reopen
        self.reopenOutcome = reopenOutcome
        let initialSources = preferences().value.vodSources
        self.sourcesBox.set(preferences().value.vodEnabled ? initialSources : [])
        self.knownSourceIDs = Set(initialSources.map(\.id))
        self.knownEnabledSourceIDs = Set(initialSources.filter(\.enabled).map(\.id))
        for source in initialSources { self.sourceNamesSeen[source.id] = source.name }
        self.library.registerVodHistoryHooks(
            onClear: { [weak self] in self?.clearSessionState() },
            onRemovePaths: { [weak self] paths in self?.handleRemovedHistoryPaths(paths) }
        )
        scheduleSourceMaintenance()
        installDiscoveryTMDBPolicy { preferences().value.allowsOnlinePosterMatching }
        installDiscoveryPolicy(read: { f in preferences().value.allowsVod(f.appFeature) },
                               write: { f, enabled in try preferences().setVodFeature(f.appFeature, enabled: enabled) })
    }

    deinit {
        supplyTask?.cancel()
        searchTask?.cancel()
        detailTask?.cancel()
        probeTask?.cancel()
        switchLineTask?.cancel()
        rememberedTask?.cancel()
        findMoreSourcesTask?.cancel()
        testAllTask?.cancel()
        for task in sourceTestTasks.values { task.cancel() }
    }

    // MARK: Preferences mirror

    /// Master feature switch (`FlayerPreferences.vodEnabled`).
    public var isEnabled: Bool {
        get { preferencesProvider().value.vodEnabled }
        set {
            guard isEnabled != newValue else { return }
            preferencesProvider().value.vodEnabled = newValue
            configurationChanged()
        }
    }

    /// All configured VOD sources in display/priority order (`FlayerPreferences.vodSources`).
    public var sources: [VodSource] {
        preferencesProvider().value.vodSources
    }

    /// Enabled VOD sources in display/priority order.
    public var enabledSources: [VodSource] {
        sources.filter { $0.enabled && sourceVisible($0) && !sourceCooling($0.id) }
    }

    /// True while any source connectivity test is in flight.
    public var isTestingAnySource: Bool {
        sourceTestStates.values.contains(.testing)
    }

    // MARK: Provider registration & lifecycle

    /// Builds a `VodDriveProvider` bound to this store's item store, live sources, and client.
    public func makeProvider() -> VodDriveProvider {
        sourcesBox.set(isEnabled ? enabledSources : [])
        return VodDriveProvider(
            itemStore: itemStore,
            sources: { [sourcesBox] in sourcesBox.get() },
            client: client
        )
    }

    /// Registers or removes the `"vod"` provider group in `registry` according to `isEnabled`.
    /// Passing a non-live registry lets tests stay isolated from `RemoteDriveRegistry.live`.
    public func register(in registry: RemoteDriveRegistry = .live) {
        registeredRegistry = registry
        sourcesBox.set(isEnabled ? enabledSources : [])
        if isEnabled {
            registry.setProviders([makeProvider()], for: .vod)
        } else {
            registry.setProviders([], for: .vod)
        }
    }

    /// Synchronizes internal state after `vodEnabled` or `vodSources` changed in preferences.
    public func configurationChanged() {
        reconcileSources()
        syncDiscoveryConfiguration()
        if !isEnabled {
            supplyEpoch &+= 1
            supplyTask?.cancel(); supplyTask = nil
            for stop in supplyRequests.values { stop() }
            testAllTask?.cancel()
            for task in sourceTestTasks.values { task.cancel() }
            sourceTestTasks.removeAll()
            sourceTestOwners.removeAll()
            sourceTestStates.removeAll()
            sourceTestPolicyErrors.removeAll()
            draftProbes.removeAll()
            invalidateSupplyResults()
            supplyTaxonomy.removeAll()
            clearSessionState()
        } else {
            scheduleSourceMaintenance()
        }
    }

    /// Clears transient VOD session state (called when playback history is cleared).
    public func clearSessionState() {
        pendingPromotion = nil
        probeGeneration &+= 1
        probeTask?.cancel()
        probeTask = nil
        isProbingLines = false
        switchLineGeneration &+= 1
        switchLineTask?.cancel()
        switchLineTask = nil
        isSwitchingLine = false
        itemStore.clearSessionMap()
        manualSelections.removeAll()
        sessionAutoTitleKeys.removeAll()
        probeResultsByTitleKey.removeAll()
        playingTitle = nil
        mappedFollowRoute = nil
        Task { await probe.invalidateAll() }
        bumpDriveResolutionCache()
    }

    private func handleRemovedHistoryPaths(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        itemStore.clearSessionMap(paths: paths)
        if let route = mappedFollowRoute, paths.contains(route.url.absoluteString) { mappedFollowRoute = nil }
        var affectedKeys = Set<String>()
        for path in paths {
            if let url = URL(string: path), let identity = VodURLCodec.decode(url) {
                affectedKeys.insert(identity.titleKey)
            }
        }
        for key in affectedKeys where itemStore.records(forTitleKey: key).isEmpty {
            manualSelections.removeValue(forKey: key)
            sessionAutoTitleKeys.remove(key)
            probeResultsByTitleKey.removeValue(forKey: key)
        }
        bumpDriveResolutionCache()
    }

    private func bumpDriveResolutionCache() {
        if let registry = registeredRegistry {
            register(in: registry)
        }
    }

    /// Existing menu/drive/search consumers must not republish an old routing or visibility decision.
    func vodPolicyChanged() {
        supplyEpoch &+= 1
        supplyTask?.cancel(); supplyTask = nil
        for stop in supplyRequests.values { stop() }
        testAllTask?.cancel()
        for task in sourceTestTasks.values { task.cancel() }
        sourceTestTasks.removeAll(); sourceTestOwners.removeAll(); sourceTestStates.removeAll()
        sourceTestPolicyErrors.removeAll(); draftProbes.removeAll()
        supplyTaxonomy.removeAll(); invalidateSupplyResults(); reconcileSources(); bumpDriveResolutionCache()
        if isEnabled { scheduleSourceMaintenance() }
    }

    func invalidateSupplyResults() {
        if isEnabled { discoveryStorage?.sourcePolicyChanged() }
        cancelSearch(); closeDetail()
        answeredSourceCount = 0; queriedSourceCount = 0
        results = []; searchFailures = []; hasMoreResults = false; currentPage = 1; searchPhase = .idle
    }

    func publishActiveSourceSnapshot() { sourcesBox.set(isEnabled ? enabledSources : []) }

    func reconcileSources() {
        let current = sources
        sourcesBox.set(isEnabled ? enabledSources : [])
        for source in current { sourceNamesSeen[source.id] = source.name }
        let allIDs = Set(current.map(\.id))
        let enabledIDs = Set(enabledSources.map(\.id))
        let removedIDs = knownSourceIDs.subtracting(allIDs).union(Set(sourceTestStates.keys).subtracting(allIDs))
        let disabledIDs = knownEnabledSourceIDs.subtracting(enabledIDs)
        let inactiveIDs = removedIDs.union(disabledIDs)

        knownSourceIDs = allIDs
        knownEnabledSourceIDs = enabledIDs

        for id in removedIDs {
            supplyTaxonomy.removeValue(forKey:id)
            sourceTestTasks.removeValue(forKey: id)?.cancel()
            sourceTestOwners.removeValue(forKey:id)
            sourceTestStates.removeValue(forKey: id)
            sourceTestPolicyErrors.removeValue(forKey: id)
        }

        guard !inactiveIDs.isEmpty else { return }
        // Discard still-running queries/details before removed offers can be published again.
        cancelSearch()
        if isLoadingDetail { detailGeneration &+= 1; detailTask?.cancel(); isLoadingDetail = false }


        for id in inactiveIDs {
            Task { await probe.invalidate(sourceID: id) }
        }
        probeResultsByTitleKey = probeResultsByTitleKey.compactMapValues { map in
            let filtered = map.filter { !inactiveIDs.contains($0.key.sourceID) }
            return filtered.isEmpty ? nil : filtered
        }
        manualSelections = manualSelections.filter { !inactiveIDs.contains($0.value.sourceID) }
        searchFailures.removeAll { inactiveIDs.contains($0.source.id) }
        detailFailures.removeAll { inactiveIDs.contains($0.source.id) }

        results = results.compactMap { card in
            let keptOffers = card.offers.filter { !inactiveIDs.contains($0.source.id) }
            guard !keptOffers.isEmpty else { return nil }
            var updated = card
            updated.offers = keptOffers
            return updated
        }

        if var playing = playingTitle {
            playing.offers = playing.offers.filter { !inactiveIDs.contains($0.source.id) }
            playingTitle = playing.offers.isEmpty ? nil : playing
        }

        if let currentTitle = selectedTitle {
            let keptOffers = currentTitle.offers.filter { !inactiveIDs.contains($0.source.id) }
            if keptOffers.isEmpty {
                closeDetail()
            } else if keptOffers.count != currentTitle.offers.count {
                var updated = currentTitle
                updated.offers = keptOffers
                selectedTitle = updated
                if isProbingLines {
                    probeGeneration &+= 1
                    probeTask?.cancel()
                    probeTask = nil
                    isProbingLines = false
                }
            }
        }
        bumpDriveResolutionCache()
    }

    // MARK: Source management

    /// Validates a user-entered source address without saving it.
    public static func validateAddress(_ text: String) -> Result<URL, FlayerError> {
        do {
            return .success(try VodSource.validatedBaseURL(text))
        } catch let error as FlayerError {
            return .failure(error)
        } catch {
            return .failure(FlayerError(category: .unsupportedFormat, message: FL("这不是一个网址。示例：https://example.invalid")))
        }
    }

    /// Validates and appends a new source to `FlayerPreferences.vodSources`.
    /// When `testImmediately` is true, starts a connectivity test in the background right away.
    @discardableResult
    public func addSource(address: String, name: String = "", testImmediately: Bool = true) throws -> VodSource {
        let source = try VodSource(name: name, address: address, enabled: true)
        let store = preferencesProvider()
        let key = VodSource.addressKey(source.baseURL)
        if store.value.vodSources.contains(where: { VodSource.addressKey($0.baseURL) == key }) {
            throw FlayerError(category: .unsupportedFormat, message: FL("这个影视源已经添加过了"))
        }
        store.value.vodSources.append(source)
        sourceNamesSeen[source.id] = source.name
        reconcileSources()
        if testImmediately {
            _ = testSource(id: source.id)
        }
        return source
    }

    /// Removes a configured source and invalidates its cached probes, selections, open offers, and test state.
    public func removeSource(id: UUID) {
        let store = preferencesProvider()
        var next = store.value
        next.vodSources.removeAll { $0.id == id }
        next.vodSupply.health[id] = nil; next.vodSupply.feedOwned.remove(id)
        next.vodSourcePolicies.rows[id.uuidString] = nil
        store.value = next
        reconcileSources()
    }

    /// Renames a configured source (normalizes control chars/length; empty text resets to the host display name).
    public func renameSource(id: UUID, name: String) {
        let store = preferencesProvider()
        guard let idx = store.value.vodSources.firstIndex(where: { $0.id == id }) else { return }
        let baseURL = store.value.vodSources[idx].baseURL
        store.value.vodSources[idx].name = VodSource.normalizedName(name, fallbackBaseURL: baseURL)
        sourceNamesSeen[id] = store.value.vodSources[idx].name
        sourcesBox.set(isEnabled ? enabledSources : [])
    }

    /// Enables or disables a configured source.
    public func setSourceEnabled(_ enabled: Bool, id: UUID) {
        let store = preferencesProvider()
        guard let idx = store.value.vodSources.firstIndex(where: { $0.id == id }) else { return }
        store.value.vodSources[idx].enabled = enabled
        reconcileSources()
    }

    /// Reorders sources (matches SwiftUI `ForEach.onMove(perform:)` semantics).
    public func reorderSources(fromOffsets: IndexSet, toOffset: Int) {
        let store = preferencesProvider()
        var list = store.value.vodSources
        let moving = fromOffsets.sorted().compactMap { list.indices.contains($0) ? list[$0] : nil }
        guard !moving.isEmpty else { return }
        var destination = max(0, min(toOffset, list.count))
        for offset in fromOffsets.sorted(by: >) where list.indices.contains(offset) {
            if offset < destination { destination -= 1 }
            list.remove(at: offset)
        }
        list.insert(contentsOf: moving, at: max(0, min(destination, list.count)))
        store.value.vodSources = list
        sourcesBox.set(isEnabled ? enabledSources : [])
    }

    public func moveSourceUp(id: UUID) {
        guard let idx = sources.firstIndex(where: { $0.id == id }), idx > 0 else { return }
        reorderSources(fromOffsets: IndexSet(integer: idx), toOffset: idx - 1)
    }

    public func moveSourceDown(id: UUID) {
        let list = sources
        guard let idx = list.firstIndex(where: { $0.id == id }), idx + 1 < list.count else { return }
        reorderSources(fromOffsets: IndexSet(integer: idx), toOffset: idx + 2)
    }

    public func moveSourceToTop(id: UUID) {
        guard let idx = sources.firstIndex(where: { $0.id == id }), idx > 0 else { return }
        reorderSources(fromOffsets: IndexSet(integer: idx), toOffset: 0)
    }

    /// Tests connectivity of one configured source and updates `sourceTestStates[id]`.
    @discardableResult
    public func testSource(id: UUID) -> Task<VodSourceTestResult?, Never> {
        sourceTestTasks[id]?.cancel()
        guard isEnabled, let source = sources.first(where: { $0.id == id }) else {
            return Task { nil }
        }
        let owner = UUID()
        let testedPause = sourceHealth[id]?.retryAt
        sourceTestOwners[id] = owner
        sourceTestPolicyErrors[id] = nil
        sourceTestStates[id] = .testing
        let client = self.client
        let task = Task { @MainActor [weak self] () -> VodSourceTestResult? in
            defer {
                if let self, self.sourceTestOwners[id] == owner {
                    self.sourceTestOwners[id] = nil; self.sourceTestTasks[id] = nil
                    if self.sourceTestStates[id] == .testing { self.sourceTestStates[id] = .idle }
                }
            }
            guard !Task.isCancelled else { return nil }
            let report = await client.testConnectionReport(source: source, timeout: source.searchTimeout)
            guard !Task.isCancelled, let self, self.isEnabled, self.sourceTestOwners[id] == owner,
                  self.sources.contains(where: { $0.id == id }) else { return nil }
            let result: VodSourceTestResult
            switch report {
            case .success(let value): result = value
            case .failure(let reason):
                self.sourceTestPolicyErrors[id] = reason
                result = .unreachable
            }
            // A reply from a test started before this pause is not an explicit retest of it.
            if case .reachable = result, let testedPause, self.sourceHealth[id]?.retryAt == testedPause {
                try? self.restoreSource(id: id)
            } else {
                self.recordSupplyHealth([(id, Self.cause(result))])
            }
            self.sourceTestStates[id] = .finished(result)
            return result
        }
        sourceTestTasks[id] = task
        return task
    }

    /// A one-shot test of the supplied settings. No preference write, saved test update or
    /// health sample. Retain the normal source binding and all imported-source restrictions.
    public func testSource(id: UUID, draftPolicy: VodSourceNetworkPolicy) async -> VodConnectionTestReport {
        let settings = preferencesProvider()
        guard settings.value.allowsVod(.networkPolicy) else { return .failure(.disabled) }
        guard let source = sources.first(where: { $0.id == id }) else { return .failure(.unknownSource) }
        let revision = settings.vodNetworkRevision
        var draft = client
        let validate = client.sourcePolicy, epoch = client.sourceEpoch
        draft.sourcePolicy = { row in
            _ = try await validate(row)
            guard await epoch() == revision else { throw VodNetworkPolicyError.sourceChanged }
            return draftPolicy
        }
        let probe = UUID()
        draftProbes[probe] = id
        defer { draftProbes[probe] = nil }
        let result = await draft.testConnectionReport(source: source, timeout: source.searchTimeout)
        guard !Task.isCancelled else { return .failure(.cancelled) }
        guard settings.vodNetworkRevision == revision, draftProbes[probe] == id else { return .failure(.sourceChanged) }
        return result
    }

    /// Tests all configured sources concurrently.
    @discardableResult
    public func testAllSources() -> Task<Void, Never> {
        testAllTask?.cancel()
        let ids = isEnabled ? sourceRowsForDisplay.map(\.id) : []
        let task = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return }
            // An imported list can have hundreds of entries: never allocate a worker/socket for every entry at once.
            await withTaskGroup(of: Void.self) { group in
                var ids = ids.makeIterator()
                func add(_ id: UUID) {
                    group.addTask { @MainActor [weak self] in
                        guard !Task.isCancelled, let self else { return }
                        let check = self.testSource(id:id)
                        _ = await withTaskCancellationHandler { await check.value } onCancel: { check.cancel() }
                    }
                }
                for _ in 0..<VodCatalog.defaultMaxConcurrency { if let id = ids.next() { add(id) } }
                while await group.next() != nil {
                    if Task.isCancelled { group.cancelAll(); break }
                    if let id = ids.next() { add(id) }
                }
            }
        }
        testAllTask = task
        return task
    }

    // MARK: Search

    /// Runs a concurrent search across all enabled sources (cancelling any previous search).
    @discardableResult
    public func search(_ text: String) -> Task<Void, Never> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        query = text
        guard isEnabled, !trimmed.isEmpty, trimmed.utf8.count <= 2048 else { return Task {} }
        searchTask?.cancel()
        searchGeneration &+= 1
        let gen = searchGeneration

        let activeSources = enabledSources
        lastSubmittedQuery = trimmed
        queriedSourceCount = activeSources.count
        answeredSourceCount = 0
        searchingSourceCount = activeSources.count
        currentPage = 1
        failedSearchPage = 1
        hasMoreResults = false
        isLoadingMore = false
        searchFailures = []
        // A new query never shows the cards of the previous one (they would read as its answer while it waits).
        results = []

        guard !activeSources.isEmpty else {
            searchPhase = .idle
            return Task {}
        }

        searchPhase = .searching
        let catalog = self.supplyCatalogSnapshot
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishSearchBatch(gen) }
            guard !Task.isCancelled, self.searchGeneration == gen else { return }
            let options = self.supplyOptions
            // When streaming is disabled, avoid repeatedly merging every completed source into unused partial snapshots.
            let progress: (@Sendable (VodSearchResult) async -> Void)?
            if options.streamSearchResults {
                progress = { [weak self] partial in await self?.applySearchProgress(partial, generation: gen) }
            } else { progress = nil }
            let outcome = await catalog.search(query: trimmed, sources: activeSources, page: 1, options: options, progress: progress)
            guard !Task.isCancelled, self.searchGeneration == gen else { return }
            self.answeredSourceCount = outcome.answeredSourceCount
            self.recordSearchHealth(outcome, attempted: activeSources)
            self.results = outcome.titles
            self.searchFailures = outcome.failures
            self.queriedSourceCount = outcome.queriedSourceCount
            self.currentPage = outcome.page
            self.hasMoreResults = outcome.hasMore
            self.searchPhase = .loaded
        }
        searchTask = task
        return task
    }

    /// Publishes the interim result of the latest search (sources that have answered so far) while it is still running.
    private func applySearchProgress(_ partial: VodSearchResult, generation: UInt64) {
        guard !Task.isCancelled, isEnabled, supplyOptions.streamSearchResults, searchGeneration == generation,
              searchPhase == .searching, lastSubmittedQuery == partial.query else { return }
        applyBatchCounts(answered: partial.answeredSourceCount, total: partial.queriedSourceCount, generation: generation)
        results = partial.titles
        searchFailures = partial.failures
    }

    private func applyBatchCounts(answered: Int, total: Int, generation: UInt64) {
        guard searchGeneration == generation, !Task.isCancelled, isEnabled, supplyOptions.streamSearchResults else { return }
        answeredSourceCount = answered
        searchingSourceCount = max(0, total - answered)
    }

    private func pageCatalog(generation: UInt64) -> VodCatalog {
        var snapshot = supplyCatalogSnapshot
        snapshot.batchReplies = { [weak self] answered, total in
            await self?.applyBatchCounts(answered: answered, total: total, generation: generation)
        }
        return snapshot
    }

    /// Loads the next page (`currentPage + 1`) for `lastSubmittedQuery` and merges it into `results`.
    @discardableResult
    public func loadMore() -> Task<Void, Never> {
        guard isEnabled, !isLoadingMore, searchPhase != .searching, hasMoreResults, !lastSubmittedQuery.isEmpty else { return Task {} }
        let activeSources = enabledSources
        guard !activeSources.isEmpty else { return Task {} }

        searchTask?.cancel()
        searchGeneration &+= 1
        let gen = searchGeneration
        isLoadingMore = true
        let nextPage = currentPage + 1
        let activeQuery = lastSubmittedQuery
        answeredSourceCount = 0
        searchingSourceCount = activeSources.filter { nextPage <= min(supplyOptions.maxPages, $0.maximumSearchPages ?? 20) }.count
        let catalog = pageCatalog(generation: gen)
        let sourceOrder = activeSources.map(\.id)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishSearchBatch(gen) }
            guard !Task.isCancelled, self.searchGeneration == gen, self.lastSubmittedQuery == activeQuery else { return }
            let outcome = await catalog.search(query: activeQuery, sources: activeSources, page: nextPage, options: self.supplyOptions)
            guard !Task.isCancelled, self.searchGeneration == gen, self.lastSubmittedQuery == activeQuery else { return }
            self.answeredSourceCount = outcome.answeredSourceCount
            self.recordSearchHealth(outcome, attempted: activeSources)
            self.searchFailures = outcome.failures
            self.failedSearchPage = nextPage
            if outcome.queriedSourceCount == 0 { self.hasMoreResults = false }
            let succeededCount = outcome.answeredSourceCount - outcome.failures.count
            if succeededCount > 0 {
                let newOffers = outcome.titles.flatMap(\.offers)
                self.results = VodCatalog.merge(existing: self.results, offers: newOffers, sourceOrder: sourceOrder)
                self.currentPage = outcome.page
                self.hasMoreResults = outcome.hasMore
            }
        }
        searchTask = task
        return task
    }

    /// Retries only the currently enabled sources that failed in the latest search and merges any recovered results.
    @discardableResult
    public func retryFailedSources() -> Task<Void, Never> {
        guard isEnabled else { return Task {} }
        let failedIDs = Set(searchFailures.map(\.source.id))
        let liveEnabled = enabledSources
        let liveEnabledIDs = Set(liveEnabled.map(\.id))
        let failedSources = liveEnabled.filter { failedIDs.contains($0.id) }
        guard !failedSources.isEmpty, !lastSubmittedQuery.isEmpty else {
            searchFailures.removeAll { !liveEnabledIDs.contains($0.source.id) }
            return Task {}
        }
        searchTask?.cancel()
        searchGeneration &+= 1
        let gen = searchGeneration
        isLoadingMore = false

        let activeQuery = lastSubmittedQuery
        let page = failedSearchPage
        let catalog = pageCatalog(generation: gen)
        let sourceOrder = liveEnabled.map(\.id)
        searchPhase = .searching
        answeredSourceCount = 0
        searchingSourceCount = failedSources.filter { page <= min(supplyOptions.maxPages, $0.maximumSearchPages ?? 20) }.count

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishSearchBatch(gen) }
            guard !Task.isCancelled, self.searchGeneration == gen else { return }
            let outcome = await catalog.search(query: activeQuery, sources: failedSources, page: page, options: self.supplyOptions)
            guard !Task.isCancelled, self.searchGeneration == gen, self.lastSubmittedQuery == activeQuery else { return }
            self.answeredSourceCount = outcome.answeredSourceCount
            self.recordSearchHealth(outcome, attempted: failedSources)
            let newOffers = outcome.titles.flatMap(\.offers)
            self.results = VodCatalog.merge(existing: self.results, offers: newOffers, sourceOrder: sourceOrder)
            self.searchFailures = outcome.failures
            if outcome.answeredSourceCount > outcome.failures.count {
                if page > self.currentPage {
                    self.currentPage = page
                    self.hasMoreResults = outcome.hasMore
                } else { self.hasMoreResults = self.hasMoreResults || outcome.hasMore }
            }
            self.searchPhase = .loaded
        }
        searchTask = task
        return task
    }

    public func cancelSearch() {
        searchGeneration &+= 1
        searchTask?.cancel()
        searchTask = nil
        finishSearchBatch(searchGeneration)
    }

    /// Also runs for direct cancellation of the returned task; an old task cannot reset a newer batch.
    private func finishSearchBatch(_ generation: UInt64) {
        guard searchGeneration == generation else { return }
        searchingSourceCount = 0
        isLoadingMore = false
        if searchPhase == .searching {
            searchPhase = results.isEmpty ? .idle : .loaded
        }
    }

    // MARK: Detail, probing, and line selection

    /// Opens `title` in detail view: recalls any remembered line from the side table, lazily loads
    /// missing play lists via `ac=detail`, and probes lines concurrently when `autoProbe` is true.
    @discardableResult
    public func openDetail(for title: VodTitle, autoProbe: Bool = true) -> Task<Void, Never> {
        guard isEnabled else { return Task {} }
        rememberedTask?.cancel()
        rememberedTask = nil
        rememberedOrigin = nil
        findMoreSourcesGeneration &+= 1
        findMoreSourcesTask?.cancel()
        findMoreSourcesTask = nil
        isFindingMoreSources = false
        return beginDetail(for: title, autoProbe: autoProbe)
    }

    private func configuredTitle(_ candidate: VodTitle) -> VodTitle {
        let configured = Dictionary(enabledSources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = candidate
        result.offers = candidate.offers.filter { configured[$0.source.id]?.baseURL == $0.source.baseURL }
        return result
    }

    private func beginDetail(for input: VodTitle, autoProbe: Bool) -> Task<Void, Never> {
        let title = configuredTitle(input)
        detailGeneration &+= 1
        let dGen = detailGeneration
        probeGeneration &+= 1
        detailTask?.cancel()
        probeTask?.cancel()
        probeTask = nil
        isProbingLines = false

        selectedTitle = title
        detailFailures = []
        isLoadingDetail = title.needsDetailLoad
        restoreRememberedSelectionIfNeeded(for: title)

        let catalog = self.supplyCatalogSnapshot
        let task = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self, self.detailGeneration == dGen else { return }
            var current = title
            if current.needsDetailLoad {
                let loaded = await catalog.loadDetail(for: current, hideAdult: self.supplyOptions.hideAdult)
                guard !Task.isCancelled, self.detailGeneration == dGen else { return }
                let requested = Set(current.offers.filter { !$0.detailLoaded }.map { $0.source.id })
                let failed = Dictionary(loaded.failures.map { ($0.source.id, VodHealthCause($0.error)) }, uniquingKeysWith: { a, _ in a })
                self.recordSupplyHealth(requested.map { ($0, failed[$0]) })
                current = loaded.title
                self.isLoadingDetail = false
                self.detailFailures = loaded.failures
                self.replaceTitle(current)
            } else {
                self.isLoadingDetail = false
            }
            guard !Task.isCancelled, self.detailGeneration == dGen else { return }
            self.restoreRememberedSelectionIfNeeded(for: current)
            if autoProbe {
                guard !Task.isCancelled, self.detailGeneration == dGen else { return }
                await self.probeLines(for: current).value
            }
        }
        detailTask = task
        return task
    }

    public func closeDetail() {
        detailGeneration &+= 1
        probeGeneration &+= 1
        detailTask?.cancel()
        detailTask = nil
        probeTask?.cancel()
        probeTask = nil
        isLoadingDetail = false
        isProbingLines = false
        selectedTitle = nil
        detailFailures = []
        rememberedTask?.cancel()
        rememberedTask = nil
        rememberedOrigin = nil
        findMoreSourcesGeneration &+= 1
        findMoreSourcesTask?.cancel()
        findMoreSourcesTask = nil
        isFindingMoreSources = false
    }

    /// Opens the detail layer for a remembered item (a row of the side table, as 最近播放 keeps it): the title, year and poster the table
    /// kept, the offer of the source the item came from while that source is enabled, and the same title as the other enabled sources
    /// offer it (one search by title; no match, no other offer). `rememberedOrigin` names the source the item came from, so that the layer
    /// can say when that source is gone or did not answer.
    @discardableResult
    public func openRemembered(_ record: VodItemRecord) -> Task<Void, Never> {
        guard isEnabled else { return Task {} }
        rememberedTask?.cancel()
        let name = sources.first(where: { $0.id == record.sourceID })?.name ?? sourceNamesSeen[record.sourceID] ?? FL("影视源")
        let live = enabledSources
        var offers: [VodOffer] = []
        if let origin = live.first(where: { $0.id == record.sourceID }) {
            offers.append(VodOffer(source: origin, vodID: record.vodID, title: record.title, posterURL: record.posterURL, year: record.year))
        }
        let base = VodTitle(id: "remembered:\(record.titleKey)", titleKey: record.titleKey, title: record.title, year: record.year,
                            posterURL: record.posterURL, offers: offers)
        rememberedOrigin = VodRememberedOrigin(sourceID: record.sourceID, sourceName: name)
        let detail = beginDetail(for: base, autoProbe: true)
        let others = live.filter { $0.id != record.sourceID }
        let order = live.map(\.id)
        let catalog = self.supplyCatalogSnapshot
        let task = Task { @MainActor [weak self] in
            await detail.value
            guard let self, !Task.isCancelled, !others.isEmpty, self.isShowingRemembered(record) else { return }
            let outcome = await catalog.search(query: record.title, sources: others, page: 1, options: self.supplyOptions)
            guard !Task.isCancelled, self.isShowingRemembered(record), var current = self.selectedTitle else { return }
            let known = Set(current.offers.map(\.id))
            let found = outcome.titles.filter { $0.titleKey == record.titleKey }.flatMap(\.offers).filter { !known.contains($0.id) }
            guard !found.isEmpty else { return }
            current.offers = (current.offers + found).sorted {
                (order.firstIndex(of: $0.source.id) ?? Int.max) < (order.firstIndex(of: $1.source.id) ?? Int.max)
            }
            await self.beginDetail(for: current, autoProbe: true).value
        }
        rememberedTask = task
        return task
    }

    /// Searches all enabled sources not yet represented on `input` and merges matching offers onto the open detail view.
    /// Useful when a title was opened from single-source browsing or when other sources omitted `vod_year` during search.
    @discardableResult
    public func findMoreSources(for input: VodTitle) -> Task<Void, Never> {
        guard isEnabled else { return Task {} }
        let live = enabledSources
        let presentSourceIDs = Set(input.offers.map(\.source.id))
        let others = live.filter { !presentSourceIDs.contains($0.id) }
        guard !others.isEmpty else { return Task {} }

        findMoreSourcesGeneration &+= 1
        let gen = findMoreSourcesGeneration
        findMoreSourcesTask?.cancel()
        isFindingMoreSources = true

        let targetKey = input.titleKey
        let targetParsed = VodNormalizedTitle.parse(input.title)
        let targetDatedKey = VodCatalog.datedMergeKey(parsed: targetParsed, year: input.year)
        let order = live.map(\.id)
        let catalog = self.supplyCatalogSnapshot
        let options = self.supplyOptions

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.findMoreSourcesGeneration == gen {
                    self.isFindingMoreSources = false
                }
            }
            let outcome = await catalog.search(query: input.title, sources: others, page: 1, options: options)
            guard !Task.isCancelled, self.findMoreSourcesGeneration == gen, self.isEnabled,
                  var current = self.selectedTitle, current.titleKey == targetKey else { return }
            self.recordSearchHealth(outcome, attempted: others)
            var seen = Set(current.offers.map(\.id))
            let matching = outcome.titles.flatMap(\.offers).filter { offer in
                let parsed = VodNormalizedTitle.parse(offer.title)
                return !parsed.normalizedTitle.isEmpty &&
                    parsed.normalizedTitle == targetParsed.normalizedTitle && parsed.season == targetParsed.season &&
                    seen.insert(offer.id).inserted
            }
            let attachedSources = Set(current.offers.map(\.source.id))
            let bySource = Dictionary(grouping: matching, by: { $0.source.id })
            let matchedOffers: [VodOffer] = others.compactMap { source in
                guard !attachedSources.contains(source.id), let candidates = bySource[source.id] else { return nil }
                if let targetDatedKey, let exact = candidates.first(where: {
                    VodCatalog.datedMergeKey(parsed: targetParsed, year: $0.year) == targetDatedKey
                }) { return exact }
                // A missing year can fill a gap only for a unique same-title/season offer at this source.
                guard candidates.count == 1, let only = candidates.first,
                      targetDatedKey == nil || VodCatalog.datedMergeKey(parsed: targetParsed, year: only.year) == nil else { return nil }
                return only
            }
            guard !matchedOffers.isEmpty else { return }
            current.offers = (current.offers + matchedOffers).sorted {
                (order.firstIndex(of: $0.source.id) ?? Int.max) < (order.firstIndex(of: $1.source.id) ?? Int.max)
            }
            if current.posterURL == nil { current.posterURL = matchedOffers.compactMap(\.posterURL).first }
            if let bestOverview = matchedOffers.compactMap(\.overview).max(by: { $0.count < $1.count }),
               bestOverview.count > (current.overview?.count ?? 0) {
                current.overview = bestOverview
            }
            await self.beginDetail(for: current, autoProbe: true).value
        }
        findMoreSourcesTask = task
        return task
    }

    private func isShowingRemembered(_ record: VodItemRecord) -> Bool {
        rememberedOrigin?.sourceID == record.sourceID && selectedTitle?.titleKey == record.titleKey
    }

    /// Probes every play line of `title` concurrently using `VodProbe.defaultPerLineTimeout` (30-minute in-memory cache).
    @discardableResult
    public func probeLines(for input: VodTitle, forceRefresh: Bool = false) -> Task<Void, Never> {
        guard isEnabled else { return Task {} }
        let title = configuredTitle(input)
        probeGeneration &+= 1
        let pGen = probeGeneration
        probeTask?.cancel()
        isProbingLines = true
        let probe = self.probe
        let manual = manualSelections[title.titleKey]
        let titleKey = title.titleKey

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.probeGeneration == pGen {
                    self.isProbingLines = false
                }
            }
            guard !Task.isCancelled, self.probeGeneration == pGen else { return }
            let ranked = await probe.probe(title: title, manualChoice: manual, forceRefresh: forceRefresh) { lineResult in
                await MainActor.run { [weak self] in
                    guard let self,
                          self.probeGeneration == pGen,
                          self.enabledSources.contains(where: { $0.id == lineResult.selection.sourceID }) else { return }
                    self.probeResultsByTitleKey[titleKey, default: [:]][lineResult.selection] = lineResult
                }
            }
            guard !Task.isCancelled, self.probeGeneration == pGen else { return }
            let liveEnabledIDs = Set(self.enabledSources.map(\.id))
            var finalMap = self.probeResultsByTitleKey[titleKey] ?? [:]
            for r in ranked where liveEnabledIDs.contains(r.selection.sourceID) {
                finalMap[r.selection] = r
            }
            if !finalMap.isEmpty {
                self.probeResultsByTitleKey[titleKey] = finalMap
            }
        }
        probeTask = task
        return task
    }

    /// True when `titleKey` uses automatic line selection rather than a hand-picked line.
    public func isAutomaticSelection(forTitleKey titleKey: String) -> Bool {
        manualSelections[titleKey] == nil
    }

    /// Returns the ranked probe results for `title`, honoring any hand-picked line.
    public func rankedProbeResults(for title: VodTitle) -> [VodLineProbeResult] {
        let map = probeResultsByTitleKey[title.titleKey] ?? [:]
        var ordered: [VodLineProbeResult] = []
        for offer in title.offers {
            for line in offer.lines {
                let selection = VodLineSelection(sourceID: offer.source.id, vodID: offer.vodID, lineName: line.name, lineIndex: line.index)
                if let result = map[selection] {
                    ordered.append(result)
                }
            }
        }
        return VodProbe.rank(ordered, manualChoice: manualSelections[title.titleKey], sourceHealth: healthRanks)
    }

    /// Effective line currently chosen for `title`:
    /// hand-picked line if valid and not probed unplayable, else best automatic probe result, else first available line.
    public func chosenLine(for title: VodTitle, episode: Int? = nil, honorManual: Bool = true) -> VodLineSelection? {
        decisions(for: title, episode: episode, honorManual: honorManual).first(where: { $0.eligible })?.line
    }

    /// Hand-picks `selection` (or `nil` to return to automatic selection) for `title`, persists the
    /// choice in the side table when history is on, invalidates the drive resolution cache, and
    /// re-opens active playback at the current position if `title` is playing.
    @discardableResult
    public func switchLine(_ selection: VodLineSelection?, for title: VodTitle, reopenIfPlaying: Bool = true, automaticFallback: Bool = false,
                           completion: (@MainActor (Bool) -> Void)? = nil) -> Bool {
        guard isEnabled, !isSwitchingLine else { return false }
        let available = allLineSelections(in: title)
        if let selection {
            guard available.contains(selection), probeResultsByTitleKey[title.titleKey]?[selection]?.canAttemptPlayback != false else { return false }
        }

        let currentURL = currentPlaybackURLProvider()
        let currentIdentity = currentURL.flatMap(VodURLCodec.decode)
        let activeEpisode = (reopenIfPlaying && currentIdentity?.titleKey == title.titleKey) ? currentIdentity?.episodeNumber : nil
        let season = title.season ?? VodNormalizedTitle.parse(title.title).season
        let activeRow = activeEpisode == nil ? nil : currentURL.flatMap { storedItem(for: $0) }
        let current = activeEpisode.flatMap {
            VodFollowCatalog.currentEpisode(in: title, line: nil, position: $0, record: activeRow)
        }
        // A known episode that vanished cannot be replaced with the new occupant of its slot.
        if current == nil, let activeRow, VodFollowCatalog.recordedNumber(activeRow, season: season) != nil { return false }
        let logical = current.flatMap { VodFollowCatalog.logical($0, season: season) }
        let effective: VodLineSelection?
        if let selection { effective = selection }
        else if let logical {
            effective = decisions(for: title, episode: logical, honorManual: false, byFollowLabel: true).first(where: { $0.eligible })?.line
        } else {
            effective = chosenLine(for: title, episode: activeEpisode, honorManual: false)
        }

        // Check active playback compatibility BEFORE mutating selections or the stable mapping.
        let activeReopenTarget: (url: URL, identity: VodStableIdentity, episode: VodEpisode)? = {
            guard let position = activeEpisode, let effective, let currentURL, let identity = currentIdentity,
                  let line = VodFollowCatalog.uniqueLine(in: title, sourceID: effective.sourceID, vodID: effective.vodID, named: effective.lineName),
                  let entry = VodFollowCatalog.switchedEpisode(in: line, current: current, position: current?.number ?? position,
                                                               season: season) else { return nil }
            return (currentURL, identity, entry)
        }()

        // If the title is currently playing and the requested line does not carry the active episode, refuse cleanly.
        if activeEpisode != nil, activeReopenTarget == nil { return false }

        let persistHistory = preferencesProvider().value.persistHistory
        let oldMapping = mappedFollowRoute
        if playingTitle?.titleKey == title.titleKey { pendingPromotion = nil }
        let oldManual = manualSelections[title.titleKey]
        let wasAuto = sessionAutoTitleKeys.contains(title.titleKey)
        if !automaticFallback {
            if let selection {
                manualSelections[title.titleKey] = selection
                sessionAutoTitleKeys.remove(title.titleKey)
            } else {
                manualSelections.removeValue(forKey: title.titleKey)
                sessionAutoTitleKeys.insert(title.titleKey)
            }
            if persistHistory, activeReopenTarget == nil { try? itemStore.setChoice(selection, for: title.titleKey) }
        }
        // Only the active episode has been verified on this line. Siblings keep their own
        // last-verified mappings even if this source has a shorter episode list.
        bumpDriveResolutionCache()

        guard let target = activeReopenTarget, let effective else {
            return false
        }

        let position = currentPlaybackPositionProvider()
        let priorOverride = itemStore.sessionRecord(for: target.url.absoluteString)
        let existing = itemStore.record(forPath: target.url.absoluteString)
        let record = VodItemRecord(
            path: target.url.absoluteString,
            titleKey: title.titleKey,
            title: existing?.title ?? title.title,
            year: existing?.year ?? title.year,
            sourceID: effective.sourceID,
            vodID: effective.vodID,
            line: effective.lineName,
            episode: target.identity.episodeNumber,
            episodeLabel: target.episode.hasSourceLabel ? target.episode.label : "",
            posterURL: VodIdentity.sanitizedPosterURL(title.posterURL ?? existing?.posterURL)
        )
        // The resolver can use this candidate now, but it is not durable until the reopen
        // reports success. A crash, cancellation, or a user who opens something else must
        // leave the last verified route (including all sibling episodes) intact.
        saveItemRecord(record, persistHistory: false)
        if persistHistory, let logical, logical != record.episode {
            mappedFollowRoute = (target.url, effective, logical)
        } else {
            mappedFollowRoute = nil
        }

        switchLineGeneration &+= 1
        let sGen = switchLineGeneration
        switchLineTask?.cancel()
        isSwitchingLine = true
        let reopenTask = reopenHandler(target.url, position)
        switchLineTask = Task { @MainActor [weak self] in
            await reopenTask.value
            guard let self, self.switchLineGeneration == sGen else { return }
            defer { if self.switchLineGeneration == sGen { self.isSwitchingLine = false } }
            guard self.itemStore.sessionRecord(for: target.url.absoluteString) == record else { return }
            let canPersist = persistHistory && self.preferencesProvider().value.persistHistory
            let result = reopenTask.isCancelled ? nil : self.reopenOutcome(target.url)
            if result == true {
                if canPersist {
                    self.saveItemRecord(record, persistHistory: true)
                    if !automaticFallback { try? self.itemStore.setChoice(selection, for: title.titleKey) }
                }
            } else {
                // Remove the temporary override. Do not write (or resurrect) a history record.
                self.itemStore.clearSessionMap(paths: [target.url.absoluteString])
                if let priorOverride { self.saveItemRecord(priorOverride, persistHistory: false) }
                if self.playingTitle?.titleKey == title.titleKey, self.mappedFollowRoute == nil || self.mappedFollowRoute?.url == target.url {
                    self.mappedFollowRoute = canPersist && oldMapping?.url == target.url ? oldMapping : nil
                }
                if !automaticFallback {
                    self.manualSelections[title.titleKey] = oldManual
                    if wasAuto { self.sessionAutoTitleKeys.insert(title.titleKey) }
                    else { self.sessionAutoTitleKeys.remove(title.titleKey) }
                }
                self.bumpDriveResolutionCache()
                guard result == false, existing != nil else { return }
                let restore = self.reopenHandler(target.url, position)
                await restore.value
                guard !restore.isCancelled, self.switchLineGeneration == sGen, self.reopenOutcome(target.url) == true else { return }
            }
            completion?(result == true)
        }
        return true
    }

    // MARK: Playback hand-off & watch progress

    /// Prepares the stable `MediaSource` for `title` (and optional 1-based `episode`, nil/0 for film)
    /// and records its `(source, vod_id, line, episode)` mapping in the side table (or session map
    /// when history recording is off). Reuses any existing canonical URL/title for `titleKey` so
    /// source reordering or removal keeps one history row and resume position.
    public func playbackSource(for input: VodTitle, episode: Int? = nil, line: VodLineSelection? = nil) -> MediaSource? {
        playbackSource(for: input, episode: episode, line: line, continuingSeries: false)
    }

    /// Explicit user-triggered playback fallback when every line failed pre-probing (e.g., CDN timeout or nonstandard segment probe):
    /// keeps all source-enabled, visibility, cooldown, and URL-safety checks intact, only bypassing the probe-playable gate.
    public func playbackSourceAllowingUnverified(for input: VodTitle, episode: Int? = nil, line: VodLineSelection? = nil) -> MediaSource? {
        playbackSource(for: input, episode: episode, line: line, continuingSeries: false, allowUnverifiedFallback: true)
    }

    /// Only a unique, explicit label on the chosen line is evidence for a numbered follow action.
    func followPlaybackSource(for title: VodTitle, episode: Int) -> MediaSource? {
        guard episode > 0 else { return nil }
        return playbackSource(for: title, episode: episode, line: nil, continuingSeries: true, byFollowLabel: true)
    }

    func followPosition(_ logical: Int, in title: VodTitle, on selection: VodLineSelection) -> Int? {
        guard let line = VodFollowCatalog.uniqueLine(in: title, sourceID: selection.sourceID, vodID: selection.vodID,
                                                     named: selection.lineName), line.index == selection.lineIndex else { return nil }
        if logical == 1, title.isFilm, VodFollowCatalog.isSingleFilmEntry(line) { return 0 }
        let season = title.season ?? VodNormalizedTitle.parse(title.title).season
        return VodFollowCatalog.uniqueEpisode(logical, in: line, season: season)?.number
    }

    private func unverifiedLine(in title: VodTitle, episode: Int) -> VodLineSelection? {
        let lines = allLineSelections(in: title)
        if let manual = manualSelections[title.titleKey], lines.contains(manual),
           findEpisode(in: title, selection: manual, episodeNumber: episode) != nil { return manual }
        return lines.first { findEpisode(in: title, selection: $0, episodeNumber: episode) != nil }
    }

    /// The detail button reads the same source, endpoint and episode gates as playback, without saving an item.
    func canOfferUnverifiedPlayback(for input: VodTitle, episode: Int) -> Bool {
        guard isEnabled else { return false }
        let title = configuredTitle(input)
        let requested = input.isFilm && title.isFilm ? 0 : max(1, episode)
        return unverifiedLine(in: title, episode: requested) != nil
    }

    private func playbackSource(for input: VodTitle, episode: Int?, line: VodLineSelection?, continuingSeries: Bool,
                                byFollowLabel: Bool = false, allowUnverifiedFallback: Bool = false) -> MediaSource? {
        // The model shown by the front end may predate removal, disabling, or reuse of a UUID with another origin.
        // No explicit/manual line is exempt, and rejection must precede even a session-only side-table write.
        guard isEnabled else { return nil }
        let title = configuredTitle(input)
        guard !title.offers.isEmpty else { return nil }
        let requested = !continuingSeries && input.isFilm && title.isFilm ? 0 : max(1, episode ?? 1)
        if byFollowLabel, line == nil, let manual = manualSelections[title.titleKey],
           followPosition(requested, in: title, on: manual) == nil { return nil }
        let automatic = line == nil
            ? decisions(for: title, episode: requested, honorManual: true, byFollowLabel: byFollowLabel).first(where: { $0.eligible }) : nil
        let unverifiedFallback = allowUnverifiedFallback && !byFollowLabel && line == nil && automatic == nil
            ? unverifiedLine(in: title, episode: requested) : nil
        guard let effectiveLine = line ?? automatic?.line ?? unverifiedFallback,
              allLineSelections(in: title).contains(effectiveLine) else { return nil }
        let episodeNumber: Int
        if byFollowLabel {
            guard let position = followPosition(requested, in: title, on: effectiveLine) else { return nil }
            episodeNumber = position
        } else {
            episodeNumber = requested
        }
        let isFilm = episodeNumber == 0
        guard !isFilm || input.isFilm else { return nil }
        guard let targetEpisode = findEpisode(in: title, selection: effectiveLine, episodeNumber: episodeNumber) else {
            return nil
        }

        let canonical = itemStore.canonicalRecord(forTitleKey: title.titleKey, episode: episodeNumber)
        let source: MediaSource
        let canonicalTitle: String
        let canonicalYear: Int?
        if let exactMatch = canonical, exactMatch.episode == episodeNumber,
           let existingURL = URL(string: exactMatch.path),
           let decoded = VodURLCodec.decode(existingURL) {
            var reused = MediaSource(url: existingURL, kind: .url, title: decoded.displayName)
            reused.driveID = VodIdentity.driveID
            source = reused
            canonicalTitle = exactMatch.title
            canonicalYear = exactMatch.year ?? title.year
        } else if let sibling = canonical,
                  let built = VodIdentity.stableSource(
                      title: sibling.title,
                      titleKey: title.titleKey,
                      year: sibling.year ?? title.year,
                      episodeNumber: isFilm ? nil : episodeNumber,
                      isFilm: isFilm
                  ) {
            source = built
            canonicalTitle = sibling.title
            canonicalYear = sibling.year ?? title.year
        } else if let fresh = VodIdentity.stableSource(title: title.title, titleKey: title.titleKey, year: title.year,
                                                        episodeNumber: isFilm ? nil : episodeNumber, isFilm: isFilm) {
            source = fresh
            canonicalTitle = title.title
            canonicalYear = title.year
        } else {
            return nil
        }

        if manualSelections[title.titleKey] == nil {
            sessionAutoTitleKeys.insert(title.titleKey)
        }
        let previousRecord = itemStore.record(forPath: source.url.absoluteString)
        let record = VodItemRecord(
            path: source.url.absoluteString,
            titleKey: title.titleKey,
            title: canonicalTitle,
            year: canonicalYear,
            sourceID: effectiveLine.sourceID,
            vodID: effectiveLine.vodID,
            line: effectiveLine.lineName,
            episode: episodeNumber,
            episodeLabel: targetEpisode.hasSourceLabel ? targetEpisode.label : "",
            posterURL: title.posterURL ?? previousRecord?.posterURL
        )
        let persist = preferencesProvider().value.persistHistory
        saveItemRecord(record, persistHistory: persist)
        if persist, let manual = manualSelections[title.titleKey] { try? itemStore.setChoice(manual, for: title.titleKey) }

        if let prev = previousRecord,
           (prev.sourceID, prev.vodID, prev.line, prev.episodeLabel) != (record.sourceID, record.vodID, record.line, record.episodeLabel) {
            bumpDriveResolutionCache()
        }
        playingTitle = title
        mappedFollowRoute = byFollowLabel && !isFilm && persist && requested != episodeNumber ? (source.url, effectiveLine, requested) : nil
        pendingPromotion = nil
        if automatic?.reason == .followQualityUpgrade, manualSelections[title.titleKey] == nil {
            pendingPromotion = VodLinePromotionAttempt(
                url: source.url, selection: effectiveLine, episode: episodeNumber,
                season: title.season ?? VodNormalizedTitle.parse(title.title).season)
        }
        return source
    }

    /// The label, not the old slot, identifies the next episode. Leave the automatic
    /// route open only for a verified upgrade so its playback proof is still collected.
    private func nextRoute(in title: VodTitle, row: VodItemRecord?, after position: Int)
        -> (number: Int, position: Int, fixed: VodLineSelection?, byLabel: Bool)? {
        let season = title.season ?? VodNormalizedTitle.parse(title.title).season
        let active = row.flatMap { VodFollowCatalog.uniqueLine(in: title, sourceID: $0.sourceID, vodID: $0.vodID, named: $0.line) }
        let logical = row.flatMap { VodFollowCatalog.recordedNumber($0, season: season, in: active) }
        let requested = (logical ?? position) + 1
        let manual = manualSelections[title.titleKey]
        let ranked = decisions(for: title, episode: requested, honorManual: true, byFollowLabel: logical != nil)
        guard let first = ranked.first(where: { $0.eligible })?.line else { return nil }
        let eligibleOrder = ranked.compactMap { $0.eligible ? $0.line : nil }
        if manual == nil, let upgrade = subscriptionRecommendation(for: title, episode: requested, order: eligibleOrder),
           upgrade.isUpgrade, upgrade.line == first, let slot = followPosition(requested, in: title, on: first), slot != position {
            return (requested, slot, nil, true)
        }
        let selection: VodLineSelection
        if let manual { selection = manual }
        else if let row, let active {
            selection = .init(sourceID: row.sourceID, vodID: row.vodID, lineName: active.name, lineIndex: active.index)
        } else {
            guard logical == nil else { return nil }
            selection = first
        }
        guard ranked.contains(where: { $0.eligible && $0.line == selection }) else { return nil }
        if logical != nil {
            guard let slot = followPosition(requested, in: title, on: selection), slot != position else { return nil }
            return (requested, slot, selection, true)
        }
        // Unnumbered series still advance by position, but never to a contradictory source label.
        guard let entry = findEpisode(in: title, selection: selection, episodeNumber: requested),
              (VodFollowCatalog.logical(entry, season: season) ?? requested) == requested else { return nil }
        return (requested, requested, selection, false)
    }

    /// Resolve only the immediate next episode, never silently skip a missing one. Peeking during natural EOF does
    /// not navigate, start a probe or write a history row; mapping is committed only after queue/power policy accepts it.
    func nextEpisode(after id: VodStableIdentity, currentURL: URL,
                     allowed: @escaping @MainActor () -> Bool) async -> VodNextEpisode? {
        guard !Task.isCancelled, allowed(), isEnabled, id.episodeNumber > 0,
              id.episodeNumber < VodURLCodec.maxEpisodeNumber else { return nil }
        let row = storedItem(for: currentURL)
        var target = [playingTitle, selectedTitle].compactMap { $0 }.first { $0.titleKey == id.titleKey }
            .map { configuredTitle($0) }
        guard let name = target?.title ?? row?.title, row == nil || row?.titleKey == id.titleKey else { return nil }
        let season = target?.season ?? VodNormalizedTitle.parse(name).season
        var load = target == nil
        if let cached = target, let row,
           let line = VodFollowCatalog.uniqueLine(in: cached, sourceID: row.sourceID, vodID: row.vodID, named: row.line),
           let logical = VodFollowCatalog.recordedNumber(row, season: season, in: line) {
            // Only absence merits a refresh. A confirmed upgrade may already carry the next episode.
            load = !line.episodes.contains { VodFollowCatalog.logical($0, season: season) == logical + 1 }
                && nextRoute(in: cached, row: row, after: id.episodeNumber) == nil
        }
        if load {
            guard let row, let source = enabledSources.first(where: { $0.id == row.sourceID }) else { return nil }
            let offer = VodOffer(source: source, vodID: row.vodID, title: row.title, year: row.year)
            let remembered = VodTitle(id: "autoplay:" + id.titleKey, titleKey: id.titleKey, title: row.title, year: row.year, offers: [offer])
            let detail = await catalog.loadDetail(for: remembered).title
            guard !Task.isCancelled, allowed(), isEnabled, storedItem(for: currentURL) == row,
                  let fresh = configuredTitle(detail).offers.first else { return nil }
            if var cached = target {
                // Keep the other offers available for later switches, without publishing a peek.
                guard let index = cached.offers.firstIndex(where: { $0.id == fresh.id }) else { return nil }
                cached.offers[index] = fresh
                target = configuredTitle(cached)
            } else {
                target = detail
            }
        }
        guard let title = target, let route = nextRoute(in: title, row: row, after: id.episodeNumber) else { return nil }
        return .init(titleKey: id.titleKey, number: route.number, position: route.position,
                     name: VodIdentity.displayName(title: title.title, year: title.year, episodeNumber: route.number, isFilm: false)) { [weak self] in
            guard !Task.isCancelled, allowed(), let self, self.isEnabled, self.storedItem(for: currentURL) == row else { return nil }
            let live = self.configuredTitle(title)
            // A manual selection or the source's eligibility may have changed since the end card appeared.
            guard let choice = self.nextRoute(in: live, row: row, after: id.episodeNumber),
                  choice.number == route.number, choice.position == route.position else { return nil }
            return self.playbackSource(for: live, episode: choice.number, line: choice.fixed, continuingSeries: true,
                                       byFollowLabel: choice.byLabel)
        }
    }

    /// Reads the remembered side-table / session-map record for a stable `flayer-vod://` URL.
    public func storedItem(for url: URL) -> VodItemRecord? {
        itemStore.record(forPath: url.absoluteString)
    }

    /// Computes watch progress for `title` from the media library in a single SQLite prefix query
    /// (works identically for unloaded search cards as well as loaded detail titles).
    public func watchSummary(for title: VodTitle) -> VodTitleWatchSummary {
        guard let database = library.database else { return .empty }
        let escapedKey = title.titleKey
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let pattern = "\(VodURLCodec.scheme)://\(VodURLCodec.host)/\(escapedKey)/%"
        guard let rows = try? database.query("""
            SELECT path, resume_position, duration, watched, last_played
            FROM media
            WHERE path LIKE ? ESCAPE '\\'
            """, [.text(pattern)]), !rows.isEmpty else {
            return .empty
        }

        var watched = Set<Int>()
        var watchedFilm = false
        var progressByEpisode: [Int: Double] = [:]
        var latestResumable: (episode: Int, position: Double, progress: Double, lastPlayed: Date)?

        for row in rows {
            guard let path = row["path"]?.stringValue,
                  let url = URL(string: path),
                  let identity = VodURLCodec.decode(url),
                  identity.titleKey == title.titleKey else { continue }
            let ep = identity.episodeNumber
            let isWatched = (row["watched"]?.intValue ?? 0) != 0
            let resumePosition = row["resume_position"]?.doubleValue ?? 0
            let duration = row["duration"]?.doubleValue ?? 0
            let lastPlayed = (row["last_played"]?.doubleValue).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil } ?? .distantPast

            if isWatched {
                if ep == 0 {
                    watchedFilm = true
                } else {
                    watched.insert(ep)
                }
            }
            if HomeRules.isResumable(position: resumePosition, duration: duration) {
                let frac = duration > 0 ? min(max(resumePosition / duration, 0), 1) : 0
                progressByEpisode[ep] = frac
                if latestResumable == nil || lastPlayed > latestResumable!.lastPlayed {
                    latestResumable = (ep, resumePosition, frac, lastPlayed)
                }
            }
        }

        let isFinished: Bool
        if title.isFilm || (title.maxEpisodeCount <= 1 && watchedFilm && watched.isEmpty) {
            isFinished = latestResumable == nil && watchedFilm
        } else if title.maxEpisodeCount > 0 {
            isFinished = latestResumable == nil
                && (watched.contains(title.maxEpisodeCount) || watched.count >= title.maxEpisodeCount)
        } else {
            isFinished = false
        }

        let cardProgress = latestResumable?.progress ?? (isFinished ? 1.0 : nil)
        return VodTitleWatchSummary(
            watchedEpisodes: watched,
            progressByEpisode: progressByEpisode,
            resumeEpisode: latestResumable?.episode,
            resumePosition: latestResumable?.position,
            cardProgress: cardProgress,
            isFinished: isFinished
        )
    }

    // MARK: Internals

    private func saveItemRecord(_ record: VodItemRecord, persistHistory: Bool) {
        do {
            try itemStore.save(record, persistHistory: persistHistory)
        } catch {
            // Fall back to the in-memory session map so active playback still resolves if SQLite fails.
            if persistHistory {
                try? itemStore.save(record, persistHistory: false)
            }
        }
    }

    private func replaceTitle(_ updated: VodTitle) {
        if selectedTitle?.id == updated.id {
            selectedTitle = updated
        }
        if playingTitle?.id == updated.id {
            playingTitle = updated
        }
        if let idx = results.firstIndex(where: { $0.id == updated.id }) {
            results[idx] = updated
        }
    }

    private func restoreRememberedSelectionIfNeeded(for title: VodTitle) {
        guard manualSelections[title.titleKey] == nil,
              !sessionAutoTitleKeys.contains(title.titleKey),
              let remembered = itemStore.choice(for: title.titleKey),
              let match = allLineSelections(in: title).first(where: {
                  $0.sourceID == remembered.sourceID
                      && $0.vodID == remembered.vodID
                      && $0.lineName == remembered.lineName
              }) else {
            return
        }
        manualSelections[title.titleKey] = match
    }

    private func allLineSelections(in title: VodTitle) -> [VodLineSelection] {
        var list: [VodLineSelection] = []
        for offer in title.offers {
            for line in offer.lines where !line.episodes.isEmpty {
                list.append(VodLineSelection(
                    sourceID: offer.source.id,
                    vodID: offer.vodID,
                    lineName: line.name,
                    lineIndex: line.index
                ))
            }
        }
        return list
    }

    private func findEpisode(in title: VodTitle, selection: VodLineSelection, episodeNumber: Int) -> VodEpisode? {
        guard let offer = title.offers.first(where: { $0.source.id == selection.sourceID && $0.vodID == selection.vodID }),
              let line = offer.lines.first(where: { $0.index == selection.lineIndex && $0.name == selection.lineName })
                ?? offer.lines.first(where: { $0.name == selection.lineName }) else {
            return nil
        }
        if episodeNumber <= 0 {
            return line.episodes.first
        }
        return line.episodes.first(where: { $0.number == episodeNumber })
    }
}
