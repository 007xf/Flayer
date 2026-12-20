import Foundation

/// A sub-unit of a series addressed as (anchor key K, folder season N); its effective key is `K#sN` (decision 1).
///
/// Nothing rewrites a file's stored `series_key` or `season`: every reader derives the unit at read time from the
/// anchor key and the season, so played, unplayed, drive, later-added and history-off files resolve the same way.
/// The suffix form keeps the anchor's `|YYYY` intact (`晴空物语|2009#s2`), so `K` is always recoverable.
public struct SeriesUnitScope: Hashable, Sendable {
    /// Marker between the anchor key and the season number.
    public static let separator = "#s"

    public let anchorKey: String
    public let season: Int

    /// Nil for an empty anchor, a season below 1, a `network-` key or an anchor that is itself a unit key.
    public init?(anchorKey: String, season: Int) {
        guard !anchorKey.isEmpty, season >= 1,
              !anchorKey.hasPrefix(Self.networkPrefix),
              Self.parse(anchorKey) == nil else { return nil }
        self.anchorKey = anchorKey
        self.season = season
    }

    /// For values that were validated when they were stored.
    init(uncheckedAnchorKey anchorKey: String, season: Int) {
        self.anchorKey = anchorKey
        self.season = season
    }

    /// `K#sN`.
    public var unitKey: String { Self.unitKey(anchorKey: anchorKey, season: season) }

    public static func unitKey(anchorKey: String, season: Int) -> String {
        anchorKey + separator + String(season)
    }

    /// The scope of a `K#sN` key; nil for any other key (including `K#film`, `network-…` and plain keys).
    public static func parse(_ key: String) -> SeriesUnitScope? {
        guard let range = key.range(of: separator, options: .backwards) else { return nil }
        let digits = key[range.upperBound...]
        guard !digits.isEmpty, digits.count <= 4, digits.first != "0",
              digits.allSatisfy({ $0.isASCII && $0.isNumber }), let season = Int(digits) else { return nil }
        return SeriesUnitScope(anchorKey: String(key[..<range.lowerBound]), season: season)
    }

    /// `K` for `K#sN`; the key itself otherwise.
    public static func anchorKey(of key: String) -> String {
        parse(key)?.anchorKey ?? key
    }

    public static func isUnitKey(_ key: String) -> Bool {
        parse(key) != nil
    }

    /// The `|YYYY` year of a key (of the anchor for a unit key; a `#film` suffix is ignored), or nil when undated.
    public static func year(ofKey key: String) -> Int? {
        var work = anchorKey(of: key)
        if work.hasSuffix(filmSuffix) { work = String(work.dropLast(filmSuffix.count)) }
        guard let bar = work.lastIndex(of: "|") else { return nil }
        let digits = work[work.index(after: bar)...]
        guard digits.count == 4, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits)
    }

    private static let networkPrefix = "network-"
    private static let filmSuffix = "#film"
}

/// What `series_unit_decision.decision` says about a unit.
public enum SeriesUnitDecisionKind: String, Equatable, Sendable, Codable {
    /// The unit is a work of its own (the stand-alone entry is carried by the row).
    case split
    /// The unit stays season N of its anchor (only ever written by the user).
    case merge
}

/// One row of the additive `series_unit_decision` table (decision 1). Written once; never re-asked while it exists.
public struct SeriesUnitDecision: Equatable, Sendable {
    public var anchorKey: String
    public var season: Int
    public var decision: SeriesUnitDecisionKind
    /// The stand-alone entry when `split`.
    public var provider: String?
    public var providerID: String?
    public var media: TMDBMediaType?
    public var matchedTitle: String?
    public var matchedYear: Int?
    /// Made by the user (`匹配本季…`, restore deletes it); automatic work never changes a locked row.
    public var userLocked: Bool
    public var decidedAt: Date

    public init(anchorKey: String, season: Int, decision: SeriesUnitDecisionKind,
                provider: String? = nil, providerID: String? = nil, media: TMDBMediaType? = nil,
                matchedTitle: String? = nil, matchedYear: Int? = nil,
                userLocked: Bool = false, decidedAt: Date = Date()) {
        self.anchorKey = anchorKey
        self.season = season
        self.decision = decision
        self.provider = provider
        self.providerID = providerID
        self.media = media
        self.matchedTitle = matchedTitle
        self.matchedYear = matchedYear
        self.userLocked = userLocked
        self.decidedAt = decidedAt
    }

    public var scope: SeriesUnitScope { SeriesUnitScope(uncheckedAnchorKey: anchorKey, season: season) }
    /// `K#sN`.
    public var unitKey: String { SeriesUnitScope.unitKey(anchorKey: anchorKey, season: season) }
    public var isSplit: Bool { decision == .split }
    public var isMerge: Bool { decision == .merge }
}
