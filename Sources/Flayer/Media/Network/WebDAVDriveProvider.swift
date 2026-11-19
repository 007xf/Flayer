import Foundation

/// A WebDAV server as a remote drive. Credentials come from a supplier closure that is called for
/// every request, so the secret is not held here; the Basic header is produced only for URLs of this
/// server's origin and below its base path.
public struct WebDAVDriveProvider: RemoteDriveProvider {
    public struct Credentials: Sendable {
        public let username: String
        public let password: String
        public init(username: String, password: String) { self.username = username; self.password = password }
    }

    public let id: String
    public let displayName: String
    public let footnote: String?
    private let base: @Sendable () -> URL
    private let credentials: @Sendable () -> Credentials?
    private let state: @Sendable () -> RemoteDriveAvailability
    private let note: @Sendable () -> String?
    private let prepare: @Sendable (_ probe: @escaping @Sendable () async throws -> Void) async throws -> Void
    private let explain: @Sendable (FlayerError) -> RemoteDriveIssue?
    private let active: @Sendable () -> Bool
    private let configuration: @Sendable () -> URLSessionConfiguration
    private let downloadDirectory: @Sendable () -> URL

    /// `owning` says whether the provider claims URLs at all (QuarkFS claims its loopback port only while it
    /// is installed and set up). `prepare` runs before every listing, resolution and subtitle download; it may start the drive's
    /// helper and call `probe` (one authenticated request) until the drive answers.
    public init(id: String, displayName: String, baseURL: @escaping @Sendable () -> URL,
                credentials: @escaping @Sendable () -> Credentials?,
                availability: @escaping @Sendable () -> RemoteDriveAvailability = { .ready },
                footnote: String? = nil,
                preparingNote: @escaping @Sendable () -> String? = { nil },
                prepare: @escaping @Sendable (_ probe: @escaping @Sendable () async throws -> Void) async throws -> Void = { _ in },
                owning: @escaping @Sendable () -> Bool = { true },
                issue: @escaping @Sendable (FlayerError) -> RemoteDriveIssue? = { _ in nil },
                configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
                downloadDirectory: @escaping @Sendable () -> URL = { WebDAVClient.runDirectory }) {
        self.active = owning
        self.id = id; self.displayName = displayName; self.base = baseURL; self.credentials = credentials
        self.state = availability; self.footnote = footnote; self.note = preparingNote; self.prepare = prepare; self.explain = issue
        self.configuration = configuration; self.downloadDirectory = downloadDirectory
    }

    public init(id: String, displayName: String, baseURL: URL, credentials: @escaping @Sendable () -> Credentials?,
                configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
                downloadDirectory: @escaping @Sendable () -> URL = { WebDAVClient.runDirectory }) {
        self.init(id: id, displayName: displayName, baseURL: { baseURL }, credentials: credentials,
                  configuration: configuration, downloadDirectory: downloadDirectory)
    }

    public var rootFolder: RemoteDriveFolder { RemoteDriveFolder(url: WebDAVClient.directoryURL(base())) }
    public var availability: RemoteDriveAvailability { state() }
    public var preparingNote: String? { note() }

    private var client: WebDAVClient {
        WebDAVClient(baseURL: base(), authorization: { authorization(for: $0) }, configuration: configuration,
                     downloadDirectory: downloadDirectory)
    }

    private func ready() async throws {
        let client = self.client
        try await prepare { try await client.ping() }
    }

    public func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
        try await ready()
        return try await client.list(folder.url)
    }

    /// The plain file URL: no header, no secret. The player calls `resolve` when it opens the file.
    public func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
        var source = MediaSource(url: entry.url, kind: .url, title: entry.url.deletingPathExtension().lastPathComponent)
        source.driveID = id
        return source
    }

    public func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL {
        try await ready()
        return try await client.download(entry.url)
    }

    public func issue(for error: FlayerError) -> RemoteDriveIssue? { explain(error) }

    // Authorization is also scoped by `owning`: a drive that does not claim a URL never signs it.

    public func ownership(of url: URL) -> Int? {
        guard active() else { return nil }
        let base = base()
        return WebDAVClient.isInside(url, base: base) ? WebDAVClient.pathComponents(base).count : nil
    }

    /// Probes the stable URL with GET and `Range: bytes=0-` (never HEAD: some servers refuse it) and
    /// cancels the transfer once the headers are in, without following redirects. A file served from
    /// the drive's own origin is opened at that URL with the `Authorization` header; a redirect to
    /// another origin (a signed CDN URL) is opened at the new URL with no header. The stable title is
    /// kept, so the CDN's file name is never shown.
    public func resolve(_ source: MediaSource) async throws -> MediaSource {
        guard ownership(of: source.url) != nil else { return source }
        try await ready()
        let target = try await client.resolve(source.url)
        var resolved = source
        resolved.url = target.url
        if resolved.title.isEmpty { resolved.title = source.displayTitle }
        if target.sendsAuthorization, let header = authorization(for: target.url) { resolved.headers["Authorization"] = header }
        return resolved
    }

    /// The Basic header for a URL of this server, nil for every other URL, for an anonymous server and
    /// while the credentials are unavailable.
    func authorization(for url: URL) -> String? {
        guard active(), WebDAVClient.isInside(url, base: base()), let credentials = credentials(), !credentials.username.isEmpty else { return nil }
        return "Basic " + Data("\(credentials.username):\(credentials.password)".utf8).base64EncodedString()
    }
}
