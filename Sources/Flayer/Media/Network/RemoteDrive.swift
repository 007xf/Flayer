import Foundation

/// A folder of a remote drive. `url` is what folder-addressed providers (WebDAV) list; `itemID` is
/// reserved for providers that address folders by an opaque identifier (no provider uses it yet).
public struct RemoteDriveFolder: Hashable, Sendable {
    public let url: URL
    public let itemID: String?
    public init(url: URL, itemID: String? = nil) { self.url = url; self.itemID = itemID }
}

/// Something the browser should tell the user when a drive fails or cannot be used yet.
public struct RemoteDriveIssue: Equatable, Sendable {
    /// A button the provider handles itself (`RemoteDriveProvider.performIssueAction`), after which the
    /// browser lists the current folder again.
    public struct Action: Equatable, Sendable {
        public let id: String
        public let title: String
        public init(id: String, title: String) { self.id = id; self.title = title }
    }
    public let message: String
    /// When set, the browser offers a button that opens the application with this bundle identifier.
    public let openApplicationBundleID: String?
    public let action: Action?
    public init(message: String, openApplicationBundleID: String? = nil, action: Action? = nil) {
        self.message = message; self.openApplicationBundleID = openApplicationBundleID; self.action = action
    }
}

public enum RemoteDriveAvailability: Equatable, Sendable {
    case ready
    /// Listed in the sidebar, but cannot browse until the user acts (the message says what).
    case needsAttention(RemoteDriveIssue)
    /// Not offered at all (the drive's application is not installed).
    case hidden
}

/// Why a passive scan listing of a remote folder (or one of its children) failed.
public enum RemoteDriveScanReason: String, Sendable, CaseIterable {
    case unreachable, timedOut, signInNeeded, forbidden, unreadable, tooLarge, vanished, serverBusy, notRunning, other
}

/// Typed failure thrown by passive scan listings so callers classify the cause without reading localized text.
public struct RemoteDriveScanError: Error, Equatable, Sendable {
    public let reason: RemoteDriveScanReason
    public let httpStatus: Int?
    public let posixErrno: Int32?

    public init(reason: RemoteDriveScanReason, httpStatus: Int? = nil, posixErrno: Int32? = nil) {
        self.reason = reason
        self.httpStatus = httpStatus
        self.posixErrno = posixErrno
    }
}

/// A direct child named by a multi-status listing whose own status was not 2xx.
public struct RemoteDriveRefusedChild: Equatable, Sendable {
    public let name: String
    public let isFolder: Bool
    public let reason: RemoteDriveScanReason
    public let httpStatus: Int?

    public init(name: String, isFolder: Bool, reason: RemoteDriveScanReason, httpStatus: Int? = nil) {
        self.name = name
        self.isFolder = isFolder
        self.reason = reason
        self.httpStatus = httpStatus
    }
}

/// One passive scan listing: accepted entries plus any direct children the server named and refused.
public struct RemoteDriveScanListing: Equatable, Sendable {
    public let entries: [NetworkShareEntry]
    public let refusedChildren: [RemoteDriveRefusedChild]
    public let skippedRows: Int
    /// Untyped direct children already included in skippedRows; keep their old paths without a partial report.
    public let preservedNames: [String]
    /// An inferred media file may have been a folder: keep its unlisted children, not a duplicate file.
    public let inferredMediaNames: [String]

    public init(entries: [NetworkShareEntry], refusedChildren: [RemoteDriveRefusedChild] = [], skippedRows: Int = 0,
                preservedNames: [String] = [], inferredMediaNames: [String] = []) {
        self.entries = entries
        self.refusedChildren = refusedChildren
        self.skippedRows = skippedRows
        self.preservedNames = preservedNames
        self.inferredMediaNames = inferredMediaNames
    }
}

/// Per-request limits for passive scan listings; nil keeps the provider's normal passive limit.
public struct RemoteDriveScanOptions: Equatable, Sendable {
    public let timeout: TimeInterval?
    public let maximumRetryWait: TimeInterval?
    public let isRetry: Bool

    public init(timeout: TimeInterval? = nil, maximumRetryWait: TimeInterval? = nil, isRetry: Bool = false) {
        self.timeout = timeout
        self.maximumRetryWait = maximumRetryWait
        self.isRetry = isRetry
    }
}

/// Metadata of the stable drive file used to invalidate cached transcripts when it changes.
public struct RemoteDriveVersion: Equatable, Sendable {
    /// Extra cache partition for a local helper. Kept out of the origin's HTTP validators.
    struct HelperGeneration: Equatable, Sendable {
        let id: String
        let current: @Sendable () -> String?
        var isCurrent: Bool { current() == id }
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }
    var helperGeneration: HelperGeneration?

    public let size: Int64?
    public let etag: String?
    public let modified: Date?

    public init(size: Int64? = nil, etag: String? = nil, modified: Date? = nil) {
        self.size = size
        self.etag = etag
        self.modified = modified
    }
}

/// A passive version lookup can say that this interactive open must first prepare its helper.
enum RemoteDriveOpenVersion: Sendable {
    case value(RemoteDriveVersion?)
    case afterResolution
}

protocol RemoteDriveOpenVersionResolving: Sendable {
    func versionForOpen(of source: MediaSource) async throws -> RemoteDriveOpenVersion
}

/// Subtitles in a source's folder and companion folders alongside the video URLs of the source's folder.
public struct RemoteDriveSidecarListing: Equatable, Sendable {
    public let subtitles: [NetworkShareEntry]
    public let videos: [URL]

    public init(subtitles: [NetworkShareEntry] = [], videos: [URL] = []) {
        self.subtitles = subtitles
        self.videos = videos
    }
}

/// What the player needs from the drives when media opens; tests replace it.
public protocol RemoteDriveResolving: Sendable {
    /// True when a drive serves this URL (a receiver such as AirPlay could not fetch it by itself).
    func owns(_ url: URL) -> Bool
    /// The id of the provider that owns the URL (what a persisted source records as its `driveID`).
    func driveID(of url: URL) -> String?
    /// The display name of the provider that owns `url`, or nil when no registered drive owns it.
    func displayName(of url: URL) -> String?
    /// Existing passive progress text while an interactive open starts its owning helper.
    func preparingNote(for url: URL) -> String?
    /// The installed version reported by the provider owning `url` (or matching `driveID`), if any.
    func providerVersion(for url: URL, driveID: String?) -> String?
    /// Changes when the configured providers change, invalidating transient playback addresses.
    var resolutionCacheRevision: UInt64 { get }
    /// True when resolutions from the provider owning `url` must not be replayed without re-running
    /// the provider's request-time credential check.
    func requiresRequestAuthorization(for url: URL) -> Bool
    /// Re-verifies the destination and refreshes `Authorization` on `resolved` immediately before
    /// connecting. When `required` is true, missing or replaced ownership fails closed.
    func reauthorize(_ resolved: MediaSource, for stable: MediaSource, driveID: String?, required: Bool) throws -> MediaSource
    /// Re-verifies `resolved` when `hadAuthorization` records whether the initial resolution carried
    /// credentials without placing a placeholder header onto `resolved`.
    func reauthorize(_ resolved: MediaSource, for stable: MediaSource, driveID: String?, required: Bool, hadAuthorization: Bool) throws -> MediaSource
    /// The source the engine should open (see `RemoteDriveProvider.resolve`).
    func resolve(_ source: MediaSource) async throws -> MediaSource
    /// Fresh resolution for playback. `knownFile` means the stable URL is in the library or history.
    func resolveForOpen(_ source: MediaSource, knownFile: Bool) async throws -> MediaSource
    /// Fresh resolution for playback. `waitForBody` is false when the open is expected to play through the byte cache.
    func resolveForOpen(_ source: MediaSource, knownFile: Bool, waitForBody: Bool) async throws -> MediaSource
    /// Fresh in-memory file version remembered from a recent folder listing during this app run, if any.
    func cachedVersion(of source: MediaSource) -> RemoteDriveVersion?
    func version(of source: MediaSource) async throws -> RemoteDriveVersion?
    func siblingSubtitles(of source: MediaSource) async throws -> [NetworkShareEntry]
    func siblingSidecars(of source: MediaSource) async throws -> RemoteDriveSidecarListing
    func downloadSubtitle(_ entry: NetworkShareEntry, for source: MediaSource) async throws -> URL
    /// Passive folder listing: lists `folder` only when the owning drive is already ready, never launching
    /// a helper process or prompting. Returns nil when not owned, not ready, or on any error.
    func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]?
    /// Passive resolution: resolves `source` only when the owning drive is already ready, never launching
    /// a helper process or prompting. Returns nil when not owned, not ready, or on any error.
    func resolveIfReady(_ source: MediaSource) async -> MediaSource?
    /// Same passive readiness contract; preserves typed errors when available.
    func resolveForPreviewIfReady(_ source: MediaSource) async throws -> MediaSource?
}

public extension RemoteDriveResolving {
    func resolveForOpen(_ source: MediaSource, knownFile: Bool) async throws -> MediaSource {
        try await resolve(source)
    }
    func resolveForOpen(_ source: MediaSource, knownFile: Bool, waitForBody: Bool) async throws -> MediaSource {
        try await resolveForOpen(source, knownFile: knownFile)
    }
    func cachedVersion(of source: MediaSource) -> RemoteDriveVersion? { nil }
    func version(of source: MediaSource) async throws -> RemoteDriveVersion? { nil }
    func siblingSubtitles(of source: MediaSource) async throws -> [NetworkShareEntry] { [] }
    func siblingSidecars(of source: MediaSource) async throws -> RemoteDriveSidecarListing {
        RemoteDriveSidecarListing(subtitles: try await siblingSubtitles(of: source))
    }
    func downloadSubtitle(_ entry: NetworkShareEntry, for source: MediaSource) async throws -> URL {
        throw URLError(.resourceUnavailable)
    }
    func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]? { nil }
    func listForScan(_ folder: RemoteDriveFolder, options: RemoteDriveScanOptions = .init()) async throws -> RemoteDriveScanListing {
        try Task.checkCancellation()
        guard let entries = await listIfReady(folder) else {
            try Task.checkCancellation()
            throw RemoteDriveScanError(reason: .other)
        }
        return RemoteDriveScanListing(entries: entries)
    }
    func resolveIfReady(_ source: MediaSource) async -> MediaSource? { nil }
    func resolveForPreviewIfReady(_ source: MediaSource) async throws -> MediaSource? { await resolveIfReady(source) }
}

public extension RemoteDriveResolving {
    var resolutionCacheRevision: UInt64 { 0 }
    func displayName(of url: URL) -> String? { nil }
    func preparingNote(for url: URL) -> String? { nil }
    /// What to show under or beside a non-file media URL: the owning drive's display name when a drive
    /// serves the URL, otherwise the URL's host. Returns nil for local file URLs.
    func sourceLabel(for url: URL) -> String? {
        guard !url.isFileURL else { return nil }
        if let name = displayName(of: url), !name.isEmpty { return name }
        return url.host
    }
    func providerVersion(for url: URL, driveID: String?) -> String? { nil }
    func requiresRequestAuthorization(for url: URL) -> Bool { false }
    func reauthorize(_ resolved: MediaSource, for stable: MediaSource, driveID: String?, required: Bool) throws -> MediaSource {
        if required { throw WebDAVClient.outside() }
        return resolved
    }
    func reauthorize(_ resolved: MediaSource, for stable: MediaSource, driveID: String?, required: Bool, hadAuthorization: Bool) throws -> MediaSource {
        try reauthorize(resolved, for: stable, driveID: driveID, required: required)
    }
}

/// A remote drive the NAS browser can list and play from.
///
/// A new provider supplies:
/// - `id`, unique and stable (the browser keys its sidebar selection by it) and `displayName`;
/// - `rootFolder` and `list(_:)`, returning the same `NetworkShareEntry` rows the SMB browser shows
///   (folders, media, subtitles, already filtered and sorted: see `NetworkShareBrowser.sorted`);
/// - `playbackSource(for:)`, the STABLE source of a file: a plain URL that identifies it. The queue,
///   the playlist file, the history, the recents and `originalSource` keep it, so it holds no secret and
///   no signed or expiring query (the persistence layer keeps it because the registry owns it);
/// - `ownership(of:)` and `resolve(_:)`, the resolution hook. When the player opens a source whose URL a
///   provider owns, it calls `resolveForOpen` (which defaults to `resolve`) before it hands the URL to the engine and plays what it
///   returns: the URL to fetch (a short-lived signed download URL, say) and the headers to send (an
///   `Authorization`). The result is transient and may be reused briefly in memory. It is never
///   persisted, logged or passed to a subprocess. A failed cached startup resolves once again.
///   `resolve` may call the network and throw;
/// - `downloadSubtitle(_:)`, a size-capped local copy of a subtitle entry;
/// - optionally `availability`, `footnote`, `preparingNote` and `issue(for:)` for drive-specific states.
///
/// Where it registers: the module that owns the provider calls
/// `RemoteDriveRegistry.live.setProviders(_:for:)` with its own `RemoteDriveGroup` (the group is replaced
/// as a whole, so changing one module's providers never drops another's). The registry picks the
/// most specific owner of a URL. The app registers its groups in `FlayerPreferencesStore.attach(to:)`.
///
/// The chosen URL is used for the engine session. A reopen checks its expiry before reusing it.
///
/// Secrets stay in the Keychain (or are read from their owner on demand) and never enter the stable
/// `MediaSource`. A provider that needs an OAuth flow adds its own account type, sign-in and
/// registration; the browser state and the player need no change.
public protocol RemoteDriveProvider: Sendable {
    var id: String { get }
    var displayName: String { get }
    var rootFolder: RemoteDriveFolder { get }
    var availability: RemoteDriveAvailability { get }
    /// A short note shown under the file list of this drive.
    var footnote: String? { get }
    /// Shown while a listing waits for the drive to become ready (a drive that starts its own helper).
    var preparingNote: String? { get }
    /// The provider's installed helper version when known (e.g. QuarkFS `CFBundleShortVersionString`).
    var providerVersion: String? { get }
    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry]
    /// Passive listing: lists `folder` only when already ready without launching helper processes or prompting.
    /// Returns nil when not ready or on any error.
    func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]?
    /// Passive listing for library scans: never launches helpers or prompts, throws a typed `RemoteDriveScanError`,
    /// and reports direct children named and refused by the server.
    func listForScan(_ folder: RemoteDriveFolder, options: RemoteDriveScanOptions) async throws -> RemoteDriveScanListing
    /// Passive resolution: resolves `source` only when already ready without launching helper processes or prompting.
    /// Returns nil when not ready or on any error.
    func resolveIfReady(_ source: MediaSource) async -> MediaSource?
    /// Same passive readiness contract; preserves typed errors when available.
    func resolveForPreviewIfReady(_ source: MediaSource) async throws -> MediaSource?
    /// The stable, secret-free `MediaSource` that identifies `entry` in the library and caches, built
    /// synchronously without network I/O. Must produce the same identity that `playbackSource(for:)` writes
    /// into playback history.
    func stableSource(for entry: NetworkShareEntry) -> MediaSource
    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource
    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL
    func cachedVersion(of source: MediaSource) -> RemoteDriveVersion?
    func version(of source: MediaSource) async throws -> RemoteDriveVersion?
    func siblingSubtitles(of source: MediaSource) async throws -> [NetworkShareEntry]
    func siblingSidecars(of source: MediaSource) async throws -> RemoteDriveSidecarListing
    /// nil when the URL is not this provider's; otherwise how specific the claim is (the number of path
    /// components of its base), so that the registry picks the deepest base for nested servers.
    func ownership(of url: URL) -> Int?
    /// True when outgoing requests to this provider's origin must pass a fresh request-time check
    /// rather than replaying a previously obtained `Authorization` header.
    var requiresRequestAuthorization: Bool { get }
    /// Re-verifies the destination and refreshes `Authorization` on `resolved` immediately before
    /// a consumer connects. Throws when the request must not be sent.
    func reauthorize(_ resolved: MediaSource, for stable: MediaSource) throws -> MediaSource
    func reauthorize(_ resolved: MediaSource, for stable: MediaSource, hadAuthorization: Bool) throws -> MediaSource
    /// Called only for sources whose URL this provider owns. The default returns the source unchanged.
    func resolve(_ source: MediaSource) async throws -> MediaSource
    func resolveForOpen(_ source: MediaSource, knownFile: Bool) async throws -> MediaSource
    func resolveForOpen(_ source: MediaSource, knownFile: Bool, waitForBody: Bool) async throws -> MediaSource
    /// A drive-specific explanation of a failed listing, if there is one.
    func issue(for error: FlayerError) -> RemoteDriveIssue?
    /// Runs the `RemoteDriveIssue.Action` with this id (a re-login, say); the browser then reloads.
    func performIssueAction(_ id: String) async throws
}

public extension RemoteDriveProvider {
    var availability: RemoteDriveAvailability { .ready }
    var footnote: String? { nil }
    var preparingNote: String? { nil }
    var providerVersion: String? { nil }
    func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]? { nil }
    func listForScan(_ folder: RemoteDriveFolder, options: RemoteDriveScanOptions = .init()) async throws -> RemoteDriveScanListing {
        try Task.checkCancellation()
        guard let entries = await listIfReady(folder) else {
            try Task.checkCancellation()
            throw RemoteDriveScanError(reason: .other)
        }
        return RemoteDriveScanListing(entries: entries)
    }
    func resolveIfReady(_ source: MediaSource) async -> MediaSource? { nil }
    func resolveForPreviewIfReady(_ source: MediaSource) async throws -> MediaSource? { await resolveIfReady(source) }
    func stableSource(for entry: NetworkShareEntry) -> MediaSource {
        var source = MediaSource(url: entry.url, kind: .url, title: entry.url.deletingPathExtension().lastPathComponent)
        source.driveID = id
        return source
    }
    func owns(_ url: URL) -> Bool { ownership(of: url) != nil }
    var requiresRequestAuthorization: Bool { false }
    func reauthorize(_ resolved: MediaSource, for stable: MediaSource) throws -> MediaSource { resolved }
    func reauthorize(_ resolved: MediaSource, for stable: MediaSource, hadAuthorization: Bool) throws -> MediaSource {
        try reauthorize(resolved, for: stable)
    }
    func resolve(_ source: MediaSource) async throws -> MediaSource { source }
    func resolveForOpen(_ source: MediaSource, knownFile: Bool) async throws -> MediaSource {
        try await resolve(source)
    }
    func resolveForOpen(_ source: MediaSource, knownFile: Bool, waitForBody: Bool) async throws -> MediaSource {
        try await resolveForOpen(source, knownFile: knownFile)
    }
    func cachedVersion(of source: MediaSource) -> RemoteDriveVersion? { nil }
    func version(of source: MediaSource) async throws -> RemoteDriveVersion? { nil }
    func siblingSubtitles(of source: MediaSource) async throws -> [NetworkShareEntry] { [] }
    func siblingSidecars(of source: MediaSource) async throws -> RemoteDriveSidecarListing {
        RemoteDriveSidecarListing(subtitles: try await siblingSubtitles(of: source))
    }
    func issue(for error: FlayerError) -> RemoteDriveIssue? { nil }
    func performIssueAction(_ id: String) async throws {}
}

/// A set of providers one module registers and replaces as a whole.
public struct RemoteDriveGroup: Hashable, Sendable {
    public let name: String
    public init(_ name: String) { self.name = name }
    public static let quarkFS = RemoteDriveGroup("quarkfs")
    public static let webDAV = RemoteDriveGroup("webdav")
}

/// Internal scheduling hooks so post-open sidecar discovery shares the byte cache's per-origin
/// background permit budget without altering Drive Browser listings or any other caller.
protocol RemoteDriveSidecarScheduling: Sendable {
    func siblingSidecars(of source: MediaSource, hostScheduler: RemoteCacheHostScheduler?,
                         sidecarScope: RemoteCacheHostScheduler.SidecarScope?) async throws -> RemoteDriveSidecarListing
    func downloadSubtitle(_ entry: NetworkShareEntry, for source: MediaSource, hostScheduler: RemoteCacheHostScheduler?,
                          sidecarScope: RemoteCacheHostScheduler.SidecarScope?) async throws -> URL
}

protocol RemoteDriveProviderSidecarScheduling: Sendable {
    func siblingSidecars(of source: MediaSource, hostScheduler: RemoteCacheHostScheduler?,
                         sidecarScope: RemoteCacheHostScheduler.SidecarScope?) async throws -> RemoteDriveSidecarListing
    func downloadSubtitle(_ entry: NetworkShareEntry, hostScheduler: RemoteCacheHostScheduler?,
                          sidecarScope: RemoteCacheHostScheduler.SidecarScope?) async throws -> URL
}

/// Opt-in hook for providers whose media API can reject a token before its locally known expiry.
protocol RemoteDrivePlaybackCredentialRecovering: AnyObject, Sendable {
    func recoverCredential(for stable: MediaSource, requestURL: URL, rejectedAuthorization: String) async throws
}

protocol RemoteDrivePlaybackRecoveryRouting: Sendable {
    func playbackRecovery(for stable: MediaSource) -> RemoteCacheUpstream.Authorizer.Recovery?
}

extension RemoteDriveRegistry: RemoteDrivePlaybackRecoveryRouting {
    func playbackRecovery(for stable: MediaSource) -> RemoteCacheUpstream.Authorizer.Recovery? {
        guard let initial = owner(of: stable.url) as? any RemoteDrivePlaybackCredentialRecovering else { return nil }
        return { [weak self, weak initial] url, rejected in
            guard let initial,
                  let current = self?.owner(of: stable.url) as? any RemoteDrivePlaybackCredentialRecovering,
                  current === initial else { throw RemoteCacheFetchError.unauthorized }
            try await current.recoverCredential(for: stable, requestURL: url, rejectedAuthorization: rejected)
        }
    }
}

extension RemoteDriveResolving {
    /// Response-time check in addition to request-time authorization. A stale registration,
    /// a changed provider, or a delivery URL cannot identify an original bridge read.
    func quarkFSReadScope(for stableURL: URL, driveID: String?) -> QuarkFSBridge.ReadScope? {
        guard driveID == "quarkfs", let registry = self as? RemoteDriveRegistry else { return nil }
        let revision = registry.resolutionCacheRevision
        return { [weak registry] url in
            guard url == stableURL, let registry,
                  let owner = registry.owner(of: url) as? WebDAVDriveProvider,
                  owner.id == "quarkfs", owner.verifiesQuarkFSReads else { return false }
            return registry.resolutionCacheRevision == revision
        }
    }

    func byteCacheAuthorizer(for stable: MediaSource, driveID: String?, hadAuthorization: Bool) -> RemoteCacheUpstream.Authorizer {
        let recovery = (self as? any RemoteDrivePlaybackRecoveryRouting)?.playbackRecovery(for: stable)
        let scope = hadAuthorization ? quarkFSReadScope(for: stable.url, driveID: driveID) : nil
        return .init(onUnauthorized: recovery, quarkFSReadScope: scope) { url in
            let candidate = MediaSource(url: url, kind: .url)
            let updated = try self.reauthorize(candidate, for: stable, driveID: driveID,
                                                required: true, hadAuthorization: hadAuthorization)
            return updated.headers.first { $0.key.lowercased() == "authorization" }?.value
        }
    }
}

protocol RemoteDriveRetryPolicyProviding: Sendable {
    func bodyCheckRetryPolicy(for url: URL) -> WebDAVRetryPolicy
}

extension RemoteDriveResolving {
    func bodyCheckRetryPolicy(for url: URL) -> WebDAVRetryPolicy {
        (self as? any RemoteDriveRetryPolicyProviding)?.bodyCheckRetryPolicy(for: url) ?? WebDAVRetryPolicy()
    }
}

/// The providers that are currently registered. `live` starts empty: the app registers its groups at
/// launch, so nothing reads drive files or settings before that (and tests never do).
public final class RemoteDriveRegistry: RemoteDriveResolving, RemoteDriveSidecarScheduling, RemoteDriveRetryPolicyProviding, RemoteDriveOpenVersionResolving, @unchecked Sendable {
    public static let live = RemoteDriveRegistry()

    private let lock = NSLock()
    private var order: [RemoteDriveGroup] = []
    private var groups: [RemoteDriveGroup: [any RemoteDriveProvider]] = [:]
    private var revision: UInt64 = 0
    private var readinessObservers: [UUID: AsyncStream<Void>.Continuation] = [:]

    /// Buffered invalidation only. The observer reads new, local facts; no network work is scheduled.
    func readinessChanges() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock { readinessObservers[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            _ = self.lock.withLock { self.readinessObservers.removeValue(forKey: id) }
        }
        return stream
    }

    func notifyReadinessChanged() {
        let observers = lock.withLock { Array(readinessObservers.values) }
        for observer in observers { observer.yield(()) }
    }

    public init() {}

    /// Replaces the providers of `group` and leaves every other group alone.
    public func setProviders(_ providers: [any RemoteDriveProvider], for group: RemoteDriveGroup) {
        lock.withLock {
            if groups[group] == nil { order.append(group) }
            groups[group] = providers
            revision &+= 1
        }
        notifyReadinessChanged()
    }

    public func removeProviders(for group: RemoteDriveGroup) {
        lock.withLock {
            groups[group] = nil; order.removeAll { $0 == group }
            revision &+= 1
        }
        notifyReadinessChanged()
    }

    public var resolutionCacheRevision: UInt64 { lock.withLock { revision } }

    public var providers: [any RemoteDriveProvider] {
        lock.lock(); defer { lock.unlock() }
        return order.flatMap { groups[$0] ?? [] }
    }

    public func provider(id: String) -> (any RemoteDriveProvider)? { providers.first { $0.id == id } }

    /// The provider with the deepest claim on the URL.
    func owner(of url: URL) -> (any RemoteDriveProvider)? {
        guard !url.isFileURL else { return nil }
        var best: (provider: any RemoteDriveProvider, depth: Int)?
        for provider in providers {
            guard let depth = provider.ownership(of: url) else { continue }
            if best == nil || depth > best!.depth { best = (provider, depth) }
        }
        return best?.provider
    }

    public func owns(_ url: URL) -> Bool { owner(of: url) != nil }

    public func driveID(of url: URL) -> String? { owner(of: url)?.id }

    public func preparingNote(for url: URL) -> String? { owner(of: url)?.preparingNote }

    public func displayName(of url: URL) -> String? { owner(of: url)?.displayName }

    public func providerVersion(for url: URL, driveID: String?) -> String? {
        if let owner = owner(of: url) { return owner.providerVersion }
        if let driveID { return provider(id: driveID)?.providerVersion }
        return nil
    }

    public func requiresRequestAuthorization(for url: URL) -> Bool {
        owner(of: url)?.requiresRequestAuthorization ?? false
    }

    public func reauthorize(_ resolved: MediaSource, for stable: MediaSource, driveID: String? = nil, required: Bool = false) throws -> MediaSource {
        try reauthorize(resolved, for: stable, driveID: driveID, required: required, hadAuthorization: false)
    }

    public func reauthorize(_ resolved: MediaSource, for stable: MediaSource, driveID: String? = nil, required: Bool = false, hadAuthorization: Bool) throws -> MediaSource {
        if let provider = owner(of: stable.url) {
            if provider.requiresRequestAuthorization {
                return try provider.reauthorize(resolved, for: stable, hadAuthorization: hadAuthorization)
            }
            guard !required else { throw WebDAVClient.outside() }
            return resolved
        }
        if let id = driveID ?? stable.driveID ?? resolved.driveID,
           let provider = provider(id: id),
           provider.requiresRequestAuthorization {
            return try provider.reauthorize(resolved, for: stable, hadAuthorization: hadAuthorization)
        }
        if required { throw WebDAVClient.outside() }
        return resolved
    }

    public func resolve(_ source: MediaSource) async throws -> MediaSource {
        guard let provider = owner(of: source.url) else { return source }
        return try await provider.resolve(source)
    }

    public func resolveForOpen(_ source: MediaSource, knownFile: Bool) async throws -> MediaSource {
        try await resolveForOpen(source, knownFile: knownFile, waitForBody: true)
    }

    public func resolveForOpen(_ source: MediaSource, knownFile: Bool, waitForBody: Bool) async throws -> MediaSource {
        guard let provider = owner(of: source.url) else { return source }
        return try await provider.resolveForOpen(source, knownFile: knownFile, waitForBody: waitForBody)
    }

    public func cachedVersion(of source: MediaSource) -> RemoteDriveVersion? {
        owner(of: source.url)?.cachedVersion(of: source)
    }

    public func version(of source: MediaSource) async throws -> RemoteDriveVersion? {
        try await owner(of: source.url)?.version(of: source)
    }

    func versionForOpen(of source: MediaSource) async throws -> RemoteDriveOpenVersion {
        guard let provider = owner(of: source.url) else { return .value(nil) }
        if let passive = provider as? any RemoteDriveOpenVersionResolving {
            return try await passive.versionForOpen(of: source)
        }
        return .value(try await provider.version(of: source))
    }

    public func siblingSubtitles(of source: MediaSource) async throws -> [NetworkShareEntry] {
        try await owner(of: source.url)?.siblingSubtitles(of: source) ?? []
    }

    public func siblingSidecars(of source: MediaSource) async throws -> RemoteDriveSidecarListing {
        try await siblingSidecars(of: source, hostScheduler: nil)
    }

    func siblingSidecars(of source: MediaSource, hostScheduler: RemoteCacheHostScheduler?,
                         sidecarScope: RemoteCacheHostScheduler.SidecarScope? = nil) async throws -> RemoteDriveSidecarListing {
        guard let provider = owner(of: source.url) else { return RemoteDriveSidecarListing() }
        if let scheduled = provider as? any RemoteDriveProviderSidecarScheduling {
            return try await scheduled.siblingSidecars(of: source, hostScheduler: hostScheduler, sidecarScope: sidecarScope)
        }
        if let hostScheduler, let host = RemoteCacheHostScheduler.originKey(for: source.url) {
            let permit = try await hostScheduler.acquireSidecar(host: host, scope: sidecarScope)
            defer { permit.release() }
            return try await provider.siblingSidecars(of: source)
        }
        return try await provider.siblingSidecars(of: source)
    }

    public func downloadSubtitle(_ entry: NetworkShareEntry, for source: MediaSource) async throws -> URL {
        try await downloadSubtitle(entry, for: source, hostScheduler: nil)
    }

    public func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]? {
        guard let provider = owner(of: folder.url) else { return nil }
        return await provider.listIfReady(folder)
    }

    public func resolveForPreviewIfReady(_ source: MediaSource) async throws -> MediaSource? {
        guard let provider = owner(of: source.url) else { return nil }
        return try await provider.resolveForPreviewIfReady(source)
    }

    public func resolveIfReady(_ source: MediaSource) async -> MediaSource? {
        guard let provider = owner(of: source.url) else { return nil }
        return await provider.resolveIfReady(source)
    }

    func downloadSubtitle(_ entry: NetworkShareEntry, for source: MediaSource, hostScheduler: RemoteCacheHostScheduler?,
                          sidecarScope: RemoteCacheHostScheduler.SidecarScope? = nil) async throws -> URL {
        guard entry.kind == .subtitle, let provider = owner(of: source.url), provider.owns(entry.url) else {
            throw URLError(.resourceUnavailable)
        }
        if let scheduled = provider as? any RemoteDriveProviderSidecarScheduling {
            return try await scheduled.downloadSubtitle(entry, hostScheduler: hostScheduler, sidecarScope: sidecarScope)
        }
        if let hostScheduler, let host = RemoteCacheHostScheduler.originKey(for: entry.url) {
            let permit = try await hostScheduler.acquireSidecar(host: host, scope: sidecarScope)
            defer { permit.release() }
            return try await provider.downloadSubtitle(entry)
        }
        return try await provider.downloadSubtitle(entry)
    }

    func bodyCheckRetryPolicy(for url: URL) -> WebDAVRetryPolicy {
        (owner(of: url) as? any RemoteDriveRetryPolicyProviding)?.bodyCheckRetryPolicy(for: url) ?? WebDAVRetryPolicy()
    }
}

/// Where a request that carries a drive's `Authorization` may travel.
public enum RemoteDriveProxyPolicy {
    /// A request that carries the credential over plain http is never proxied: a proxy would read it in
    /// clear text. https requests may use the proxy (a CONNECT tunnel hides the header). One predicate
    /// serves the WebDAV client (URLSession) and the coordinator (mpv's `http-proxy`).
    public static func mayUseProxy(to url: URL, carriesAuthorization: Bool) -> Bool {
        !(carriesAuthorization && url.scheme?.lowercased() == "http")
    }

    /// True when the system's proxy settings would route a request to `url` through a proxy. AVFoundation
    /// follows those settings and cannot be told otherwise per asset.
    public static func systemProxyApplies(to url: URL) -> Bool {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
              let proxies = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[String: Any]] else { return false }
        return proxies.contains { ($0[kCFProxyTypeKey as String] as? String) != (kCFProxyTypeNone as String) }
    }
}
