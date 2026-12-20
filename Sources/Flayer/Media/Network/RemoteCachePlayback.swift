import Foundation
import Observation

/// What one metadata request (or a drive's own metadata) says about a remote file version.
struct RemoteCacheProbeResult: Sendable, Equatable {
    var totalLength: Int64?
    /// A strong entity tag only; weak tags do not promise identical bytes.
    var etag: String?
    var lastModified: Date?
    var contentType: String?
}

/// Learns the length and validators of a progressive file without reading its body: a HEAD request,
/// and only when the server refuses HEAD or omits the length, one ranged GET for the first byte.
/// The request follows the cache transport's redirect and header-scoping rules. Nothing is logged.
enum RemoteCacheProbe {
    static func probe(_ upstream: RemoteCacheUpstream, transport: RemoteCacheHTTPTransport) async -> RemoteCacheProbeResult? {
        if let head = try? await transport.open(upstream, method: "HEAD", range: nil) {
            head.cancel()
            if let result = result(head.response, ranged: false), result.totalLength != nil { return result }
        }
        guard !Task.isCancelled, let first = try? await transport.open(upstream, method: "GET", range: "bytes=0-0") else { return nil }
        first.cancel()
        return result(first.response, ranged: true)
    }

    static func result(_ http: HTTPURLResponse, ranged: Bool) -> RemoteCacheProbeResult? {
        let coding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard coding == nil || coding == "identity" else { return nil }
        var result = RemoteCacheProbeResult()
        switch http.statusCode {
        case 200:
            result.totalLength = http.value(forHTTPHeaderField: "Content-Length").flatMap(integer)
        case 206 where ranged:
            // Only the requested first byte can establish the resource length. Reject malformed
            // ranges altogether so their validators cannot become a persistent cache identity.
            guard let segment = RemoteRangeFetcher.parseContentRange(http), segment.range == 0..<1 else { return nil }
            if let length = http.value(forHTTPHeaderField: "Content-Length"), integer(length) != 1 { return nil }
            result.totalLength = segment.total
        default:
            return nil
        }
        if let tag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespaces),
           !tag.isEmpty, !tag.lowercased().hasPrefix("w/") {
            result.etag = tag
        }
        result.lastModified = http.value(forHTTPHeaderField: "Last-Modified").flatMap(httpDate)
        result.contentType = http.value(forHTTPHeaderField: "Content-Type").flatMap { value in
            value.utf8.count <= 256 && value.utf8.allSatisfy { (32...126).contains($0) } ? value : nil
        }
        return result
    }

    private static func integer(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(trimmed)
    }

    private static func httpDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        return formatter.date(from: value)
    }
}

/// Which remote sources the player may route through the byte cache, and under which identity.
/// Every function returns nil for "play the original source directly".
enum RemoteCacheRouting {
    /// The longest a web or direct-URL metadata probe may delay an open. A slower answer
    /// means the open plays directly, without the cache.
    static let metadataDeadline: Duration = .seconds(5)
    /// The longest a drive file's per-file version check (Depth-0 PROPFIND) may delay an open.
    static let driveVersionDeadline: Duration = .seconds(15)

    /// True when `version` carries a positive size and a strong validator (strong ETag or finite modified date).
    static func hasUsableDriveVersion(_ version: RemoteDriveVersion?) -> Bool {
        guard let version, let size = version.size, size > 0 else { return false }
        if let etag = version.etag?.trimmingCharacters(in: .whitespacesAndNewlines),
           !etag.isEmpty, !etag.lowercased().hasPrefix("w/") {
            return true
        }
        if let modified = version.modified, modified.timeIntervalSince1970.isFinite {
            return true
        }
        return false
    }

    /// An address of the byte cache's own loopback server (never routed again, never sent to a proxy).
    static func isCacheAddress(_ url: URL) -> Bool { RemoteCacheHTTPServer.shared.isLocalRoute(url) }

    /// A progressive http(s) file that is not a manifest and not already an address of the cache.
    static func mayRoute(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false, !isCacheAddress(url) else { return false }
        return !RemoteMediaCache.isManifest(url)
    }

    /// Drive file: the drive id, the stable (persistable, secret-free) address, the size and the drive's
    /// own version marker. The marker is a declared version (RemoteCacheIdentity.Validator.declared)
    /// because the bytes often come from a CDN the drive redirects to, whose ETag differs from the drive's.
    static func versionMarker(etag: String?, modified: Date?) -> String? {
        if let tag = etag?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty, !tag.lowercased().hasPrefix("w/") {
            return "etag:" + tag
        }
        if let time = modified?.timeIntervalSince1970, time.isFinite { return "modified:" + String(time.bitPattern) }
        return nil
    }

    static func driveIdentity(driveID: String, stable: URL, version: RemoteDriveVersion?,
                              comparingWithOpenGeneration: RemoteDriveVersion.HelperGeneration? = nil) -> RemoteCacheIdentity? {
        guard let version, let size = version.size, size > 0, !driveID.isEmpty else { return nil }
        guard var marker = versionMarker(etag: version.etag, modified: version.modified) else { return nil }
        if let generation = version.helperGeneration {
            guard generation.isCurrent else { return nil }
            // Partition only the version digest, not the stable path or the raw DAV ETag.
            // A fresh open always adopts the current generation. A 401 recovery on an existing
            // stream compares the new file metadata against its original version, not the old PID:
            // valid credential rotation can restart the helper without replacing the file.
            marker += "\u{0}local-helper:" + (comparingWithOpenGeneration ?? generation).id
        } else if comparingWithOpenGeneration != nil {
            return nil
        }
        var components = URLComponents(url: stable, resolvingAgainstBaseURL: true)
        components?.user = nil
        components?.password = nil
        components?.fragment = nil
        guard let route = components?.string else { return nil }
        let path: String
        if stable.scheme == CloudService.googleDrive.urlScheme || stable.scheme == CloudService.oneDrive.urlScheme {
            guard let root = CloudDriveAddress.resourceRoot(for: stable.absoluteString, driveID: driveID) else { return nil }
            path = root
        } else { path = route }
        let identity = RemoteCacheIdentity.drive(id: driveID, path: path, totalLength: size, validator: .declared(marker))
        return identity.isCacheable ? identity : nil
    }

    /// Web video rendition (yt-dlp and the native resolvers): the canonical page, the resolver's format id
    /// and the exact length. CDN renditions rarely carry a validator, so the resolver's format is the
    /// declared version; a different length is a different version.
    static func webIdentity(page: URL, formatID: String, totalLength: Int64?) -> RemoteCacheIdentity? {
        guard let totalLength, totalLength > 0, !formatID.isEmpty else { return nil }
        let identity = RemoteCacheIdentity.webRendition(pageURL: page, formatID: formatID, totalLength: totalLength,
                                                        validator: .declared("rendition:" + formatID))
        return identity.isCacheable ? identity : nil
    }

    /// Direct media URL: the address without credentials and signature/expiry parameters, the length and
    /// the server's own validator (strong ETag, else Last-Modified). No validator: not cached.
    static func directIdentity(_ url: URL, probe: RemoteCacheProbeResult?) -> RemoteCacheIdentity? {
        guard let probe, let length = probe.totalLength, length > 0 else { return nil }
        let validator: RemoteCacheIdentity.Validator
        if let etag = probe.etag { validator = .etag(etag) }
        else if let modified = probe.lastModified { validator = .lastModified(modified) }
        else { return nil }
        let identity = RemoteCacheIdentity.directURL(url, totalLength: length, validator: validator)
        return identity.isCacheable ? identity : nil
    }

    /// Returns nil to play directly when the deadline wins. The group waits for the cancelled operation to exit.
    static func withDeadline<T: Sendable>(_ deadline: Duration = metadataDeadline,
                                          _ body: @escaping @Sendable () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await body() }
            group.addTask {
                try? await Task.sleep(for: deadline)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// The request headers an engine would send for the source (its own headers, then user agent and referer).
    static func requestHeaders(_ source: MediaSource) -> [String: String] {
        var headers = source.headers
        if let ua = source.userAgent, !headers.keys.contains(where: { $0.lowercased() == "user-agent" }) { headers["User-Agent"] = ua }
        if let referer = source.referer, !headers.keys.contains(where: { $0.lowercased() == "referer" }) { headers["Referer"] = referer }
        return headers
    }
}

/// One registration of the current item with the cache: what the engine got instead of the original.
struct RemoteCacheRoute: Sendable {
    /// The cache the registrations belong to.
    let cache: RemoteMediaCache
    /// The item (PlaybackCoordinator.generation) the route belongs to.
    let generation: UInt64
    /// What the engine loads: the loopback address(es) and no request headers.
    let source: MediaSource
    /// What the engine would have loaded without the cache.
    let direct: MediaSource
    /// The main file's registration; audio is the separate audio rendition of a web video when it is cached too.
    let main: RemoteCacheDescriptor
    let audio: RemoteCacheDescriptor?
    /// Local URLs to release when the item is closed or replaced.
    let localURLs: [URL]

    var identity: RemoteCacheIdentity { main.identity }
    var persistent: Bool { main.options.persistent }

    func bodyEndedEarly() async -> Bool {
        for url in localURLs {
            if await cache.bodyEndedEarly(for: url) { return true }
        }
        return false
    }

    func upstreamNetworkFailure() async -> RemoteCacheFetchError? {
        for url in localURLs {
            if let failure = await cache.upstreamNetworkFailure(for: url) { return failure }
        }
        return nil
    }

    func stalledAwaitingFirstByte(age: TimeInterval? = nil) async -> Bool {
        for url in localURLs {
            if await cache.stalledAwaitingFirstByte(for: url, age: age) { return true }
        }
        return false
    }
}

/// What an audio extraction of the current item reads through: a background-priority registration
/// of the same file version the player uses, so ranges already on disk are not fetched again.
struct RemoteCacheRelayRoute: Sendable {
    let cache: RemoteMediaCache
    let descriptor: RemoteCacheDescriptor
}

/// A web video rendition as the resolver described it; refresh closures resolve the page again and
/// return the same format's new address (signed CDN links expire).
struct RemoteCacheWebRendition: Sendable {
    let page: URL
    let formatID: String
    let transport: LiveTransport
    let refreshVideo: RemoteRangeFetcher.Refresh?
    let refreshAudio: RemoteRangeFetcher.Refresh?
}

/// Cache state of the current item for the user interface. Main actor only; the values describe the item
/// "generation" (PlaybackItemState.identity) and are reset when another item opens or the item closes.
@MainActor @Observable
final class RemoteCacheItemStatus {
    /// The item these values describe; nil when the current item does not go through the cache.
    private(set) var generation: UInt64?
    /// True while the current item plays through the cache and its bytes are kept on disk.
    private(set) var isPersistent = false
    private(set) var totalLength: Int64?
    /// Half-open byte ranges of the current file that are on disk, in ascending order.
    private(set) var coveredRanges: [Range<Int64>] = []
    /// Bytes on disk divided by the file length, 0...1.
    private(set) var fractionCached: Double = 0
    /// Upstream speed of the current item's fetcher (bytes per second); 0 when idle.
    private(set) var bytesPerSecond: Double = 0

    var isActive: Bool { generation != nil }

    func reset() {
        generation = nil; isPersistent = false; totalLength = nil
        coveredRanges = []; fractionCached = 0; bytesPerSecond = 0
    }

    func begin(generation: UInt64, totalLength: Int64?, persistent: Bool) {
        self.generation = generation; self.totalLength = totalLength; isPersistent = persistent
        coveredRanges = []; fractionCached = 0; bytesPerSecond = 0
    }

    func update(generation: UInt64, coveredRanges: [Range<Int64>], progress: RemoteCacheProgress) {
        guard self.generation == generation else { return }
        if self.coveredRanges != coveredRanges { self.coveredRanges = coveredRanges }
        if fractionCached != progress.fractionCached { fractionCached = progress.fractionCached }
        if bytesPerSecond != progress.bytesPerSecond { bytesPerSecond = progress.bytesPerSecond }
    }

    /// The covered byte ranges as media time, assuming the bytes are spread evenly over the duration.
    /// An estimate (variable bit rate, headers and indexes make it inexact): for display only.
    func timeRanges(duration: Double?) -> [ClosedRange<Double>] {
        Self.timeRanges(coveredRanges, totalLength: totalLength, duration: duration)
    }

    nonisolated static func timeRanges(_ ranges: [Range<Int64>], totalLength: Int64?, duration: Double?) -> [ClosedRange<Double>] {
        guard let totalLength, totalLength > 0, let duration, duration.isFinite, duration > 0 else { return [] }
        let scale = duration / Double(totalLength)
        return ranges.compactMap { range in
            let start = max(0, Double(range.lowerBound) * scale), end = min(duration, Double(range.upperBound) * scale)
            return end > start ? start...end : nil
        }
    }

    /// Seek-bar preview thumbnail gate:
    /// - A fully cached file is never filtered.
    /// - Requests nothing when the file's first or last block is missing.
    /// - Otherwise applies a 1 % inward safety margin to range edges that border a gap
    ///   (an edge at offset 0 or at `totalLength` borders no gap and gets no margin).
    nonisolated static func allowsThumbnail(at seconds: Double, duration: Double?,
                                            coveredRanges: [Range<Int64>], totalLength: Int64?) -> Bool {
        guard seconds.isFinite, seconds >= 0, let totalLength, totalLength > 0, !coveredRanges.isEmpty else { return false }
        let normalized = coveredRanges
            .compactMap { range -> Range<Int64>? in
                let lower = max(0, range.lowerBound), upper = min(totalLength, range.upperBound)
                return upper > lower ? lower..<upper : nil
            }
            .sorted { $0.lowerBound < $1.lowerBound }
        guard !normalized.isEmpty else { return false }
        var merged: [Range<Int64>] = []
        for range in normalized {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        if merged.count == 1, merged[0].lowerBound == 0, merged[0].upperBound == totalLength {
            return true
        }
        guard merged.first?.lowerBound == 0, merged.last?.upperBound == totalLength else { return false }
        guard let duration, duration.isFinite, duration > 0 else { return false }
        let fraction = min(max(seconds / duration, 0), 1)
        let margin = 0.01
        let epsilon = 1e-12
        let total = Double(totalLength)
        return merged.contains { range in
            let lower = range.lowerBound == 0 ? 0.0 : Double(range.lowerBound) / total + margin
            let upper = range.upperBound == totalLength ? 1.0 : Double(range.upperBound) / total - margin
            return lower <= upper + epsilon && fraction + epsilon >= lower && fraction - epsilon <= upper
        }
    }

    /// The engine's buffered ranges merged with the cached ranges: sorted; overlapping or touching ranges joined.
    nonisolated static func merged(_ buffered: [ClosedRange<Double>], _ cached: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        let all = (buffered + cached).filter { $0.lowerBound.isFinite && $0.upperBound.isFinite }
            .sorted { $0.lowerBound < $1.lowerBound }
        var result: [ClosedRange<Double>] = []
        for range in all {
            if let last = result.last, range.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }
}
