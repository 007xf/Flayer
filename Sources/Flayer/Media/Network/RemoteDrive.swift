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

/// What the player needs from the drives when media opens; tests replace it.
public protocol RemoteDriveResolving: Sendable {
    /// True when a drive serves this URL (a receiver such as AirPlay could not fetch it by itself).
    func owns(_ url: URL) -> Bool
    /// The id of the provider that owns the URL (what a persisted source records as its `driveID`).
    func driveID(of url: URL) -> String?
    /// The source the engine should open: transient, for this open only (see `RemoteDriveProvider.resolve`).
    func resolve(_ source: MediaSource) async throws -> MediaSource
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
/// - `ownership(of:)` and `resolve(_:)`, the open-time hook. When the player opens a source whose URL a
///   provider owns, it calls `resolve` right before it hands the URL to the engine and plays what it
///   returns: the URL to fetch (a short-lived signed download URL, say) and the headers to send (an
///   `Authorization`). The result is transient: it is used in memory for that open only and is
///   never stored, logged or passed to a subprocess; every reopen (retry, engine switch, next file)
///   resolves again, so a URL that expired is replaced. `resolve` may call the network and throw;
/// - `downloadSubtitle(_:)`, a size-capped local copy of a subtitle entry;
/// - optionally `availability`, `footnote`, `preparingNote` and `issue(for:)` for drive-specific states.
///
/// Where it registers: the module that owns the provider calls
/// `RemoteDriveRegistry.live.setProviders(_:for:)` with its own `RemoteDriveGroup` (the group is replaced
/// as a whole, so changing one module's providers never drops another's). The registry picks the
/// most specific owner of a URL. The app registers its groups in `FlayerPreferencesStore.attach(to:)`.
///
/// Limit: a resolved URL is used for the whole engine session. A provider whose URLs expire quickly
/// (minutes) needs a re-resolve-on-failure hook that does not exist yet; any reopen resolves again.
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
    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry]
    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource
    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL
    /// nil when the URL is not this provider's; otherwise how specific the claim is (the number of path
    /// components of its base), so that the registry picks the deepest base for nested servers.
    func ownership(of url: URL) -> Int?
    /// Called only for sources whose URL this provider owns. The default returns the source unchanged.
    func resolve(_ source: MediaSource) async throws -> MediaSource
    /// A drive-specific explanation of a failed listing, if there is one.
    func issue(for error: FlayerError) -> RemoteDriveIssue?
    /// Runs the `RemoteDriveIssue.Action` with this id (a re-login, say); the browser then reloads.
    func performIssueAction(_ id: String) async throws
}

public extension RemoteDriveProvider {
    var availability: RemoteDriveAvailability { .ready }
    var footnote: String? { nil }
    var preparingNote: String? { nil }
    func owns(_ url: URL) -> Bool { ownership(of: url) != nil }
    func resolve(_ source: MediaSource) async throws -> MediaSource { source }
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

/// The providers that are currently registered. `live` starts empty: the app registers its groups at
/// launch, so nothing reads drive files or settings before that (and tests never do).
public final class RemoteDriveRegistry: RemoteDriveResolving, @unchecked Sendable {
    public static let live = RemoteDriveRegistry()

    private let lock = NSLock()
    private var order: [RemoteDriveGroup] = []
    private var groups: [RemoteDriveGroup: [any RemoteDriveProvider]] = [:]

    public init() {}

    /// Replaces the providers of `group` and leaves every other group alone.
    public func setProviders(_ providers: [any RemoteDriveProvider], for group: RemoteDriveGroup) {
        lock.lock(); defer { lock.unlock() }
        if groups[group] == nil { order.append(group) }
        groups[group] = providers
    }

    public func removeProviders(for group: RemoteDriveGroup) {
        lock.lock(); defer { lock.unlock() }
        groups[group] = nil; order.removeAll { $0 == group }
    }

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

    public func resolve(_ source: MediaSource) async throws -> MediaSource {
        guard let provider = owner(of: source.url) else { return source }
        return try await provider.resolve(source)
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
