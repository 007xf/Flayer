import CryptoKit
import Foundation

// The seam between the drive browser's interface and its back end (drive-browser spec, sections 3, 4, 6).
//
// The interface is written against the four protocols below and the value types they exchange. Three sets of
// implementations exist:
// - the in-memory fakes in `DriveBrowserFakes.swift` (tests and render fixtures; deterministic, no timers, no I/O);
// - the minimal live adapter in `DriveBrowserLive.swift`, which works with what the app has today and marks every gap
//   with a comment starting "T21-BE:";
// - the real back end (B2-B10), which replaces the live adapter's parts behind the same protocols.
//
// Rules every implementation keeps (the caller may rely on them):
// - no network request is made on the main actor, and nothing here blocks the main actor on I/O;
// - with the history switch off (`DrivePicturePolicy.persistHistory == false`) nothing is written to disk: no watch
//   marks, no frame files, no failure memory, and no online lookup is made;
// - only the cleaned title, the kind and the year of a folder ever leave the machine for an online lookup
//   (`DriveLookupQuery` cannot carry anything else);
// - nothing here touches playback: picture reads never start while a network source is open (the playback gate).

// MARK: - Sources, folders and the stable identity of a file (B1, B2)

/// Where a browsed folder lives. A remote drive is keyed by its `RemoteDriveProvider.id`; an SMB share by the id of the
/// saved `FlayerSMBShare`; a mounted network volume by its mount point.
enum DriveBrowserSource: Hashable, Sendable, Codable {
    case remote(driveID: String)
    case share(UUID)
    case volume(URL)

    /// True for drives read over HTTP through a provider (QuarkFS, WebDAV, PikPak): they have the per-drive frame switch,
    /// the 12 MiB / 24 MiB (from 1 GiB) read budget and the "1 per drive / 3 overall" read limit. Shares and volumes are
    /// read as local files.
    var isRemote: Bool { if case .remote = self { return true }; return false }

    /// The provider id of a remote drive, nil otherwise.
    var driveID: String? { if case .remote(let id) = self { return id }; return nil }

    /// A key that tells sources apart inside caches and indexes. It may contain a mount path or a provider id, so it is
    /// hashed (`DriveFileIdentity.cacheKey`, `storageHash`) before it reaches any file name or file content.
    var storageKey: String {
        switch self {
        case .remote(let id): return "remote:" + id
        case .share(let id): return "share:" + id.uuidString.lowercased()
        case .volume(let url): return "volume:" + url.standardizedFileURL.path
        }
    }

    /// SHA-256 of `storageKey` (hex). What a disk index records to remove "every entry of this drive" (B9).
    var storageHash: String { DriveBrowserHash.sha256Hex(storageKey) }
}

/// A folder the browser lists: the remote folder of a drive, or a folder URL of a share or volume.
struct DriveFolderRef: Hashable, Sendable {
    var source: DriveBrowserSource
    /// The folder's URL: the provider's folder address for a remote drive, a file URL for a share or volume.
    var url: URL
    /// Opaque folder id for providers that address folders by id (none does yet; `RemoteDriveFolder.itemID`).
    var itemID: String?

    init(source: DriveBrowserSource, url: URL, itemID: String? = nil) {
        self.source = source; self.url = url; self.itemID = itemID
    }

    var remoteFolder: RemoteDriveFolder { RemoteDriveFolder(url: url, itemID: itemID) }

    /// The folder a listed folder entry opens.
    func child(_ entry: NetworkShareEntry) -> DriveFolderRef {
        DriveFolderRef(source: source, url: entry.url, itemID: entry.itemID)
    }
}

/// One drive file version: stable source/path, size and strong ETag or exact modification time.
/// Built from the listing alone (no network). The library keys watch state by `libraryPath`; caches and the 24 h
/// failure memory key by `cacheKey`, so a replaced file (new size or date) is read again.
struct DriveFileIdentity: Hashable, Sendable, Codable {
    var source: DriveBrowserSource
    /// The library `media.path` of the file: the same string playback writes for this stable source
    /// (`libraryPath(for:)`).
    var libraryPath: String
    var size: Int64?
    var modified: Date?
    var etag: String?
    private var helperFrameScope: NetworkShareEntry.HelperFrameScope?

    init(source: DriveBrowserSource, libraryPath: String, size: Int64?, modified: Date?, etag: String? = nil) {
        self.source = source; self.libraryPath = libraryPath; self.size = size; self.modified = modified; self.etag = etag
    }

    /// The identity of a listed media entry whose stable source is `stable`.
    init(entry: NetworkShareEntry, stable: MediaSource, source: DriveBrowserSource) {
        self.init(source: source, libraryPath: Self.libraryPath(for: stable), size: entry.size, modified: entry.modified, etag: entry.etag)
        if source.driveID == "quarkfs" { helperFrameScope = entry.helperFrameScope }
    }

    /// An old or unverified QuarkFS listing can display a sampled frame, but must not retain it or a failure.
    var hasUsableFrameScope: Bool {
        if source.driveID != "quarkfs" { return true }
        if case .verified = helperFrameScope { return true }
        return false
    }

    var mayReuseFileFrame: Bool {
        guard hasUsableFrameScope else { return false }
        guard source.isRemote else { return true }
        guard let marker = RemoteCacheRouting.versionMarker(etag: etag, modified: modified) else { return false }
        return marker.hasPrefix("etag:") || (size ?? 0) > 0
    }

    /// SHA-256 (hex, 64 characters) of source, stable path, size and exact validator. Used as the
    /// `drive-frames` file name and the failure-memory key; it contains no host, user name or path in clear.
    var cacheKey: String {
        let version = RemoteCacheRouting.versionMarker(etag: etag, modified: modified) ?? "-"
        let size = size.map(String.init) ?? "-"
        let path = source.driveID.flatMap { CloudDriveAddress.resourceRoot(for: libraryPath, driveID: $0) } ?? libraryPath
        let namespace: String
        if source.driveID == "quarkfs" {
            switch helperFrameScope {
            case .verified(let digest): namespace = "frame-v3:helper:" + digest
            case .listing(let nonce): namespace = "frame-v3:listing:" + nonce.uuidString
            case nil: namespace = "frame-v3:unverified"
            }
        } else {
            namespace = "frame-v2"
        }
        return DriveBrowserHash.sha256Hex([namespace, source.storageKey, path, size, version].joined(separator: "\n"))
    }

    /// The path the library stores for a stable source: the standardized file path for local files, the absolute URL
    /// otherwise. Delegates to `MediaLibrary.playbackPath(for:)`, which playback uses when it saves positions.
    static func libraryPath(for stable: MediaSource) -> String {
        MediaLibrary.playbackPath(for: stable)
    }
}

enum DriveBrowserHash {
    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// B1 + B2: listing and stable sources.
///
/// - `list` may be slow and may call the network; it never runs its work on the main actor and honours task
///   cancellation (going up a level cancels it). It returns folders, media and subtitles as the providers do today
///   (`NetworkShareBrowser.sorted` order); the browser sorts and filters itself.
/// - `stableSource` is cheap and synchronous: no network, no disk beyond what the entry already holds. It returns the
///   secret-free stable `MediaSource` that playback, history and caches key by, or nil for an entry that is not media
///   (folders, subtitles) or a source that is gone.
protocol DriveBrowserListing: Sendable {
    func list(_ folder: DriveFolderRef) async throws -> [NetworkShareEntry]
    /// Lists `folder` only when the drive or mount is already connected (never starts QuarkFS).
    /// Returns nil when the drive is not ready or listing fails (S3).
    func listIfReady(_ folder: DriveFolderRef) async -> [NetworkShareEntry]?
    func stableSource(for entry: NetworkShareEntry, in folder: DriveFolderRef) -> MediaSource?
}

extension DriveBrowserListing {
    func listIfReady(_ folder: DriveFolderRef) async -> [NetworkShareEntry]? {
        guard !Task.isCancelled else { return nil }
        return try? await list(folder)
    }

    /// The identity of a media entry, nil when it has no stable source.
    func identity(for entry: NetworkShareEntry, in folder: DriveFolderRef) -> DriveFileIdentity? {
        stableSource(for: entry, in: folder).map { DriveFileIdentity(entry: entry, stable: $0, source: folder.source) }
    }
}

// MARK: - Watch state (B3, B4, B10)

/// What the library knows about one file. A file the library never saw has no state (`watchStates` leaves it out);
/// the browser treats it as `.unplayed`.
struct DriveWatchState: Equatable, Sendable {
    var watched = false
    /// The saved position in seconds; nil or 0 when there is none.
    var position: Double?
    /// The duration in seconds when known.
    var duration: Double?
    var lastPlayed: Date?
    /// B10: facts of a file that was played before (nil when unknown).
    var videoWidth: Int?
    var videoHeight: Int?
    var audioTrackCount: Int?
    var subtitleTrackCount: Int?
    var chapterCount: Int?

    static let unplayed = DriveWatchState()

    enum Phase: Equatable, Sendable { case unwatched, inProgress, watched }

    var isResumable: Bool {
        guard let position else { return false }
        return HomeRules.isResumable(position: position, duration: duration ?? 0)
    }

    /// Single watched predicate shared with Home and detail pages (`watched && !isResumable`, 070-decision §6).
    var isWatched: Bool {
        HomeRules.isWatched(watched: watched, position: position ?? 0, duration: duration ?? 0)
    }

    /// Watched (`watched && !isResumable`) wins; a resumable position (`HomeRules.isResumable`) is in progress; everything else is unwatched.
    var phase: Phase {
        if isWatched { return .watched }
        if isResumable { return .inProgress }
        return .unwatched
    }
}

/// What a marking call did. `historyOff` means nothing was written at all.
struct DriveMarkResult: Equatable, Sendable {
    /// Library paths whose state now matches the request.
    var marked: [String] = []
    /// Library paths that could not be marked (see the implementation; the live adapter cannot mark never-played files).
    var notMarked: [String] = []
    var historyOff = false

    static let refusedHistoryOff = DriveMarkResult(historyOff: true)
}

/// B3 + B4: batch watch state and batch marking.
///
/// - `watchStates` answers for every path the library has a row for and leaves the others out. It does its query work
///   off the main actor in batches (500 paths per query) and never touches the network.
/// - `setWatched` marks every source in one transaction. Watched clears the position; unwatched clears the watched flag
///   and the position (the file reads as new). Missing rows are inserted (title, kind, size, container). With the
///   history switch off it writes nothing and returns `DriveMarkResult.refusedHistoryOff`. After a write it signals
///   `changes()`.
/// - `changes()` gives a new stream per call; it yields whenever watch state may have changed (a marking call, playback
///   saving a position, clearing the history). The consumer re-reads the paths it shows. Never finishes by itself.
protocol DriveWatchStateStore: Sendable {
    func watchStates(for paths: [String]) async -> [String: DriveWatchState]
    func setWatched(_ sources: [MediaSource], watched: Bool) async -> DriveMarkResult
    func changes() async -> AsyncStream<Void>
}

// MARK: - Pictures (B5, B6, B7, B9)

/// Typed reasons a drive frame was not read (spec 3.4).
enum DrivePictureFailure: String, Equatable, Sendable, Codable, CaseIterable {
    /// Response headers arrived but no body bytes before the deadline (QuarkFS large-file behaviour).
    case noData
    case timedOut
    case metered
    case budgetExhausted
    case notVideo
    case unavailable
}

/// Where a shown picture came from (spec 3.1 order).
enum DrivePictureKind: String, Equatable, Sendable {
    case onlineStill, onlineBackdrop, cachedBytesFrame, driveFrame, shareFrame

    var isOnline: Bool { self == .onlineStill || self == .onlineBackdrop }
}

/// An encoded picture (JPEG or PNG) ready for the decoded-image cache. `cacheKey` is stable for the same picture.
struct DrivePicture: Equatable, Sendable {
    var kind: DrivePictureKind
    var imageData: Data
    var pixelWidth: Int
    var pixelHeight: Int
    var cacheKey: String
}

/// Why a tile shows the generated picture.
enum DriveGeneratedReason: Equatable, Sendable {
    /// The per-drive switch is off.
    case frameReadingOff
    /// The network is metered and the session override was not given.
    case metered
    /// A read was tried (now or within 24 h) and failed silently; `.noData` never appears here (it is its own state).
    case failed(DrivePictureFailure)
    /// The request waited 30 s without a result; the tile shows the generated picture provisionally and stays subscribed
    /// for the real frame or real failure (moving to the back of the queue only if it scrolls away).
    case waitedTooLong
    /// Nothing tried to read a picture (the live adapter before the back end lands).
    case notRead
}

/// The picture state of one tile. `loading` and provisional `.generated(.waitedTooLong)` are not final; every other
/// state is final.
enum DrivePictureState: Equatable, Sendable {
    case loading
    case picture(DrivePicture)
    /// The drive sent headers and no data (failure `.noData`, also when remembered from an earlier visit).
    case noData
    case generated(DriveGeneratedReason)

    var isFinal: Bool {
        switch self {
        case .loading, .generated(.waitedTooLong): return false
        case .picture, .noData, .generated: return true
        }
    }
}

/// What a tile asks for. `order` is the position in the listing (top-left first); the service starts visible requests
/// in ascending order.
struct DrivePictureRequest: Hashable, Sendable {
    var identity: DriveFileIdentity
    /// The stable source (never a resolved, signed or credentialed one).
    var source: MediaSource
    var isAudio = false
    /// The folder's series or film, when recognised; used for the online still or backdrop (step 1).
    var title: DriveLookupQuery?
    var season: Int?
    var episode: Int?
    var order = 0
}

/// The switches the picture service and the lookup obey. The browser builds it from the preferences and the session and
/// pushes it with `apply(_:)` whenever one of them changes.
struct DrivePicturePolicy: Equatable, Sendable {
    var persistHistory = true
    var onlineMatching = true
    /// True once the user has answered the current version of the online poster matching notice.
    /// Drive-browser online lookups (folders, tiles and detail pages) stay off until this is true.
    var onlineNoticeAcknowledged = true
    /// Per-drive frame switch by provider id; a missing id means on (B12 `driveFrameReading`).
    var frameReading: [String: Bool] = [:]
    /// True while the open media is a network source: drive frame reads wait (online stills still load).
    var networkMediaOpen = false

    init(persistHistory: Bool = true, onlineMatching: Bool = true, onlineNoticeAcknowledged: Bool = true,
         frameReading: [String: Bool] = [:], networkMediaOpen: Bool = false) {
        self.persistHistory = persistHistory; self.onlineMatching = onlineMatching
        self.onlineNoticeAcknowledged = onlineNoticeAcknowledged
        self.frameReading = frameReading; self.networkMediaOpen = networkMediaOpen
    }

    /// Shares and volumes are always read (no switch for them); a remote drive follows its switch.
    func readsFrames(from source: DriveBrowserSource) -> Bool {
        guard let id = source.driveID else { return true }
        return frameReading[id] ?? true
    }

    /// Online lookups in the drive browser need history on, online matching on, and the current notice acknowledged.
    var allowsOnlineLookup: Bool { persistHistory && onlineMatching && onlineNoticeAcknowledged }
}

/// Counts of drive frame reads in the current batch that ended without a frame, grouped by reason.
struct DrivePictureFailureCounts: Equatable, Sendable {
    var timedOut = 0
    var noData = 0
    var budgetExhausted = 0
    var other = 0

    var total: Int { timedOut + noData + budgetExhausted + other }
    var isEmpty: Bool { total == 0 }

    /// Records a drive-read failure into its display bucket.
    /// `.notVideo` (non-video file) and `.metered` (policy deferral) are not counted as read failures;
    /// `.unavailable` is the default read-error bucket and counts as `other`.
    mutating func record(_ failure: DrivePictureFailure) {
        switch failure {
        case .timedOut: timedOut += 1
        case .noData: noData += 1
        case .budgetExhausted: budgetExhausted += 1
        case .unavailable: other += 1
        case .notVideo, .metered: break
        }
    }
}

/// The session figures the footnote and the notices show.
struct DrivePictureSessionStatus: Equatable, Sendable {
    /// Drive frame reads finished / requested in the current batch ("正在读取画面 %d/%d" in the footnote).
    var driveReadsFinished = 0
    var driveReadsTotal = 0
    /// Bytes read from drives by the picture service since the browser opened (resets only on `endSession()`).
    var bytesRead: Int64 = 0
    /// The current path is metered (drive reads are skipped unless `meteredReadsAllowed`).
    var isMetered = false
    /// The user chose "仍然读取" for this browser session.
    var meteredReadsAllowed = false
    /// Drive reads wait because a network source is open.
    var pausedForNetworkPlayback = false
    /// Per-drive pause deadlines for remote drives that answered slowly and still have foreground requests waiting.
    var slowDrivePausedUntil: [String: Date] = [:]
    /// Reads of the current batch that ended without a frame, grouped by reason.
    var readFailures = DrivePictureFailureCounts()

    var isReading: Bool { driveReadsFinished < driveReadsTotal }

    func slowDrivePausedUntil(forDriveID driveID: String?) -> Date? {
        guard let driveID else { return nil }
        return slowDrivePausedUntil[driveID]
    }

    func isPausedForSlowDrive(_ driveID: String?) -> Bool {
        slowDrivePausedUntil(forDriveID: driveID) != nil
    }
}

/// B5-B7, B9: pictures for visible tiles.
///
/// Calls return at once and may be made from the main actor; the work runs elsewhere.
/// - `pictureStates(for:)` returns a stream for one tile. It yields `.loading` first unless a final state is known at
///   once, may yield provisional `.generated(.waitedTooLong)` after 30 s while staying subscribed, then yields one
///   final state and finishes. Terminating the stream (the tile's task is cancelled when it leaves the screen) before
///   the read started removes the request from the queue unless it already yielded `.generated(.waitedTooLong)`, in
///   which case it moves to the back of the queue to cache; a read that already started finishes and is cached, and
///   nothing more is yielded to the left tile. Source order, limits and memory are the back end's: online still or
///   backdrop -> cached bytes -> drive frame -> generated; at most 1 drive read per remote drive and 3 overall (2 for
///   local reads); no drive read while `networkMediaOpen`; failures are remembered for 24 h per `cacheKey`, except
///   timeouts which are remembered for 10 min in memory only (never persisted to disk).
/// - `cachedState(for:)` answers from memory only (never disk, never network, never blocks): the last final state of
///   that identity in this session, or nil. The tile uses it to avoid a loading flash.
/// - `status` / `statusUpdates()` report the session figures; each `statusUpdates()` call gives a new stream that yields
///   the current value first.
/// - `apply(_:)` takes new switches. Turning a drive's frame switch off removes that drive's stored frames.
/// - `allowMeteredReadsForSession()` is the notice's "仍然读取" (until `endSession()`).
/// - `readAgain(_:)` forgets the failures of these identities ("重新读取画面" for a folder, "重新读取" on the detail page).
/// - `resetFolderBatch()` clears the current folder's read and failure counters when navigation changes the shown folder,
///   while leaving session-wide state (such as `bytesRead`, `meteredReadsAllowed`, and cached pictures) intact.
/// - `recordRememberedFailures(_:known:)` records already-known failures for the current folder's files into
///   `status.readFailures` (idempotently once per file identity per folder visit), without reading from disk or mutating
///   during view-body evaluation.
/// - `endSession()` is called when the browser closes: queued requests are dropped, the byte counter and the metered
///   override reset, and with history off the frames read in the session are forgotten.
protocol DrivePictureService: AnyObject, Sendable {
    func pictureStates(for request: DrivePictureRequest) -> AsyncStream<DrivePictureState>
    func cachedState(for identity: DriveFileIdentity) -> DrivePictureState?
    var status: DrivePictureSessionStatus { get }
    func statusUpdates() -> AsyncStream<DrivePictureSessionStatus>
    func apply(_ policy: DrivePicturePolicy)
    func allowMeteredReadsForSession()
    func readAgain(_ identities: [DriveFileIdentity])
    func resetFolderBatch()
    /// For a successful same-folder refresh: forget only retired file versions, not sibling reads.
    func retainFolderBatch(keeping keys: Set<String>)
    func recordRememberedFailures(_ identities: [DriveFileIdentity], known: [DriveFileIdentity: DrivePictureFailure])
    /// Cache keys currently counted in `status.readFailures` for the active folder batch (t25-fix2:S3).
    var countedFailureCacheKeys: Set<String> { get }
    func endSession()
}

extension DrivePictureService {
    func resetFolderBatch() {}
    func retainFolderBatch(keeping keys: Set<String>) {
        if !countedFailureCacheKeys.isSubset(of: keys) { resetFolderBatch() }
    }
    func recordRememberedFailures(_ identities: [DriveFileIdentity], known: [DriveFileIdentity: DrivePictureFailure]) {}
    func recordRememberedFailures(_ identities: [DriveFileIdentity]) {
        recordRememberedFailures(identities, known: [:])
    }
    var countedFailureCacheKeys: Set<String> { [] }
}

// MARK: - Online lookup without a library media id (B8)

enum DriveLookupKind: String, Hashable, Sendable, Codable { case series, film }

/// The only input of an online lookup: a cleaned title (plus optional alternate title and composite anchor context),
/// a kind and an optional year. It cannot hold a path, a file name with release tags, a host or a drive address.
struct DriveLookupQuery: Hashable, Sendable {
    let title: String
    let alternateTitle: String?
    let kind: DriveLookupKind
    let year: Int?
    let composite: CompositeTitleContext?
    /// `K#sN` when the query is for a split season folder (070 decision 1): the lookup resolves it from the unit's own locked
    /// row, its stored row or the decision's entry, and never by a name search.
    let unitKey: String?

    /// Canonical title key shared with Home and `ArtworkStore` (`MediaTitleParser.titleKey`); the unit key for a unit query.
    var titleKey: String { unitKey ?? MediaTitleParser.titleKey(title: title, year: year) }
    /// Canonical cache bucket for `online_match_cache` (`"series"` or `"film"`).
    var cacheKind: String { kind == .series ? "series" : "film" }

    /// From the parser's cleaned title (`ParsedMediaTitle.title`); nil when the parser found no title or when the title
    /// fails `PreparedTitle.looksLikeATitle` (D5.1: bare numbers/counters like `"01"` never leave the machine).
    init?(parsed: ParsedMediaTitle, kind: DriveLookupKind, unitKey: String? = nil) {
        let title = parsed.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, PreparedTitle.looksLikeATitle(title) else { return nil }
        self.title = title
        let alt = parsed.alternateTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.alternateTitle = (alt.map { !$0.isEmpty && PreparedTitle.looksLikeATitle($0) } == true) ? alt : nil
        self.kind = kind
        self.year = parsed.year
        self.composite = unitKey == nil ? CompositeTitleContext(parsed: parsed) : nil
        self.unitKey = unitKey
    }
}

/// An image of a match, fetched with `DriveOnlineLookup.imageData`. Opaque to the interface.
struct DriveArtworkRef: Hashable, Sendable {
    var provider: String
    var id: String
}

struct DriveLookupMatch: Equatable, Sendable {
    /// `MediaTitleParser.titleKey(title:year:)` of the matched title.
    var titleKey: String
    var provider: String
    var providerID: String
    var title: String
    var year: Int?
    var overview: String?
    var poster: DriveArtworkRef?
    var backdrop: DriveArtworkRef?
    /// False for Bangumi and TVmaze matches: they give no episode stills (spec 3.1 step 1 is skipped).
    var hasEpisodeStills: Bool
    /// Full title details (cast, genres, creators/directors, release date, countries) when the provider supplied them.
    var details: TMDBTitleDetails? = nil
}

enum DriveLookupOutcome: Equatable, Sendable {
    case matched(DriveLookupMatch)
    case noMatch
    /// The history or matching switch is off: no request was made.
    case notAllowed
    /// No lookup service (the live adapter before the back end lands).
    case unavailable
}

struct DriveEpisodeStill: Equatable, Sendable {
    var episode: Int
    var title: String?
    var still: DriveArtworkRef?
}

/// B8: the folder-level lookup.
///
/// - Every call checks `policy.allowsOnlineLookup` first and makes no request when it is false (`.notAllowed`, `[]`, nil).
/// - `lookup` sends only the query's title, kind and year. `seasonEpisodes` asks for one season of a TMDB match by its
///   provider id (one request per folder) and returns the episodes in order. `imageData` fetches through the existing
///   artwork store (its size limits and cache rules) and returns encoded bytes.
/// - Results may be cached by the back end with the existing artwork rules; nothing is cached with history off.
/// - All work is off the main actor; network failures come back as `.noMatch`, `[]` or nil, never as a thrown error.
/// Offline unit state loaded off the main actor from the shared `ArtworkStore` for a drive series detail page (S3).
struct DriveUnitOfflineState: Sendable {
    var placements: [String: MediaPlacementRecord] = [:]
    var artwork: [String: ArtworkRecord] = [:]
    var cache: [String: OnlineMatchCacheRecord] = [:]
    var posterFiles: [String: URL] = [:]
    var anchorProvider: String? = nil
    var anchorProviderID: String? = nil
    var anchorGenreIDs: [Int] = []
}

protocol DriveOnlineLookup: Sendable {
    func lookup(_ query: DriveLookupQuery, policy: DrivePicturePolicy) async -> DriveLookupOutcome
    func lookup(_ query: DriveLookupQuery, policy: DrivePicturePolicy, includeDetails: Bool) async -> DriveLookupOutcome
    func seasonEpisodes(of match: DriveLookupMatch, season: Int, policy: DrivePicturePolicy) async -> [DriveEpisodeStill]
    func imageData(_ ref: DriveArtworkRef, policy: DrivePicturePolicy) async -> Data?
    /// The same picture where it is on this disk already; nothing is fetched.
    func storedImageData(_ ref: DriveArtworkRef, policy: DrivePicturePolicy) async -> Data?

    // S3: Drive series detail page unit resolution sharing `SeriesUnitResolver`, `UnitResolutionBudget`, and `online_match_cache`.
    func loadUnitOfflineState(for units: [TitleDetailDiscoveredUnit], anchorKey: String) async -> DriveUnitOfflineState
    func persistKnownUnitRoles(_ records: [OnlineMatchCacheRecord], policy: DrivePicturePolicy) async -> Bool
    func seriesMovieCandidates(forAnchorTMDBID tmdbID: String, seriesTitles: [String], seriesYear: Int?, seriesFacts: PosterContentFacts?, policy: DrivePicturePolicy) async -> [TMDBMovieCandidate]
    func resolveUnitsOnline(offline: SeriesUnitResolver.OfflineResolutionOutput, anchor: SeriesUnitResolver.AnchorContext, movieCandidates: [TMDBMovieCandidate], movieDetails: [String: TMDBTitleDetails], preloadedBangumiRelations: [BangumiRelatedSubject]?, budget: UnitResolutionBudget, policy: DrivePicturePolicy) async -> SeriesUnitResolver.OnlineResolutionOutput
    func relatedTVDetails(tvID: String, policy: DrivePicturePolicy) async -> TMDBTitleDetails?
    func relatedTVSeason(tvID: String, seasonNumber: Int, originalLanguage: String?, policy: DrivePicturePolicy) async -> TMDBSeasonDetails?
    func movieDetails(movieID: String, policy: DrivePicturePolicy) async -> TMDBTitleDetails?
    /// The unit decisions (`split` / `merge`) stored for an anchor key, by folder season (070 decision 1). A plain read of the shared store:
    /// no request, and it works while the history is off (nothing is written).
    func unitDecisions(forAnchorKey anchorKey: String) -> [Int: SeriesUnitDecision]
}

extension DriveOnlineLookup {
    func storedImageData(_ ref: DriveArtworkRef, policy: DrivePicturePolicy) async -> Data? { nil }
    func unitDecisions(forAnchorKey anchorKey: String) -> [Int: SeriesUnitDecision] { [:] }

    func lookup(_ query: DriveLookupQuery, policy: DrivePicturePolicy, includeDetails: Bool) async -> DriveLookupOutcome {
        await lookup(query, policy: policy)
    }

    func loadUnitOfflineState(for units: [TitleDetailDiscoveredUnit], anchorKey: String) async -> DriveUnitOfflineState {
        DriveUnitOfflineState()
    }

    func persistKnownUnitRoles(_ records: [OnlineMatchCacheRecord], policy: DrivePicturePolicy) async -> Bool {
        false
    }

    func seriesMovieCandidates(forAnchorTMDBID tmdbID: String, seriesTitles: [String], seriesYear: Int?, seriesFacts: PosterContentFacts?, policy: DrivePicturePolicy) async -> [TMDBMovieCandidate] {
        []
    }

    func resolveUnitsOnline(offline: SeriesUnitResolver.OfflineResolutionOutput, anchor: SeriesUnitResolver.AnchorContext, movieCandidates: [TMDBMovieCandidate], movieDetails: [String: TMDBTitleDetails], preloadedBangumiRelations: [BangumiRelatedSubject]?, budget: UnitResolutionBudget, policy: DrivePicturePolicy) async -> SeriesUnitResolver.OnlineResolutionOutput {
        SeriesUnitResolver.OnlineResolutionOutput()
    }

    func relatedTVDetails(tvID: String, policy: DrivePicturePolicy) async -> TMDBTitleDetails? { nil }
    func relatedTVSeason(tvID: String, seasonNumber: Int, originalLanguage: String?, policy: DrivePicturePolicy) async -> TMDBSeasonDetails? { nil }
    func movieDetails(movieID: String, policy: DrivePicturePolicy) async -> TMDBTitleDetails? { nil }
}

// MARK: - The services the interface receives

/// The library's own pictures for folders and sources: which films lie below, and their stills on this disk. Nobody lists a folder or goes online
/// for an answer. A listing asks once, and the page follows `revisions()`; no tile does.
@MainActor protocol DriveLibraryArtProviding: AnyObject, Sendable {
    /// The present number at once, and a new one whenever the films or their posters have changed.
    func revisions() -> AsyncStream<UInt64>
    /// `levels`: the folders from the source down to `folder`. A folder without a film below it may be answered by the title its name says.
    func choices(below folder: URL, children: [NetworkShareEntry], levels: [DriveArtLevel]) async -> DriveArtAnswers<URL>
    func choices(at places: [DriveArtPlace]) async -> DriveArtAnswers<String>
    /// The stored stills by the key of the question.
    func stills(_ queries: [StoredStillQuery]) async -> [String: URL]
}

/// No library: every folder keeps to what it has by itself.
@MainActor final class NoDriveLibraryArt: DriveLibraryArtProviding {
    nonisolated static let shared = NoDriveLibraryArt()
    private nonisolated init() {}
    func revisions() -> AsyncStream<UInt64> { AsyncStream { $0.yield(0); $0.finish() } }
    func choices(below folder: URL, children: [NetworkShareEntry], levels: [DriveArtLevel]) async -> DriveArtAnswers<URL> { .init() }
    func choices(at places: [DriveArtPlace]) async -> DriveArtAnswers<String> { .init() }
    func stills(_ queries: [StoredStillQuery]) async -> [String: URL] { [:] }
}

/// One injection point for the browser: the live adapter in the app, fakes in tests and render fixtures.
struct DriveBrowserServices: Sendable {
    var listing: any DriveBrowserListing
    var watch: any DriveWatchStateStore
    var pictures: any DrivePictureService
    var lookup: any DriveOnlineLookup
    var art: any DriveLibraryArtProviding = NoDriveLibraryArt.shared
}

// MARK: - Preferences (B12)

/// 网格 / 列表 of the drive browser, remembered globally.
enum DriveBrowserLayout: String, Codable, Equatable, Sendable, CaseIterable { case grid, list }

/// Sort order of the drive browser (folders always first; name = natural order).
struct DriveBrowserSort: Codable, Equatable, Sendable {
    enum Field: String, Codable, Equatable, Sendable, CaseIterable { case name, modified, size }
    var field: Field = .name
    var ascending = true

    init(field: Field = .name, ascending: Bool = true) { self.field = field; self.ascending = ascending }

    init(from decoder: Decoder) throws {
        // Tolerant like `FlayerPreferences`: an unknown field or a missing key keeps the default of that part.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        field = (try? c.decodeIfPresent(Field.self, forKey: .field)) ?? .name
        ascending = (try? c.decodeIfPresent(Bool.self, forKey: .ascending)) ?? true
    }
}
