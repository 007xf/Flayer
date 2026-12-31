import CryptoKit
import Foundation

/// One source's offering of a VOD title.
public struct VodOffer: Equatable, Hashable, Sendable, Identifiable {
    public var id: String { "\(source.id.uuidString):\(vodID)" }
    public var source: VodSource
    public var vodID: String
    public var title: String
    public var posterURL: URL?
    public var year: Int?
    public var remarks: String?
    public var overview: String?
    public var typeName: String?
    public var area: String?
    public var language: String?
    public var actors: String?
    public var director: String?
    /// Directly playable lines parsed from `vod_play_from` / `vod_play_url`.
    public var lines: [VodPlayLine]
    /// True once this offer has received its play list (either from search or from `ac=detail`).
    public var detailLoaded: Bool
    /// Explicitly tracks the query used, not whether a title contains traditional characters.
    public internal(set) var isVariantMatch = false

    public init(source: VodSource, vodID: String, title: String, posterURL: URL? = nil,
                year: Int? = nil, remarks: String? = nil, overview: String? = nil,
                typeName: String? = nil, area: String? = nil, language: String? = nil,
                actors: String? = nil, director: String? = nil,
                lines: [VodPlayLine] = [], detailLoaded: Bool = false) {
        self.source = source
        self.vodID = vodID
        self.title = title
        self.posterURL = posterURL
        self.year = year
        self.remarks = remarks
        self.overview = overview
        self.typeName = typeName
        self.area = area
        self.language = language
        self.actors = actors
        self.director = director
        self.lines = lines
        self.detailLoaded = detailLoaded
    }

    public init(source: VodSource, item: VodCMSItem) {
        let lines = item.parsedLines
        self.init(
            source: source,
            vodID: item.vodID,
            title: item.name,
            posterURL: item.posterURL.flatMap { VodProbe.isAllowedFetchURL($0, initialURL: source.baseURL, initialIsConfiguredSource: true) ? $0 : nil },
            year: item.year,
            remarks: item.remarks,
            overview: item.overview,
            typeName: item.typeName,
            area: item.area,
            language: item.language,
            actors: item.actors,
            director: item.director,
            lines: lines,
            detailLoaded: !lines.isEmpty
        )
    }
}

/// Merged VOD title card presented in search results and detail view.
public struct VodTitle: Equatable, Hashable, Sendable, Identifiable {
    /// Card identity (merge key; undated items stay distinct per source + vodID).
    public var id: String
    /// Short deterministic hash of normalized title (+ season) + year for stable `flayer-vod://` URLs.
    public var titleKey: String
    public var title: String
    public var year: Int?
    public var season: Int?
    public var posterURL: URL?
    public var overview: String?
    public var remarks: String?
    /// Offers ordered by configured source order (`FlayerPreferences.vodSources`).
    public var offers: [VodOffer]

    public init(id: String, titleKey: String, title: String, year: Int? = nil, season: Int? = nil,
                posterURL: URL? = nil, overview: String? = nil, remarks: String? = nil,
                offers: [VodOffer]) {
        self.id = id
        self.titleKey = titleKey
        self.title = title
        self.year = year
        self.season = season
        self.posterURL = posterURL
        self.overview = overview
        self.remarks = remarks
        self.offers = offers
    }

    public var hasVariantMatches: Bool { offers.contains(where: \.isVariantMatch) }

    /// Number of distinct sources offering this title.
    public var sourceCount: Int { Set(offers.map(\.source.id)).count }
    /// True when at least one offer still needs lazy `ac=detail` loading.
    public var needsDetailLoad: Bool { offers.contains { !$0.detailLoaded } }
    /// Highest episode count available on any line across all offers.
    public var maxEpisodeCount: Int { offers.flatMap(\.lines).map(\.episodes.count).max() ?? 0 }
    /// A loaded, unseasoned title whose lines each contain exactly one episode is treated as a film.
    public var isFilm: Bool { season == nil && !needsDetailLoad && maxEpisodeCount == 1 }
}

/// Non-fatal failure reported for one source during search or detail loading.
public struct VodSourceFailure: Equatable, Hashable, Sendable, Identifiable {
    public var id: UUID { source.id }
    public var source: VodSource
    public var error: VodClientError
    /// Prefer this diagnostic over the legacy transport fallback when present.
    public internal(set) var policyError: VodNetworkPolicyError?

    public init(source: VodSource, error: VodClientError) {
        self.source = source
        self.error = error
    }
}

/// Aggregate result of a concurrent multi-source search.
public struct VodSearchResult: Equatable, Sendable {
    public var query: String
    public var page: Int
    public var titles: [VodTitle]
    public var failures: [VodSourceFailure]
    public var queriedSourceCount: Int
    /// Sources that replied, including empty pages and failures. Pending sources are not failures.
    public internal(set) var answeredSourceCount: Int
    public var hasVariantMatches: Bool { titles.contains(where: \.hasVariantMatches) }
    public var hasMore: Bool

    public init(query: String, page: Int, titles: [VodTitle], failures: [VodSourceFailure],
                queriedSourceCount: Int, hasMore: Bool) {
        self.query = query
        self.page = page
        self.titles = titles
        self.failures = failures
        self.queriedSourceCount = queriedSourceCount
        self.answeredSourceCount = queriedSourceCount
        self.hasMore = hasMore
    }
}

/// Normalized title + optional season token extracted for cross-source merging and stable `titleKey` hashing.
public struct VodNormalizedTitle: Equatable, Hashable, Sendable {
    public var normalizedTitle: String
    public var season: Int?

    public init(normalizedTitle: String, season: Int? = nil) {
        self.normalizedTitle = normalizedTitle
        self.season = season
    }

    private static let traditionalToSimplified = StringTransform("Hant-Hans")
    private static let trailingParenYearRegex = try! NSRegularExpression(
        pattern: #"\s*[\(（\[【]\s*(?:19|20)\d{2}\s*[\)）\]】]\s*$"#  // l10n-ignore: year delimiter pattern
    )
    private static let chineseSeasonRegex = try! NSRegularExpression(
        pattern: #"第\s*([0-9]{1,2}|[零〇一二两三四五六七八九十]{1,3})\s*(?:季|期(?=$|[\s._:\-–—/\)\]）】]))"#  // l10n-ignore: season pattern
    )
    private static let englishSeasonWordRegex = try! NSRegularExpression(
        pattern: #"(?:^|[\s._:\-–—\(\[（【]|(?<=[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]))(?:season|series)[\s._\-]*0*([0-9]{1,2})(?=$|[\s._:\-–—/\)\]）】])"#,  // l10n-ignore: season pattern
        options: [.caseInsensitive]
    )
    private static let shortSeasonRegex = try! NSRegularExpression(
        pattern: #"(?:^|[\s._:\-–—\(\[（【]|(?<=[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]))s0*([0-9]{1,2})(?=$|[\s._:\-–—/\)\]）】])"#,  // l10n-ignore: season pattern
        options: [.caseInsensitive]
    )

    public static func parse(_ rawTitle: String) -> VodNormalizedTitle {
        var work = rawTitle.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "\u{3000}", with: " ")  // l10n-ignore: ideographic space normalization
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip trailing parenthesized year like "(2024)" when a title precedes it.
        if let match = trailingParenYearRegex.firstMatch(in: work, range: NSRange(work.startIndex..., in: work)),
           let range = Range(match.range, in: work),
           range.lowerBound > work.startIndex {
            let prefix = String(work[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty { work = prefix }
        }

        // Convert Traditional -> Simplified before matching Chinese season markers.
        if work.unicodeScalars.contains(where: isIdeograph) {
            work = work.applyingTransform(traditionalToSimplified, reverse: false) ?? work
        }

        var season: Int?
        if let (found, stripped) = extractChineseSeason(from: work) {
            season = found
            work = stripped
        } else if let (found, stripped) = extractRegexSeason(englishSeasonWordRegex, from: work) {
            season = found
            work = stripped
        } else if let (found, stripped) = extractRegexSeason(shortSeasonRegex, from: work) {
            season = found
            work = stripped
        }

        let normalized = foldToKey(work)
        return VodNormalizedTitle(normalizedTitle: normalized, season: season)
    }

    /// Short deterministic hex hash (12 chars) of normalized title + season + year (plus optional disambiguator for undated unmerged cards).
    public static func titleKey(title: String, year: Int?, disambiguator: String? = nil) -> String {
        let parsed = parse(title)
        let base = parsed.normalizedTitle.isEmpty ? title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : parsed.normalizedTitle
        let seasonPart = parsed.season.map(String.init) ?? ""
        let yearPart = year.flatMap { (1900...2100).contains($0) ? String($0) : nil } ?? ""
        let payload: String
        if let disambiguator, !disambiguator.isEmpty, yearPart.isEmpty {
            payload = "\(base)|\(seasonPart)||\(disambiguator)"
        } else {
            payload = "\(base)|\(seasonPart)|\(yearPart)"
        }
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private static func extractChineseSeason(from text: String) -> (Int, String)? {
        let nsRange = NSRange(text.startIndex..., in: text)
        guard let match = chineseSeasonRegex.firstMatch(in: text, range: nsRange),
              let fullRange = Range(match.range, in: text),
              let numRange = Range(match.range(at: 1), in: text),
              let number = parseChineseOrArabicNumber(String(text[numRange])),
              (1...99).contains(number) else {
            return nil
        }
        var stripped = text
        stripped.replaceSubrange(fullRange, with: " ")
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !foldToKey(trimmed).isEmpty else { return nil }
        return (number, trimmed)
    }

    private static func extractRegexSeason(_ regex: NSRegularExpression, from text: String) -> (Int, String)? {
        let nsRange = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: nsRange),
              let fullRange = Range(match.range, in: text),
              let numRange = Range(match.range(at: 1), in: text),
              let number = Int(text[numRange]),
              (1...99).contains(number) else {
            return nil
        }
        var stripped = text
        stripped.replaceSubrange(fullRange, with: " ")
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !foldToKey(trimmed).isEmpty else { return nil }
        return (number, trimmed)
    }

    private static func parseChineseOrArabicNumber(_ text: String) -> Int? {
        if let arabic = Int(text) { return arabic }
        let digits: [Character: Int] = [
            "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,  // l10n-ignore: numeral lookup
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,  // l10n-ignore: numeral lookup
        ]
        var total = 0
        var current = 0
        var sawAny = false
        for ch in text {
            if ch == "十" {  // l10n-ignore: numeral lookup
                sawAny = true
                total += (current == 0 ? 1 : current) * 10
                current = 0
            } else if let d = digits[ch] {
                sawAny = true
                current = current * 10 + d
            } else {
                return nil
            }
        }
        guard sawAny else { return nil }
        return total + current
    }

    private static func foldToKey(_ text: String) -> String {
        let lower = text.lowercased()
        var kept = String.UnicodeScalarView()
        var lastWasLatin = false
        for scalar in lower.decomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar.properties.generalCategory == .nonspacingMark, lastWasLatin { continue }
            kept.append(scalar)
            lastWasLatin = scalar.value < 0x0250
        }
        let canonical = String(kept).precomposedStringWithCanonicalMapping
        var out = ""
        out.reserveCapacity(canonical.count)
        for ch in canonical where ch.isLetter || ch.isNumber {
            out.append(ch)
        }
        return out
    }

    private static func isIdeograph(_ scalar: Unicode.Scalar) -> Bool {
        (0x3400...0x4DBF).contains(scalar.value)
            || (0x4E00...0x9FFF).contains(scalar.value)
            || (0xF900...0xFAFF).contains(scalar.value)
            || (0x20000...0x2FA1F).contains(scalar.value)
    }
}

/// Concurrent MacCMS v10 catalog search, cross-source merging, and lazy detail loading.
public struct VodCatalog: Sendable {
    public static let defaultMaxConcurrency = 6
    var hiddenCategoriesBySource: [UUID:(URL,Set<Int>)] = [:]
    /// Pages/retries only need counts; don't rebuild the entire catalog for each reply.
    var batchReplies: (@Sendable (_ answered: Int, _ total: Int) async -> Void)?
    private func knownHidden(for source: VodSource) -> Set<Int> {
        guard let (origin,ids) = hiddenCategoriesBySource[source.id], origin == source.apiEndpointURL else { return [] }
        return ids
    }


    private let client: VodCMSClient
    private let maxConcurrency: Int
    private let perSourceTimeout: TimeInterval

    public init(client: VodCMSClient = VodCMSClient(),
                maxConcurrency: Int = VodCatalog.defaultMaxConcurrency,
                perSourceTimeout: TimeInterval = VodCMSClient.defaultTimeout) {
        self.client = client
        self.maxConcurrency = max(1, maxConcurrency)
        self.perSourceTimeout = perSourceTimeout.isFinite ? min(600, max(0.1, perSourceTimeout)) : VodCMSClient.defaultTimeout
    }

    /// Searches enabled sources concurrently with bounded concurrency and per-source timeouts.
    /// Individual source failures are reported in `result.failures` and never abort the search.
    ///
    /// `progress` (optional) receives an interim result after every source that answers except the last one,
    /// so a view can show what has already returned while a slow source is still waiting; the final value is
    /// the return value.
    public func search(query: String, sources: [VodSource], page: Int = 1,
                       options: VodSupplyOptions = .init(),
                       progress: (@Sendable (VodSearchResult) async -> Void)? = nil) async -> VodSearchResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var seenIDs = Set<UUID>()
        let targetPage = max(1, page)
        let enabled = sources.filter { $0.enabled && seenIDs.insert($0.id).inserted
            && (!options.hideAdult || (!$0.adult && !VodContentClassification.adultLabel($0.name)))
            && targetPage <= min(options.maxPages, $0.maximumSearchPages ?? 20) }
        guard trimmed.utf8.count <= 2048, !trimmed.isEmpty, !enabled.isEmpty else {
            return VodSearchResult(query: trimmed, page: max(1, page), titles: [], failures: [], queriedSourceCount: 0, hasMore: false)
        }

        let variants = VodContentClassification.variants(trimmed, enabled: options.variantSearch)
        let operation: @Sendable (VodSource) async throws -> VodCMSPage = { source in
            let rawBudget = source.searchTimeout ?? perSourceTimeout
            let budget = rawBudget.isFinite ? min(600,max(0.1,rawBudget)) : perSourceTimeout
            let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(budget))
            var result = VodCMSPage(page: targetPage, pageCount: targetPage, limit: 20, total: 0, items: [])
            var furthestPage = targetPage
            // Primary results retain source order. Fallback (never an extra request for a hit) lets a one-script index match.
            for variant in variants {
                try Task.checkCancellation()
                let left = clock.now.duration(to: deadline).components
                let seconds = Double(left.seconds) + Double(left.attoseconds)/1e18
                guard seconds > 0 else { throw VodClientError.timeout }
                result = try await client.search(source: source, query: variant, page: targetPage, timeout: seconds)
                result.isVariantMatch = variant != trimmed
                furthestPage = max(furthestPage, result.pageCount)
                result.applyFilter(hideAdult: options.hideAdult, knownHidden:knownHidden(for:source))
                if !result.items.isEmpty { break }
            }
            result.pageCount = min(furthestPage, min(options.maxPages, source.maximumSearchPages ?? 20))
            return result
        }
        let results: [UUID: Result<VodCMSPage, FetchFailure>]
        if let progress {
            results = await fetchBounded(sources: enabled, onCompletion: { partial in
                await progress(Self.assembleReports(query: trimmed, page: targetPage, enabled: enabled, results: partial))
            }, operation: operation)
        } else if options.streamSearchResults, let batchReplies {
            results = await fetchBounded(sources: enabled, onCompletion: { partial in
                await batchReplies(partial.count, enabled.count)
            }, operation: operation)
        } else {
            results = await fetchBounded(sources: enabled, operation: operation)
        }
        return Self.assembleReports(query: trimmed, page: targetPage, enabled: enabled, results: results)
    }

    /// Builds a search result from the outcomes that exist so far (all of them for the final value).
    static func assemble(query: String, page: Int, enabled: [VodSource],
                         results: [UUID: Result<VodCMSPage, VodClientError>]) -> VodSearchResult {
        assembleReports(query: query, page: page, enabled: enabled,
                        results: results.mapValues { $0.mapError(FetchFailure.client) })
    }

    private static func assembleReports(query: String, page: Int, enabled: [VodSource],
                                        results: [UUID: Result<VodCMSPage, FetchFailure>]) -> VodSearchResult {
        var succeeded: [(source: VodSource, page: VodCMSPage)] = []
        var failures: [VodSourceFailure] = []
        var hasMore = false
        for source in enabled {
            switch results[source.id] {
            case .success(let cmsPage)?:
                succeeded.append((source, cmsPage))
                if cmsPage.hasMore { hasMore = true }
            case .failure(let error)?:
                failures.append(error.report(for: source))
            case nil:
                break
            }
        }

        let titles = Self.merge(pages: succeeded, sourceOrder: enabled.map(\.id))
        var result = VodSearchResult(
            query: query,
            page: page,
            titles: titles,
            failures: failures,
            queriedSourceCount: enabled.count,
            hasMore: hasMore
        )
        result.answeredSourceCount = succeeded.count + failures.count
        return result
    }

    /// Lazily loads play lists and full metadata (`ac=detail`) for every offer of `title` that lacks them.
    public func loadDetail(for title: VodTitle, hideAdult: Bool = true) async -> (title: VodTitle, failures: [VodSourceFailure]) {
        let pendingOffers = title.offers.filter { !$0.detailLoaded }
        guard !pendingOffers.isEmpty else {
            return (title, [])
        }

        // Group pending offers by source so one detail call can supply multiple ids if needed.
        var orderedSources: [VodSource] = []
        var idsBySource: [UUID: [String]] = [:]
        for offer in pendingOffers {
            if idsBySource[offer.source.id] == nil {
                orderedSources.append(offer.source)
                idsBySource[offer.source.id] = []
            }
            idsBySource[offer.source.id]?.append(offer.vodID)
        }

        let idsSnapshot = idsBySource
        let fetched = await fetchBounded(sources: orderedSources) { source in
            try await client.detail(source: source, ids: idsSnapshot[source.id] ?? [], timeout: source.searchTimeout ?? perSourceTimeout)
        }

        var detailMap: [String: VodCMSItem] = [:]
        var succeededSources = Set<UUID>()
        var failures: [VodSourceFailure] = []
        for source in orderedSources {
            switch fetched[source.id] {
            case .success(let items)?:
                succeededSources.insert(source.id)
                for item in items {
                    detailMap["\(source.id.uuidString):\(item.vodID)"] = item
                }
            case .failure(let error)?:
                failures.append(error.report(for: source))
            case nil:
                break
            }
        }

        var updated = title
        updated.offers = title.offers.compactMap { offer in
            if let item = detailMap[offer.id] {
                if hideAdult && (item.markedAdultCategory || VodContentClassification.adultLabel(item.typeName) ||
                                 VodContentClassification.adultLabel(item.genres) || item.typeID.map(knownHidden(for:offer.source).contains) == true) { return nil }
                var merged = offer
                merged.lines = item.parsedLines
                merged.detailLoaded = true
                if merged.posterURL == nil {
                    merged.posterURL = item.posterURL.flatMap { VodProbe.isAllowedFetchURL($0, initialURL: offer.source.baseURL, initialIsConfiguredSource: true) ? $0 : nil }
                }
                if merged.year == nil { merged.year = item.year }
                if merged.remarks == nil { merged.remarks = item.remarks }
                if let overview = item.overview, overview.count > (merged.overview?.count ?? 0) {
                    merged.overview = overview
                }
                if merged.typeName == nil { merged.typeName = item.typeName }
                if merged.area == nil { merged.area = item.area }
                if merged.language == nil { merged.language = item.language }
                if merged.actors == nil { merged.actors = item.actors }
                if merged.director == nil { merged.director = item.director }
                return merged
            }
            // Source returned HTTP 200 without this vodID: mark detailLoaded so callers don't retry infinitely.
            if !offer.detailLoaded && succeededSources.contains(offer.source.id) {
                var empty = offer
                empty.detailLoaded = true
                return empty
            }
            return offer
        }
        let previousYear = updated.year
        updated.year = updated.year ?? updated.offers.compactMap(\.year).first(where: { (1900...2100).contains($0) })
        if previousYear == nil, let discoveredYear = updated.year, (1900...2100).contains(discoveredYear) {
            updated.titleKey = VodNormalizedTitle.titleKey(title: updated.title, year: discoveredYear)
        }
        updated.posterURL = updated.posterURL ?? updated.offers.compactMap(\.posterURL).first
        if let bestOverview = updated.offers.compactMap(\.overview).max(by: { $0.count < $1.count }),
           bestOverview.count > (updated.overview?.count ?? 0) {
            updated.overview = bestOverview
        }
        updated.remarks = updated.remarks ?? updated.offers.compactMap(\.remarks).first
        return (updated, failures)
    }

    // MARK: Merging (pure)

    /// Merges search results across sources.
    ///
    /// Two items merge into one card when:
    /// - their normalized titles match,
    /// - their season tokens match, AND
    /// - both carry the same valid non-nil year (a missing or out-of-range year on either side never merges).
    public static func merge(pages: [(source: VodSource, page: VodCMSPage)], sourceOrder: [UUID]) -> [VodTitle] {
        let rankBySource = Dictionary(sourceOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let orderedPages = pages.sorted {
            (rankBySource[$0.source.id] ?? Int.max) < (rankBySource[$1.source.id] ?? Int.max)
        }
        var offers: [VodOffer] = []
        for entry in orderedPages {
            for item in entry.page.items {
                var offer = VodOffer(source: entry.source, item: item)
                offer.isVariantMatch = entry.page.isVariantMatch
                offers.append(offer)
            }
        }
        return merge(offers: offers, sourceOrder: sourceOrder)
    }

    /// Merges flat offers (or appends new page / retried offers onto existing titles) using the exact same rules.
    public static func merge(existing: [VodTitle] = [], offers newOffers: [VodOffer], sourceOrder: [UUID]) -> [VodTitle] {
        let rankBySource = Dictionary(sourceOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })

        var result = existing
        var indexByCardID: [String: Int] = Dictionary(existing.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        var seenOfferIDs = Set(existing.flatMap(\.offers).map(\.id))

        for offer in newOffers {
            guard seenOfferIDs.insert(offer.id).inserted else { continue }
            let parsed = VodNormalizedTitle.parse(offer.title)
            let validYear = offer.year.flatMap { (1900...2100).contains($0) ? $0 : nil }
            let cardID = mergeKey(parsed: parsed, year: validYear, sourceID: offer.source.id, vodID: offer.vodID)
            let titleKey = VodNormalizedTitle.titleKey(
                title: offer.title,
                year: validYear,
                disambiguator: validYear == nil ? cardID : nil
            )

            if let idx = indexByCardID[cardID] {
                var card = result[idx]
                card.offers.append(offer)
                card.offers.sort {
                    (rankBySource[$0.source.id] ?? Int.max) < (rankBySource[$1.source.id] ?? Int.max)
                }
                if card.posterURL == nil { card.posterURL = offer.posterURL }
                if let overview = offer.overview, overview.count > (card.overview?.count ?? 0) {
                    card.overview = overview
                }
                if card.remarks == nil { card.remarks = offer.remarks }
                result[idx] = card
            } else {
                let card = VodTitle(
                    id: cardID,
                    titleKey: titleKey,
                    title: offer.title,
                    year: validYear,
                    season: parsed.season,
                    posterURL: offer.posterURL,
                    overview: offer.overview,
                    remarks: offer.remarks,
                    offers: [offer]
                )
                indexByCardID[cardID] = result.count
                result.append(card)
            }
        }
        return result
    }

    static func datedMergeKey(parsed: VodNormalizedTitle, year: Int?) -> String? {
        guard let year, (1900...2100).contains(year), !parsed.normalizedTitle.isEmpty else { return nil }
        let tag = parsed.season.map { "s\($0)" } ?? "s0"
        return "m:\(parsed.normalizedTitle)|\(tag)|\(year)"
    }

    public static func mergeKey(parsed: VodNormalizedTitle, year: Int?, sourceID: UUID, vodID: String) -> String {
        if let key = datedMergeKey(parsed: parsed, year: year) { return key }
        // Missing or invalid year remains a source-scoped card.
        return "u:\(sourceID.uuidString):\(vodID)"
    }

    // MARK: Bounded concurrency helper

    private enum FetchFailure: Error, Sendable {
        case client(VodClientError)
        case policy(VodNetworkPolicyError)

        func report(for source: VodSource) -> VodSourceFailure {
            switch self {
            case .client(let error):
                return VodSourceFailure(source: source, error: error)
            case .policy(let reason):
                var failure = VodSourceFailure(source: source, error: .unreachable)
                failure.policyError = reason
                return failure
            }
        }
    }

    private func fetchBounded<T: Sendable>(
        sources: [VodSource],
        operation: @escaping @Sendable (VodSource) async throws -> T
    ) async -> [UUID: Result<T, FetchFailure>] {
        await fetchBounded(sources: sources, onCompletion: nil, operation: operation)
    }

    /// `onCompletion` gets the outcomes recorded so far after each source finishes, except after the last one.
    private func fetchBounded<T: Sendable>(
        sources: [VodSource],
        onCompletion: (@Sendable ([UUID: Result<T, FetchFailure>]) async -> Void)?,
        operation: @escaping @Sendable (VodSource) async throws -> T
    ) async -> [UUID: Result<T, FetchFailure>] {
        guard !sources.isEmpty else { return [:] }
        var output: [UUID: Result<T, FetchFailure>] = [:]
        output.reserveCapacity(sources.count)

        await withTaskGroup(of: (UUID, Result<T, FetchFailure>?)?.self) { group in
            var nextIndex = 0
            let initial = min(maxConcurrency, sources.count)

            func enqueue(_ source: VodSource) {
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    do {
                        let value = try await operation(source)
                        return (source.id, .success(value))
                    } catch is CancellationError {
                        return nil
                    } catch let error as VodNetworkPolicyError {
                        return (source.id, .failure(.policy(error)))
                    } catch let error as VodClientError {
                        return (source.id, .failure(.client(error)))
                    } catch {
                        return (source.id, .failure(.client(.unreachable)))
                    }
                }
            }

            while nextIndex < initial {
                enqueue(sources[nextIndex])
                nextIndex += 1
            }

            while let completed = await group.next() {
                var recorded = false
                if let (id, outcome) = completed, let outcome {
                    output[id] = outcome
                    recorded = true
                }
                if !Task.isCancelled, nextIndex < sources.count {
                    enqueue(sources[nextIndex])
                    nextIndex += 1
                }
                if recorded, let onCompletion, !Task.isCancelled, output.count < sources.count {
                    await onCompletion(output)
                }
            }
        }
        return output
    }
}
