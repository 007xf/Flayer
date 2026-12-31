import Darwin
import Foundation

/// `RemoteDriveProvider` implementation for the VOD section.
///
/// - `availability` is `.hidden` (not a browsable file drive).
/// - `list` is empty and `version` is nil (so the remote byte cache is never used).
/// - `ownership(of:)` claims valid `flayer-vod://title/...` URLs.
/// - `resolve(_:)` looks up the side table / session map, re-fetches `ac=detail` from the configured
///   source, and returns a transient `MediaSource` pointing to the fresh episode stream URL.
public struct VodDriveProvider: RemoteDriveProvider, Sendable {
    public let id = VodIdentity.driveID
    public var displayName: String { FL("影视") }
    public let availability: RemoteDriveAvailability = .hidden
    public let rootFolder = RemoteDriveFolder(url: URL(string: "flayer-vod://title/")!)

    /// Only the active engine-resolution task may vouch for a proposed promotion.
    /// Preview, download and concurrent opens cannot accidentally confirm one another.
    @TaskLocal static var promotionAttempt: VodLinePromotionAttempt?

    private let itemStore: VodItemStore
    private let sourcesProvider: @Sendable () -> [VodSource]
    private let client: VodCMSClient

    public init(itemStore: VodItemStore,
                sources: @escaping @Sendable () -> [VodSource],
                client: VodCMSClient = VodCMSClient()) {
        self.itemStore = itemStore
        self.sourcesProvider = sources
        self.client = client
    }

    public func ownership(of url: URL) -> Int? {
        VodURLCodec.isVodURL(url) ? 0 : nil
    }

    public func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
        []
    }

    public func version(of source: MediaSource) async throws -> RemoteDriveVersion? {
        nil
    }

    public func cachedVersion(of source: MediaSource) -> RemoteDriveVersion? {
        nil
    }

    public func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
        stableSource(for: entry)
    }

    public func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL {
        throw URLError(.unsupportedURL)
    }

    public func resolve(_ source: MediaSource) async throws -> MediaSource {
        guard VodURLCodec.decode(source.url) != nil,
              let record = itemStore.record(forPath: source.url.absoluteString) else {
            throw Self.sourceUnavailableError()
        }

        guard let vodSource = sourcesProvider().first(where: { $0.id == record.sourceID && $0.enabled }) else {
            throw Self.sourceUnavailableError()
        }

        let items: [VodCMSItem]
        do {
            items = try await client.detail(source: vodSource, ids: [record.vodID])
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.sourceUnavailableError()
        }

        guard let item = items.first(where: { $0.vodID == record.vodID }) else {
            throw Self.sourceUnavailableError()
        }

        let lines = item.parsedLines
        guard let (line, episode) = Self.selectEpisode(from: lines, record: record),
              VodProbe.isAllowedFetchURL(episode.streamURL, initialURL: vodSource.baseURL, initialIsConfiguredSource: true) else {
            throw Self.sourceUnavailableError()
        }

        if let attempt = Self.promotionAttempt {
            await attempt.verify(record: record, line: line, episode: episode)
        }
        var resolved = MediaSource(url: episode.streamURL, kind: .url, title: source.displayTitle)
        resolved.driveID = id
        resolved.userAgent = VodCMSClient.defaultUserAgent
        if Self.shouldAttachReferer(streamURL: episode.streamURL, sourceBaseURL: vodSource.baseURL) {
            resolved.referer = Self.originReferer(for: vodSource.baseURL)
        }
        return resolved
    }

    /// Error thrown when the configured VOD source was removed, disabled, unreachable, or no longer serves the item.
    /// Never includes any source URL, stream URL, or response body.
    public static func sourceUnavailableError() -> FlayerError {
        FlayerError(
            category: .network,
            message: FL("这个影视源现在用不了。在“影视”里重新搜索这部片，换一个源试试。"),
            recoveries: [.retry]
        )
    }

    /// Attaches an origin-only Referer header only when the resolved stream lives on the same origin
    /// (matching normalized port) or a subdomain of the source without downgrading HTTPS to HTTP.
    static func shouldAttachReferer(streamURL: URL, sourceBaseURL: URL) -> Bool {
        guard let streamScheme = streamURL.scheme?.lowercased(),
              let sourceScheme = sourceBaseURL.scheme?.lowercased(),
              (streamScheme == "http" || streamScheme == "https"),
              (sourceScheme == "http" || sourceScheme == "https"),
              let streamHost = streamURL.host?.lowercased(),
              let sourceHost = sourceBaseURL.host?.lowercased(),
              !streamHost.isEmpty, !sourceHost.isEmpty else {
            return false
        }
        // Never leak an HTTPS source origin over a cleartext HTTP stream request.
        if sourceScheme == "https" && streamScheme != "https" {
            return false
        }
        let streamPort = normalizedPort(streamURL, scheme: streamScheme)
        let sourcePort = normalizedPort(sourceBaseURL, scheme: sourceScheme)
        guard streamPort == sourcePort else {
            return false
        }
        if streamHost == sourceHost {
            return true
        }
        // Subdomain match applies only to DNS hostnames (not IPv4/IPv6 literals).
        if isIPLiteral(sourceHost) {
            return false
        }
        return streamHost.hasSuffix("." + sourceHost)
    }

    /// Origin-only Referer (`scheme://host[:nonDefaultPort]/`), stripping any subpath/query/fragment.
    static func originReferer(for baseURL: URL) -> String? {
        guard let scheme = baseURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = baseURL.host?.lowercased(), !rawHost.isEmpty else {
            return nil
        }
        let host = rawHost.contains(":") && !rawHost.hasPrefix("[") ? "[\(rawHost)]" : rawHost
        let port = normalizedPort(baseURL, scheme: scheme)
        let isDefault = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        return isDefault ? "\(scheme)://\(host)/" : "\(scheme)://\(host):\(port)/"
    }

    private static func normalizedPort(_ url: URL, scheme: String) -> Int {
        url.port ?? (scheme == "https" ? 443 : 80)
    }

    private static func isIPLiteral(_ host: String) -> Bool {
        let stripped = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        var v4 = in_addr()
        if inet_pton(AF_INET, stripped, &v4) == 1 { return true }
        var v6 = in6_addr()
        return inet_pton(AF_INET6, stripped, &v6) == 1
    }

    private static func selectEpisode(from lines: [VodPlayLine], record: VodItemRecord) -> (VodPlayLine, VodEpisode)? {
        let season = VodNormalizedTitle.parse(record.title).season
        let fallback = VodFollowCatalog.recordedNumber(record, season: season) == nil ? lines.first : nil
        guard let preferred = VodFollowCatalog.uniqueLine(in: lines, named: record.line, ifMissing: fallback) else { return nil }
        if let number = VodFollowCatalog.recordedNumber(record, season: season, in: preferred) {
            guard let entry = VodFollowCatalog.recordedEpisode(number, position: record.episode, in: preferred,
                                                               season: season) else { return nil }
            return (preferred, entry)
        }

        for line in [preferred] + lines.filter({ $0.id != preferred.id }) {
            if record.episode == 0 {
                let films = line.episodes.filter { $0.hasSourceLabel && !$0.label.isEmpty && $0.label == record.episodeLabel }
                if let film = films.count == 1 ? films.first : line.episodes.first { return (line, film) }
            } else {
                if let byNumber = line.episodes.first(where: { $0.number == record.episode }) {
                    return (line, byNumber)
                }
                if !record.episodeLabel.isEmpty,
                   let byLabel = line.episodes.first(where: { $0.label == record.episodeLabel }) {
                    return (line, byLabel)
                }
            }
        }
        return nil
    }
}
