import Foundation
import Observation

/// Display presentation mode for the Private Cinema screen.
public enum CinemaDisplayMode: String, CaseIterable, Codable, Equatable, Sendable {
    /// Netflix / Apple TV / PS5 horizontal Hero + categorized carousels.
    case shelves = "shelves"
    /// Flayer-style adaptive poster wall grid with category/genre/source filters.
    case posterWall = "posterWall"
}

/// A connected remote drive or mounted share currently available to add as a Cinema source.
struct CinemaConnectableDrive: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let kind: CinemaSourceKind
    let rootURL: URL
    let isAlreadyAdded: Bool
}

/// Counts are visible entries, not deduplicated titles. Errors are intentionally session-local.
struct CinemaSourceScanSummary: Equatable, Sendable {
    let entryCount: Int
    let lastScannedAt: Date?
    let lastError: String?
}

/// FlayerPreferencesStore observes its entire value; compare only inputs consumed by Cinema.
private struct CinemaPreferenceInputs {
    let persistHistory: Bool
    let onlinePosterMatching: Bool
    let vodEnabled: Bool
    let cinema: CinemaPreferences

    init(_ value: FlayerPreferences) {
        persistHistory = value.persistHistory
        onlinePosterMatching = value.allowsOnlinePosterMatching
        vodEnabled = value.vodEnabled
        cinema = value.cinema
    }

    func artworkPolicyChanged(from old: Self) -> Bool {
        persistHistory != old.persistHistory || onlinePosterMatching != old.onlinePosterMatching
            || cinema.onlineEnrichment != old.cinema.onlineEnrichment
    }

    func artworkPermissionRevoked(from old: Self) -> Bool {
        (old.persistHistory && !persistHistory) || (old.onlinePosterMatching && !onlinePosterMatching)
            || (old.cinema.onlineEnrichment && !cinema.onlineEnrichment)
    }

    func snapshotChanged(from old: Self) -> Bool {
        // Cache invalidation drops artwork's title registrations; a refresh reinstalls them.
        artworkPolicyChanged(from: old) || vodEnabled != old.vodEnabled
            || cinema.showOfflineVolumeTitles != old.cinema.showOfflineVolumeTitles
            || cinema.showSourceShelves != old.cinema.showSourceShelves
            || cinema.preferLocalSourceOverRemote != old.cinema.preferLocalSourceOverRemote
    }
}

/// View-facing `@MainActor @Observable` façade for Private Cinema (`影院`), completely separate from
/// `NASBrowserState` (`NAS 与媒体库`) and owned lazily by `FlayerSession.cinema`.
///
/// Frontend views bind to observable properties here (`snapshot`, `filteredTitles`, `sources`,
/// `excludedEntries`, `filter`, `displayMode`, `selectedDetail`, `isScanning`, `lastError`) and call
/// intent methods; all SQLite reads/writes, directory scans, USB UUID resolution, watch-state sync,
/// artwork loading, and playback routing stay encapsulated off the view layer.
@MainActor
@Observable
final class CinemaService {
    // MARK: Observable UI state

    private(set) var snapshot: CinemaHomeSnapshot = CinemaHomeSnapshot()
    private(set) var sources: [CinemaSource] = []
    private(set) var excludedEntries: [CinemaEntry] = []
    private(set) var connectableDrives: [CinemaConnectableDrive] = []
    private(set) var scanningSourceIDs: Set<String> = []
    private(set) var scanProgress: [String: CinemaScanProgress] = [:]
    private(set) var isLoading: Bool = false
    private(set) var lastError: String?
    private(set) var loadError: String?
    private(set) var lastNotice: String?
    private(set) var scanSummaries: [String: CinemaSourceScanSummary] = [:]
    private(set) var scanReports: [String: CinemaScanReport] = [:]

    func clearLastError() {
        dismissedReportSourceIDs.formUnion(scanReports.keys)
        nonReportScanErrors.removeAll()
        clearDisplayedError()
    }
    /// Acknowledges just the ordinary error on screen, not reports or action errors waiting behind it.
    func dismissCurrentOrdinaryError() {
        let error = currentError
        if case .action = error { return }
        if case .other = error, let sourceID = newestOrdinaryScanError?.key {
            nonReportScanErrors.removeValue(forKey: sourceID)
        } else {
            // A report may be current while the page is showing the separate catalogue failure.
            // Match the page's visibility rule without removing any older ordinary scan error.
            guard lastError != nil, undismissedLoadError != nil else { return }
            loadErrorDismissed = true
        }
        recomputeLastError()
    }

    func dismissScanReport(sourceID: String) {
        dismissedReportSourceIDs.insert(sourceID)
        recomputeLastError()
    }
    func clearLastNotice() { lastNotice = nil }

    enum CurrentError: Equatable { case action(String), scan(CinemaScanReport), other(String) }
    /// What went wrong and is not dismissed, the newest first. Read from the reports themselves: clearing an action error leaves
    /// `lastError` empty while a report still stands. A source that is being scanned again keeps its old report to itself.
    var currentError: CurrentError? {
        let shown = lastError
        if lastErrorOrigin == .action, let shown { return .action(shown) }
        let report = scanReports.values
            .filter { !dismissedReportSourceIDs.contains($0.sourceID) && !scanningSourceIDs.contains($0.sourceID) }
            .max { ($0.finishedAt, $0.sourceID) < ($1.finishedAt, $1.sourceID) }
        let other = newestOrdinaryScanError?.value
        if let report, report.finishedAt >= other?.at ?? .distantPast { return .scan(report) }
        return (other?.message ?? (shown == nil ? nil : undismissedLoadError)).map(CurrentError.other)
    }

    var selectedTitle: CinemaTitle?
    private(set) var selectedDetail: CinemaTitleDetail?

    var filter: CinemaFilter = CinemaFilter() {
        didSet { recomputeFilteredTitles() }
    }
    var sourceFilterID: String? {
        didSet { recomputeFilteredTitles() }
    }
    var myListOnly: Bool = false {
        didSet { recomputeFilteredTitles() }
    }
    /// Active only in this session; disabling creators cannot enter or retain their shelf scope.
    private(set) var shelfScope: CinemaShelfScope?
    func setShelfScope(_ scope: CinemaShelfScope?) {
        let allowed = scope == .creatorPicks && !preferencesProvider().value.allowsVod(.creatorSubscriptions) ? nil : scope
        guard shelfScope != allowed else { return }
        shelfScope = allowed
        recomputeFilteredTitles()
    }

    var unwatchedOnly: Bool = false {
        didSet { recomputeFilteredTitles() }
    }
    var displayMode: CinemaDisplayMode = .shelves {
        didSet {
            guard displayMode.rawValue != preferencesProvider().value.cinema.defaultDisplayMode else { return }
            preferencesProvider().value.cinema.defaultDisplayMode = displayMode.rawValue
        }
    }

    private(set) var filteredTitles: [CinemaTitle] = []

    var isScanning: Bool { !scanningSourceIDs.isEmpty }
    var isEmpty: Bool { snapshot.allTitles.isEmpty && sources.isEmpty }
    var heroCandidates: [CinemaHeroItem] { snapshot.heroCandidates }
    var continueWatching: [CinemaTitle] { snapshot.continueWatching }
    var shelves: [CinemaShelf] { snapshot.shelves }

    // MARK: Dependencies & internal tasks

    @ObservationIgnored let artwork: CinemaArtworkService
    @ObservationIgnored let detailService: CinemaDetailService
    @ObservationIgnored private let library: MediaLibrary
    @ObservationIgnored private let store: CinemaStore
    @ObservationIgnored private let scanner: CinemaScanner
    @ObservationIgnored private let volumeResolver: CinemaVolumeResolver
    @ObservationIgnored private let volumeMonitor: CinemaVolumeMonitor
    @ObservationIgnored private let preferencesProvider: @MainActor () -> FlayerPreferencesStore
    @ObservationIgnored private let drivesProvider: @MainActor () -> RemoteDriveRegistry
    @ObservationIgnored private let mountedSharesProvider: @Sendable () -> [URL]
    @ObservationIgnored private let playlistProvider: @MainActor () -> PlaylistStore?
    @ObservationIgnored private let opener: @MainActor (FlayerOpenRequest) -> Void
    @ObservationIgnored private let playVodHandler: @MainActor (CinemaVODSnapshot, Int?, Bool) async -> Bool
    @ObservationIgnored private let playCreatorHandler: @MainActor (CinemaCreatorSnapshot, Bool) async -> Bool
    @ObservationIgnored private let vodStoreProvider: @MainActor () -> VodStore?
    @ObservationIgnored private let creatorFeedsLoader: (@MainActor () async -> [CreatorFeedListing])?
    @ObservationIgnored private var cachedCreatorFeeds: [CreatorFeedListing] = []

    @ObservationIgnored private var started = false
    @ObservationIgnored private var refreshGeneration: UInt64 = 0
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var preferenceTask: Task<Void, Never>?
    @ObservationIgnored private var scanTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var scanTokens: [String: UUID] = [:]
    @ObservationIgnored private var readinessEvents: Task<Void, Never>?
    @ObservationIgnored private var readinessTask: Task<Void, Never>?
    @ObservationIgnored private var readinessRun: UInt64 = 0
    @ObservationIgnored private var playRun: UInt64 = 0
    @ObservationIgnored private var markRun: UInt64 = 0
    @ObservationIgnored private var markTail: Task<Bool, Never>?
    @ObservationIgnored private var latestVolumes: [CinemaVolume] = []
    @ObservationIgnored private var refusals: [String: CinemaReadinessStamp] = [:]
    // A successful first folder hides an old refusal immediately, but cancellation rolls that change back.
    @ObservationIgnored private var provisionalRecovery: [String: (token: UUID, stamp: CinemaReadinessStamp)] = [:]
    @ObservationIgnored private var scanEpoch: UInt64 = 0
    @ObservationIgnored private var autoScanTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    private enum LastErrorOrigin { case scanOrLoad, action }
    // `currentError` observes these even while `lastError` stays the same.
    private var dismissedReportSourceIDs: Set<String> = []
    private var nonReportScanErrors: [String: (message: String, at: Date)] = [:]
    private var newestOrdinaryScanError: (key: String, value: (message: String, at: Date))? {
        nonReportScanErrors.max { ($0.value.at, $0.key) < ($1.value.at, $1.key) }
    }
    private var loadErrorDismissed = false
    /// Presentation fallback for a page displaying a scan report; `loadError` remains the actual catalogue state.
    var undismissedLoadError: String? { loadErrorDismissed ? nil : loadError }
    private var lastErrorOrigin: LastErrorOrigin = .scanOrLoad
    @ObservationIgnored private var knownRegistrations: [String: UUID?] = [:]
    private var vodTitleKeysInCinema = Set<String>()
    private var creatorKeysInCinema = Set<String>()

    init(
        library: MediaLibrary,
        store: CinemaStore,
        scanner: CinemaScanner? = nil,
        volumeResolver: CinemaVolumeResolver = .init(),
        volumeMonitor: CinemaVolumeMonitor? = nil,
        artwork: CinemaArtworkService,
        detailService: CinemaDetailService? = nil,
        preferencesProvider: @escaping @MainActor () -> FlayerPreferencesStore = { .shared },
        drivesProvider: @escaping @MainActor () -> RemoteDriveRegistry = { .live },
        mountedSharesProvider: @escaping @Sendable () -> [URL] = { NetworkShareBrowser.mountedNetworkVolumes() },
        playlistProvider: @escaping @MainActor () -> PlaylistStore? = { nil },
        opener: @escaping @MainActor (FlayerOpenRequest) -> Void = { _ in },
        playVod: @escaping @MainActor (CinemaVODSnapshot, Int?, Bool) async -> Bool = { _, _, _ in false },
        playCreator: @escaping @MainActor (CinemaCreatorSnapshot, Bool) async -> Bool = { _, _ in false },
        vodStoreProvider: @escaping @MainActor () -> VodStore? = { nil },
        vodLookupEnabled: @escaping @MainActor () -> Bool = { false },
        creatorFeedsLoader: (@MainActor () async -> [CreatorFeedListing])? = nil
    ) {
        self.library = library
        self.store = store
        self.volumeResolver = volumeResolver
        self.scanner = scanner ?? CinemaScanner(
            volumeResolver: volumeResolver,
            remoteListing: CinemaLiveRemoteListing(registry: drivesProvider(), mountedShares: mountedSharesProvider)
        )
        self.volumeMonitor = volumeMonitor ?? CinemaVolumeMonitor()
        self.artwork = artwork
        self.detailService = detailService ?? CinemaDetailService()
        self.preferencesProvider = preferencesProvider
        self.drivesProvider = drivesProvider
        self.mountedSharesProvider = mountedSharesProvider
        self.playlistProvider = playlistProvider
        self.opener = opener
        self.playVodHandler = playVod
        self.playCreatorHandler = playCreator
        self.vodStoreProvider = vodStoreProvider
        self.creatorFeedsLoader = creatorFeedsLoader
        let savedMode = preferencesProvider().value.cinema.defaultDisplayMode
        self.displayMode = CinemaDisplayMode(rawValue: savedMode) ?? .shelves
        // Keep the owner checks on the artwork façade too: direct callers must not
        // bypass the settings, nor instantiate a disabled VOD store.
        artwork.ownerAllowsLookup = { [weak self] needsVOD, startingRequest in
            guard let self else { return false }
            let settings = self.preferencesProvider().value
            guard settings.persistHistory, settings.allowsOnlinePosterMatching, settings.cinema.onlineEnrichment else { return false }
            guard needsVOD else { return true }
            // A passive status read must not instantiate the session's lazy VOD store.
            guard settings.vodEnabled else { return false }
            return startingRequest ? self.vodStoreProvider()?.isEnabled == true : vodLookupEnabled()
        }
        do {
            let membership = try store.curatedMembership()
            self.vodTitleKeysInCinema = membership.vod
            self.creatorKeysInCinema = membership.creators
        } catch {
            self.loadError = CinemaError.invalidRecord.localizedDescription
            self.lastErrorOrigin = .scanOrLoad
            self.lastError = self.loadError
        }
    }

    deinit {
        refreshTask?.cancel()
        readinessEvents?.cancel()
        readinessTask?.cancel()
        watchTask?.cancel()
        preferenceTask?.cancel()
        autoScanTask?.cancel()
        detailTask?.cancel()
        for task in scanTasks.values { task.cancel() }
    }

    // MARK: Lifecycle & reactivity

    /// Starts observing watch-state updates, USB mount/unmount notifications, and Cinema preferences,
    /// then loads the initial snapshot off the main actor. Safe to call repeatedly.
    func start() {
        guard !started else { _ = checkReadiness(); return }
        started = true

        volumeMonitor.start(onActivation: { [weak self] in _ = self?.checkReadiness() }) { [weak self] _ in
            _ = self?.checkReadiness()
        }
        let events = drivesProvider().readinessChanges()
        readinessEvents = Task { @MainActor [weak self] in
            for await _ in events {
                guard !Task.isCancelled, let self else { return }
                _ = self.checkReadiness()
            }
        }

        let watchStream = library.watchStateChanges()
        watchTask = Task { @MainActor [weak self] in
            for await _ in watchStream {
                guard !Task.isCancelled, let self else { return }
                await self.refresh().value
            }
        }

        let prefs = preferencesProvider()
        let initialInputs = CinemaPreferenceInputs(prefs.value)
        preferenceTask = Task { @MainActor [weak self] in
            var previous = initialInputs
            while !Task.isCancelled, self != nil {
                let current = CinemaPreferenceInputs(prefs.value)
                if current.artworkPermissionRevoked(from: previous) { self?.artwork.clearRemoteCache() }
                let mode = CinemaDisplayMode(rawValue: current.cinema.defaultDisplayMode) ?? .shelves
                if self?.displayMode != mode { self?.displayMode = mode }
                if current.snapshotChanged(from: previous) { _ = self?.refresh() }
                previous = current
                // Do not wait for SQLite before observing the next privacy/layout change.
                await FlayerObservation.nextChange { _ = prefs.value }
            }
        }

        let initial = refresh()
        if preferencesProvider().value.cinema.autoRefreshOnOpen {
            autoScanTask = Task { @MainActor [weak self] in
                await initial.value
                guard !Task.isCancelled, self?.started == true else { return }
                await self?.scanAllSources()
            }
        }
    }

    /// Cancels all background observers and scans.
    func stop() {
        started = false
        playRun &+= 1
        markRun &+= 1
        markTail?.cancel(); markTail = nil
        readinessRun &+= 1
        readinessEvents?.cancel(); readinessEvents = nil
        readinessTask?.cancel(); readinessTask = nil
        volumeMonitor.stop()
        refreshGeneration &+= 1
        isLoading = false
        refreshTask?.cancel(); refreshTask = nil
        watchTask?.cancel(); watchTask = nil
        preferenceTask?.cancel(); preferenceTask = nil
        detailTask?.cancel(); detailTask = nil
        cancelScan(checkAfter: false)
        artwork.clearRemoteCache()
    }

    private struct Availability: Sendable {
        let rows: [CinemaSource]
        let raw: CinemaDriveReadings
        let volumes: [CinemaVolume]
        let mounts: [URL]
        let options: [CinemaConnectableDrive]
    }

    /// SQLite releases its source-list lock before any mount/process/provider lookup.
    private nonisolated static func measure(store: CinemaStore, scanner: CinemaScanner,
        registry: RemoteDriveRegistry, resolver: CinemaVolumeResolver, mounts: @Sendable () -> [URL]) throws -> Availability {
        let rows = try store.sources()
        try Task.checkCancellation()
        let mounted = mounts()
        let volumes = rows.contains { $0.kind == .removableVolume } ? resolver.mountedVolumes() : []
        let raw = scanner.readings(for: rows, mounts: mounted)
        let options = makeConnectableDrives(sources: rows, registry: registry, mounts: mounted, addable: raw.addable)
        return Availability(rows: rows, raw: raw, volumes: volumes, mounts: mounted, options: options)
    }

    /// Signals do not reload entries merely because a process registered again:
    /// compare effective flags, identities and removable mount paths first.
    @discardableResult
    private func checkReadiness() -> Task<Void, Never> {
        readinessRun &+= 1
        let run = readinessRun, gen = refreshGeneration
        readinessTask?.cancel()
        let store = self.store, scanner = self.scanner, registry = drivesProvider()
        let resolver = volumeResolver, mounts = mountedSharesProvider
        let next = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .utility) {
                try Self.measure(store: store, scanner: scanner, registry: registry, resolver: resolver, mounts: mounts)
            }
            let outcome = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, run == self.readinessRun, gen == self.refreshGeneration else { return }
            // A notification is not a fresh catalogue load. Without facts there is nothing to
            // compare, and an unrelated, already-dismissed load error must not be raised again.
            guard case .success(let facts) = outcome else { return }
            self.pruneRefusals(facts.raw)
            let readings = facts.raw.applying(self.refusals)
            var rows = facts.rows
            for i in rows.indices {
                if let reading = readings[rows[i].id] { rows[i].isOnline = reading.state.shownOnline }
                if rows[i].kind == .removableVolume {
                    rows[i].isOnline = (try? resolver.resolve(rows[i], volumes: facts.volumes)) != nil
                }
            }
            self.connectableDrives = facts.options
            guard rows != self.sources || facts.volumes != self.latestVolumes else { return }
            await self.refresh(using: facts).value
        }
        readinessTask = next
        return next
    }

    private func pruneRefusals(_ raw: CinemaDriveReadings) {
        refusals = refusals.filter { raw.sources[$0.key]?.stamp == $0.value }
    }

    /// Rebuilds the complete Cinema snapshot off the main actor from SQLite + live watch states + volume availability.
    @discardableResult
    func refresh() -> Task<Void, Never> { refresh(using: nil) }

    private func refresh(using measured: Availability?) -> Task<Void, Never> {
        refreshGeneration &+= 1
        let gen = refreshGeneration, signalWhenMeasured = readinessRun
        refreshTask?.cancel()
        isLoading = true

        let store = self.store, scanner = self.scanner, registry = drivesProvider()
        let resolver = volumeResolver, mounts = mountedSharesProvider, refusals = self.refusals
        let prefs = preferencesProvider().value
        let persistHistory = prefs.persistHistory
        let cinemaPrefs = prefs.cinema
        let posterRevision = artwork.posters.lookupRevision

        let task = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .userInitiated) { () -> Result<(CinemaCatalogInput, CinemaHomeSnapshot, [CinemaEntry], Availability), Error> in
                do {
                    let facts = try measured ?? Self.measure(store: store, scanner: scanner, registry: registry,
                                                              resolver: resolver, mounts: mounts)
                    let input = try store.loadCatalog(persistHistory: persistHistory,
                        readiness: facts.raw.applying(refusals), mountedVolumes: facts.volumes)
                    try Task.checkCancellation()
                    let built = CinemaCatalogBuilder.build(
                        input,
                        filter: CinemaFilter(),
                        persistHistory: persistHistory,
                        preferLocalSourceOverRemote: cinemaPrefs.preferLocalSourceOverRemote
                    )
                    try Task.checkCancellation()
                    // The catalogue already reflects current membership. A failed housekeeping
                    // transaction leaves the old preferences in place for the next refresh.
                    try? store.reconcileFavoriteExclusions(in: built.allTitles, preferences: input.preferences)
                    try Task.checkCancellation()
                    let excluded = (try? store.excludedEntries()) ?? []
                    return .success((input, built, excluded, facts))
                } catch {
                    return .failure(error)
                }
            }
            let loaded = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }

            guard !Task.isCancelled, let self, self.refreshGeneration == gen else { return }
            if self.preferencesProvider().value.persistHistory != persistHistory || self.refusals != refusals {
                _ = self.refresh()
                return
            }
            self.isLoading = false
            switch loaded {
            case .success(let (input, rawSnapshot, excluded, facts)):
                self.pruneRefusals(facts.raw)
                self.latestVolumes = facts.volumes
                self.loadError = nil
                self.sources = input.sources
                self.reconcileReports(with: input.sources)
                self.refreshScanSummaries(from: input)
                self.recomputeLastError()
                self.excludedEntries = excluded
                self.snapshot = self.applyDisplayPreferences(rawSnapshot, preferences: cinemaPrefs)
                self.artwork.replaceCatalog(self.snapshot.allTitles, readAt: posterRevision)
                self.rebuildCuratedIndex(from: input.entries)
                self.connectableDrives = facts.options
                self.recomputeFilteredTitles()
                self.refreshSelectedDetailIfOpen()
                // A newer signal might have compared against the old display while this slower
                // database snapshot was loading. Compare again; don't reload on a no-op signal.
                if signalWhenMeasured != self.readinessRun { _ = self.checkReadiness() }
            case .failure(let error):
                if !(error is CancellationError) {
                    let message = (error as? CinemaError ?? .invalidRecord).localizedDescription
                    self.loadErrorDismissed = false // Even the same message belongs to a new failed load.
                    self.loadError = message
                    // A refresh after a scan failure or action error must not replace its banner with a raw DB error.
                    if self.lastError == nil {
                        self.lastErrorOrigin = .scanOrLoad
                        self.lastError = message
                    }
                }
            }
        }
        refreshTask = task
        return task
    }

    /// Refreshes the list of currently connected WebDAV, QuarkFS, OneDrive, Google Drive, and mounted share
    /// drives that the user can one-click connect to Private Cinema.
    func refreshConnectableDrives() {
        connectableDrives = Self.makeConnectableDrives(sources: sources, registry: drivesProvider(),
                                                      mounts: mountedSharesProvider(), addable: [:])
    }

    private nonisolated static func makeConnectableDrives(sources: [CinemaSource], registry: RemoteDriveRegistry,
        mounts: [URL], addable: [String: Bool]) -> [CinemaConnectableDrive] {
        let existingKeys = Set(sources.map { "\($0.kind.rawValue)|\($0.shareID ?? "")|\($0.path)" })
        var options: [CinemaConnectableDrive] = []
        for provider in registry.providers {
            guard provider.id != VodIdentity.driveID, addable[provider.id] ?? (provider.availability == .ready) else { continue }
            guard let kind = Self.cinemaKind(for: provider) else { continue }
            let rootURL = provider.rootFolder.url
            let added = existingKeys.contains("\(kind.rawValue)|\(provider.id)|\(rootURL.absoluteString)")
                || sources.contains(where: { $0.kind == kind && $0.shareID == provider.id })
            options.append(CinemaConnectableDrive(
                id: provider.id,
                displayName: provider.displayName,
                kind: kind,
                rootURL: rootURL,
                isAlreadyAdded: added
            ))
        }
        for mountURL in mounts {
            let added = sources.contains(where: { $0.kind == .mountedShare && $0.path == mountURL.path })
            options.append(CinemaConnectableDrive(
                id: "share:\(mountURL.path)",
                displayName: mountURL.lastPathComponent,
                kind: .mountedShare,
                rootURL: mountURL,
                isAlreadyAdded: added
            ))
        }
        return options
    }

    // MARK: Source management (Local / USB / Cloud / WebDAV / Mounted Share)

    /// Authorizes a user-selected local folder, USB/external drive folder, or mounted network share folder.
    /// Automatically detects removable volumes by Volume UUID so unplug/replug & mount renames keep working.
    @discardableResult
    func addLocalOrUSBFolder(
        _ folderURL: URL,
        customName: String? = nil,
        scanImmediately: Bool = true
    ) async throws -> CinemaSource {
        let standardized = folderURL.standardizedFileURL
        var source = try volumeResolver.source(for: standardized)
        if let customName = CinemaMetadata.text(customName), !customName.isEmpty {
            source.name = customName
        }
        let priorRegistration = sources.first(where: { $0.id == source.id })?.registrationID
        let existed = sources.contains(where: { $0.id == source.id })
        source = try store.upsertSource(source)
        if !existed || source.registrationID != priorRegistration {
            removeReport(for: source.id)
            nonReportScanErrors.removeValue(forKey: source.id)
            scanSummaries.removeValue(forKey: source.id)
        }
        clearActionErrorIfNeeded()
        recomputeLastError()
        await refresh().value
        if scanImmediately {
            await scanSource(id: source.id)
        }
        return source
    }

    /// Connects an already-configured remote drive (WebDAV, QuarkFS, OneDrive, Google Drive) or subfolder into Cinema.
    @discardableResult
    func addRemoteDriveSource(
        driveID: String,
        kind: CinemaSourceKind,
        folderURL: URL? = nil,
        itemID: String? = nil,
        name: String? = nil,
        scanImmediately: Bool = true
    ) async throws -> CinemaSource {
        guard kind.isRemote else { throw CinemaError.invalidSource }
        let registry = drivesProvider()
        guard let provider = registry.provider(id: driveID), provider.availability == .ready,
              Self.cinemaKind(for: provider) == kind else {
            throw CinemaError.sourceUnavailable
        }
        let base = provider.rootFolder.url
        let resolvedURL = kind == .googleDrive ? base : (folderURL ?? base)
        guard provider.owns(resolvedURL), registry.driveID(of: resolvedURL) == driveID,
              CinemaPath.contains(resolvedURL, in: base, kind: kind) else { throw CinemaError.invalidSource }
        let resolvedName = CinemaMetadata.text(name) ?? provider.displayName
        let pathString = resolvedURL.absoluteString
        let effectiveItemID = kind == .googleDrive ? nil : itemID
        let sourceID = CinemaMetadata.key("remote", kind.rawValue, driveID, pathString, effectiveItemID ?? "")
        let source = CinemaSource(
            id: sourceID,
            kind: kind,
            name: resolvedName.isEmpty ? kind.displayName : resolvedName,
            path: pathString,
            shareID: driveID,
            isOnline: true,
            itemID: effectiveItemID
        )
        let priorRegistration = sources.first(where: { $0.id == source.id })?.registrationID
        let existed = sources.contains(where: { $0.id == source.id })
        let saved = try store.upsertSource(source)
        if !existed || saved.registrationID != priorRegistration {
            removeReport(for: saved.id)
            nonReportScanErrors.removeValue(forKey: saved.id)
            scanSummaries.removeValue(forKey: saved.id)
        }
        clearActionErrorIfNeeded()
        recomputeLastError()
        await refresh().value
        if scanImmediately {
            await scanSource(id: saved.id)
        }
        return saved
    }

    /// Removes a source from Private Cinema. Never touches files on disk, cloud storage, or play history.
    func removeSource(id: String) async throws {
        cancelScan(sourceID: id)
        try store.removeSource(id: id)
        if sourceFilterID == id { sourceFilterID = nil }
        removeReport(for: id)
        nonReportScanErrors.removeValue(forKey: id)
        clearActionErrorIfNeeded()
        recomputeLastError()
        await refresh().value
    }

    /// Scans one Cinema source off the main actor and commits its generation atomically.
    /// Failed, cancelled, offline, or ambiguous empty remote/USB scans preserve the previous snapshot intact.
    func scanSource(id: String) async {
        guard !Task.isCancelled else { return }
        guard let source = sources.first(where: { $0.id == id }) ?? (try? store.sources().first(where: { $0.id == id })) else {
            return
        }
        rollbackFirstFolder(id)
        scanTasks[id]?.cancel()
        let token = UUID()
        scanTokens[id] = token
        scanProgress[id] = CinemaScanProgress()
        scanningSourceIDs.insert(id)

        let onProgress: CinemaScanner.ProgressHandler = { @MainActor [weak self] progress in
            guard !Task.isCancelled, let self, self.scanTokens[id] == token else { return }
            self.scanProgress[id] = progress
        }
        enum ScanWorkerOutcome: Sendable {
            case complete
            case partial(CinemaScanReport)
            case failedReport(CinemaScanReport)
            case failure(Error)
        }
        let scanner = self.scanner, mounts = self.mountedSharesProvider
        let store = self.store
        let onFirstListed: @MainActor @Sendable (CinemaReadinessStamp?) -> Void = { [weak self] observed in
            guard !Task.isCancelled, let self, self.scanTokens[id] == token else { return }
            if let old = self.refusals[id], old == observed {
                self.provisionalRecovery[id] = (token, old)
                self.refusals.removeValue(forKey: id)
            }
            _ = self.checkReadiness()
        }
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.scanTokens[id] == token {
                    self?.scanTokens.removeValue(forKey: id)
                    self?.scanningSourceIDs.remove(id)
                    self?.scanProgress.removeValue(forKey: id)
                    self?.scanTasks.removeValue(forKey: id)
                }
            }
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .utility) { () -> (CinemaSource, CinemaReadinessStamp?, ScanWorkerOutcome) in
                var baseline = source
                var startingStamp: CinemaReadinessStamp?
                func confirmedRefusal() -> CinemaReadinessStamp? {
                    guard !Task.isCancelled, let startingStamp else { return nil }
                    let reading = scanner.readings(for: [baseline], mounts: baseline.kind == .mountedShare ? mounts() : [])
                        .sources[id]
                    return reading?.state == .usable && reading?.stamp == startingStamp ? startingStamp : nil
                }
                do {
                    baseline = try store.scanSnapshot(for: source)
                    let initial = scanner.readings(for: [baseline], mounts: baseline.kind == .mountedShare ? mounts() : [])
                        .sources[id]?.stamp
                    startingStamp = initial
                    let scan = try await scanner.scan(baseline, onFirstListed: { await onFirstListed(initial) },
                                                      onProgress: onProgress)
                    try Task.checkCancellation()
                    let committed = try store.commit(scan, for: baseline, requiringUnchangedScan: true)
                    if scan.isPartial {
                        var reasons: [CinemaScanReason: Int] = [:]
                        for missed in scan.missedPaths { reasons[missed.reason, default: 0] += 1 }
                        let report = CinemaScanReport(
                            sourceID: id,
                            sourceName: baseline.name,
                            outcome: .partial,
                            missedFolders: scan.missedFolderCount,
                            reasons: reasons,
                            keptEntries: committed.keptEntries,
                            finishedAt: Date()
                        )
                        return (baseline, reasons[.signInNeeded] != nil ? confirmedRefusal() : nil, .partial(report))
                    }
                    return (baseline, nil, .complete)
                } catch let listingError as CinemaScanListingError {
                    do {
                        // A provider may finish with a typed failure after cancellation. Retiring
                        // the UI token does not authorize the detached worker to mutate the source.
                        try Task.checkCancellation()
                        if listingError.reason == .signInNeeded || listingError.reason == .notRunning {
                            try store.setOnline(false, sourceID: id, matching: baseline)
                        } else {
                            guard try store.scanSnapshotIsCurrent(baseline) else { throw CinemaError.staleSource }
                        }
                        let existing = (try? store.visibleScannedEntryCount(for: id)) ?? 0
                        let report = CinemaScanReport(
                            sourceID: id,
                            sourceName: baseline.name,
                            outcome: .failed,
                            missedFolders: 0,
                            reasons: [listingError.reason: 1],
                            keptEntries: existing,
                            finishedAt: Date()
                        )
                        return (baseline, listingError.reason == .signInNeeded ? confirmedRefusal() : nil, .failedReport(report))
                    } catch {
                        return (baseline, nil, .failure(error))
                    }
                } catch {
                    return (baseline, nil, .failure(error))
                }
            }
            let (baseline, refused, outcome) = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }

            guard !Task.isCancelled, let self, self.scanTokens[id] == token else { return }
            if case .failure(let error) = outcome, error is CancellationError {
                self.rollbackFirstFolder(id)
                await self.checkReadiness().value
                return
            }
            self.provisionalRecovery.removeValue(forKey: id)
            if let refused { self.refusals[id] = refused }
            self.scanProgress.removeValue(forKey: id)
            switch outcome {
            case .complete:
                self.removeReport(for: id)
                self.nonReportScanErrors.removeValue(forKey: id)
                self.recordScanError(nil, source: source)
                self.recomputeLastError()
                await self.refresh().value
            case .partial(let report):
                self.installReport(report, source: baseline)
                await self.refresh().value // membership, scan date and kept entries may also have changed
            case .failedReport(let report):
                self.installReport(report, source: baseline)
                await self.checkReadiness().value
            case .failure(let error):
                guard !(error is CancellationError) else { return }
                let cinemaError = error as? CinemaError
                do {
                    switch cinemaError {
                    case .offlineVolume(_)?, .sourceUnavailable?:
                        try store.setOnline(false, sourceID: id, matching: baseline)
                    case .staleSource?:
                        throw CinemaError.staleSource
                    default:
                        guard try store.scanSnapshotIsCurrent(baseline) else { throw CinemaError.staleSource }
                    }
                } catch {
                    // A scan for a replaced source must not leave its error on the new registration.
                    await self.checkReadiness().value
                    return
                }
                let message = cinemaError?.localizedDescription ?? FL("影院扫描失败")
                self.removeReport(for: id)
                let floor = max(self.scanReports.values.map(\.finishedAt).max() ?? .distantPast,
                                self.nonReportScanErrors.values.map(\.at).max() ?? .distantPast)
                let now = Date()
                self.nonReportScanErrors[id] = (message, now > floor ? now : floor.addingTimeInterval(0.001))
                self.knownRegistrations[id] = baseline.registrationID
                self.recordScanError(message, source: baseline)
                self.lastErrorOrigin = .scanOrLoad
                self.recomputeLastError()
                await self.checkReadiness().value
            }
        }
        scanTasks[id] = task
        await withTaskCancellationHandler { await task.value } onCancel: { [weak self] in
            task.cancel()
            // An uncooperative provider can still be inside its listing. Retire the visible
            // generation now, but never clear a replacement that acquired this ID first.
            Task { @MainActor in
                guard let self, self.scanTokens[id] == token else { return }
                self.cancelScan(sourceID: id)
            }
        }
    }

    private func installReport(_ incoming: CinemaScanReport, source: CinemaSource) {
        let floor = max(scanReports.values.map(\.finishedAt).max() ?? .distantPast,
                        nonReportScanErrors.values.map(\.at).max() ?? .distantPast)
        let finishedAt = incoming.finishedAt > floor ? incoming.finishedAt : floor.addingTimeInterval(0.001)
        let report = CinemaScanReport(
            sourceID: incoming.sourceID,
            sourceName: incoming.sourceName,
            outcome: incoming.outcome,
            missedFolders: incoming.missedFolders,
            reasons: incoming.reasons,
            keptEntries: incoming.keptEntries,
            finishedAt: finishedAt
        )
        scanReports[report.sourceID] = report
        dismissedReportSourceIDs.remove(report.sourceID)
        nonReportScanErrors.removeValue(forKey: report.sourceID)
        knownRegistrations[report.sourceID] = source.registrationID
        recordScanError(report.shortMessage, source: source)
        lastErrorOrigin = .scanOrLoad
        recomputeLastError()
    }

    private func removeReport(for sourceID: String) {
        scanReports.removeValue(forKey: sourceID)
        dismissedReportSourceIDs.remove(sourceID)
    }

    private func reconcileReports(with currentSources: [CinemaSource]) {
        let byID = Dictionary(uniqueKeysWithValues: currentSources.map { ($0.id, $0) })
        let trackedIDs = Set(scanReports.keys).union(nonReportScanErrors.keys)
        for id in trackedIDs {
            guard let current = byID[id] else {
                removeReport(for: id)
                nonReportScanErrors.removeValue(forKey: id)
                continue
            }
            if let prior = knownRegistrations[id], prior != current.registrationID {
                removeReport(for: id)
                nonReportScanErrors.removeValue(forKey: id)
                scanSummaries.removeValue(forKey: id)
            }
        }
        for source in currentSources {
            if let prior = knownRegistrations[source.id], prior != source.registrationID {
                scanSummaries.removeValue(forKey: source.id)
            }
        }
        knownRegistrations = Dictionary(uniqueKeysWithValues: currentSources.map { ($0.id, $0.registrationID) })
    }

    private func recomputeLastError() {
        guard lastErrorOrigin == .scanOrLoad else { return }
        let newest = scanReports.values
            .filter { !dismissedReportSourceIDs.contains($0.sourceID) }
            .max { a, b in
                if a.finishedAt != b.finishedAt { return a.finishedAt < b.finishedAt }
                return a.sourceID < b.sourceID
            }
        let newestOther = newestOrdinaryScanError?.value
        if let newest, let other = newestOther {
            lastError = other.at > newest.finishedAt ? other.message : newest.message
        } else {
            lastError = newest?.message ?? newestOther?.message ?? undismissedLoadError
        }
    }

    private func refreshScanSummaries(from input: CinemaCatalogInput) {
        var counts: [String: Int] = [:]
        for entry in input.entries {
            if let id = entry.sourceID { counts[id, default: 0] += 1 }
        }
        var next: [String: CinemaSourceScanSummary] = [:]
        for source in input.sources {
            let summaryError = scanReports[source.id]?.shortMessage ?? scanSummaries[source.id]?.lastError
            next[source.id] = .init(entryCount: counts[source.id, default: 0],
                                     lastScannedAt: source.lastScannedAt,
                                     lastError: summaryError)
        }
        if next != scanSummaries { scanSummaries = next }
    }

    private func recordScanError(_ error: String?, source: CinemaSource) {
        let prior = scanSummaries[source.id]
        scanSummaries[source.id] = .init(entryCount: prior?.entryCount ?? 0,
                                         lastScannedAt: prior?.lastScannedAt ?? source.lastScannedAt,
                                         lastError: error)
    }

    /// Scans all registered Cinema sources (QuarkFS serializes itself via `CinemaQuarkLane`).
    func scanAllSources() async {
        let epoch = scanEpoch
        let current = sources.isEmpty ? ((try? store.sources()) ?? []) : sources
        for source in current {
            if Task.isCancelled || epoch != scanEpoch { break }
            await scanSource(id: source.id)
        }
    }

    private func rollbackFirstFolder(_ id: String) {
        if let pending = provisionalRecovery.removeValue(forKey: id), scanTokens[id] == pending.token {
            refusals[id] = pending.stamp
        }
    }

    /// Cancels an active scan for `sourceID`, or all active scans when `sourceID` is nil.
    func cancelScan(sourceID: String? = nil, checkAfter: Bool = true) {
        let affected = sourceID.map { [$0] } ?? Array(scanTokens.keys)
        let hadScan = affected.contains { scanTokens[$0] != nil }
        for id in affected { rollbackFirstFolder(id) }
        defer { if checkAfter && hadScan { _ = checkReadiness() } }
        if let sourceID {
            scanTokens.removeValue(forKey: sourceID)
            scanTasks.removeValue(forKey: sourceID)?.cancel()
            scanningSourceIDs.remove(sourceID)
            scanProgress.removeValue(forKey: sourceID)
        } else {
            scanEpoch &+= 1
            autoScanTask?.cancel(); autoScanTask = nil
            scanTokens.removeAll()
            for task in scanTasks.values { task.cancel() }
            scanTasks.removeAll()
            scanningSourceIDs.removeAll()
            scanProgress.removeAll()
        }
    }

    // MARK: Add and remove local files, remote files, online-video titles, and creator items

    /// Adds a single local or USB video file directly into Cinema without requiring a full folder scan.
    @discardableResult
    func addLocalFile(_ fileURL: URL) async throws -> CinemaEntry {
        let standardized = fileURL.standardizedFileURL
        let folder = standardized.deletingLastPathComponent()
        let owner = try existingLocalSourceCovering(standardized) ?? {
            let created = try volumeResolver.source(for: folder)
            try store.upsertSource(created)
            return created
        }()
        let entry = try CinemaEntry.localFile(standardized, source: owner, volumeResolver: volumeResolver)
        try store.addManualEntry(entry)
        clearDisplayedError()
        lastNotice = FL("已添加到影院")
        await refresh().value
        return entry
    }

    /// Adds a single video file from an already-connected WebDAV / QuarkFS / OneDrive / Google Drive share into Cinema.
    @discardableResult
    func addRemoteFile(
        driveID: String,
        kind: CinemaSourceKind,
        entry remoteEntry: NetworkShareEntry,
        sourceName: String? = nil
    ) async throws -> CinemaEntry {
        guard kind.isRemote else { throw CinemaError.invalidSource }
        let registry = drivesProvider()
        guard let provider = registry.provider(id: driveID), provider.availability == .ready,
              Self.cinemaKind(for: provider) == kind, provider.owns(remoteEntry.url),
              registry.driveID(of: remoteEntry.url) == driveID else { throw CinemaError.sourceUnavailable }
        let stable = provider.stableSource(for: remoteEntry)
        let stableURL = stable.url
        guard stable.driveID == driveID, provider.owns(stableURL),
              registry.driveID(of: stableURL) == driveID,
              CinemaPath.contains(stableURL, in: provider.rootFolder.url, kind: kind) else { throw CinemaError.unsafePath }
        let owner: CinemaSource
        if let existing = sources.first(where: {
            guard $0.kind == kind, $0.shareID == driveID else { return false }
            if $0.path.isEmpty { return true }
            guard let root = URL(string: $0.path) else { return false }
            return CinemaPath.contains(stableURL, in: root, kind: kind)
        }) {
            owner = existing
        } else {
            let rootURL = provider.rootFolder.url
            owner = try await addRemoteDriveSource(
                driveID: driveID,
                kind: kind,
                folderURL: rootURL,
                name: sourceName ?? provider.displayName,
                scanImmediately: false
            )
        }
        let item = try CinemaEntry.remoteFile(stableURL, source: owner, name: remoteEntry.name)
        try store.addManualEntry(item)
        clearDisplayedError()
        lastNotice = FL("已添加到影院")
        await refresh().value
        return item
    }

    /// Adds an online-video title from search or detail to Private Cinema.
    /// Stores only a secret-free `CinemaVODSnapshot` (never stream URLs, tokens, or CMS endpoints).
    @discardableResult
    func addVodTitle(_ title: VodTitle, preferredOffer: VodOffer? = nil) async throws -> CinemaEntry {
        let snapshot = CinemaVODSnapshot(title, preferredOffer: preferredOffer)
        let entry = CinemaEntry.vod(snapshot)
        try store.addManualEntry(entry)
        clearDisplayedError()
        lastNotice = FL("已添加到影院")
        await refresh().value
        return entry
    }

    /// Adds a creator feed item (RSS, Atom or JSON Feed) to Private Cinema.
    /// Stores only a secret-free `CinemaCreatorSnapshot` (never raw feed/media/original URLs).
    @discardableResult
    func addCreatorItem(feed: CreatorFeedListing, item: CreatorItemListing) async throws -> CinemaEntry {
        let snapshot = CinemaCreatorSnapshot(feed: feed, item: item)
        let entry = CinemaEntry.creator(snapshot)
        try store.addManualEntry(entry)
        clearDisplayedError()
        lastNotice = FL("已添加到影院")
        await refresh().value
        return entry
    }

    /// Fast O(1) check so VOD views can show an "已在影院" badge or toggle button.
    func isVodTitleInCinema(_ titleKey: String) -> Bool {
        vodTitleKeysInCinema.contains(titleKey)
    }

    /// Fast O(1) check so Creator feed views can show an "已在影院" badge or toggle button.
    func isCreatorItemInCinema(feedID: UUID, itemID: String) -> Bool {
        creatorKeysInCinema.contains("\(feedID.uuidString):\(itemID)")
    }

    /// Removes a title (and all of its constituent entries) from Private Cinema.
    /// Manual entries are deleted; scanned entries receive durable exclusion tombstones so rescans never
    /// resurrect them. Never deletes user files on disk or remote drives.
    func removeFromCinema(title: CinemaTitle) async throws {
        try store.removeEntries(ids: title.entries.map(\.id))
        if selectedTitle?.id == title.id { closeDetail() }
        clearDisplayedError()
        lastNotice = FL("已从影院移除")
        await refresh().value
    }

    /// Removes one individual entry (e.g. a single copy or VOD entry) from Private Cinema.
    func removeEntry(id: String) async throws {
        try store.removeEntry(id: id)
        clearDisplayedError()
        lastNotice = FL("已从影院移除")
        await refresh().value
    }

    /// Restores a previously excluded scanned entry back into Private Cinema.
    func restoreExcluded(entryID: String) async throws {
        try store.restoreExcluded(entryID: entryID)
        clearDisplayedError()
        await refresh().value
    }

    /// Restores all excluded entries back into Private Cinema.
    func restoreAllExcluded() async throws {
        try store.restoreAllExcluded()
        clearDisplayedError()
        await refresh().value
    }

    // MARK: Personalization (My List, Category Override, Custom Tags)

    func setInMyList(_ inList: Bool, for title: CinemaTitle) async throws {
        var pref = try store.preference(forTitleID: title.id) ?? CinemaTitlePreference(
            titleID: title.id,
            isPinned: title.isPinned,
            category: nil,
            tags: title.tags
        )
        pref.isPinned = inList
        let current = snapshot.allTitles.first { $0.id == title.id } ?? title
        pref.excludesFavoriteFromMyList = !inList && current.isFavorite ? true : nil
        pref.excludedThroughFavoriteID = pref.excludesFavoriteFromMyList == true ? current.latestFavoriteID : nil
        try store.setPreference(pref)
        await refresh().value
    }

    func toggleMyList(for title: CinemaTitle) async throws {
        let current = snapshot.allTitles.first { $0.id == title.id } ?? title
        try await setInMyList(!current.inMyList, for: current)
    }

    func setCustomCategory(_ category: CinemaMediaCategory?, for title: CinemaTitle) async throws {
        var pref = (try? store.preference(forTitleID: title.id)) ?? CinemaTitlePreference(
            titleID: title.id,
            isPinned: title.isPinned,
            category: nil,
            tags: title.tags
        )
        pref.category = category
        try store.setPreference(pref)
        await refresh().value
    }

    func setCustomTags(_ tags: [String], for title: CinemaTitle) async throws {
        var pref = (try? store.preference(forTitleID: title.id)) ?? CinemaTitlePreference(
            titleID: title.id,
            isPinned: title.isPinned,
            category: nil,
            tags: []
        )
        pref.tags = tags
        try store.setPreference(pref)
        await refresh().value
    }

    // MARK: Detail, playback & watch state

    func artworkOrigin(for id: CinemaTitle.ID) -> CinemaArtworkOrigin? {
        artwork.artworkOrigin(for: id)
    }

    func onlineLookupState(for id: CinemaTitle.ID) -> CinemaOnlineLookupState {
        artwork.onlineLookupState(for: id)
    }

    func retryOnlineLookup(for id: CinemaTitle.ID) {
        artwork.retryOnlineLookup(for: id)
    }

    func openDetail(for title: CinemaTitle) {
        artwork.register(title)
        detailTask?.cancel()
        detailTask = nil
        selectedTitle = title
        selectedDetail = detailService.detail(
            for: title,
            sources: sources,
            vodStore: title.entries.contains { $0.vod != nil } ? vodStoreProvider() : nil,
            creatorFeeds: cachedCreatorFeeds
        )
        if let vod = selectedDetail?.vodDetail?.snapshot, let vodStore = vodStoreProvider(), vodStore.isEnabled {
            detailTask = Task { @MainActor [weak self] in
                guard !Task.isCancelled else { return }
                _ = await self?.detailService.hydrateVodDetail(for: vod, using: vodStore)
                guard !Task.isCancelled, self?.selectedTitle?.id == title.id else { return }
                self?.refreshSelectedDetailIfOpen()
            }
        }
        if selectedDetail?.creatorDetail != nil, let loader = creatorFeedsLoader {
            detailTask = Task { @MainActor [weak self] in
                guard !Task.isCancelled else { return }
                let feeds = await loader()
                guard !Task.isCancelled, let self, self.selectedTitle?.id == title.id else { return }
                self.cachedCreatorFeeds = feeds
                self.refreshSelectedDetailIfOpen()
            }
        }
    }

    func closeDetail() {
        detailTask?.cancel(); detailTask = nil
        selectedTitle = nil
        selectedDetail = nil
    }

    /// Plays `title` using its active primary copy (or VOD/Creator handler), resuming saved progress unless `fromStart` is true.
    @discardableResult
    func play(_ title: CinemaTitle, fromStart: Bool = false) async -> Bool {
        guard let entry = title.primaryEntry else {
            setActionError(FL("无法打开所选影片"))
            return false
        }
        return await playEntry(entry, in: title, fromStart: fromStart)
    }

    /// Plays a specific episode or alternate source copy of `title`.
    @discardableResult
    func playEntry(_ entry: CinemaEntry, in title: CinemaTitle, fromStart: Bool = false) async -> Bool {
        playRun &+= 1
        let request = playRun
        clearDisplayedError()

        if let vod = entry.vod {
            let ok = await playVodHandler(vod, entry.episode, fromStart)
            if !ok, lastErrorOrigin != .action {
                setActionError(vodStoreProvider()?.isEnabled != true ? FL("请先在设置中启用影视功能") : FL("无法打开所选影片"))
            }
            return ok
        }

        if let creator = entry.creator {
            let ok = await playCreatorHandler(creator, false)
            if !ok, lastErrorOrigin != .action {
                setActionError(FL("无法打开所选影片"))
            }
            return ok
        }

        let queuesEpisodes = title.category == .series || title.category == .anime || entry.episode != nil
        let relevant = queuesEpisodes ? title.entries + [entry] : [entry]
        let context = await playbackContext(for: relevant, isCurrent: { request == playRun })
        guard !Task.isCancelled, playRun == request else { return false }
        guard let context, let sourceID = entry.sourceID, let source = context.sources[sourceID] else {
            setActionError(CinemaError.sourceUnavailable.localizedDescription)
            return false
        }

        let resolvedURL: URL
        do {
            resolvedURL = try checkedURL(for: entry, in: source, mounts: context.mounts)
        } catch {
            setActionError(error.localizedDescription)
            return false
        }

        let prefs = preferencesProvider().value
        let resumeTime: Double?
        if fromStart || !prefs.persistHistory || !prefs.resumePlayback {
            resumeTime = 0
        } else if entry.id == title.primaryEntryID, entry.duration > 0,
                  let progress = title.watchProgress, progress > 0, progress < 1,
                  HomeRules.isResumable(position: progress * entry.duration, duration: entry.duration) {
            resumeTime = progress * entry.duration
        } else if entry.isResumable, entry.resumePosition > 0 {
            resumeTime = entry.resumePosition
        } else {
            resumeTime = nil
        }

        // Load sibling episodes into the playback queue when playing a series / anime.
        if let playlist = playlistProvider(), queuesEpisodes {
            let queueSources = resolvedEpisodeQueue(for: title, activeEntry: entry, activeURL: resolvedURL,
                                                    context: context)
            if queueSources.count > 1 {
                playlist.load(sources: queueSources)
                if let current = queueSources.first(where: { $0.url == resolvedURL }) {
                    playlist.setCurrent(current)
                }
            }
        }

        opener(FlayerOpenRequest(source: .url(resolvedURL), startTime: resumeTime))
        return true
    }

    /// Marks all resolvable file entries of `title` as watched or unwatched in `MediaLibrary`.
    /// Respects `persistHistory == false` (refuses without writing to history).
    @discardableResult
    func markWatched(_ title: CinemaTitle, watched: Bool) async -> Bool {
        let persistHistory = preferencesProvider().value.persistHistory
        guard persistHistory else {
            setActionError(FL("记录播放历史已关闭"))
            return false
        }
        let request = markRun
        let previous = markTail
        // Measurements can overlap, but writes keep click order, including two marks
        // of the same film. Neither a play nor a detail transition invalidates a mark.
        let mark = Task { @MainActor in
            await finishMark(title, watched: watched, request: request, after: previous)
        }
        markTail = mark
        let marked = await withTaskCancellationHandler { await mark.value } onCancel: { mark.cancel() }
        if marked, request == markRun, !Task.isCancelled { await refresh().value }
        return marked
    }

    private func finishMark(_ title: CinemaTitle, watched: Bool, request: UInt64,
                            after previous: Task<Bool, Never>?) async -> Bool {
        let context = await playbackContext(for: title.entries, isCurrent: { request == markRun }, after: previous)
        guard !Task.isCancelled, request == markRun else { return false }
        guard preferencesProvider().value.persistHistory else {
            setActionError(FL("记录播放历史已关闭"))
            return false
        }
        guard let context else {
            setActionError(FL("无法更新观看状态"))
            return false
        }
        let sourceMap = context.sources
        var targets: [MediaSource] = []
        var seen = Set<String>()
        for entry in title.entries where entry.vod == nil && entry.creator == nil {
            guard let sourceID = entry.sourceID, let source = sourceMap[sourceID] else { continue }
            guard let url = try? checkedURL(for: entry, in: source, mounts: context.mounts) else { continue }
            let key = url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
            guard seen.insert(key).inserted else { continue }
            var mediaSource = MediaSource(url: url, kind: url.isFileURL ? .file : .url, title: entry.title)
            if source.kind.isRemote { mediaSource.driveID = source.shareID }
            targets.append(mediaSource)
        }
        guard !targets.isEmpty else {
            setActionError(FL("无法更新观看状态"))
            return false
        }
        let result = library.setWatched(targets, watched: watched, persistHistory: true)
        if result.marked.isEmpty {
            setActionError(FL("无法更新观看状态"))
            return false
        }
        clearDisplayedError()
        return true
    }

    private func setActionError(_ message: String) {
        lastErrorOrigin = .action
        lastError = message
    }

    /// Clearing an action must not keep its precedence or dismiss a report that is still visible.
    private func clearDisplayedError() {
        lastErrorOrigin = .scanOrLoad
        lastError = nil
    }

    func clearActionErrorIfNeeded() {
        if lastErrorOrigin == .action {
            clearDisplayedError()
        }
    }

    func resetFilters() {
        setShelfScope(nil)
        filter = CinemaFilter()
        sourceFilterID = nil
        myListOnly = false
        unwatchedOnly = false
    }

    // MARK: Private helpers

    private func recomputeFilteredTitles() {
        if shelfScope == .creatorPicks, !preferencesProvider().value.allowsVod(.creatorSubscriptions) { shelfScope = nil }
        var result = CinemaCatalogBuilder.filtered(snapshot.allTitles, by: filter, shelfScope: shelfScope)
        if let sourceFilterID {
            result = result.filter { title in
                title.entries.contains { $0.sourceID == sourceFilterID }
            }
        }
        if myListOnly {
            result = result.filter(\.inMyList)
        }
        if unwatchedOnly {
            result = result.filter { $0.lastPlayedAt == nil && $0.watchProgress == nil }
        }
        filteredTitles = result
    }

    private func applyDisplayPreferences(_ raw: CinemaHomeSnapshot, preferences: CinemaPreferences) -> CinemaHomeSnapshot {
        var out = raw
        if !preferences.showOfflineVolumeTitles {
            let visible: (CinemaTitle) -> Bool = { title in
                if case .offlineVolume = title.availability { return false }
                return true
            }
            out.allTitles = out.allTitles.filter(visible)
            out.continueWatching = out.continueWatching.filter(visible)
            out.heroCandidates = out.heroCandidates.filter { visible($0.title) }
            out.shelves = out.shelves.compactMap { shelf in
                let kept = shelf.titles.filter(visible)
                return kept.isEmpty ? nil : CinemaShelf(id: shelf.id, title: shelf.title, titles: kept, kind: shelf.kind)
            }
        }
        if !preferences.showSourceShelves {
            out.shelves = out.shelves.filter { shelf in
                if case .source = shelf.kind { return false }
                return true
            }
        }
        return out
    }

    private func rebuildCuratedIndex(from entries: [CinemaEntry]) {
        vodTitleKeysInCinema = Set(entries.compactMap { $0.vod?.titleKey })
        creatorKeysInCinema = Set(entries.compactMap { entry -> String? in
            guard let creator = entry.creator else { return nil }
            return "\(creator.feedID.uuidString):\(creator.itemID)"
        })
    }

    private func refreshSelectedDetailIfOpen() {
        guard let currentID = selectedTitle?.id else { return }
        guard let updated = snapshot.allTitles.first(where: { $0.id == currentID }) else {
            closeDetail()
            return
        }
        selectedTitle = updated
        selectedDetail = detailService.detail(
            for: updated,
            sources: sources,
            vodStore: updated.entries.contains { $0.vod != nil } ? vodStoreProvider() : nil,
            creatorFeeds: cachedCreatorFeeds
        )
    }

    private func existingLocalSourceCovering(_ fileURL: URL) -> CinemaSource? {
        for source in sources where !source.kind.isRemote {
            guard let root = try? volumeResolver.resolve(source),
                  CatalogDisk.relative(fileURL, to: root) != nil else { continue }
            return source
        }
        return nil
    }

    private struct PlaybackSources: Sendable {
        let sources: [String: CinemaSource]
        let mounts: [URL]
    }

    /// The same live evidence used by the page, sampled once per involved drive.
    /// Never borrow a newly registered drive with an old title's source ID.
    private func playbackContext(for entries: [CinemaEntry], isCurrent: () -> Bool,
                                 after previousMark: Task<Bool, Never>? = nil) async -> PlaybackSources? {
        let ids = Set(entries.compactMap(\.sourceID))
        let previous = Dictionary(uniqueKeysWithValues: sources.filter { ids.contains($0.id) }.map { ($0.id, $0) })
        let scanner = self.scanner, store = self.store, mounts = mountedSharesProvider
        let worker = Task.detached(priority: .userInitiated) {
            let rows = try store.sources().filter { ids.contains($0.id) }
            let mounted = rows.contains { $0.kind == .mountedShare } ? mounts() : []
            return (rows, mounted, scanner.readings(for: rows, mounts: mounted))
        }
        let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
        if let previousMark { _ = await previousMark.value }
        guard !Task.isCancelled, isCurrent(), case .success(let (rows, mounted, raw)) = result else { return nil }
        let readings = raw.applying(refusals)
        var map: [String: CinemaSource] = [:]
        var changed = false
        for var row in rows {
            guard let old = previous[row.id], row.registrationID == old.registrationID,
                  sources.contains(where: { $0.id == row.id && $0.registrationID == row.registrationID }) else {
                changed = true; continue
            }
            if let reading = readings[row.id] {
                guard reading.stamp.revision == scanner.readinessRevision else { changed = true; continue }
                row.isOnline = reading.state.allowsOpening
                if old.isOnline != reading.state.shownOnline { changed = true }
            }
            map[row.id] = row
        }
        if changed || map.count != previous.count { _ = checkReadiness() }
        return PlaybackSources(sources: map, mounts: mounted)
    }

    /// A URL-only open must still belong to the configured drive selected when
    /// this copy was indexed. Do not fall through to another provider or raw HTTP.
    private func checkedURL(for entry: CinemaEntry, in source: CinemaSource, mounts: [URL]) throws -> URL {
        if source.kind == .mountedShare && !source.isOnline { throw CinemaError.sourceUnavailable }
        let url = try volumeResolver.resolve(entry, in: source, mountedShares: mounts)
        if source.kind.isRemote {
            let registry = drivesProvider()
            guard let id = source.shareID, let provider = registry.provider(id: id),
                  Self.cinemaKind(for: provider) == source.kind,
                  provider.owns(url), registry.driveID(of: url) == id else { throw CinemaError.sourceUnavailable }
        }
        return url
    }

    private func resolvedEpisodeQueue(for title: CinemaTitle, activeEntry: CinemaEntry, activeURL: URL,
                                      context: PlaybackSources) -> [MediaSource] {
        let sourceMap = context.sources
        var liveTitle = title
        for i in liveTitle.entries.indices {
            if let id = liveTitle.entries[i].sourceID,
               let source = sourceMap[id], source.kind.isRemote || source.kind == .mountedShare {
                liveTitle.entries[i].isAvailable = source.isOnline
            }
        }
        let episodes = detailService.detail(for: liveTitle, sources: Array(sourceMap.values)).episodes
        var queue: [MediaSource] = []
        var seenURLs = Set<String>()
        for preferred in episodes {
            let activeUnit = (activeEntry.episode ?? 0) > 0 && preferred.episode == activeEntry.episode
                && (preferred.season ?? 1) == (activeEntry.season ?? 1)
            let ep = activeUnit ? activeEntry : preferred
            let url: URL?
            if ep.id == activeEntry.id {
                url = activeURL
            } else if let sid = ep.sourceID, let src = sourceMap[sid] {
                url = try? checkedURL(for: ep, in: src, mounts: context.mounts)
            } else {
                url = nil
            }
            guard let url else { continue }
            let key = url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
            guard seenURLs.insert(key).inserted else { continue }
            var mediaSource = MediaSource(url: url, kind: url.isFileURL ? .file : .url, title: ep.title)
            if let sid = ep.sourceID, let src = sourceMap[sid], src.kind.isRemote {
                mediaSource.driveID = src.shareID
            }
            queue.append(mediaSource)
        }
        return queue
    }

    private nonisolated static func cinemaKind(for provider: any RemoteDriveProvider) -> CinemaSourceKind? {
        CinemaLiveRemoteListing.cinemaKind(for: provider)
    }
}
