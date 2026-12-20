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
    public var episodeCount: Int
    /// Video height in pixels read from HLS `RESOLUTION` (nil when unknown).
    public var resolutionHeight: Int?
    /// Declared stream bitrate in bits/sec read from HLS `BANDWIDTH` / `AVERAGE-BANDWIDTH` (nil when unknown).
    public var bandwidthBitsPerSecond: Int?
    /// Measured download speed in bytes/sec from sampling up to 512 KiB of the first segment.
    public var measuredBytesPerSecond: Double?
    public var failure: VodProbeFailure?
    public var probedAt: Date

    public init(selection: VodLineSelection, playable: Bool, episodeCount: Int,
                resolutionHeight: Int? = nil, bandwidthBitsPerSecond: Int? = nil,
                measuredBytesPerSecond: Double? = nil, failure: VodProbeFailure? = nil,
                probedAt: Date = Date()) {
        self.selection = selection
        self.playable = playable
        self.episodeCount = episodeCount
        self.resolutionHeight = resolutionHeight
        self.bandwidthBitsPerSecond = bandwidthBitsPerSecond
        self.measuredBytesPerSecond = measuredBytesPerSecond
        self.failure = failure
        self.probedAt = probedAt
    }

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

    public static func parse(_ text: String, baseURL: URL) -> ParsedPlaylist {
        var stripped = text
        if stripped.hasPrefix("\u{FEFF}") {
            stripped.removeFirst()
        }
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#EXTM3U") else { return .invalid }

        let lines = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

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
            if line.hasPrefix("#EXTINF:") || line.hasPrefix("#EXT-X-TARGETDURATION:") {
                sawMediaTag = true
                continue
            }
            if line.hasPrefix("#") {
                continue
            }
            guard let resolved = URL(string: line, relativeTo: baseURL)?.absoluteURL,
                  VodProbe.isAllowedFetchURL(resolved, initialURL: baseURL, previousURL: baseURL) else {
                pendingStreamInf = nil
                continue
            }
            if let info = pendingStreamInf {
                variants.append(Variant(url: resolved, resolutionHeight: info.height, bandwidthBitsPerSecond: info.bandwidth))
                pendingStreamInf = nil
            } else if firstSegment == nil {
                firstSegment = resolved
            }
        }

        if !variants.isEmpty {
            return .master(variants)
        }
        if let firstSegment, sawMediaTag {
            return .media(firstSegmentURL: firstSegment)
        }
        return .invalid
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
    public static let defaultPerLineTimeout: TimeInterval = 5
    public static let defaultMaxSampleBytes: Int = 512 * 1024
    public static let defaultMaxPlaylistBytes: Int = 1024 * 1024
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
        self.perLineTimeout = perLineTimeout.isFinite ? min(600, max(0.1, perLineTimeout)) : Self.defaultPerLineTimeout
        self.maxSampleBytes = max(1024, maxSampleBytes)
        self.maxPlaylistBytes = max(1024, maxPlaylistBytes)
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
    /// 5. Measured speed against bitrate (fluency band: `smooth` > `mayBuffer` > unknown-with-speed > `willStall` > unknown-no-speed;
    ///    then quantized speed/bitrate ratio; then measured finite speed).
    /// 6. Exact resolution height (breaks ties within the same resolution tier after speed).
    /// 7. Original input order as deterministic tie-breaker.
    public nonisolated static func rank(
        _ results: [VodLineProbeResult],
        manualChoice: VodLineSelection? = nil, sourceHealth: [UUID:Int] = [:]
    ) -> [VodLineProbeResult] {
        let keyed = results.enumerated().map { (element: $0.element, key: sortKey(for: $0.element, index: $0.offset, manualChoice: manualChoice, health: sourceHealth[$0.element.selection.sourceID] ?? 50)) }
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
        manualChoice: VodLineSelection?, health: Int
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
            playable: item.playable ? 1 : 0,
            isManual: (item.playable && manualChoice == item.selection) ? 1 : 0,
            episodeCount: item.episodeCount,
            resolutionTier: item.resolutionTier,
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
    /// - refuses `https` -> `http` downgrade relative to `previousURL` (or `initialURL`);
    /// - when `initialURL` is non-loopback, refuses loopback and link-local hosts.
    public nonisolated static func isAllowedFetchURL(
        _ candidate: URL,
        initialURL: URL,
        previousURL: URL? = nil
    ) -> Bool {
        guard let parts = URLComponents(url: candidate, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else {
            return false
        }
        let referenceScheme = (previousURL ?? initialURL).scheme?.lowercased()
        if referenceScheme == "https" && scheme != "https" {
            return false
        }
        if !isLoopbackOrLinkLocalHost(initialURL.host), isLoopbackOrLinkLocalHost(host) {
            return false
        }
        return true
    }

    private nonisolated static func isLoopbackOrLinkLocalHost(_ rawHost: String?) -> Bool {
        guard let rawHost, !rawHost.isEmpty else { return false }
        var host = rawHost.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let zone = host.firstIndex(of: "%") {
            host = String(host[..<zone])
        }
        if host == "localhost" || host.hasSuffix(".localhost") {
            return true
        }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let addr = UInt32(bigEndian: ipv4.s_addr)
            let firstOctet = (addr >> 24) & 0xFF
            let secondOctet = (addr >> 16) & 0xFF
            // 127.0.0.0/8 (loopback), 0.0.0.0/8 (unspecified), 169.254.0.0/16 (link-local).
            return firstOctet == 127 || firstOctet == 0 || (firstOctet == 169 && secondOctet == 254)
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
            // ::1 (loopback) or :: (unspecified)
            let prefix15Zero = bytes[0..<15].allSatisfy { $0 == 0 }
            if prefix15Zero && (bytes[15] == 1 || bytes[15] == 0) {
                return true
            }
            // fe80::/10 (link-local)
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
                return true
            }
            // ::ffff:0:0/96 (IPv4-mapped IPv6)
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                let firstOctet = bytes[12]
                let secondOctet = bytes[13]
                return firstOctet == 127 || firstOctet == 0 || (firstOctet == 169 && secondOctet == 254)
            }
        }
        return false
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
        // Do not cache transient network failures (.timeout / .unreachable) for 30 minutes.
        guard result.playable || result.failure == .notVideo else { return }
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

    /// Probes every line across all offers of `title` concurrently (bounded concurrency, 5 s each).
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
            let probeURL: URL
            let configuredOrigin: URL
        }

        var targets: [Target] = []
        for offer in title.offers {
            for line in offer.lines {
                guard let firstEpisode = line.episodes.first else { continue }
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
                    probeURL: firstEpisode.streamURL, configuredOrigin: offer.source.baseURL
                ))
            }
        }
        guard !targets.isEmpty else { return [] }

        var byOrder: [Int: VodLineProbeResult] = [:]
        var toProbe: [Target] = []
        for target in targets {
            guard Self.isAllowedFetchURL(target.probeURL, initialURL: target.configuredOrigin) else {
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
            await withTaskGroup(of: (Int, VodLineProbeResult)?.self) { group in
                var nextIndex = 0
                let initial = min(maxConcurrency, toProbe.count)

                func enqueue(_ target: Target) {
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        guard let result = await Self.probeLine(
                            selection: target.selection,
                            episodeCount: target.episodeCount,
                            url: target.probeURL,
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
                    if let (order, result) = finished, !Task.isCancelled {
                        byOrder[order] = result
                        let srcGen = startSourceGens[result.selection.sourceID] ?? 0
                        if globalGeneration == startGlobalGen && (sourceGenerations[result.selection.sourceID] ?? 0) == srcGen {
                            storeCacheEntry(result, titleKey: title.titleKey)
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

    private static func probeLine(
        selection: VodLineSelection,
        episodeCount: Int,
        url: URL,
        timeout: TimeInterval,
        maxSampleBytes: Int,
        maxPlaylistBytes: Int,
        userAgent: String,
        configurationFactory: @Sendable (TimeInterval) -> URLSessionConfiguration,
        now: @Sendable () -> Date
    ) async -> VodLineProbeResult? {
        guard !Task.isCancelled else { return nil }
        guard isAllowedFetchURL(url, initialURL: url, previousURL: nil) else {
            return failed(selection, episodeCount: episodeCount, reason: .unreachable, at: now())
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(Int((timeout * 1000).rounded())))

        func remainingSeconds() -> TimeInterval {
            let remaining = clock.now.duration(to: deadline)
            return Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
        }

        let isExplicitM3U8 = url.pathExtension.lowercased() == "m3u8"
        let mayBePlaylist = !isExplicitM3U8 && selection.lineName.lowercased().contains("m3u8")

        var resolutionHeight: Int?
        var bandwidth: Int?
        var sampleURL = url
        var sampleParentURL = url

        if isExplicitM3U8 || mayBePlaylist {
            let rem1 = remainingSeconds()
            guard rem1 > 0.05 else {
                return failed(selection, episodeCount: episodeCount, reason: .timeout, at: now())
            }
            // For ambiguous non-`.m3u8` URLs on `*m3u8` lines, fetch once with `stopAtCap: true` so large direct
            // videos succeed in a single request while playlists (starting with `#EXTM3U`) still parse as HLS.
            guard let firstFetch = await fetchCapped(
                url: url,
                initialURL: url,
                previousURL: nil,
                maxBytes: isExplicitM3U8 ? maxPlaylistBytes : maxSampleBytes,
                timeout: rem1,
                sendRangeHeader: false,
                stopAtCap: mayBePlaylist,
                retainFullData: true,
                userAgent: userAgent,
                configurationFactory: configurationFactory
            ) else {
                return nil
            }
            switch firstFetch {
            case .failure(let reason):
                return failed(selection, episodeCount: episodeCount, reason: reason, at: now())
            case .success(let fetched):
                let base = fetched.finalURL ?? url
                let hasM3UHeader = startsWithEXTM3U(fetched.data)
                if hasM3UHeader {
                    let text = String(decoding: fetched.data, as: UTF8.self)
                    switch VodHLSParser.parse(text, baseURL: base) {
                    case .invalid:
                        return failed(selection, episodeCount: episodeCount, reason: .notVideo, at: now())
                    case .media(let firstSegment):
                        sampleURL = firstSegment
                        sampleParentURL = base
                    case .master(let variants):
                        guard let best = VodHLSParser.bestVariant(in: variants) else {
                            return failed(selection, episodeCount: episodeCount, reason: .notVideo, at: now())
                        }
                        resolutionHeight = best.resolutionHeight
                        bandwidth = best.bandwidthBitsPerSecond

                        let rem2 = remainingSeconds()
                        guard rem2 > 0.05 else {
                            return failed(selection, episodeCount: episodeCount, reason: .timeout, at: now())
                        }
                        guard let variantFetch = await fetchCapped(
                            url: best.url,
                            initialURL: url,
                            previousURL: base,
                            maxBytes: maxPlaylistBytes,
                            timeout: rem2,
                            sendRangeHeader: false,
                            stopAtCap: false,
                            retainFullData: true,
                            userAgent: userAgent,
                            configurationFactory: configurationFactory
                        ) else {
                            return nil
                        }
                        switch variantFetch {
                        case .failure(let reason):
                            return failed(selection, episodeCount: episodeCount, reason: reason, at: now())
                        case .success(let mediaPlaylist):
                            let mediaText = String(decoding: mediaPlaylist.data, as: UTF8.self)
                            let mediaBase = mediaPlaylist.finalURL ?? best.url
                            guard case .media(let firstSegment) = VodHLSParser.parse(mediaText, baseURL: mediaBase) else {
                                return failed(selection, episodeCount: episodeCount, reason: .notVideo, at: now())
                            }
                            sampleURL = firstSegment
                            sampleParentURL = mediaBase
                        }
                    }
                } else if isExplicitM3U8 {
                    return failed(selection, episodeCount: episodeCount, reason: .notVideo, at: now())
                } else {
                    // Extensionless URL on `*m3u8` line returned non-playlist bytes: reject text/HTML/JSON/XML errors,
                    // or reuse the already-sampled binary video bytes without a second request.
                    guard fetched.byteCount > 0,
                          !looksLikeNonVideoResponse(data: fetched.data, contentType: fetched.contentType) else {
                        return failed(selection, episodeCount: episodeCount, reason: .notVideo, at: now())
                    }
                    let elapsed = max(0.001, fetched.elapsedSeconds)
                    let speed = Double(fetched.byteCount) / elapsed
                    return VodLineProbeResult(
                        selection: selection,
                        playable: true,
                        episodeCount: episodeCount,
                        resolutionHeight: nil,
                        bandwidthBitsPerSecond: nil,
                        measuredBytesPerSecond: speed,
                        failure: nil,
                        probedAt: now()
                    )
                }
            }
        }

        let remSample = remainingSeconds()
        guard remSample > 0.05 else {
            return failed(selection, episodeCount: episodeCount, reason: .timeout, at: now())
        }
        guard let sampleResult = await fetchCapped(
            url: sampleURL,
            initialURL: url,
            previousURL: sampleParentURL,
            maxBytes: maxSampleBytes,
            timeout: remSample,
            sendRangeHeader: true,
            stopAtCap: true,
            retainFullData: false,
            userAgent: userAgent,
            configurationFactory: configurationFactory
        ) else {
            return nil
        }
        switch sampleResult {
        case .failure(let reason):
            return failed(selection, episodeCount: episodeCount, reason: reason, at: now())
        case .success(let sample):
            guard sample.byteCount > 0,
                  !looksLikeNonVideoResponse(data: sample.data, contentType: sample.contentType) else {
                return failed(selection, episodeCount: episodeCount, reason: .notVideo, at: now())
            }
            let elapsed = max(0.001, sample.elapsedSeconds)
            let speed = Double(sample.byteCount) / elapsed
            return VodLineProbeResult(
                selection: selection,
                playable: true,
                episodeCount: episodeCount,
                resolutionHeight: resolutionHeight,
                bandwidthBitsPerSecond: bandwidth,
                measuredBytesPerSecond: speed,
                failure: nil,
                probedAt: now()
            )
        }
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

    private static func looksLikeNonVideoResponse(data: Data, contentType: String?) -> Bool {
        let lowerType = contentType?.lowercased() ?? ""
        if lowerType.contains("text/html")
            || lowerType.contains("application/xhtml")
            || lowerType.contains("application/json")
            || lowerType.contains("text/json")
            || lowerType.contains("application/xml")
            || lowerType.contains("text/xml")
            || lowerType.contains("text/plain") {
            return true
        }
        let prefix = strippedPrefix(data, maxCount: 64).lowercased()
        return prefix.hasPrefix("<!doctype")
            || prefix.hasPrefix("<html")
            || prefix.hasPrefix("<head")
            || prefix.hasPrefix("<body")
            || prefix.hasPrefix("<script")
            || prefix.hasPrefix("<?xml")
            || prefix.hasPrefix("<rss")
            || prefix.hasPrefix("<xml")
            || prefix.hasPrefix("<error")
            || prefix.hasPrefix("{")
            || prefix.hasPrefix("[")
    }

    private struct SampleFetch: Sendable {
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
        maxBytes: Int,
        timeout: TimeInterval,
        sendRangeHeader: Bool,
        stopAtCap: Bool,
        retainFullData: Bool,
        userAgent: String,
        configurationFactory: @Sendable (TimeInterval) -> URLSessionConfiguration
    ) async -> Result<SampleFetch, VodProbeFailure>? {
        guard isAllowedFetchURL(url, initialURL: initialURL, previousURL: previousURL) else {
            return .failure(.unreachable)
        }
        let clamped = timeout.isFinite ? min(600, max(0.1, timeout)) : defaultPerLineTimeout
        let baseConfig = configurationFactory(clamped)
        let config = BoundedHTTPTransfer.hardenedConfiguration(baseConfig, timeout: clamped)
        config.timeoutIntervalForResource = config.timeoutIntervalForRequest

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
            currentURL: url,
            maxBytes: maxBytes,
            stopAtCap: stopAtCap,
            retainFullData: retainFullData,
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
        private let maxBytes: Int
        private let stopAtCap: Bool
        private let retainFullData: Bool
        private let userAgent: String
        private let rangeHeader: String?
        private let lock = NSLock()
        private var currentURL: URL
        private var continuation: CheckedContinuation<Result<SampleFetch, VodProbeFailure>?, Never>?
        private var session: URLSession?
        private var response: HTTPURLResponse?
        private var data = Data()
        private var byteCount = 0
        private var redirects = 0
        private var startInstant: ContinuousClock.Instant?
        private var cancelled = false

        init(configuration: URLSessionConfiguration,
             initialURL: URL,
             currentURL: URL,
             maxBytes: Int,
             stopAtCap: Bool,
             retainFullData: Bool,
             userAgent: String,
             rangeHeader: String?) {
            self.configuration = configuration
            self.initialURL = initialURL
            self.currentURL = currentURL
            self.maxBytes = maxBytes
            self.stopAtCap = stopAtCap
            self.retainFullData = retainFullData
            self.userAgent = userAgent
            self.rangeHeader = rangeHeader
        }

        func run(_ request: URLRequest) async -> Result<SampleFetch, VodProbeFailure>? {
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

        private func finish(_ result: Result<SampleFetch, VodProbeFailure>?) {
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
                  VodProbe.isAllowedFetchURL(nextURL, initialURL: initialURL, previousURL: prev) else {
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
            guard (200...299).contains(http.statusCode) else {
                completionHandler(.cancel)
                finish(.failure(http.statusCode == 404 || http.statusCode == 403 ? .notVideo : .unreachable))
                return
            }
            if !stopAtCap, response.expectedContentLength > Int64(maxBytes) {
                completionHandler(.cancel)
                finish(.failure(.notVideo))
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
            let remaining = maxBytes - byteCount
            let keepLimit = retainFullData ? maxBytes : 4096
            if chunk.count >= remaining {
                if stopAtCap {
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
                        data: capturedData,
                        byteCount: totalBytes,
                        elapsedSeconds: elapsed,
                        contentType: http?.value(forHTTPHeaderField: "Content-Type"),
                        finalURL: http?.url
                    )))
                    return
                } else if chunk.count > remaining {
                    lock.unlock()
                    finish(.failure(.notVideo))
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
                } else if code == .timedOut, stopAtCap, let http, totalBytes > 0 {
                    finish(.success(SampleFetch(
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
