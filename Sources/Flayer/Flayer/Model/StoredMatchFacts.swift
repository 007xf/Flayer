import Foundation

/// The question for the stored still of one film or series: its own key and those folded into it. A collection asks with its own, not with a part's.
struct StoredStillQuery: Hashable, Sendable {
    let key: String
    let memberKeys: [String]
    let isSeries: Bool
}

/// What a title of the library was matched to online.
struct StoredTitleMatch: Equatable, Sendable {
    let id: String
    let media: TMDBMediaType
}

/// As much of a stored poster as decides which match, and so which still, a title has: nil where it was not matched by it (a drawn poster, a file
/// beside the film, a remembered miss, a row that waits to be matched again).
struct StoredMatchDecision: Equatable, Sendable {
    let provider: String
    let isUserDecision: Bool

    init?(_ record: ArtworkRecord?) {
        guard let record, !record.isPendingRescope else { return nil }
        self.init(PosterLookupFacts(source: record.source, provider: record.provider, userLocked: record.userLocked))
    }

    init?(_ facts: PosterLookupFacts?) {
        guard let facts, facts.source == .online || facts.isUserDecision else { return nil }
        provider = facts.provider
        isUserDecision = facts.isUserDecision
    }
}

/// The stills of some titles that are on this disk, and what the answer rests on, by the key of the question.
struct StoredStills: Sendable {
    var files: [String: URL] = [:]
    var decisions: [String: StoredMatchDecision] = [:]
}

extension Task where Failure == Never {
    /// A read off the main actor that is given up together with whoever waits for it: it looks at `Task.isCancelled` in its loops.
    static func reading(priority: TaskPriority, _ read: @escaping @Sendable () -> Success) async -> Success {
        let task = Task<Success, Never>.detached(priority: priority) { read() }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}

/// The three reads the match of a title rests on, for many titles at once.
protocol StoredMatchReading {
    func records(forKeys keys: [String]) -> [String: ArtworkRecord]
    func onlineMatches(forKeys keys: [String]) -> [OnlineMatchCacheRecord]
    func unitDecisions(forAnchorKeys keys: [String]) -> [SeriesUnitDecision]
}

extension ArtworkStore: StoredMatchReading {}

/// What the library has stored about the online matches of some titles, and the one rule that reads a title's match and still out of it. The title page
/// asks for one title and reads no more than the rule comes to; a page of tiles has everything read before.
struct StoredMatchFacts {
    let records: [String: ArtworkRecord]
    /// By the key and the kind (`series`, `film`) it was stored under.
    let onlineMatch: (String, String) -> OnlineMatchCacheRecord?
    /// By the key of the series and the season.
    let unitDecision: (String, Int) -> SeriesUnitDecision?

    private struct Place: Hashable { let key: String, kind: String }
    private struct Unit: Hashable { let anchor: String, season: Int }

    /// One title: every further read is made when the rule asks for it.
    init(store: ArtworkStore, keys: [String]) {
        records = keys.isEmpty ? [:] : store.records(forKeys: keys)
        onlineMatch = { store.onlineMatch(forKey: $0, kind: $1) }
        unitDecision = { store.unitDecision(anchorKey: $0, season: $1) }
    }

    /// Many titles: three reads for all of them.
    init(for queries: [StoredStillQuery], from store: some StoredMatchReading) {
        let keys = Array(Set(queries.flatMap { [$0.key] + $0.memberKeys }))
        let anchors = Array(Set(queries.compactMap { SeriesUnitScope.parse($0.key)?.anchorKey }))
        let matches = Dictionary(store.onlineMatches(forKeys: keys).map { (Place(key: $0.titleKey, kind: $0.kind), $0) }, uniquingKeysWith: { first, _ in first })
        let decisions = Dictionary((anchors.isEmpty ? [] : store.unitDecisions(forAnchorKeys: anchors)).map { (Unit(anchor: $0.anchorKey, season: $0.season), $0) },
                                   uniquingKeysWith: { first, _ in first })
        records = store.records(forKeys: keys)
        onlineMatch = { matches[Place(key: $0, kind: $1)] }
        unitDecision = { decisions[Unit(anchor: $0, season: $1)] }
    }

    /// The match of a title, and the path of its still where that was stored with the match. `partID`: the part a collection page has chosen.
    func still(key: String, members: [String], media: TMDBMediaType, partID: String?) -> (match: StoredTitleMatch, backdrop: TMDBDetailImage?)? {
        // The collection page opens exactly its chosen part's TMDB movie ID, not a stale artwork match.
        let selected: StoredTitleMatch?
        if let partID {
            selected = TMDBClient.validDetailProviderID(partID) ? StoredTitleMatch(id: partID, media: .movie) : nil
        } else {
            selected = match(key: key, memberKeys: members, fallback: media)
        }
        guard let selected else { return nil }
        // `match` may take the media type from the facts of a row stored under the other kind, so both are read. A row
        // counts only when its own media type is the resolved one: the same number of the other kind is another work.
        let kinds: [TMDBMediaType] = selected.media == .tv ? [.tv, .movie] : [.movie, .tv]
        for kind in kinds {
            for k in [key] + members {
                if let record = onlineMatch(k, Self.kind(kind)),
                   !record.isMiss, record.provider == ArtworkService.tmdb.rawValue, record.providerID == selected.id,
                   (record.contentFacts?.media ?? kind) == selected.media,
                   let path = record.backdropPath, let image = TMDBDetailImage(kind: .backdrop, path: path) {
                    return (selected, image)
                }
            }
        }
        return (selected, nil)
    }

    func match(key: String, memberKeys: [String], fallback: TMDBMediaType) -> StoredTitleMatch? {
        func matched(_ record: ArtworkRecord) -> StoredTitleMatch? {
            guard !record.isPendingRescope,
                  record.source == .online, record.provider == ArtworkService.tmdb.rawValue,
                  TMDBClient.validDetailProviderID(record.providerID) else { return nil }
            return StoredTitleMatch(id: record.providerID, media: record.contentFacts?.media ?? fallback)
        }
        func unitDecisionMatch(for unitKey: String) -> StoredTitleMatch? {
            guard let scope = SeriesUnitScope.parse(unitKey),
                  let decision = unitDecision(scope.anchorKey, scope.season),
                  decision.isSplit,
                  decision.provider == ArtworkService.tmdb.rawValue,
                  let providerID = decision.providerID,
                  TMDBClient.validDetailProviderID(providerID) else { return nil }
            return StoredTitleMatch(id: providerID, media: decision.media ?? .tv)
        }
        if let canonical = records[key], !canonical.isPendingRescope, canonical.source == .online || canonical.userLocked {
            if let onlineMatch = matched(canonical) {
                return onlineMatch
            }
            // N16: a split unit `K#sN` whose artwork row is a `.user` image still has its online entry in `series_unit_decision`.
            if SeriesUnitScope.parse(key) != nil {
                return unitDecisionMatch(for: key)
            }
            return nil
        }
        let aliasMatches = memberKeys.compactMap { records[$0].flatMap(matched) }
        if let first = aliasMatches.first, aliasMatches.allSatisfy({ $0 == first }) {
            return first
        }
        // D5.2: also consult shared `online_match_cache` (e.g. matched earlier in Drive Browser).
        for candidateKey in [key] + memberKeys {
            if let cached = onlineMatch(candidateKey, Self.kind(fallback)),
               !cached.isMiss, cached.provider == ArtworkService.tmdb.rawValue,
               TMDBClient.validDetailProviderID(cached.providerID) {
                return StoredTitleMatch(id: cached.providerID, media: cached.contentFacts?.media ?? fallback)
            }
        }
        // 070 decision 1 (U4): a split unit key `K#sN` may have a `series_unit_decision` row before its
        // poster/artwork row or online match cache exists. Fall back to the split decision's TMDB match.
        return unitDecisionMatch(for: key)
    }

    private static func kind(_ media: TMDBMediaType) -> String { media == .tv ? "series" : "film" }
}
