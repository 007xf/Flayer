import Darwin
import Foundation

/// Identifies a specific offer and play line of a VOD title.
public struct VodLineSelection: Equatable, Hashable, Sendable {
    public var sourceID: UUID
    public var vodID: String
    public var lineName: String
    public var lineIndex: Int

    public init(sourceID: UUID, vodID: String, lineName: String, lineIndex: Int) {
        self.sourceID = sourceID
        self.vodID = vodID
        self.lineName = lineName
        self.lineIndex = lineIndex
    }
}

/// Failure classification from probing one play line.
public enum VodProbeFailure: Error, Equatable, Hashable, Sendable {
    case timeout
    case notVideo
    case unreachable
}

/// Fluency evaluation comparing measured download speed against declared stream bitrate.
public enum VodFluencyRating: Int, Comparable, Equatable, Hashable, Sendable {
    /// Measured speed is below declared bitrate (< 1.0×).
    case willStall = 0
    /// Measured speed is between 1.0× and 1.5× declared bitrate.
    case mayBuffer = 1
    /// Measured speed is at least 1.5× declared bitrate.
    case smooth = 2

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Result of probing one play line (HLS master/media playlist + capped first-segment speed sample).
/// Kept in memory only; never written to disk.
public struct VodLineProbeResult: Equatable, Hashable, Sendable {
    public var selection: VodLineSelection
    public var playable: Bool
    /// A supported encrypted HLS declaration and opaque transport sample, not evidence of decoded media.
    /// Never a playable/cacheable success. A playback-aware consumer can distinguish this from failure.
    public fileprivate(set) var requiresPlaybackVerification = false
    public var episodeCount: Int
    /// Video height in pixels read from HLS `RESOLUTION` (nil when unknown).
    public var resolutionHeight: Int?
    /// Declared stream bitrate in bits/sec read from HLS `BANDWIDTH` / `AVERAGE-BANDWIDTH` (nil when unknown).
    public var bandwidthBitsPerSecond: Int?
    /// Measured download speed in bytes/sec from sampling up to 512 KiB of the first segment.
    public var measuredBytesPerSecond: Double?
    public var failure: VodProbeFailure?
    /// The episode actually sampled, not a guarantee about all episodes on the line.
    public var sampledEpisodeNumber: Int? = nil
    public var probedAt: Date

    public init(selection: VodLineSelection, playable: Bool, episodeCount: Int,
                resolutionHeight: Int? = nil, bandwidthBitsPerSecond: Int? = nil,
                measuredBytesPerSecond: Double? = nil, failure: VodProbeFailure? = nil,
                probedAt: Date = Date(), requiresPlaybackVerification: Bool = false) {
        self.selection = selection
        self.playable = playable
        self.requiresPlaybackVerification = requiresPlaybackVerification
        self.episodeCount = episodeCount
        self.resolutionHeight = resolutionHeight
        self.bandwidthBitsPerSecond = bandwidthBitsPerSecond
        self.measuredBytesPerSecond = measuredBytesPerSecond
        self.failure = failure
        self.probedAt = probedAt
    }

    /// True when the line is either confirmed playable or a declared AES-128 HLS stream awaiting playback verification.
    public var canAttemptPlayback: Bool { playable || requiresPlaybackVerification }

    /// Coarse resolution tier for ranking (4K=4, 1080p=3, 720p=2, 480p=1, unknown/SD=0).
    public var resolutionTier: Int {
        guard let height = resolutionHeight else { return 0 }
        if height >= 2000 { return 4 }
        if height >= 1000 { return 3 }
        if height >= 700 { return 2 }
        if height >= 400 { return 1 }
        return 0
    }

    /// Measured speed divided by declared byte rate, or nil when either metric is unavailable.
    public var speedToBitrateRatio: Double? {
        guard let speed = measuredBytesPerSecond, speed.isFinite, speed > 0,
              let bandwidth = bandwidthBitsPerSecond, bandwidth > 0 else { return nil }
        return speed / (Double(bandwidth) / 8.0)
    }

    /// Fluency band derived from `speedToBitrateRatio`.
    public var fluency: VodFluencyRating? {
        guard let ratio = speedToBitrateRatio else { return nil }
        if ratio >= 1.5 { return .smooth }
        if ratio >= 1.0 { return .mayBuffer }
        return .willStall
    }
}

/// Pure HLS playlist parser for master playlists (`#EXT-X-STREAM-INF`) and media playlists.
public enum VodHLSParser {
    public struct Variant: Equatable, Sendable {
        public var url: URL
        public var resolutionHeight: Int?
        public var bandwidthBitsPerSecond: Int?
    }

    public enum ParsedPlaylist: Equatable, Sendable {
        case master([Variant])
        case media(firstSegmentURL: URL)
        case invalid
    }

    fileprivate enum SegmentKey { case clear, identityAES128, unsupported }

    public static func parse(_ text: String, baseURL: URL) -> ParsedPlaylist {
        parseForProbe(text, baseURL: baseURL, configuredOrigin: baseURL).playlist
    }

    fileprivate static func parseForProbe(_ text: String, baseURL: URL, configuredOrigin: URL,
                                          originIsConfiguredSource: Bool = false,
                                          requireTargetDuration: Bool = false)
        -> (playlist: ParsedPlaylist, key: SegmentKey) {
        var stripped = text
        if stripped.hasPrefix("\u{FEFF}") {
            stripped.removeFirst()
        }
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)

        let lines = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard lines.first == "#EXTM3U" else { return (.invalid, .unsupported) }
        var effectiveKey: SegmentKey = .clear
        var firstKey: SegmentKey = .clear
        var hasTargetDuration = false
        var pendingDuration = false
        var firstHasDuration = false
        var variants: [Variant] = []
        var pendingStreamInf: (height: Int?, bandwidth: Int?)?
        var firstSegment: URL?
        var sawMediaTag = false

        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let attrs = String(line.dropFirst("#EXT-X-STREAM-INF:".count))
                pendingStreamInf = parseStreamInfAttributes(attrs)
                continue
            }
            if line.hasPrefix("#EXT-X-KEY:") {
                effectiveKey = segmentKey(String(line.dropFirst("#EXT-X-KEY:".count)), baseURL: baseURL,
                                          origin: configuredOrigin, originIsConfiguredSource: originIsConfiguredSource)
                continue
            }
            if line.hasPrefix("#EXTINF:") {
                let field = line.dropFirst("#EXTINF:".count)
                pendingDuration = field.firstIndex(of: ",").flatMap { Double(field[..<$0]) }
                    .map { $0.isFinite && $0 > 0 } ?? false
                sawMediaTag = true
                continue
            }
            if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                hasTargetDuration = Int(line.dropFirst("#EXT-X-TARGETDURATION:".count)).map { $0 > 0 } ?? false
                sawMediaTag = true
                continue
            }
            if line.hasPrefix("#") {
                continue
            }
            defer { pendingDuration = false }
            guard let resolved = URL(string: line, relativeTo: baseURL)?.absoluteURL,
                  VodProbe.isAllowedFetchURL(resolved, initialURL: configuredOrigin, previousURL: baseURL,
                                             initialIsConfiguredSource: originIsConfiguredSource) else {
                pendingStreamInf = nil
                continue
            }
            if let info = pendingStreamInf {
                variants.append(Variant(url: resolved, resolutionHeight: info.height, bandwidthBitsPerSecond: info.bandwidth))
                pendingStreamInf = nil
            } else if firstSegment == nil {
                firstSegment = resolved
                firstKey = effectiveKey
                firstHasDuration = pendingDuration
            }
        }

        if !variants.isEmpty {
            return (.master(variants), .clear)
        }
        if let firstSegment, sawMediaTag {
            // A plain extended M3U also has #EXTINF. New HLS hints and encrypted
            // candidates require both an HLS-specific target and a duration on this URI.
            let validDuration = hasTargetDuration && firstHasDuration
            if requireTargetDuration && !validDuration { return (.invalid, .unsupported) }
            return (.media(firstSegmentURL: firstSegment), firstKey == .identityAES128 && !validDuration ? .unsupported : firstKey)
        }
        return (.invalid, .unsupported)
    }

    // Recognize only the standard identity key declaration. Inspect metadata only:
    // no key requests, no decryption, and no token or credential handling.
    private static func segmentKey(_ raw: String, baseURL: URL, origin: URL, originIsConfiguredSource: Bool) -> SegmentKey {
        if raw == "METHOD=NONE" { return .clear }
        guard !raw.isEmpty, raw.utf8.count <= 16_384, !raw.hasSuffix(",") else { return .unsupported }
        var attrs: [String: String] = [:]
        for pair in splitAttributes(raw) {
            guard let equal = pair.firstIndex(of: "=") else { return .unsupported }
            let name = String(pair[..<equal]), value = String(pair[pair.index(after: equal)...])
            guard ["METHOD", "URI", "KEYFORMAT", "KEYFORMATVERSIONS", "IV"].contains(name),
                  !value.isEmpty, attrs.updateValue(value, forKey: name) == nil else { return .unsupported }
        }
        guard attrs["METHOD"] == "AES-128", (attrs["KEYFORMAT"] ?? "\"identity\"") == "\"identity\"",
              (attrs["KEYFORMATVERSIONS"] ?? "\"1\"") == "\"1\"", let uri = attrs["URI"],
              uri.count > 2, uri.first == "\"", uri.last == "\"" else { return .unsupported }
        let ref = String(uri.dropFirst().dropLast())
        guard !ref.contains("\""), !ref.contains("\\"), !ref.contains(where: { $0.isWhitespace }),
              let keyURL = URL(string: ref, relativeTo: baseURL)?.absoluteURL,
              VodProbe.isAllowedFetchURL(keyURL, initialURL: origin, previousURL: baseURL,
                                         initialIsConfiguredSource: originIsConfiguredSource) else { return .unsupported }
        if let iv = attrs["IV"] {
            guard iv.hasPrefix("0x") || iv.hasPrefix("0X"), (1...32).contains(iv.utf8.count - 2),
                  iv.dropFirst(2).utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
            else { return .unsupported }
        }
        return .identityAES128
    }

    /// Selects the highest-resolution (then highest-bandwidth) variant from a master playlist.
    public static func bestVariant(in variants: [Variant]) -> Variant? {
        variants.max { lhs, rhs in
            let lh = lhs.resolutionHeight ?? 0
            let rh = rhs.resolutionHeight ?? 0
            if lh != rh { return lh < rh }
            return (lhs.bandwidthBitsPerSecond ?? 0) < (rhs.bandwidthBitsPerSecond ?? 0)
        }
    }

    private static func parseStreamInfAttributes(_ raw: String) -> (height: Int?, bandwidth: Int?) {
        var height: Int?
        var bandwidth: Int?
        var averageBandwidth: Int?

        for pair in splitAttributes(raw) {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let key = pair[..<eq].trimmingCharacters(in: .whitespaces).uppercased()
            var value = pair[pair.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            switch key {
            case "RESOLUTION":
                let dims = value.lowercased().split(separator: "x")
                if dims.count == 2, let h = Int(dims[1]), h > 0 {
                    height = h
                }
            case "BANDWIDTH":
                if let bw = Int(value), bw > 0 { bandwidth = bw }
            case "AVERAGE-BANDWIDTH":
                if let bw = Int(value), bw > 0 { averageBandwidth = bw }
            default:
                break
            }
        }
        return (height, averageBandwidth ?? bandwidth)
    }

    private static func splitAttributes(_ raw: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        for ch in raw {
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
            } else if ch == "," && !inQuotes {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }
}

/// Probes VOD play lines concurrently and caches results in memory for 30 minutes (never written to disk).
public actor VodProbe {
    public static let defaultPerLineTimeout: TimeInterval = 10
    public static let defaultMaxSampleBytes: Int = 512 * 1024
    public static let defaultMaxPlaylistBytes: Int = 2 * 1024 * 1024
    public static let defaultCacheTTL: TimeInterval = 30 * 60
    public static let defaultMaxConcurrency: Int = 6
    public static let defaultMaxCacheEntries: Int = 512

    private struct CacheKey: Hashable {
        let titleKey: String
        let selection: VodLineSelection
    }

    private struct CacheEntry {
        let result: VodLineProbeResult
        let expiresAt: Date
    }

    private let perLineTimeout: TimeInterval
    private let maxSampleBytes: Int
    private let maxPlaylistBytes: Int
    private let cacheTTL: TimeInterval
    private let maxCacheEntries: Int
    private let maxConcurrency: Int
    private let userAgent: String
    private let now: @Sendable () -> Date
    private let configurationFactory: @Sendable (TimeInterval) -> URLSessionConfiguration
    private var cache: [CacheKey: CacheEntry] = [:]
    private var globalGeneration: UInt64 = 0
    private var sourceGenerations: [UUID: UInt64] = [:]

    public init(perLineTimeout: TimeInterval = VodProbe.defaultPerLineTimeout,
                maxSampleBytes: Int = VodProbe.defaultMaxSampleBytes,
                maxPlaylistBytes: Int = VodProbe.defaultMaxPlaylistBytes,
                cacheTTL: TimeInterval = VodProbe.defaultCacheTTL,
                maxCacheEntries: Int = VodProbe.defaultMaxCacheEntries,
                maxConcurrency: Int = VodProbe.defaultMaxConcurrency,
                userAgent: String = VodCMSClient.defaultUserAgent,
                now: @escaping @Sendable () -> Date = { Date() },
                configuration: @escaping @Sendable (TimeInterval) -> URLSessionConfiguration = {
                    BoundedHTTPTransfer.hardenedConfiguration(timeout: $0)
                }) {
        self.perLineTimeout = perLineTimeout.isFinite ? min(Self.defaultPerLineTimeout, max(0.1, perLineTimeout)) : Self.defaultPerLineTimeout
        self.maxSampleBytes = min(Self.defaultMaxSampleBytes, max(1024, maxSampleBytes))
        self.maxPlaylistBytes = min(Self.defaultMaxPlaylistBytes, max(1024, maxPlaylistBytes))
        self.cacheTTL = cacheTTL.isFinite ? max(0, cacheTTL) : Self.defaultCacheTTL
        self.maxCacheEntries = max(1, maxCacheEntries)
        self.maxConcurrency = max(1, maxConcurrency)
        self.userAgent = userAgent
        self.now = now
        self.configurationFactory = configuration
    }

    /// Pure total-order ranking of probed lines (mathematically guaranteed strict weak ordering).
    ///
    /// Order:
    /// 1. Playable before unplayable.
    /// 2. A hand-picked playable line wins over every other playable line.
    /// 3. Completeness of the episode list (more episodes first).
    /// 4. Resolution tier (4K > 1080p > 720p > 480p > unknown/SD).
    /// 5. Source without playback failure before source with one (presence only, not count).
    /// 6. Source health.
    /// 7. Measured speed against bitrate (fluency band: `smooth` > `mayBuffer` > unknown-with-speed > `willStall` > unknown-no-speed;
    ///    then quantized speed/bitrate ratio; then measured finite speed).
    /// 8. Exact resolution height (breaks ties within the same resolution tier after speed).
    /// 9. Original input order as deterministic tie-breaker.
    public nonisolated static func rank(
        _ results: [VodLineProbeResult],
        manualChoice: VodLineSelection? = nil, sourceHealth: [UUID:Int] = [:]
    ) -> [VodLineProbeResult] {
        rank(results, manualChoice: manualChoice, sourceHealth: sourceHealth, playbackFaults: [:])
    }

    nonisolated static func rank(_ results: [VodLineProbeResult], manualChoice: VodLineSelection?,
                                 sourceHealth: [UUID:Int], playbackFaults: [UUID:Int]) -> [VodLineProbeResult] {
        let keyed = results.enumerated().map { index, item in
            let sourceID = item.selection.sourceID
            return (element: item, key: sortKey(for: item, index: index, manualChoice: manualChoice,
                                                health: sourceHealth[sourceID] ?? 50, playbackFaults: playbackFaults[sourceID] ?? 0))
        }
        return keyed.sorted { $0.key > $1.key }.map(\.element)
    }

    /// Picks the winning line from `results`, honoring `manualChoice` when present and playable.
    public nonisolated static func bestLine(
        from results: [VodLineProbeResult],
        manualChoice: VodLineSelection? = nil
    ) -> VodLineProbeResult? {
        rank(results, manualChoice: manualChoice).first(where: \.playable)
    }

    private struct SortKey: Comparable {
        let playable: Int
        let isManual: Int
        let episodeCount: Int
        let resolutionTier: Int
        let noPlaybackFault: Int
        let health: Int
        let fluencyRank: Int
        let quantizedRatio: Int
        let finiteSpeed: Int64
        let exactHeight: Int
        let reverseIndex: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.playable != rhs.playable { return lhs.playable < rhs.playable }
            if lhs.isManual != rhs.isManual { return lhs.isManual < rhs.isManual }
            if lhs.episodeCount != rhs.episodeCount { return lhs.episodeCount < rhs.episodeCount }
            if lhs.resolutionTier != rhs.resolutionTier { return lhs.resolutionTier < rhs.resolutionTier }
            if lhs.noPlaybackFault != rhs.noPlaybackFault { return lhs.noPlaybackFault < rhs.noPlaybackFault }
            if lhs.health != rhs.health { return lhs.health < rhs.health }
            if lhs.fluencyRank != rhs.fluencyRank { return lhs.fluencyRank < rhs.fluencyRank }
            if lhs.quantizedRatio != rhs.quantizedRatio { return lhs.quantizedRatio < rhs.quantizedRatio }
            if lhs.finiteSpeed != rhs.finiteSpeed { return lhs.finiteSpeed < rhs.finiteSpeed }
            if lhs.exactHeight != rhs.exactHeight { return lhs.exactHeight < rhs.exactHeight }
            return lhs.reverseIndex < rhs.reverseIndex
        }
    }

    private nonisolated static func sortKey(
        for item: VodLineProbeResult,
        index: Int,
        manualChoice: VodLineSelection?, health: Int, playbackFaults: Int
    ) -> SortKey {
        let validSpeed: Double? = item.measuredBytesPerSecond.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let fluencyRank: Int
        switch item.fluency {
        case .smooth?: fluencyRank = 3
        case .mayBuffer?: fluencyRank = 2
        case nil: fluencyRank = validSpeed != nil ? 1 : -1
        case .willStall?: fluencyRank = 0
        }
        let quantizedRatio: Int = {
            guard let ratio = item.speedToBitrateRatio, ratio.isFinite, ratio > 0 else { return -1 }
            return Int((min(ratio, 1_000.0) * 20.0).rounded())
        }()
        let finiteSpeed: Int64 = {
            guard let speed = validSpeed else { return -1 }
            return Int64(min(speed, 1e12).rounded())
        }()
        return SortKey(
            playable: item.playable ? 2 : (item.requiresPlaybackVerification ? 1 : 0),
            isManual: (item.canAttemptPlayback && manualChoice == item.selection) ? 1 : 0,
            episodeCount: item.episodeCount,
            resolutionTier: item.resolutionTier,
            noPlaybackFault: playbackFaults > 0 ? 0 : 1,
            health: health,
            fluencyRank: fluencyRank,
            quantizedRatio: quantizedRatio,
            finiteSpeed: finiteSpeed,
            exactHeight: item.resolutionHeight ?? 0,
            reverseIndex: -index
        )
    }

    /// Validates a probe URL or redirect target:
    /// - http/https only, non-empty host, valid port, no userinfo;
    /// - never downgrades the configured source or the previous HTTPS hop;
    /// - only a configured local address (explicit local literal, `.local` name or bare single-label name
    ///   when `initialIsConfiguredSource` is true) can authorize non-public literals.
    public nonisolated static func isAllowedFetchURL(
        _ candidate: URL,
        initialURL: URL,
        previousURL: URL? = nil,
        initialIsConfiguredSource: Bool = false
    ) -> Bool {
        guard let parts = URLComponents(url: candidate, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else {
            return false
        }
        if scheme != "https" && (initialURL.scheme?.lowercased() == "https" || previousURL?.scheme?.lowercased() == "https") { return false }
        let kind = LiteralAddressPolicy.kind(host)
        guard kind != .ambiguous else { return false }
        let previousKind = previousURL.map { LiteralAddressPolicy.kind($0.host) }
        guard previousKind != .ambiguous else { return false }
        if kind == .global && (previousKind == nil || previousKind == .global) { return true }
        switch LiteralAddressPolicy.kind(initialURL.host) {
        case .local, .reserved, .nonUnicast: return true
        case .global:
            return initialIsConfiguredSource && isLocalConfiguredSourceHost(initialURL.host)
        case .ambiguous: return false
        }
    }

    /// Recognizes only a configured source host whose name ends in `.local` (with optional single trailing dot)
    /// or is a bare single label without a trailing dot (excluding IPv6 and numeric notations). Never resolves DNS.
    private nonisolated static func isLocalConfiguredSourceHost(_ raw: String?) -> Bool {
        guard let raw, !raw.isEmpty else { return false }
        let lower = raw.lowercased()
        guard !lower.contains(":"), !lower.contains("["), !lower.contains("]"), !lower.contains("%"),
              !lower.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else {
            return false
        }
        let hasTrailingDot = lower.hasSuffix(".")
        let normalized = hasTrailingDot ? String(lower.dropLast()) : lower
        guard !normalized.isEmpty, !normalized.hasPrefix("."), !normalized.hasSuffix("."), !normalized.contains("..") else {
            return false
        }
        let labels = normalized.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count >= 2 {
            return labels.last == "local"
        }
        guard !hasTrailingDot else { return false }
        if normalized.utf8.allSatisfy({ (48...57).contains($0) }) { return false }
        if normalized.hasPrefix("0x"), normalized.count > 2,
           normalized.dropFirst(2).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            return false
        }
        var addr = in_addr()
        if inet_aton(normalized, &addr) == 1 { return false }
        return true
    }

    /// Returns a fresh cached result if present and within the 30-minute TTL.
    public func cachedResult(titleKey: String, selection: VodLineSelection) -> VodLineProbeResult? {
        let key = CacheKey(titleKey: titleKey, selection: selection)
        let current = now()
        guard let entry = cache[key] else { return nil }
        if entry.expiresAt > current {
            return entry.result
        }
        cache.removeValue(forKey: key)
        return nil
    }

    /// Current number of cached entries (for tests).
    public var cachedEntryCount: Int { cache.count }

    /// Removes cached entries for a removed/changed source and prevents in-flight probes from resurrecting them.
    public func invalidate(sourceID: UUID) {
        sourceGenerations[sourceID, default: 0] &+= 1
        cache = cache.filter { $0.key.selection.sourceID != sourceID }
    }

    /// Clears all in-memory probe cache entries and prevents in-flight probes from resurrecting them.
    public func invalidateAll() {
        globalGeneration &+= 1
        cache.removeAll()
    }

    private func storeCacheEntry(_ result: VodLineProbeResult, titleKey: String) {
        let current = now()
        let key = CacheKey(titleKey: titleKey, selection: result.selection)
        cache[key] = CacheEntry(result: result, expiresAt: current.addingTimeInterval(cacheTTL))
        if cache.count > maxCacheEntries {
            cache = cache.filter { $0.value.expiresAt > current }
        }
        while cache.count > maxCacheEntries {
            if let oldest = cache.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
                cache.removeValue(forKey: oldest)
            } else {
                break
            }
        }
    }

    /// Probes every line across all offers of `title` concurrently (bounded concurrency, one shared deadline per line).
    /// Returns ranked results, using cached results within the 30-minute TTL unless `forceRefresh` is true.
    public func probe(
        title: VodTitle,
        manualChoice: VodLineSelection? = nil,
        forceRefresh: Bool = false,
        onLineFinished: (@Sendable (VodLineProbeResult) async -> Void)? = nil
    ) async -> [VodLineProbeResult] {
        struct Target: Sendable {
            let order: Int
            let selection: VodLineSelection
            let episodeCount: Int
            let episodes: [VodEpisode]
            var probeURL: URL { episodes[0].streamURL }
            let configuredOrigin: URL
        }

        var targets: [Target] = []
        for offer in title.offers {
            for line in offer.lines {
                guard !line.episodes.isEmpty else { continue }
                let selection = VodLineSelection(
                    sourceID: offer.source.id,
                    vodID: offer.vodID,
                    lineName: line.name,
                    lineIndex: line.index
                )
                targets.append(Target(
                    order: targets.count,
                    selection: selection,
                    episodeCount: line.episodes.count,
                    episodes: Array(line.episodes.prefix(2)), configuredOrigin: offer.source.baseURL
                ))
            }
        }
        guard !targets.isEmpty else { return [] }

        var byOrder: [Int: VodLineProbeResult] = [:]
        var toProbe: [Target] = []
        for target in targets {
            guard Self.isAllowedFetchURL(target.probeURL, initialURL: target.configuredOrigin, initialIsConfiguredSource: true) else {
                let refused = Self.failed(target.selection, episodeCount: target.episodeCount, reason: .unreachable, at: now())
                byOrder[target.order] = refused
                await onLineFinished?(refused)
                continue
            }
            if !forceRefresh, let hit = cachedResult(titleKey: title.titleKey, selection: target.selection) {
                var refreshed = hit
                refreshed.episodeCount = target.episodeCount
                byOrder[target.order] = refreshed
                await onLineFinished?(refreshed)
            } else {
                toProbe.append(target)
            }
        }

        let timeout = perLineTimeout
        let maxSample = maxSampleBytes
        let maxPlaylist = maxPlaylistBytes
        let ua = userAgent
        let configFactory = configurationFactory
        let clockNow = now
        let startGlobalGen = globalGeneration
        let startSourceGens = Dictionary(uniqueKeysWithValues: Set(toProbe.map(\.selection.sourceID)).map { ($0, sourceGenerations[$0] ?? 0) })

        if !toProbe.isEmpty {
            await withTaskGroup(of: (Int, LineEvidence)?.self) { group in
                var nextIndex = 0
                let initial = min(maxConcurrency, toProbe.count)

                func enqueue(_ target: Target) {
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        guard let result = await Self.probeLine(
                            selection: target.selection,
                            episodeCount: target.episodeCount,
                            episodes: target.episodes, configuredOrigin: target.configuredOrigin,
                            timeout: timeout,
                            maxSampleBytes: maxSample,
                            maxPlaylistBytes: maxPlaylist,
                            userAgent: ua,
                            configurationFactory: configFactory,
                            now: clockNow
                        ) else {
                            return nil
                        }
                        return (target.order, result)
                    }
                }

                while nextIndex < initial {
                    enqueue(toProbe[nextIndex])
                    nextIndex += 1
                }

                while let finished = await group.next() {
                    if let (order, evidence) = finished, !Task.isCancelled {
                        let result = evidence.result
                        byOrder[order] = result
                        let srcGen = startSourceGens[result.selection.sourceID] ?? 0
                        if globalGeneration == startGlobalGen && (sourceGenerations[result.selection.sourceID] ?? 0) == srcGen {
                            if evidence.cacheable { storeCacheEntry(result, titleKey: title.titleKey) }
                            else { cache.removeValue(forKey: CacheKey(titleKey: title.titleKey, selection: result.selection)) }
                        }
                        await onLineFinished?(result)
                    }
                    if !Task.isCancelled, nextIndex < toProbe.count {
                        enqueue(toProbe[nextIndex])
                        nextIndex += 1
                    }
                }
            }
        }

        let ordered = (0..<targets.count).compactMap { byOrder[$0] }
        return Self.rank(ordered, manualChoice: manualChoice)
    }

    // MARK: Network probe for one line

    /// Keep protocol status and response evidence until the final result. In particular, a
    /// nested missing segment is not a missing episode, and a policy rejection is never a placeholder.
    private indirect enum ProbeIssue: Error {
        case timeout, unreachable, inconclusive
        case http(Int)
        case nonMedia(status: Int, placeholder: Bool, confirmed: Bool)
        case child(ProbeIssue)
        case afterAlternative(ProbeIssue)

        var publicReason: VodProbeFailure {
            switch self {
            case .timeout: return .timeout
            case .unreachable, .http, .inconclusive: return .unreachable
            case .nonMedia: return .notVideo
            case .child(let issue), .afterAlternative(let issue): return issue.publicReason
            }
        }
        var permitsAlternative: Bool {
            switch self {
            case .http(404), .nonMedia(_, true, _): return true
            default: return false
            }
        }
        var cacheable: Bool {
            switch self {
            case .nonMedia(200, _, true): return true
            case .child(let issue): return issue.cacheable
            default: return false
            }
        }
    }

    private struct LineEvidence: Sendable {
        var result: VodLineProbeResult
        var cacheable: Bool
    }

    private static func probeLine(
        selection: VodLineSelection, episodeCount: Int, episodes: [VodEpisode], configuredOrigin: URL,
        timeout: TimeInterval, maxSampleBytes: Int, maxPlaylistBytes: Int, userAgent: String,
        configurationFactory: @Sendable (TimeInterval) -> URLSessionConfiguration,
        now: @Sendable () -> Date
    ) async -> LineEvidence? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(Int((timeout * 1000).rounded())))
        var usedRangeFallback = false

        func fetch(_ url: URL, parent: URL?, playlist: Bool, ambiguous: Bool = false) async throws -> SampleFetch {
            func attempt(range: Bool) async throws -> SampleFetch {
                try Task.checkCancellation()
                let left = clock.now.duration(to: deadline).components
                let seconds = Double(left.seconds) + Double(left.attoseconds) / 1e18
                guard seconds > 0 else { throw ProbeIssue.timeout }
                guard let outcome = await fetchCapped(
                    url: url, initialURL: configuredOrigin, previousURL: parent,
                    initialIsConfiguredSource: true,
                    maxBytes: playlist ? maxPlaylistBytes : maxSampleBytes, timeout: seconds,
                    sendRangeHeader: range, stopAtCap: !playlist, retainFullData: playlist,
                    ambiguousSampleCap: ambiguous ? maxSampleBytes : nil,
                    userAgent: userAgent, configurationFactory: configurationFactory
                ) else { throw CancellationError() }
                return try outcome.get()
            }
            let ranged = !playlist
            do { return try await attempt(range: ranged) }
            catch ProbeIssue.http(let status) where ranged && !usedRangeFallback && [405, 416, 501].contains(status) {
                usedRangeFallback = true
                return try await attempt(range: false)
            }
        }

        func sample(_ bytes: SampleFetch, episode: VodEpisode, variant: VodHLSParser.Variant? = nil,
                    key: VodHLSParser.SegmentKey = .clear) throws -> VodLineProbeResult {
            guard key != .unsupported else { throw ProbeIssue.inconclusive }
            let encrypted = key == .identityAES128
            if let issue = nonMediaIssue(bytes, encrypted: encrypted) { throw issue }
            var result = VodLineProbeResult(
                selection: selection, playable: !encrypted, episodeCount: episodeCount,
                resolutionHeight: variant?.resolutionHeight, bandwidthBitsPerSecond: variant?.bandwidthBitsPerSecond,
                measuredBytesPerSecond: encrypted ? nil : Double(bytes.byteCount) / max(0.001, bytes.elapsedSeconds), probedAt: now()
            )
            result.requiresPlaybackVerification = encrypted
            result.sampledEpisodeNumber = episode.number
            return result
        }

        func episodeResult(_ episode: VodEpisode) async throws -> VodLineProbeResult {
            let url = episode.streamURL
            guard isAllowedFetchURL(url, initialURL: configuredOrigin, initialIsConfiguredSource: true) else { throw ProbeIssue.unreachable }
            let ext = url.pathExtension.lowercased()
            let explicit = ext == "m3u" || ext == "m3u8"
            let playlist = explicit || (ext.isEmpty && VodPlaylistParser.isDirectlyPlayable(url, lineName: selection.lineName))
            let requireTargetDuration = ext == "m3u" || (!explicit && !selection.lineName.lowercased().contains("m3u8"))
            let first = try await fetch(url, parent: nil, playlist: playlist, ambiguous: playlist && !explicit)
            guard playlist, startsWithEXTM3U(first.data) else {
                if explicit { throw nonMediaIssue(first) ?? ProbeIssue.inconclusive }
                return try sample(first, episode: episode)
            }
            if isDocumentMIME(first.contentType) { throw ProbeIssue.nonMedia(status: first.status, placeholder: false, confirmed: false) }
            let base = first.finalURL ?? url
            guard let text = String(data: first.data, encoding: .utf8) else { throw ProbeIssue.inconclusive }
            let manifest = VodHLSParser.parseForProbe(text, baseURL: base, configuredOrigin: configuredOrigin,
                                                      originIsConfiguredSource: true, requireTargetDuration: requireTargetDuration)
            switch manifest.playlist {
            case .invalid: throw ProbeIssue.inconclusive
            case .media(let segment):
                guard manifest.key != .unsupported else { throw ProbeIssue.inconclusive }
                do { return try sample(try await fetch(segment, parent: base, playlist: false), episode: episode, key: manifest.key) }
                catch let issue as ProbeIssue { throw ProbeIssue.child(issue) }
            case .master(let variants):
                guard let best = VodHLSParser.bestVariant(in: variants) else { throw ProbeIssue.inconclusive }
                var choices = [best]
                if let next = VodHLSParser.bestVariant(in: variants.filter({ $0.url != best.url })) { choices.append(next) }
                for (i, variant) in choices.enumerated() {
                    do {
                        let media = try await fetch(variant.url, parent: base, playlist: true)
                        guard !isDocumentMIME(media.contentType), let text = String(data: media.data, encoding: .utf8)
                        else { throw nonMediaIssue(media) ?? ProbeIssue.inconclusive }
                        let mediaBase = media.finalURL ?? variant.url
                        let manifest = VodHLSParser.parseForProbe(text, baseURL: mediaBase, configuredOrigin: configuredOrigin,
                                                                  originIsConfiguredSource: true, requireTargetDuration: requireTargetDuration)
                        guard case .media(let segment) = manifest.playlist, manifest.key != .unsupported else { throw ProbeIssue.inconclusive }
                        let bytes = try await fetch(segment, parent: mediaBase, playlist: false)
                        return try sample(bytes, episode: episode, variant: variant, key: manifest.key)
                    } catch let issue as ProbeIssue {
                        if i == 0, choices.count > 1, issue.permitsAlternative { continue }
                        throw ProbeIssue.child(i == 0 ? issue : .afterAlternative(issue))
                    }
                }
                throw ProbeIssue.inconclusive
            }
        }

        for (index, episode) in episodes.enumerated() {
            do {
                let result = try await episodeResult(episode)
                // A later episode is evidence for the line, not a cached success for the missing first episode.
                return LineEvidence(result: result, cacheable: index == 0 && result.playable)
            } catch let issue as ProbeIssue {
                if index == 0, episodes.count == 2, episode.streamURL != episodes[1].streamURL,
                   issue.permitsAlternative { continue }
                return LineEvidence(result: failed(selection, episodeCount: episodeCount, reason: issue.publicReason, at: now()),
                                    cacheable: index == 0 && issue.cacheable)
            } catch { return nil }
        }
        return nil
    }

    private static func failed(_ selection: VodLineSelection, episodeCount: Int, reason: VodProbeFailure, at date: Date) -> VodLineProbeResult {
        VodLineProbeResult(
            selection: selection,
            playable: false,
            episodeCount: episodeCount,
            failure: reason,
            probedAt: date
        )
    }

    private static func strippedPrefix(_ data: Data, maxCount: Int = 96) -> String {
        var slice = data.prefix(maxCount + 3)[...]
        if slice.count >= 3,
           slice[slice.startIndex] == 0xEF,
           slice[slice.index(after: slice.startIndex)] == 0xBB,
           slice[slice.index(slice.startIndex, offsetBy: 2)] == 0xBF {
            slice = slice.dropFirst(3)
        }
        while let first = slice.first, first == 0x20 || first == 0x09 || first == 0x0A || first == 0x0D {
            slice = slice.dropFirst()
        }
        return String(decoding: slice.prefix(maxCount), as: UTF8.self)
    }

    private static func startsWithEXTM3U(_ data: Data) -> Bool {
        strippedPrefix(data, maxCount: 16).hasPrefix("#EXTM3U")
    }

    private static func isDocumentMIME(_ value: String?) -> Bool {
        let type = value?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return ["text/html", "text/xml", "application/xml", "application/json", "text/json"].contains(type)
            || type.hasSuffix("+xml") || type.hasSuffix("+json")
    }

    private static func nonMediaIssue(_ sample: SampleFetch, encrypted: Bool = false) -> ProbeIssue? {
        guard sample.byteCount > 0 else { return .inconclusive }
        let type = sample.contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let prefix = strippedPrefix(sample.data, maxCount: 96).lowercased()
        if isDocumentMIME(type) || ["<", "{", "["].contains(where: { prefix.hasPrefix($0) }) {
            // A web page or error envelope may be an access refusal. Do not try another address.
            return .nonMedia(status: sample.status, placeholder: false, confirmed: false)
        }
        let bytes = Array(sample.data.prefix(4096))
        let png = bytes.starts(with: [0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10])
        let jpeg = bytes.starts(with: [0xff, 0xd8, 0xff])
        let gif = bytes.starts(with: Array("GIF87a".utf8)) || bytes.starts(with: Array("GIF89a".utf8))
        let webp = bytes.starts(with: Array("RIFF".utf8)) && bytes.dropFirst(8).starts(with: Array("WEBP".utf8))
        if type.hasPrefix("image/") || png || jpeg || gif || webp {
            // Even images can be denial notices. Only an explicitly labelled plain placeholder below
            // authorizes sampling a different episode; an image is not evidence of a playable container.
            return .nonMedia(status: sample.status, placeholder: false, confirmed: false)
        }
        if encrypted {
            let mediaType = type.hasPrefix("video/") || type.hasPrefix("audio/")
            // A capped sample need not end on a block boundary. Reject ordinary notices even if mislabeled.
            let textual = String(bytes: bytes, encoding: .utf8).map { value in
                value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0) }
            } ?? false
            guard bytes.count >= 16, !textual,
                  mediaType || ["", "application/octet-stream", "text/plain"].contains(type) else {
                return .nonMedia(status: sample.status, placeholder: false, confirmed: false)
            }
            return nil // caller returns provisional only, even for a video/* MIME
        }
        if type.hasPrefix("video/") || type.hasPrefix("audio/") { return nil }
        if hasContainerStructure(bytes) { return nil }
        let plain = type == "text/plain"
        let fullText = sample.byteCount == sample.data.count && sample.byteCount <= 128
            ? String(data: sample.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            : nil
        let placeholder = plain && ["placeholder", "episode placeholder", "coming soon", "暂无视频", "敬请期待"].contains(fullText ?? "")  // l10n-ignore
        // Opaque bytes are not affirmative media evidence. They are also not a confirmed negative to cache.
        return .nonMedia(status: sample.status, placeholder: placeholder, confirmed: placeholder)
    }

    /// A few structured, clear media containers, not "non-UTF8 means video". Inspect only the prefix.
    private static func hasContainerStructure(_ b: [UInt8]) -> Bool {
        // MPEG-TS: three full 188-byte packets with sane unencrypted payload headers and at least
        // one recognizable PSI/PES payload start. A repeated 0x47 or encrypted data does not qualify.
        if b.count >= 3 * 188 {
            var starts = false
            var valid = true
            for offset in [0, 188, 376] {
                let control = (b[offset + 3] >> 4) & 3
                guard b[offset] == 0x47, b[offset + 1] & 0x80 == 0, b[offset + 3] & 0xc0 == 0, control != 0
                else { valid = false; break }
                var payload = offset + 4
                if control >= 2 {
                    let length = Int(b[payload])
                    guard control == 2 ? length == 183 : length <= 182 else { valid = false; break }
                    payload += 1 + length
                }
                if control != 2, b[offset + 1] & 0x40 != 0, payload + 3 < offset + 188 {
                    let pid = (Int(b[offset + 1] & 0x1f) << 8) | Int(b[offset + 2])
                    if pid == 0 {
                        let section = payload + 1 + Int(b[payload])
                        if section + 7 < offset + 188, b[section] == 0, b[section+1] & 0xf0 == 0xb0 { starts = true }
                    } else if b[payload] == 0, b[payload + 1] == 0, b[payload + 2] == 1,
                              (0xc0...0xef).contains(b[payload + 3]) { starts = true }
                }
            }
            if valid && starts { return true }
        }
        // ISO BMFF: require an actual ftyp box with a known media major brand AND a following
        // media or movie box, not an isolated "ftyp" string (HEIF/AVIF are not video here).
        guard b.count >= 25 else { return false }
        func size(_ i: Int) -> Int { Int(b[i]) << 24 | Int(b[i+1]) << 16 | Int(b[i+2]) << 8 | Int(b[i+3]) }
        func tag(_ i: Int) -> String { String(decoding: b[i..<i+4], as: UTF8.self) }
        let next = size(0)
        guard tag(4) == "ftyp", next >= 16, (next - 16).isMultiple(of: 4), next <= b.count - 9,
              ["isom","iso2","iso5","iso6","mp41","mp42","avc1","M4V ","qt  "].contains(tag(8)),
              size(next) >= 9 else { return false }
        guard next <= b.count - 24 else { return false }
        let child = next + 8
        let childSize = size(child)
        guard childSize >= 16, childSize <= size(next) - 8 else { return false }
        if tag(next + 4) == "moof" && tag(child + 4) == "mfhd" {
            return childSize == 16 && size(child + 8) == 0
        }
        guard tag(next + 4) == "moov", tag(child + 4) == "mvhd", b[child + 8] <= 1 else { return false }
        let v1 = b[child + 8] == 1
        let timescale = child + (v1 ? 28 : 20)
        return childSize >= (v1 ? 120 : 108) && timescale <= b.count - 4 && size(timescale) > 0
    }

    private struct SampleFetch: Sendable {
        let status: Int
        let data: Data
        let byteCount: Int
        let elapsedSeconds: Double
        let contentType: String?
        let finalURL: URL?
    }

    private static func fetchCapped(
        url: URL,
        initialURL: URL,
        previousURL: URL?,
        initialIsConfiguredSource: Bool = false,
        maxBytes: Int,
        timeout: TimeInterval,
        sendRangeHeader: Bool,
        stopAtCap: Bool,
        retainFullData: Bool,
        ambiguousSampleCap: Int?,
        userAgent: String,
        configurationFactory: @Sendable (TimeInterval) -> URLSessionConfiguration
    ) async -> Result<SampleFetch, ProbeIssue>? {
        guard isAllowedFetchURL(url, initialURL: initialURL, previousURL: previousURL,
                                initialIsConfiguredSource: initialIsConfiguredSource) else {
            return .failure(.unreachable)
        }
        let clamped = timeout.isFinite ? min(600, max(0.1, timeout)) : defaultPerLineTimeout
        let baseConfig = configurationFactory(clamped)
        let config = BoundedHTTPTransfer.hardenedConfiguration(baseConfig, timeout: clamped)
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if sendRangeHeader {
            request.setValue("bytes=0-\(maxBytes - 1)", forHTTPHeaderField: "Range")
        }

        let sampler = CappedSpeedSampler(
            configuration: config,
            initialURL: initialURL,
            initialIsConfiguredSource: initialIsConfiguredSource,
            currentURL: url,
            maxBytes: maxBytes,
            stopAtCap: stopAtCap,
            retainFullData: retainFullData,
            ambiguousSampleCap: ambiguousSampleCap,
            userAgent: userAgent,
            rangeHeader: sendRangeHeader ? "bytes=0-\(maxBytes - 1)" : nil
        )
        return await sampler.run(request)
    }

    /// Streams up to `maxBytes` of an HTTP(S) response without cookies or credential storage.
    /// When `stopAtCap` is true (segment/direct sampling), hitting `maxBytes` succeeds immediately and cancels the remainder,
    /// and a timeout after receiving valid bytes returns the time-capped partial sample instead of discarding it.
    /// Returns nil only when explicitly cancelled so cancelled probes are never cached as failures.
    private final class CappedSpeedSampler: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let configuration: URLSessionConfiguration
        private let initialURL: URL
        private let initialIsConfiguredSource: Bool
        private let maxBytes: Int
        private let stopAtCap: Bool
        private let retainFullData: Bool
        private let ambiguousSampleCap: Int?
        private let userAgent: String
        private let rangeHeader: String?
        private let lock = NSLock()
        private var currentURL: URL
        private var continuation: CheckedContinuation<Result<SampleFetch, ProbeIssue>?, Never>?
        private var session: URLSession?
        private var response: HTTPURLResponse?
        private var data = Data()
        private var byteCount = 0
        private var redirects = 0
        private var startInstant: ContinuousClock.Instant?
        private var cancelled = false

        init(configuration: URLSessionConfiguration,
             initialURL: URL,
             initialIsConfiguredSource: Bool,
             currentURL: URL,
             maxBytes: Int,
             stopAtCap: Bool,
             retainFullData: Bool,
             ambiguousSampleCap: Int?,
             userAgent: String,
             rangeHeader: String?) {
            self.configuration = configuration
            self.initialURL = initialURL
            self.initialIsConfiguredSource = initialIsConfiguredSource
            self.currentURL = currentURL
            self.maxBytes = maxBytes
            self.stopAtCap = stopAtCap
            self.retainFullData = retainFullData
            self.ambiguousSampleCap = ambiguousSampleCap
            self.userAgent = userAgent
            self.rangeHeader = rangeHeader
        }

        func run(_ request: URLRequest) async -> Result<SampleFetch, ProbeIssue>? {
            await withTaskCancellationHandler(operation: {
                if Task.isCancelled { return nil }
                return await withCheckedContinuation { continuation in
                    lock.lock()
                    guard !cancelled else {
                        lock.unlock()
                        continuation.resume(returning: nil)
                        return
                    }
                    self.continuation = continuation
                    self.startInstant = ContinuousClock().now
                    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                    self.session = session
                    let task = session.dataTask(with: request)
                    lock.unlock()
                    task.resume()
                }
            }, onCancel: {
                self.cancel()
            })
        }

        private func cancel() {
            lock.lock(); cancelled = true; lock.unlock()
            finish(nil)
        }

        private func finish(_ result: Result<SampleFetch, ProbeIssue>?) {
            lock.lock()
            let cont = continuation
            let sess = session
            continuation = nil
            session = nil
            lock.unlock()
            guard let cont else { return }
            sess?.invalidateAndCancel()
            cont.resume(returning: result)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            lock.lock()
            let count = redirects
            let prev = currentURL
            redirects += 1
            lock.unlock()
            guard count < 5,
                  let nextURL = request.url,
                  VodProbe.isAllowedFetchURL(nextURL, initialURL: initialURL, previousURL: prev,
                                             initialIsConfiguredSource: initialIsConfiguredSource) else {
                completionHandler(nil)
                finish(.failure(.unreachable))
                return
            }
            lock.lock()
            currentURL = nextURL
            lock.unlock()
            var sanitized = request
            sanitized.httpShouldHandleCookies = false
            sanitized.cachePolicy = .reloadIgnoringLocalCacheData
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
            sanitized.setValue(nil, forHTTPHeaderField: "Referer")
            sanitized.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            if let rangeHeader {
                sanitized.setValue(rangeHeader, forHTTPHeaderField: "Range")
            }
            completionHandler(sanitized)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(.failure(.unreachable))
                return
            }
            if http.value(forHTTPHeaderField: "WWW-Authenticate") != nil || http.value(forHTTPHeaderField: "Proxy-Authenticate") != nil {
                completionHandler(.cancel)
                finish(.failure(.unreachable))
                return
            }
            guard (200...299).contains(http.statusCode) else {
                completionHandler(.cancel)
                // Do not repeat an original request after a redirected target returned an error.
                let direct = lock.withLock { redirects == 0 }
                finish(.failure(direct ? .http(http.statusCode) : .unreachable))
                return
            }
            if !stopAtCap, ambiguousSampleCap == nil, response.expectedContentLength > Int64(maxBytes) {
                completionHandler(.cancel)
                finish(.failure(.inconclusive))
                return
            }
            lock.lock()
            self.response = http
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            lock.lock()
            guard continuation != nil else { lock.unlock(); return }
            // Extensionless resources can be either a playlist or a large direct video. Decide
            // from a bounded prefix before choosing the cap; never parse a truncated playlist.
            var directCap: Int?
            if let ambiguousSampleCap, byteCount + chunk.count >= min(ambiguousSampleCap, maxBytes) {
                var prefix = Data(data.prefix(100))
                prefix.append(contentsOf: chunk.prefix(100 - prefix.count))
                if !VodProbe.startsWithEXTM3U(prefix) { directCap = min(ambiguousSampleCap, maxBytes) }
            }
            let remaining = (directCap ?? maxBytes) - byteCount
            let keepLimit = retainFullData ? maxBytes : 4096
            if chunk.count >= remaining {
                if stopAtCap || directCap != nil {
                    let take = chunk.prefix(remaining)
                    if data.count < keepLimit {
                        data.append(contentsOf: take.prefix(keepLimit - data.count))
                    }
                    byteCount += take.count
                    let elapsed = elapsedSecondsLocked()
                    let http = response
                    let capturedData = data
                    let totalBytes = byteCount
                    lock.unlock()
                    finish(.success(SampleFetch(
                        status: http?.statusCode ?? 0,
                        data: capturedData,
                        byteCount: totalBytes,
                        elapsedSeconds: elapsed,
                        contentType: http?.value(forHTTPHeaderField: "Content-Type"),
                        finalURL: http?.url
                    )))
                    return
                } else if chunk.count > remaining {
                    lock.unlock()
                    finish(.failure(.inconclusive))
                    return
                }
            }
            if data.count < keepLimit {
                data.append(contentsOf: chunk.prefix(keepLimit - data.count))
            }
            byteCount += chunk.count
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                let code = (error as? URLError)?.code
                lock.lock()
                let wasCancelled = cancelled
                let http = response
                let capturedData = data
                let totalBytes = byteCount
                let elapsed = elapsedSecondsLocked()
                lock.unlock()

                if code == .cancelled {
                    finish((wasCancelled || Task.isCancelled) ? nil : .failure(.unreachable))
                } else if code == .timedOut, (stopAtCap || (ambiguousSampleCap != nil && !VodProbe.startsWithEXTM3U(capturedData))), let http, totalBytes > 0 {
                    finish(.success(SampleFetch(
                        status: http.statusCode,
                        data: capturedData,
                        byteCount: totalBytes,
                        elapsedSeconds: elapsed,
                        contentType: http.value(forHTTPHeaderField: "Content-Type"),
                        finalURL: http.url
                    )))
                } else {
                    finish(.failure(code == .timedOut ? .timeout : .unreachable))
                }
                return
            }
            lock.lock()
            guard continuation != nil else { lock.unlock(); return }
            let elapsed = elapsedSecondsLocked()
            let http = response
            let capturedData = data
            let totalBytes = byteCount
            lock.unlock()
            guard let http else {
                finish(.failure(.unreachable))
                return
            }
            finish(.success(SampleFetch(
                status: http.statusCode,
                data: capturedData,
                byteCount: totalBytes,
                elapsedSeconds: elapsed,
                contentType: http.value(forHTTPHeaderField: "Content-Type"),
                finalURL: http.url
            )))
        }

        private func elapsedSecondsLocked() -> Double {
            guard let start = startInstant else { return 0.001 }
            let duration = start.duration(to: ContinuousClock().now)
            return max(0.001, Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
        }
    }
}
