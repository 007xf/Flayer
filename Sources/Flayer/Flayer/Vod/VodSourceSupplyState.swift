import Foundation

extension VodCMSPage {
    static func hiddenCategoryIDs(_ categories: [VodSourceCategory], known: Set<Int> = []) -> Set<Int> {
        var hidden = known, children: [Int:[Int]] = [:]
        for c in categories {
            if VodContentClassification.adultLabel(c.name) { hidden.insert(c.id) }
            if let p = c.parentID, p > 0 { children[p, default: []].append(c.id) }
        }
        var queue = Array(hidden), i = 0
        while i < queue.count {
            for id in children[queue[i]] ?? [] where hidden.insert(id).inserted { queue.append(id) }
            i += 1
        }
        return hidden
    }
    mutating func applyFilter(hideAdult: Bool, filter: VodBrowseFilter = .init(), knownHidden: Set<Int> = []) {
        let hidden = hideAdult ? Self.hiddenCategoryIDs(categories, known:knownHidden) : []
        if !hidden.isEmpty { categories.removeAll { hidden.contains($0.id) } }
        let genre = VodContentClassification.tags(filter.genre).first
        items.removeAll { item in
            if hideAdult && (VodContentClassification.adultLabel(item.typeName) ||
                              VodContentClassification.adultLabel(item.genres) || item.typeID.map(hidden.contains) == true) { return true }
            if let id = filter.categoryID, item.typeID != id { return true }
            if let year = filter.year, item.year != year { return true }
            if let genre, !(VodContentClassification.tags(item.genres) + VodContentClassification.tags(item.typeName)).contains(genre) { return true }
            return false
        }
    }
}
public enum VodHealthCause: String, Codable, Sendable {
    case timeout, unreachable, refused, tooLarge, httpError, unsupported, malformed
    init(_ e: VodClientError) {
        switch e {
        case .timeout: self = .timeout
        case .unreachable: self = .unreachable
        case .redirectRefused: self = .refused
        case .tooLarge: self = .tooLarge
        case .httpStatus: self = .httpError
        case .unsupportedXML, .unsupportedEndpoint: self = .unsupported
        case .invalidJSON: self = .malformed
        }
    }
}
enum VodPlaybackFault: String, Codable, Sendable { case openFailure, stall }

struct VodPlaybackHealth: Equatable, Codable, Sendable {
    let cause: VodPlaybackFault
    let count: Int
}

public struct VodSourceHealth: Equatable, Codable, Sendable {
    public private(set) var successes = 0, failures = 0, consecutiveFailures = 0
    public private(set) var lastFailure: VodHealthCause?
    public private(set) var lastSuccessAt: Date?
    public private(set) var lastFailureAt: Date?
    public private(set) var cooldownLevel = 0
    public private(set) var retryAt: Date?
    /// Separate from the catalogue API counters and cooldown; absent in legacy preferences.
    private(set) var playback: VodPlaybackHealth?
    public init() {}
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func count(_ key: CodingKeys, limit: Int = 1_000_000_001) -> Int { min(limit,max(0,(try? c.decode(Int.self,forKey:key)) ?? 0)) }
        successes = count(.successes); failures = count(.failures); consecutiveFailures = count(.consecutiveFailures)
        lastFailure = try? c.decode(VodHealthCause.self,forKey:.lastFailure)
        lastSuccessAt = try? c.decode(Date.self, forKey: .lastSuccessAt)
        lastFailureAt = try? c.decode(Date.self, forKey: .lastFailureAt)
        cooldownLevel = count(.cooldownLevel,limit:3)
        if cooldownLevel > 0 { retryAt = try? c.decode(Date.self,forKey:.retryAt) }
        if let value = try? c.decode(VodPlaybackHealth.self, forKey: .playback), value.count > 0 {
            playback = .init(cause: value.cause, count: min(value.count, 1_000_000))
        }
    }
    public var successRate: Double? {
        let n = Double(successes) + Double(failures)
        return n > 0 ? Double(successes)/n : nil
    }
    /// Unknown sources start neutral; shrink small samples toward neutral.
    var rankPercent: Int { Int((100 * (Double(successes)+2)/(Double(successes)+Double(failures)+4)).rounded()) }
    mutating func recordPlayback(_ cause: VodPlaybackFault?) {
        if let cause { playback = .init(cause: cause, count: min((playback?.count ?? 0) + 1, 1_000_000)) }
        else { playback = nil }
    }

    mutating func record(_ error: VodHealthCause?, at now: Date) {
        // A late result from an older request must never shorten or escalate a live cooldown.
        guard retryAt.map({ $0 <= now }) ?? true else { return }
        func inc(_ n: Int) -> Int { min(max(n,0), 1_000_000_000) + 1 }
        if let error {
            lastFailureAt = now
            failures = inc(failures); consecutiveFailures = inc(consecutiveFailures); lastFailure = error
            if consecutiveFailures >= 3 {
                cooldownLevel = min(3,cooldownLevel+1)
                let delay: TimeInterval = [1800,86400,604800][cooldownLevel-1]
                retryAt = now.addingTimeInterval(delay)
            }
        } else {
            lastSuccessAt = now
            successes = inc(successes); restore()
        }
    }
    mutating func restore() { consecutiveFailures = 0; cooldownLevel = 0; retryAt = nil }
}

public struct VodSourceFeed: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let url: URL
    public internal(set) var intervalDays: Int
    public internal(set) var nextCheck: Date
    public internal(set) var lastSuccess: Date?
    public internal(set) var lastFailure: VodHealthCause?
    var members: [UUID] = []
    mutating func setMembers(_ ids: [UUID]) { members = ids }
}
public struct VodSupplyOptions: Equatable, Codable, Sendable {
    public var importEnabled = false, subscriptionsEnabled = false, healthEnabled = false
    public var variantSearch = false, hideAdult = true, browsingEnabled = false, explanationsEnabled = false
    public var streamSearchResults = false
    /// When true (追番模式), home charts show Bangumi anime shelves only; when false, movies, TV dramas, variety, and anime are all shown.
    public var animeOnlyCharts = false
    public var maxPages = 8
    public var minimumHeight = 0, minimumBitrate = 0
    public init() {}
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func flag(_ k: CodingKeys, _ fallback: Bool) -> Bool { (try? c.decode(Bool.self,forKey:k)) ?? fallback }
        importEnabled = flag(.importEnabled,false); subscriptionsEnabled = flag(.subscriptionsEnabled,false)
        healthEnabled = flag(.healthEnabled,false); variantSearch = flag(.variantSearch,false)
        hideAdult = flag(.hideAdult,true); browsingEnabled = flag(.browsingEnabled,false)
        explanationsEnabled = flag(.explanationsEnabled,false); streamSearchResults = flag(.streamSearchResults,false)
        animeOnlyCharts = flag(.animeOnlyCharts,false)
        maxPages = min(20,max(1,(try? c.decode(Int.self,forKey:.maxPages)) ?? 8))
        minimumHeight = min(16_384,max(0,(try? c.decode(Int.self,forKey:.minimumHeight)) ?? 0))
        minimumBitrate = min(1_000_000_000,max(0,(try? c.decode(Int.self,forKey:.minimumBitrate)) ?? 0))
    }
    var valid: Bool { (1...20).contains(maxPages) && (0...16_384).contains(minimumHeight) && (0...1_000_000_000).contains(minimumBitrate) }
}
struct VodSupplyState: Codable, Equatable {
    var options = VodSupplyOptions()
    var feeds: [VodSourceFeed] = []
    var feedOwned: Set<UUID> = [] // only entries we created for a feed may be removed on refresh
    var health: [UUID:VodSourceHealth] = [:]
}
public enum VodLineReason: String, Sendable {
    case followQualityUpgrade
    case chosen, lowerRank, sourcePlaybackFault, manuallyPreferred, timeout, notVideo, unreachable, missingEpisode, lowResolution, lowBitrate, qualityUnknown, cooldown, disabled, unprobed, noLines
}
public struct VodLineDecision: Equatable, Sendable {
    public let sourceID: UUID
    public let line: VodLineSelection?
    public let eligible: Bool
    public let reason: VodLineReason
    /// 1 is best. The order and score components are the same ones used for actual selection.
    public let rank: Int?
    /// Normalised ordinal among eligible lines (0 for excluded). Metric components are also exposed.
    public let rankScorePercent: Double
    public let healthPercent: Int
    public let resolutionHeight, bitrate: Int?
    public let episodeCount: Int
    public let fluencyBand: Int?
    /// Declared AES-128 HLS candidate awaiting player verification (not a confirmed probe pass).
    public let requiresPlaybackVerification: Bool

    public init(sourceID: UUID, line: VodLineSelection?, eligible: Bool, reason: VodLineReason,
                rank: Int?, rankScorePercent: Double, healthPercent: Int,
                resolutionHeight: Int?, bitrate: Int?, episodeCount: Int, fluencyBand: Int?,
                requiresPlaybackVerification: Bool = false) {
        self.sourceID = sourceID
        self.line = line
        self.eligible = eligible
        self.reason = reason
        self.rank = rank
        self.rankScorePercent = rankScorePercent
        self.healthPercent = healthPercent
        self.resolutionHeight = resolutionHeight
        self.bitrate = bitrate
        self.episodeCount = episodeCount
        self.fluencyBand = fluencyBand
        self.requiresPlaybackVerification = requiresPlaybackVerification
    }
}
