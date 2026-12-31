import CryptoKit
import Foundation
import os

/// A WebDAV server as a remote drive. Credentials come from a supplier closure that is called for
/// every request, so the secret is not held here; the Basic header is produced only for URLs of this
/// server's origin and below its base path.
public struct WebDAVDriveProvider: RemoteDriveProvider, RemoteDriveProviderSidecarScheduling, RemoteDriveRetryPolicyProviding, RemoteDriveOpenVersionResolving {
    public struct Credentials: Sendable {
        public let username: String
        public let password: String
        public init(username: String, password: String) { self.username = username; self.password = password }
    }

    public static let listedVersionMaxAge: TimeInterval = 5 * 60

    private static let continuousClockOrigin = ContinuousClock.now

    /// Monotonic clock that keeps advancing while the Mac sleeps, so a folder listing from before
    /// sleep expires on schedule after wake instead of hiding a same-size file replacement.
    static func continuousClockSeconds(now: () -> ContinuousClock.Instant = { ContinuousClock().now }) -> TimeInterval {
        let origin = continuousClockOrigin
        let elapsed = now() - origin
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    private struct ListedFile: Sendable {
        // Known files can lack validators. Do not mistake an unusable version for an unlisted URL.
        let version: RemoteDriveVersion?
    }

    private struct FolderSnapshot: Sendable {
        let listedAt: TimeInterval
        let files: [Data: ListedFile]
    }

    private struct Listings: Sendable {
        var latest: [Data: UUID] = [:]
        var folders: [Data: FolderSnapshot] = [:]
        var fileCount = 0
    }

    public let id: String
    public let displayName: String
    private let footnoteText: @Sendable () -> String?
    private let base: @Sendable () -> URL
    private let credentials: @Sendable () -> Credentials?
    private let requestCredentials: (@Sendable (URL) throws -> Credentials?)?
    private let state: @Sendable () -> RemoteDriveAvailability
    private let note: @Sendable () -> String?
    private let prepare: @Sendable (_ probe: @escaping @Sendable () async throws -> Void) async throws -> Void
    private let explain: @Sendable (FlayerError) -> RemoteDriveIssue?
    private let active: @Sendable () -> Bool
    private let isReadyPassively: @Sendable () -> Bool
    private let passiveScanReadiness: (@Sendable () -> RemoteDriveScanReason?)?
    /// Injected per provider; fixtures may replace transport on their private copy before registration.
    var configuration: @Sendable () -> URLSessionConfiguration
    private let downloadDirectory: @Sendable () -> URL
    private let retryPolicy: WebDAVRetryPolicy
    /// Only installed by the QuarkFS bridge; invalidates cached settings, never supplies credentials.
    var resetForExplicitBrowserRetry: (@Sendable () -> Void)?
    /// Synthetic DAV validators are only valid during the lifetime of the helper that issued them.
    var quarkFSGeneration: (@Sendable () -> String?)?
    var passiveQuarkSnapshot: (@Sendable () -> (status: QuarkFSBridge.Status, generation: String?))?
    private var helperGeneration: RemoteDriveVersion.HelperGeneration? {
        guard let current = quarkFSGeneration, let id = current() else { return nil }
        return .init(id: id, current: current)
    }
    private let isQuarkFS: Bool
    private let quarkFSVersion: (@Sendable () -> String?)?
    private let firstByteTimeout: TimeInterval
    private let clock: @Sendable () -> TimeInterval
    private let listings = OSAllocatedUnfairLock(initialState: Listings())

    /// `owning` controls URL ownership independently of readiness. `prepare` may start a helper and probe
    /// its readiness. `requestCredentials` can verify a specific request's destination before it is sent.
    public init(id: String, displayName: String, baseURL: @escaping @Sendable () -> URL,
                credentials: @escaping @Sendable () -> Credentials? = { nil },
                requestCredentials: (@Sendable (URL) throws -> Credentials?)? = nil,
                availability: @escaping @Sendable () -> RemoteDriveAvailability = { .ready },
                footnote: @escaping @Sendable () -> String? = { nil },
                preparingNote: @escaping @Sendable () -> String? = { nil },
                prepare: @escaping @Sendable (_ probe: @escaping @Sendable () async throws -> Void) async throws -> Void = { _ in },
                owning: @escaping @Sendable () -> Bool = { true },
                issue: @escaping @Sendable (FlayerError) -> RemoteDriveIssue? = { _ in nil },
                configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
                downloadDirectory: @escaping @Sendable () -> URL = { WebDAVClient.runDirectory },
                retryPolicy: WebDAVRetryPolicy = .init()) {
        self.init(id: id, displayName: displayName, baseURL: baseURL, credentials: credentials,
                  requestCredentials: requestCredentials, availability: availability, footnote: footnote,
                  preparingNote: preparingNote, prepare: prepare, owning: owning, issue: issue,
                  configuration: configuration, downloadDirectory: downloadDirectory,
                  retryPolicy: retryPolicy, isQuarkFS: false, firstByteTimeout: DriveFileBodyFailure.firstByteTimeout)
    }

    init(id: String, displayName: String, baseURL: @escaping @Sendable () -> URL,
         credentials: @escaping @Sendable () -> Credentials? = { nil },
         requestCredentials: (@Sendable (URL) throws -> Credentials?)? = nil,
         availability: @escaping @Sendable () -> RemoteDriveAvailability = { .ready },
         footnote: @escaping @Sendable () -> String? = { nil },
         preparingNote: @escaping @Sendable () -> String? = { nil },
         prepare: @escaping @Sendable (_ probe: @escaping @Sendable () async throws -> Void) async throws -> Void = { _ in },
         owning: @escaping @Sendable () -> Bool = { true },
         issue: @escaping @Sendable (FlayerError) -> RemoteDriveIssue? = { _ in nil },
         configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
         downloadDirectory: @escaping @Sendable () -> URL = { WebDAVClient.runDirectory },
         retryPolicy: WebDAVRetryPolicy = .init(),
         isQuarkFS: Bool,
         quarkFSVersion: (@Sendable () -> String?)? = nil,
         firstByteTimeout: TimeInterval = DriveFileBodyFailure.firstByteTimeout,
         clock: (@Sendable () -> TimeInterval)? = nil,
         isReadyPassively: @escaping @Sendable () -> Bool = { true },
         passiveScanReadiness: (@Sendable () -> RemoteDriveScanReason?)? = nil) {
        self.active = owning
        self.isReadyPassively = isReadyPassively
        self.passiveScanReadiness = passiveScanReadiness
        self.id = id; self.displayName = displayName; self.base = baseURL; self.credentials = credentials
        self.requestCredentials = requestCredentials
        self.state = availability; self.footnoteText = footnote; self.note = preparingNote; self.prepare = prepare; self.explain = issue
        self.configuration = configuration; self.downloadDirectory = downloadDirectory
        self.retryPolicy = retryPolicy
        self.isQuarkFS = isQuarkFS
        self.quarkFSVersion = quarkFSVersion
        self.firstByteTimeout = firstByteTimeout
        self.clock = clock ?? { Self.continuousClockSeconds(now: retryPolicy.now) }
    }

    public init(id: String, displayName: String, baseURL: URL, credentials: @escaping @Sendable () -> Credentials?,
                configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
                downloadDirectory: @escaping @Sendable () -> URL = { WebDAVClient.runDirectory },
                retryPolicy: WebDAVRetryPolicy = .init()) {
        self.init(id: id, displayName: displayName, baseURL: { baseURL }, credentials: credentials,
                  configuration: configuration, downloadDirectory: downloadDirectory, retryPolicy: retryPolicy)
    }

    public var rootFolder: RemoteDriveFolder { RemoteDriveFolder(url: WebDAVClient.directoryURL(base())) }
    public var availability: RemoteDriveAvailability { state() }
    public var footnote: String? { footnoteText() }
    public var preparingNote: String? { note() }
    public var providerVersion: String? { quarkFSVersion?() }
    public var requiresRequestAuthorization: Bool { requestCredentials != nil }
    // A user-configured DAV entry cannot opt into the built-in bridge by name or URL.
    var verifiesQuarkFSReads: Bool { isQuarkFS && requiresRequestAuthorization && quarkFSGeneration != nil }
    var passiveScanNotReadyReason: RemoteDriveScanReason? { passiveScanReadiness?() }

    func bodyCheckRetryPolicy(for url: URL) -> WebDAVRetryPolicy { retryPolicy }

    private var client: WebDAVClient {
        let baseURL = base()
        return WebDAVClient(baseURL: baseURL, requestAuthorization: { try authorization(for: $0, relativeTo: baseURL) },
                            recheckRedirectAuthorization: requestCredentials != nil,
                            configuration: configuration, downloadDirectory: downloadDirectory,
                            retryPolicy: retryPolicy, isQuarkFS: isQuarkFS, quarkFSVersion: quarkFSVersion,
                            firstByteTimeout: firstByteTimeout)
    }

    private func ready() async throws {
        try await prepare { try await client.ping() }
    }

    public func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
        try await fetchListing(folder, passive: false)
    }

    /// Passive listing: never runs `prepare` or launches a helper, never prompts, and returns nil on error.
    public func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]? {
        guard !Task.isCancelled, active(), availability == .ready, isReadyPassively(), owns(folder.url) else { return nil }
        return try? await fetchListing(folder, passive: true)
    }

    /// Passive listing for scans: never launches helpers or prompts, classifies transport/HTTP/bridge failures,
    /// and reports refused direct children instead of dropping them.
    public func listForScan(_ folder: RemoteDriveFolder, options: RemoteDriveScanOptions = .init()) async throws -> RemoteDriveScanListing {
        try Task.checkCancellation()
        if let notReady = passiveScanReadiness?() { throw RemoteDriveScanError(reason: notReady) }
        switch availability {
        case .ready: break
        case .needsAttention: throw RemoteDriveScanError(reason: .signInNeeded)
        case .hidden: throw RemoteDriveScanError(reason: isQuarkFS ? .notRunning : .other)
        }
        guard active(), isReadyPassively(), owns(folder.url) else {
            throw RemoteDriveScanError(reason: passiveScanReadiness?() ?? (isQuarkFS ? .notRunning : .other))
        }
        let folderKey = Self.folderKey(folder.url)
        let request = UUID()
        listings.withLock { $0.latest[folderKey] = request }
        defer {
            listings.withLock { state in
                if state.latest[folderKey] == request { state.latest[folderKey] = nil }
            }
        }
        let generation = helperGeneration
        let listedAt = clock()
        let listing: RemoteDriveScanListing
        do {
            listing = try await client.listForScan(folder.url, passiveRetry: isQuarkFS, timeoutOverride: options.timeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            if let notReady = passiveScanReadiness?() { throw RemoteDriveScanError(reason: notReady) }
            if let scanError = error as? RemoteDriveScanError { throw scanError }
            throw RemoteDriveScanError(reason: .other)
        }
        try Task.checkCancellation()
        if let notReady = passiveScanReadiness?() { throw RemoteDriveScanError(reason: notReady) }
        guard active(), isReadyPassively(), owns(folder.url) else {
            throw RemoteDriveScanError(reason: isQuarkFS ? .notRunning : .other)
        }

        var entries = listing.entries
        let current = quarkFSGeneration == nil || generation?.isCurrent == true
        let scope: NetworkShareEntry.HelperFrameScope?
        if !isQuarkFS {
            scope = nil
        } else if current, let generation, !generation.id.isEmpty {
            scope = .verified(Data(SHA256.hash(data: Data(generation.id.utf8))).base64EncodedString())
        } else {
            scope = .listing(UUID())
        }
        var files: [Data: ListedFile] = [:]
        for index in entries.indices where entries[index].kind == .media {
            if let scope { entries[index].helperFrameScope = scope }
            guard current, listing.refusedChildren.isEmpty else { continue }
            let entry = entries[index]
            var version = RemoteDriveVersion(size: entry.size, etag: entry.etag, modified: entry.modified)
            version.helperGeneration = generation
            files[Self.listingKey(entry.url)] = ListedFile(version: RemoteCacheRouting.hasUsableDriveVersion(version) ? version : nil)
        }
        try Task.checkCancellation()
        if current, listing.refusedChildren.isEmpty {
            let snapshot = FolderSnapshot(listedAt: listedAt, files: files)
            listings.withLock { state in
                guard state.latest[folderKey] == request else { return }
                state.fileCount -= state.folders.removeValue(forKey: folderKey)?.files.count ?? 0
                guard !snapshot.files.isEmpty else { return }
                if state.fileCount + snapshot.files.count > WebDAVClient.entryLimit {
                    state.folders.removeAll()
                    state.fileCount = 0
                }
                state.folders[folderKey] = snapshot
                state.fileCount += snapshot.files.count
            }
        }
        return RemoteDriveScanListing(entries: entries, refusedChildren: listing.refusedChildren, skippedRows: listing.skippedRows,
                                      preservedNames: listing.preservedNames, inferredMediaNames: listing.inferredMediaNames)
    }

    private func fetchListing(_ folder: RemoteDriveFolder, passive: Bool) async throws -> [NetworkShareEntry] {
        try Task.checkCancellation()
        let folderKey = Self.folderKey(folder.url)
        let request = UUID()
        listings.withLock { $0.latest[folderKey] = request }
        defer {
            listings.withLock { state in
                if state.latest[folderKey] == request { state.latest[folderKey] = nil }
            }
        }
        if !passive { try await ready() }
        let generation = helperGeneration
        let listedAt = clock()
        var entries = try await client.list(folder.url, browsing: !passive, passiveRetry: passive && isQuarkFS)
        try Task.checkCancellation()
        if passive, !(active() && isReadyPassively() && owns(folder.url)) { throw CancellationError() }

        // Stamp once, before an image lookup can reuse a JPEG without looking up the byte cache.
        // Never expose helper process details to the browser or perform a probe per tile.
        let current = quarkFSGeneration == nil || generation?.isCurrent == true
        let scope: NetworkShareEntry.HelperFrameScope?
        if !isQuarkFS {
            scope = nil
        } else if current, let generation, !generation.id.isEmpty {
            scope = .verified(Data(SHA256.hash(data: Data(generation.id.utf8))).base64EncodedString())
        } else {
            scope = .listing(UUID())
        }
        var files: [Data: ListedFile] = [:]
        for index in entries.indices where entries[index].kind == .media {
            if let scope { entries[index].helperFrameScope = scope }
            guard current else { continue }
            let entry = entries[index]
            var version = RemoteDriveVersion(size: entry.size, etag: entry.etag, modified: entry.modified)
            version.helperGeneration = generation
            files[Self.listingKey(entry.url)] = ListedFile(version: RemoteCacheRouting.hasUsableDriveVersion(version) ? version : nil)
        }
        try Task.checkCancellation()
        guard current else { return entries }
        // Publish membership and versions together. A slow old response must not undo a later
        // refresh (even with an identical clock tick); a failed refresh keeps the previous snapshot.
        let snapshot = FolderSnapshot(listedAt: listedAt, files: files)
        listings.withLock { state in
            guard state.latest[folderKey] == request else { return }
            state.fileCount -= state.folders.removeValue(forKey: folderKey)?.files.count ?? 0
            guard !snapshot.files.isEmpty else { return }
            if state.fileCount + snapshot.files.count > WebDAVClient.entryLimit {
                state.folders.removeAll()
                state.fileCount = 0
            }
            state.folders[folderKey] = snapshot
            state.fileCount += snapshot.files.count
        }
        return entries
    }

    /// Passive resolution: resolves `source` only when already ready without launching helper processes or prompting.
    public func resolveIfReady(_ source: MediaSource) async -> MediaSource? {
        try? await resolveForPreviewIfReady(source)
    }

    public func resolveForPreviewIfReady(_ source: MediaSource) async throws -> MediaSource? {
        guard !Task.isCancelled, active(), availability == .ready, isReadyPassively(),
              ownership(of: source.url) != nil else { return nil }
        let client = self.client
        let target = try await client.resolve(source.url)
        try Task.checkCancellation()
        var resolved = source
        resolved.url = target.url
        if resolved.title.isEmpty { resolved.title = source.displayTitle }
        // Credentials are scoped to the verified destination, never copied to a redirected preview.
        resolved.headers = resolved.headers.filter { !["authorization", "cookie", "proxy-authorization"].contains($0.key.lowercased()) }
        if target.sendsAuthorization,
           let header = try authorization(for: target.url, relativeTo: client.baseURL) {
            resolved.headers["Authorization"] = header
        }
        return resolved
    }

    /// The plain file URL: no header, no secret. Built without network I/O so browsing and playback share one identity.
    public func stableSource(for entry: NetworkShareEntry) -> MediaSource {
        var source = MediaSource(url: entry.url, kind: .url, title: entry.url.deletingPathExtension().lastPathComponent)
        source.driveID = id
        return source
    }

    /// The plain file URL: no header, no secret. The player calls `resolve` when it opens the file.
    public func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
        stableSource(for: entry)
    }

    public func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL {
        try await downloadSubtitle(entry, hostScheduler: nil)
    }

    func downloadSubtitle(_ entry: NetworkShareEntry, hostScheduler: RemoteCacheHostScheduler?,
                          sidecarScope: RemoteCacheHostScheduler.SidecarScope? = nil) async throws -> URL {
        // Automatic sidecar discovery may still be finishing when the helper exits.
        if isQuarkFS { guard isReadyPassively() else { throw CancellationError() } }
        else { try await ready() }
        return try await client.download(entry.url, hostScheduler: hostScheduler, sidecarScope: sidecarScope)
    }

    public func cachedVersion(of source: MediaSource) -> RemoteDriveVersion? {
        guard owns(source.url) else { return nil }
        let folder = Self.folderKey(source.url, parent: true)
        let key = Self.listingKey(source.url)
        let now = clock()
        let version: RemoteDriveVersion? = listings.withLock { state in
            guard let snapshot = state.folders[folder] else { return nil }
            let age = now - snapshot.listedAt
            guard age >= 0, age <= Self.listedVersionMaxAge else { return nil }
            return snapshot.files[key]?.version
        }
        // Never query the file system or libproc under the shared listings lock. For a local
        // helper get both liveness and generation in one observation: an engine record alone
        // cannot attest to a listing while the helper is closed.
        guard let version else { return nil }
        if let snapshot = passiveQuarkSnapshot, let generation = version.helperGeneration {
            guard snapshot().generation == generation.id else { return nil }
        } else {
            guard version.helperGeneration?.isCurrent != false else { return nil }
            if isQuarkFS, !isReadyPassively() { return nil }
        }
        return version
    }

    public func version(of source: MediaSource) async throws -> RemoteDriveVersion? {
        if case .value(let version) = try await versionForOpen(of: source) { return version }
        return nil
    }

    func versionForOpen(of source: MediaSource) async throws -> RemoteDriveOpenVersion {
        guard owns(source.url) else { return .value(nil) }
        // Optional metadata never starts a helper. Distinguish "not ready yet" from an
        // answered version request without usable validators for this particular open.
        if isQuarkFS { guard isReadyPassively() else { return .afterResolution } }
        else { try await ready() }
        try Task.checkCancellation()
        let generation = helperGeneration
        var version = try await client.version(of: source.url)
        if quarkFSGeneration != nil {
            guard let generation else { return .value(nil) }
            guard generation.isCurrent else { return .afterResolution }
        }
        version?.helperGeneration = generation
        return .value(version)
    }

    public func siblingSubtitles(of source: MediaSource) async throws -> [NetworkShareEntry] {
        try await siblingSidecars(of: source).subtitles
    }

    public func siblingSidecars(of source: MediaSource) async throws -> RemoteDriveSidecarListing {
        try await siblingSidecars(of: source, hostScheduler: nil)
    }

    func siblingSidecars(of source: MediaSource, hostScheduler: RemoteCacheHostScheduler?,
                         sidecarScope: RemoteCacheHostScheduler.SidecarScope? = nil) async throws -> RemoteDriveSidecarListing {
        guard owns(source.url) else { return RemoteDriveSidecarListing() }
        let parent = source.url.deletingLastPathComponent()
        guard owns(parent) else { return RemoteDriveSidecarListing() }
        if isQuarkFS { guard isReadyPassively() else { return .init() } }
        else { try await ready() }
        let client = self.client
        let parentPath = WebDAVClient.pathComponents(parent)
        let entries = try await client.list(parent, hostScheduler: hostScheduler, sidecarScope: sidecarScope).filter {
            WebDAVClient.pathComponents($0.url).dropLast() == parentPath[...]
        }
        var seenVideos = Set<URL>()
        let videos = entries.compactMap { entry -> URL? in
            guard entry.kind == .media, SubtitleLocator.isVideoFile(entry.url),
                  seenVideos.insert(entry.url).inserted else { return nil }
            return entry.url
        }
        var subtitles = entries.filter { $0.kind == .subtitle }
        let companions = entries.filter { $0.kind == .folder && SubtitleLocator.isCompanionDirectory(named: $0.name) }
        var listedFolders = Set<URL>()
        for folder in companions where listedFolders.insert(folder.url).inserted {
            try Task.checkCancellation()
            do {
                let children = try await client.list(folder.url, hostScheduler: hostScheduler, sidecarScope: sidecarScope)
                let path = WebDAVClient.pathComponents(folder.url)
                subtitles += children.filter {
                    $0.kind == .subtitle && WebDAVClient.pathComponents($0.url).dropLast() == path[...]
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A companion folder can be unreadable even when other sidecars are available.
                try Task.checkCancellation()
            }
        }
        try Task.checkCancellation()
        var seen = Set<URL>()
        let filteredSubtitles = subtitles.filter {
            SubtitleLocator.subtitleExtension(of: $0.url) != nil && seen.insert($0.url).inserted
        }
        return RemoteDriveSidecarListing(subtitles: filteredSubtitles, videos: videos)
    }

    public func issue(for error: FlayerError) -> RemoteDriveIssue? { explain(error) }

    // Authorization is also scoped by `owning`: a drive that does not claim a URL never signs it.

    public func ownership(of url: URL) -> Int? {
        guard active() else { return nil }
        let base = base()
        return WebDAVClient.isInside(url, base: base) ? WebDAVClient.pathComponents(base).count : nil
    }

    /// Probes the stable URL with GET and `Range: bytes=0-3` (never HEAD: some servers refuse it) and
    /// cancels the transfer once the headers (or initial prefix when `waitForBody` is true) are in, without following redirects. A file served from
    /// the drive's own origin is opened at that URL with the `Authorization` header; a redirect to
    /// another origin (a signed CDN URL) is opened at the new URL with no header. The stable title is
    /// kept, so the CDN's file name is never shown.
    public func resolve(_ source: MediaSource) async throws -> MediaSource {
        try await resolve(source, openingKnownFile: nil, waitForBody: true)
    }

    public func resolveForOpen(_ source: MediaSource, knownFile: Bool) async throws -> MediaSource {
        try await resolveForOpen(source, knownFile: knownFile, waitForBody: true)
    }

    public func resolveForOpen(_ source: MediaSource, knownFile: Bool, waitForBody: Bool) async throws -> MediaSource {
        let folder = Self.folderKey(source.url, parent: true)
        let key = Self.listingKey(source.url)
        let listed = knownFile || listings.withLock { $0.folders[folder]?.files[key] != nil }
        return try await resolve(source, openingKnownFile: listed, waitForBody: waitForBody)
    }

    public func reauthorize(_ resolved: MediaSource, for stable: MediaSource) throws -> MediaSource {
        try reauthorize(resolved, for: stable, hadAuthorization: false)
    }

    public func reauthorize(_ resolved: MediaSource, for stable: MediaSource, hadAuthorization: Bool) throws -> MediaSource {
        guard let requestCredentials else { return resolved }
        let previouslyAuthorized = hadAuthorization || resolved.headers.keys.contains { $0.lowercased() == "authorization" }
        guard previouslyAuthorized || WebDAVClient.sameOrigin(resolved.url, stable.url) else { return resolved }
        let baseURL = base()
        guard WebDAVClient.isInside(resolved.url, base: baseURL) else { throw WebDAVClient.outside() }
        let supplied = try requestCredentials(resolved.url)
        var updated = resolved
        updated.headers = updated.headers.filter { $0.key.lowercased() != "authorization" }
        if let credentials = supplied, !credentials.username.isEmpty {
            updated.headers["Authorization"] = "Basic " + Data("\(credentials.username):\(credentials.password)".utf8).base64EncodedString()
        } else if previouslyAuthorized {
            // Never downgrade a previously authenticated resolution to an unauthenticated request.
            throw WebDAVClient.error(forStatus: 401, context: .file)
        }
        return updated
    }

    /// Use the same origin and path rules as the Depth-1 parser. A server can spell the parent
    /// differently in an absolute href (default port, escaped characters or trailing slash).
    private static func folderKey(_ url: URL, parent: Bool = false) -> Data {
        let components = WebDAVClient.pathComponents(url)
        let path = components.dropLast(parent ? 1 : 0).joined(separator: "/")
        let origin = [url.scheme?.lowercased() ?? "", url.host?.lowercased() ?? "",
                      String(WebDAVClient.effectivePort(url) ?? -1)]
        let value = (origin + [path]).joined(separator: "\u{0}")
        return Data(SHA256.hash(data: Data(value.utf8)))
    }

    private static func listingKey(_ url: URL) -> Data {
        Data(SHA256.hash(data: Data(url.absoluteString.utf8)))
    }

    private func resolve(_ source: MediaSource, openingKnownFile: Bool?, waitForBody: Bool) async throws -> MediaSource {
        guard ownership(of: source.url) != nil else { return source }
        try await ready()
        let client = self.client
        let target: WebDAVClient.Resolution
        if let openingKnownFile {
            target = try await client.resolveForOpen(source.url, knownFile: openingKnownFile, waitForBody: waitForBody)
        } else {
            target = try await client.resolve(source.url)
        }
        var resolved = source
        resolved.url = target.url
        if resolved.title.isEmpty { resolved.title = source.displayTitle }
        if target.sendsAuthorization,
           let header = try authorization(for: target.url, relativeTo: client.baseURL) {
            resolved.headers["Authorization"] = header
        }
        return resolved
    }

    /// The Basic header for a URL of this server, nil for every other URL, for an anonymous server and
    /// while the credentials are unavailable.
    func authorization(for url: URL) -> String? {
        try? authorization(for: url, relativeTo: base())
    }

    private func authorization(for url: URL, relativeTo baseURL: URL) throws -> String? {
        let supplied: Credentials?
        if let requestCredentials {
            // A resolved CDN URL gets no credentials. Requests to the drive itself must pass its check.
            guard WebDAVClient.sameOrigin(url, baseURL) else { return nil }
            guard WebDAVClient.isInside(url, base: baseURL) else { throw WebDAVClient.outside() }
            supplied = try requestCredentials(url)
        } else {
            guard active(), WebDAVClient.isInside(url, base: baseURL), WebDAVClient.isInside(url, base: base()) else { return nil }
            supplied = credentials()
        }
        guard let credentials = supplied, !credentials.username.isEmpty else { return nil }
        return "Basic " + Data("\(credentials.username):\(credentials.password)".utf8).base64EncodedString()
    }
}
