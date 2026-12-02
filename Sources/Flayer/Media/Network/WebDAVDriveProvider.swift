import CryptoKit
import Foundation
import os

/// A WebDAV server as a remote drive. Credentials come from a supplier closure that is called for
/// every request, so the secret is not held here; the Basic header is produced only for URLs of this
/// server's origin and below its base path.
public struct WebDAVDriveProvider: RemoteDriveProvider, RemoteDriveProviderSidecarScheduling, RemoteDriveRetryPolicyProviding {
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

    private struct ListedVersion: Sendable {
        let version: RemoteDriveVersion
        let listedAt: TimeInterval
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
    private let configuration: @Sendable () -> URLSessionConfiguration
    private let downloadDirectory: @Sendable () -> URL
    private let retryPolicy: WebDAVRetryPolicy
    private let isQuarkFS: Bool
    private let quarkFSVersion: (@Sendable () -> String?)?
    private let firstByteTimeout: TimeInterval
    private let clock: @Sendable () -> TimeInterval
    private let listedFiles = OSAllocatedUnfairLock(initialState: Set<Data>())
    private let listedVersions = OSAllocatedUnfairLock(initialState: [Data: ListedVersion]())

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
         isReadyPassively: @escaping @Sendable () -> Bool = { true }) {
        self.active = owning
        self.isReadyPassively = isReadyPassively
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
        try await ready()
        let listedAt = clock()
        let entries = try await client.list(folder.url, browsing: true)
        try Task.checkCancellation()
        var mediaKeys = Set<Data>()
        var freshVersions: [Data: ListedVersion] = [:]
        var staleVersionKeys = Set<Data>()
        for entry in entries where entry.kind == .media {
            let key = Self.listingKey(entry.url)
            mediaKeys.insert(key)
            let version = RemoteDriveVersion(size: entry.size, etag: entry.etag, modified: entry.modified)
            if RemoteCacheRouting.hasUsableDriveVersion(version) {
                freshVersions[key] = ListedVersion(version: version, listedAt: listedAt)
            } else {
                staleVersionKeys.insert(key)
            }
        }
        // A pasted URL can belong to the drive without ever appearing in a listing.
        listedFiles.withLock { known in
            known.formUnion(mediaKeys)
            if known.count > WebDAVClient.entryLimit { known = mediaKeys }
        }
        listedVersions.withLock { known in
            for key in staleVersionKeys { known.removeValue(forKey: key) }
            for (key, value) in freshVersions { known[key] = value }
            if known.count > WebDAVClient.entryLimit { known = freshVersions }
        }
        return entries
    }

    /// Passive listing: never runs `prepare` or launches any helper process, never prompts, and returns nil when
    /// not ready or on any error. Still uses `WebDAVClient`'s credential, origin, and redirect checks.
    public func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]? {
        guard !Task.isCancelled, active(), availability == .ready, isReadyPassively(), owns(folder.url) else { return nil }
        do {
            let entries = try await client.list(folder.url, browsing: false)
            guard !Task.isCancelled else { return nil }
            return entries
        } catch {
            return nil
        }
    }

    /// Passive resolution: resolves `source` only when already ready without launching helper processes or prompting.
    public func resolveIfReady(_ source: MediaSource) async -> MediaSource? {
        guard !Task.isCancelled, active(), availability == .ready, isReadyPassively(),
              ownership(of: source.url) != nil else { return nil }
        let client = self.client
        guard let target = try? await client.resolve(source.url), !Task.isCancelled else { return nil }
        var resolved = source
        resolved.url = target.url
        if resolved.title.isEmpty { resolved.title = source.displayTitle }
        if target.sendsAuthorization,
           let header = try? authorization(for: target.url, relativeTo: client.baseURL) {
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

    func downloadSubtitle(_ entry: NetworkShareEntry, hostScheduler: RemoteCacheHostScheduler?) async throws -> URL {
        try await ready()
        return try await client.download(entry.url, hostScheduler: hostScheduler)
    }

    public func cachedVersion(of source: MediaSource) -> RemoteDriveVersion? {
        guard owns(source.url) else { return nil }
        let key = Self.listingKey(source.url)
        let now = clock()
        return listedVersions.withLock { known in
            guard let entry = known[key] else { return nil }
            let age = now - entry.listedAt
            guard age >= 0, age <= Self.listedVersionMaxAge,
                  RemoteCacheRouting.hasUsableDriveVersion(entry.version) else {
                known.removeValue(forKey: key)
                return nil
            }
            return entry.version
        }
    }

    public func version(of source: MediaSource) async throws -> RemoteDriveVersion? {
        guard owns(source.url) else { return nil }
        try await ready()
        return try await client.version(of: source.url)
    }

    public func siblingSubtitles(of source: MediaSource) async throws -> [NetworkShareEntry] {
        try await siblingSidecars(of: source).subtitles
    }

    public func siblingSidecars(of source: MediaSource) async throws -> RemoteDriveSidecarListing {
        try await siblingSidecars(of: source, hostScheduler: nil)
    }

    func siblingSidecars(of source: MediaSource, hostScheduler: RemoteCacheHostScheduler?) async throws -> RemoteDriveSidecarListing {
        guard owns(source.url) else { return RemoteDriveSidecarListing() }
        let parent = source.url.deletingLastPathComponent()
        guard owns(parent) else { return RemoteDriveSidecarListing() }
        try await ready()
        let client = self.client
        let parentPath = WebDAVClient.pathComponents(parent)
        let entries = try await client.list(parent, hostScheduler: hostScheduler).filter {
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
                let children = try await client.list(folder.url, hostScheduler: hostScheduler)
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
        let key = Self.listingKey(source.url)
        return try await resolve(source, openingKnownFile: knownFile || listedFiles.withLock { $0.contains(key) },
                                 waitForBody: waitForBody)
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
