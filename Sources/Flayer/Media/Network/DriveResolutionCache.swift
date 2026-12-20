import Foundation

/// Short-lived playback addresses. Keep credentials and redirects in memory only.
@MainActor
final class DriveResolutionCache {
    private struct Key: Hashable {
        let url: URL
        let driveID: String
        let revision: UInt64
    }

    private struct Entry {
        let source: MediaSource
        let version: RemoteDriveVersion?
        let expires: Date
    }

    private let now: () -> Date
    private var entries: [Key: Entry] = [:]

    init(now: @escaping () -> Date = Date.init) { self.now = now }

    /// A cheap preflight only: never hand out a URL before the metadata check and final lease check.
    func hasCandidate(source: MediaSource, resolver: any RemoteDriveResolving) -> Bool {
        guard !entries.isEmpty, let key = key(source, resolver: resolver), let entry = entries[key] else { return false }
        return entry.expires > now()
    }

    func lookup(source: MediaSource, resolver: any RemoteDriveResolving,
                matching version: RemoteDriveVersion? = nil) -> MediaSource? {
        let instant = now()
        let revision = resolver.resolutionCacheRevision
        entries = entries.filter { $0.value.expires > instant && $0.key.revision == revision }
        guard let key = key(source, resolver: resolver), let entry = entries[key] else { return nil }
        // A signed delivery address can keep serving A after the stable path has been replaced
        // by B. Do not reuse A's address with B's byte-cache identity, even within the 30 s lease.
        guard entry.version == version else {
            entries[key] = nil
            return nil
        }
        var adjusted = entry.source
        adjusted.id = source.id
        adjusted.startPosition = source.startPosition
        adjusted.subtitleURL = source.subtitleURL
        if !source.title.isEmpty { adjusted.title = source.title }
        return adjusted
    }

    func store(_ resolved: MediaSource, source: MediaSource, resolver: any RemoteDriveResolving,
               expectedRevision: UInt64? = nil, version: RemoteDriveVersion? = nil) {
        guard let key = key(source, resolver: resolver), expectedRevision == nil || expectedRevision == key.revision,
              !resolved.isLiveStream else { return }
        let instant = now()
        let lease = [resolved.url, resolved.audioURL].compactMap { $0.flatMap(ResolutionLease.expiry) }.min()
        let expires = min(instant.addingTimeInterval(30), lease?.addingTimeInterval(-5) ?? .distantFuture)
        guard expires > instant else { return }
        entries = entries.filter { $0.value.expires > instant && $0.key.revision == key.revision }
        entries[key] = .init(source: resolved, version: version, expires: expires)
        if entries.count > 32, let oldest = entries.min(by: { $0.value.expires < $1.value.expires })?.key { entries[oldest] = nil }
    }

    func remove(source: MediaSource, resolver: any RemoteDriveResolving) {
        guard let key = key(source, resolver: resolver) else { return }
        entries[key] = nil
    }

    private func key(_ source: MediaSource, resolver: any RemoteDriveResolving) -> Key? {
        let revision = resolver.resolutionCacheRevision
        guard source.kind != .virtual, !source.isLiveStream, !source.url.isFileURL,
              source.headers.isEmpty, source.userAgent == nil, source.referer == nil, source.audioURL == nil,
              let parts = URLComponents(url: source.url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let driveID = resolver.driveID(of: source.url),
              !resolver.requiresRequestAuthorization(for: source.url),
              revision == resolver.resolutionCacheRevision else { return nil }
        return .init(url: source.url, driveID: driveID, revision: revision)
    }
}
