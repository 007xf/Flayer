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
    private(set) var lastNotice: String?
    private(set) var scanSummaries: [String: CinemaSourceScanSummary] = [:]

    func clearLastError() { lastError = nil }
    func clearLastNotice() { lastNotice = nil }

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
    @ObservationIgnored private let mountedSharesProvider: @MainActor () -> [URL]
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
    @ObservationIgnored private var scanEpoch: UInt64 = 0
    @ObservationIgnored private var autoScanTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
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
        mountedSharesProvider: @escaping @MainActor () -> [URL] = { NetworkShareBrowser.mountedNetworkVolumes() },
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
            remoteListing: CinemaLiveRemoteListing(registry: drivesProvider())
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
            self.lastError = CinemaError.invalidRecord.localizedDescription
        }
    }

    deinit {
        refreshTask?.cancel()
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
        guard !started else { return }
        started = true

        volumeMonitor.start { [weak self] _ in
            guard let self else { return }
            _ = self.refresh()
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
        volumeMonitor.stop()
        refreshGeneration &+= 1
        isLoading = false
        refreshTask?.cancel(); refreshTask = nil
        watchTask?.cancel(); watchTask = nil
        preferenceTask?.cancel(); preferenceTask = nil
        detailTask?.cancel(); detailTask = nil
        cancelScan()
        artwork.clearRemoteCache()
    }

    /// Rebuilds the complete Cinema snapshot off the main actor from SQLite + live watch states + volume availability.
    @discardableResult
    func refresh() -> Task<Void, Never> {
        refreshGeneration &+= 1
        let gen = refreshGeneration
        refreshTask?.cancel()
        isLoading = true

        let store = self.store
        let prefs = preferencesProvider().value
        let persistHistory = prefs.persistHistory
        let cinemaPrefs = prefs.cinema
        let posterRevision = artwork.posters.lookupRevision

        let task = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .userInitiated) { () -> Result<(CinemaCatalogInput, CinemaHomeSnapshot, [CinemaEntry]), Error> in
                do {
                    let input = try store.loadCatalog(persistHistory: persistHistory)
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
                    return .success((input, built, excluded))
                } catch {
                    return .failure(error)
                }
            }
            let loaded = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }

            guard !Task.isCancelled, let self, self.refreshGeneration == gen else { return }
            if self.preferencesProvider().value.persistHistory != persistHistory {
                _ = self.refresh()
                return
            }
            self.isLoading = false
            switch loaded {
            case .success(let (input, rawSnapshot, excluded)):
                self.sources = input.sources
                self.refreshScanSummaries(from: input)
                self.excludedEntries = excluded
                self.snapshot = self.applyDisplayPreferences(rawSnapshot, preferences: cinemaPrefs)
                self.artwork.replaceCatalog(self.snapshot.allTitles, readAt: posterRevision)
                self.rebuildCuratedIndex(from: input.entries)
                self.refreshConnectableDrives()
                self.recomputeFilteredTitles()
                self.refreshSelectedDetailIfOpen()
            case .failure(let error):
                if !(error is CancellationError) {
                    // A refresh after a scan failure must not replace its safe banner with a raw DB error.
                    self.lastError = self.lastError ?? (error as? CinemaError ?? .invalidRecord).localizedDescription
                }
            }
        }
        refreshTask = task
        return task
    }

    /// Refreshes the list of currently connected WebDAV, QuarkFS, OneDrive, Google Drive, and mounted share
    /// drives that the user can one-click connect to Private Cinema.
    func refreshConnectableDrives() {
        let existingKeys = Set(sources.map { "\($0.kind.rawValue)|\($0.shareID ?? "")|\($0.path)" })
        var options: [CinemaConnectableDrive] = []
        for provider in drivesProvider().providers {
            guard provider.availability == .ready, provider.id != VodIdentity.driveID else { continue }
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
        for mountURL in mountedSharesProvider() {
            let added = sources.contains(where: { $0.kind == .mountedShare && $0.path == mountURL.path })
            options.append(CinemaConnectableDrive(
                id: "share:\(mountURL.path)",
                displayName: mountURL.lastPathComponent,
                kind: .mountedShare,
                rootURL: mountURL,
                isAlreadyAdded: added
            ))
        }
        connectableDrives = options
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
        source = try store.upsertSource(source)
        lastError = nil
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
        let saved = try store.upsertSource(source)
        lastError = nil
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
        lastError = nil
        await refresh().value
    }

    /// Scans one Cinema source off the main actor and commits its generation atomically.
    /// Failed, cancelled, offline, or ambiguous empty remote/USB scans preserve the previous snapshot intact.
    func scanSource(id: String) async {
        guard !Task.isCancelled else { return }
        guard let source = sources.first(where: { $0.id == id }) ?? (try? store.sources().first(where: { $0.id == id })) else {
            return
        }
        scanTasks[id]?.cancel()
        let token = UUID()
        scanTokens[id] = token
        scanProgress[id] = CinemaScanProgress()
        scanningSourceIDs.insert(id)
        lastError = nil

        let onProgress: CinemaScanner.ProgressHandler = { @MainActor [weak self] progress in
            guard !Task.isCancelled, let self, self.scanTokens[id] == token else { return }
            self.scanProgress[id] = progress
        }
        let scanner = self.scanner
        let store = self.store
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
            let worker = Task.detached(priority: .utility) { () -> (CinemaSource, Result<Int, Error>) in
                var baseline = source
                do {
                    baseline = try store.scanSnapshot(for: source)
                    let entries = try await scanner.scan(baseline, onProgress: onProgress)
                    try Task.checkCancellation()
                    try store.commit(entries, for: baseline, requiringUnchangedScan: true)
                    return (baseline, .success(entries.count))
                } catch {
                    return (baseline, .failure(error))
                }
            }
            let (baseline, outcome) = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }

            guard !Task.isCancelled, let self, self.scanTokens[id] == token else { return }
            self.scanProgress.removeValue(forKey: id)
            switch outcome {
            case .success:
                self.recordScanError(nil, source: source)
                await self.refresh().value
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
                    await self.refresh().value
                    return
                }
                let message = cinemaError?.localizedDescription ?? FL("影院扫描失败")
                self.recordScanError(message, source: baseline)
                self.lastError = message
                await self.refresh().value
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

    private func refreshScanSummaries(from input: CinemaCatalogInput) {
        var counts: [String: Int] = [:]
        for entry in input.entries {
            if let id = entry.sourceID { counts[id, default: 0] += 1 }
        }
        var next: [String: CinemaSourceScanSummary] = [:]
        for source in input.sources {
            next[source.id] = .init(entryCount: counts[source.id, default: 0],
                                     lastScannedAt: source.lastScannedAt,
                                     lastError: scanSummaries[source.id]?.lastError)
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

    /// Cancels an active scan for `sourceID`, or all active scans when `sourceID` is nil.
    func cancelScan(sourceID: String? = nil) {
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
        lastError = nil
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
        lastError = nil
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
        lastError = nil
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
        lastError = nil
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
        lastError = nil
        lastNotice = FL("已从影院移除")
        await refresh().value
    }

    /// Removes one individual entry (e.g. a single copy or VOD entry) from Private Cinema.
    func removeEntry(id: String) async throws {
        try store.removeEntry(id: id)
        lastError = nil
        lastNotice = FL("已从影院移除")
        await refresh().value
    }

    /// Restores a previously excluded scanned entry back into Private Cinema.
    func restoreExcluded(entryID: String) async throws {
        try store.restoreExcluded(entryID: entryID)
        lastError = nil
        await refresh().value
    }

    /// Restores all excluded entries back into Private Cinema.
    func restoreAllExcluded() async throws {
        try store.restoreAllExcluded()
        lastError = nil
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
            lastError = FL("无法打开所选影片")
            return false
        }
        return await playEntry(entry, in: title, fromStart: fromStart)
    }

    /// Plays a specific episode or alternate source copy of `title`.
    @discardableResult
    func playEntry(_ entry: CinemaEntry, in title: CinemaTitle, fromStart: Bool = false) async -> Bool {
        lastError = nil

        if let vod = entry.vod {
            let ok = await playVodHandler(vod, entry.episode, fromStart)
            if !ok, lastError == nil {
                lastError = vodStoreProvider()?.isEnabled != true ? FL("请先在设置中启用影视功能") : FL("无法打开所选影片")
            }
            return ok
        }

        if let creator = entry.creator {
            let ok = await playCreatorHandler(creator, false)
            if !ok, lastError == nil {
                lastError = FL("无法打开所选影片")
            }
            return ok
        }

        guard let sourceID = entry.sourceID,
              let source = sources.first(where: { $0.id == sourceID }) else {
            lastError = CinemaError.sourceUnavailable.localizedDescription
            return false
        }

        let resolvedURL: URL
        do {
            resolvedURL = try checkedURL(for: entry, in: source)
        } catch {
            lastError = error.localizedDescription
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
        if let playlist = playlistProvider(),
           (title.category == .series || title.category == .anime || entry.episode != nil) {
            let queueSources = resolvedEpisodeQueue(for: title, activeEntry: entry, activeURL: resolvedURL)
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
            lastError = FL("记录播放历史已关闭")
            return false
        }
        let sourceMap = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        var targets: [MediaSource] = []
        var seen = Set<String>()
        for entry in title.entries where entry.vod == nil && entry.creator == nil {
            guard let sourceID = entry.sourceID, let source = sourceMap[sourceID] else { continue }
            guard let url = try? checkedURL(for: entry, in: source) else { continue }
            let key = url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
            guard seen.insert(key).inserted else { continue }
            var mediaSource = MediaSource(url: url, kind: url.isFileURL ? .file : .url, title: entry.title)
            if source.kind.isRemote { mediaSource.driveID = source.shareID }
            targets.append(mediaSource)
        }
        guard !targets.isEmpty else {
            lastError = FL("无法更新观看状态")
            return false
        }
        let result = library.setWatched(targets, watched: watched, persistHistory: true)
        if result.marked.isEmpty {
            lastError = FL("无法更新观看状态")
            return false
        }
        lastError = nil
        await refresh().value
        return true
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

    /// A URL-only open must still belong to the configured drive selected when
    /// this copy was indexed. Do not fall through to another provider or raw HTTP.
    private func checkedURL(for entry: CinemaEntry, in source: CinemaSource) throws -> URL {
        let url = try volumeResolver.resolve(entry, in: source)
        if source.kind.isRemote {
            let registry = drivesProvider()
            guard let id = source.shareID, let provider = registry.provider(id: id),
                  provider.availability == .ready, Self.cinemaKind(for: provider) == source.kind,
                  provider.owns(url), registry.driveID(of: url) == id else { throw CinemaError.sourceUnavailable }
        }
        return url
    }

    private func resolvedEpisodeQueue(for title: CinemaTitle, activeEntry: CinemaEntry, activeURL: URL) -> [MediaSource] {
        let sourceMap = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        let episodes = detailService.detail(for: title, sources: sources).episodes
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
                url = try? checkedURL(for: ep, in: src)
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

    private static func cinemaKind(for provider: any RemoteDriveProvider) -> CinemaSourceKind? {
        if provider.id == "quarkfs" { return .quarkFS }
        let scheme = provider.rootFolder.url.scheme?.lowercased()
        if scheme == CloudService.oneDrive.urlScheme { return .oneDrive }
        if scheme == CloudService.googleDrive.urlScheme { return .googleDrive }
        if scheme == "http" || scheme == "https" { return .webDAV }
        return nil
    }
}
