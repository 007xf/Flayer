import Foundation

/// UI-test and snapshot runs are isolated: no online request is made and no secret store is touched. The same two
/// signals the other services use: the `FLAYER_UI_TEST_ROOT` data root of a packaged GUI test, and the snapshot renderer
/// (`--render-ui`, which scopes its data root and sets `FlayerSnapshotMode`).
public enum ArtworkOnlineEnvironment {
    public static var isIsolated: Bool { FlayerUITestEnvironment.requested || FlayerSnapshotMode.isActive }
}

/// The privacy switch as the queue and the clients can read it from any thread. The preferences store keeps it in step
/// with "online poster matching".
public final class OnlineArtworkSwitch: @unchecked Sendable {
    /// Starts from the stored preference, so a stored "off" holds from the first request of the process.
    public static let shared = OnlineArtworkSwitch(isOn: FlayerPreferencesStore.storedOnlinePosterMatching())
    private let lock = NSLock()
    private var on: Bool

    public init(isOn: Bool = true) { on = isOn }

    public var isOn: Bool {
        get { lock.lock(); defer { lock.unlock() }; return on }
        set { lock.lock(); on = newValue; lock.unlock() }
    }
}

/// Assembles the online side of the poster pipeline: one request queue, the clients (Bangumi and TVmaze always, TMDB
/// when a key exists) and the key lookup. The producer and the resolver take its `providers()`; the privacy switch is
/// read before every request, so switching it off stops everything at once.
public final class OnlineArtworkService: @unchecked Sendable {
    public static var userAgent: String { "Flayer/\(AppInfo.version) (+https://github.com/007xf/Flayer)" }

    public let queue: ArtworkRequestQueue
    public let keys: MetadataKeyLookup
    public let isolated: Bool
    private let clock: any ArtworkClock
    private let agent: String
    private let isSwitchOn: @Sendable () -> Bool
    private let lock = NSLock()
    private var tmdb: TMDBClient?
    private var tmdbSecret: MetadataSecret?

    public init(transport: any ArtworkTransport = BoundedArtworkTransport(), clock: any ArtworkClock = SystemArtworkClock(),
                keys: MetadataKeyLookup = MetadataKeyLookup(), isSwitchOn: @escaping @Sendable () -> Bool = { OnlineArtworkSwitch.shared.isOn },
                isolated: Bool = ArtworkOnlineEnvironment.isIsolated, userAgent: String = OnlineArtworkService.userAgent,
                minimumInterval: TimeInterval = ArtworkRequestQueue.minimumInterval) {
        self.keys = keys
        self.clock = clock
        self.agent = userAgent
        self.isolated = isolated
        self.isSwitchOn = isSwitchOn
        queue = ArtworkRequestQueue(transport: transport, clock: clock, minimumInterval: minimumInterval, isEnabled: { !isolated && isSwitchOn() })
    }

    /// Whether anything may be asked at all.
    public var isEnabled: Bool { !isolated && isSwitchOn() }

    /// The installed providers: none in an isolated run, otherwise Bangumi, TVmaze and (with a key) TMDB. Look the key up
    /// again each time, so a key saved or removed in Settings takes effect on the next call of `ArtworkResolver.setProviders`.
    public func providers() -> [any ArtworkProvider] {
        guard !isolated else { return [] }
        var list: [any ArtworkProvider] = [BangumiClient(queue: queue, clock: clock, userAgent: agent), TVmazeClient(queue: queue, clock: clock, userAgent: agent)]
        if let client = tmdbClient() { list.append(client) }
        return list
    }

    /// The TMDB client for the current key; the same object while the key is unchanged (a 401 stays in force), a new one
    /// when the key changes (a new key gets its chance).
    func tmdbClient() -> TMDBClient? {
        guard let key = keys.tmdbKey() else {
            lock.lock(); tmdb = nil; tmdbSecret = nil; lock.unlock()
            return nil
        }
        lock.lock(); defer { lock.unlock() }
        if let tmdb, tmdbSecret == key.secret { return tmdb }
        let client = TMDBClient(key: key, queue: queue, clock: clock, userAgent: agent)
        tmdb = client; tmdbSecret = key.secret
        return client
    }

    /// For the headless command and the settings view: which key is in use, if any (never its value).
    public var tmdbKeyOrigin: MetadataKeyOrigin? { keys.tmdbKey()?.origin }

    public func requestCounts() async -> [ArtworkService: Int] { await queue.requestCounts }
}

public extension ArtworkResolver {
    /// Installs the online providers and the switch: the whole wiring the resolver needs. `switchOn` is the user's
    /// "online poster matching" preference; call again when it changes or when a TMDB key is saved or removed.
    func applyOnline(_ service: OnlineArtworkService, switchOn: Bool) {
        setProviders(service.providers())
        setOnlineEnabled(switchOn && service.isEnabled)
    }
}
