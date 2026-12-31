import Foundation

public enum TMDBDetailLanguage {
    public static let english = "en-US"

    public static func interfaceCode(_ language: String) -> String { code(language) ?? english }

    static func code(_ language: String?) -> String? {
        guard let language, language.utf8.count <= 32 else { return nil }
        let tag = language.replacingOccurrences(of: "_", with: "-").lowercased()
        let parts = tag.split(separator: "-", omittingEmptySubsequences: false)
        guard let base = parts.first, isISOCode(base) else { return nil }
        if base == "zh", parts.count > 1 {
            if parts[1] == "hans" { return "zh-CN" }
            if parts[1] == "hant" { return "zh-TW" }
        }
        if parts.count == 2, isISOCode(parts[1]) { return "\(base)-\(parts[1].uppercased())" }
        guard parts.count == 1 else { return nil }
        switch base {
        case "de": return "de-DE"
        case "en": return english
        case "es": return "es-ES"
        case "fr": return "fr-FR"
        case "ja": return "ja-JP"
        case "ko": return "ko-KR"
        case "pt": return "pt-BR"
        case "ru": return "ru-RU"
        case "zh": return "zh-CN"
        default: return String(base)
        }
    }

    private static func isISOCode(_ text: Substring) -> Bool {
        text.utf8.count == 2 && text.utf8.allSatisfy { (97...122).contains($0) }
    }

}

public struct TMDBDetailImage: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case poster, backdrop, profile, still

        var size: String {
            switch self {
            case .poster: return "w500"
            case .backdrop: return "w780"
            case .profile: return "w185"
            case .still: return "w300"
            }
        }
    }

    public let kind: Kind
    public let path: String

    public init?(kind: Kind, path: String) {
        guard Self.valid(path) else { return nil }
        self.kind = kind
        self.path = path
    }

    public var url: URL? {
        guard Self.valid(path) else { return nil }
        return ArtworkNetworkPolicy.imageURL(from: TMDBClient.defaultImageBase + kind.size + path, service: .tmdb)
    }

    /// Separate, non-Codable size tier: existing detail URLs, keys and Codable kinds do not change.
    var originalStillURL: URL? { largeBackdropURL(size: "original") }

    fileprivate func largeBackdropURL(size: String) -> URL? {
        guard kind == .backdrop, Self.valid(path), size == "original" || size == "w1280" else { return nil }
        return ArtworkNetworkPolicy.imageURL(from: TMDBClient.defaultImageBase + size + path, service: .tmdb)
    }

    private static func valid(_ path: String) -> Bool {
        path.count > 1 && TMDBClient.validPosterPath(path) && !path.dropFirst().contains("/")
    }
}

public struct TMDBGenre: Codable, Equatable, Sendable {
    public var id: Int
    public var name: String
}

public struct TMDBProductionCountry: Codable, Equatable, Sendable {
    public var code: String
    public var name: String?
}

public struct TMDBPerson: Codable, Equatable, Sendable {
    public var id: Int?
    public var name: String
    public var profile: TMDBDetailImage?
}

public struct TMDBCastMember: Codable, Equatable, Sendable {
    public var id: Int?
    public var name: String
    public var character: String?
    public var profile: TMDBDetailImage?
}

public struct TMDBSeasonSummary: Codable, Equatable, Sendable {
    public var seasonNumber: Int
    public var name: String?
    public var overview: String?
    public var airDate: String?
    public var episodeCount: Int?
    public var poster: TMDBDetailImage?
}

public struct TMDBTitleDetails: Codable, Equatable, Sendable {
    public var title: String?
    public var originalTitle: String?
    public var originalLanguage: String?
    public var overview: String?
    public var tagline: String?
    public var runtimeMinutes: Int?
    /// Movie release date or series first-air date, as supplied by TMDB.
    public var releaseDate: String?
    public var voteAverage: Double?
    public var genres: [TMDBGenre] = []
    public var productionCountries: [TMDBProductionCountry] = []
    public var cast: [TMDBCastMember] = []
    public var directors: [TMDBPerson] = []
    public var creators: [TMDBPerson] = []
    public var seasons: [TMDBSeasonSummary] = []
    public var poster: TMDBDetailImage?
    public var backdrop: TMDBDetailImage?
    /// TMDB collection ID from `belongs_to_collection.id` on movie details (A3 film anchor candidates, 070-decision §5).
    public var collectionID: String? = nil
    /// TMDB collection name from `belongs_to_collection.name` on movie details (070-decision §5).
    public var collectionName: String? = nil
}

/// A TMDB movie collection (`GET /3/collection/{id}`): its ID, localized name, and member films with release dates (070-decision §5).
public struct TMDBCollectionDetails: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var parts: [TMDBMovieCandidate]

    public init(id: String, name: String, parts: [TMDBMovieCandidate]) {
        self.id = id
        self.name = name
        self.parts = parts
    }
}

/// Lightweight result of reading `/3/movie/{id}` solely for collection membership (`belongs_to_collection` and `release_date`).
public struct TMDBMovieCollectionRef: Codable, Equatable, Sendable {
    public var movieID: String
    public var collectionID: String?
    public var collectionName: String?
    public var releaseDate: String?

    public init(movieID: String, collectionID: String? = nil, collectionName: String? = nil, releaseDate: String? = nil) {
        self.movieID = movieID
        self.collectionID = collectionID
        self.collectionName = collectionName
        self.releaseDate = releaseDate
    }
}

public struct TMDBEpisodeDetails: Codable, Equatable, Sendable {
    public var number: Int
    public var name: String?
    public var overview: String?
    public var airDate: String?
    public var runtimeMinutes: Int?
    public var still: TMDBDetailImage?
}

public struct TMDBSeasonDetails: Codable, Equatable, Sendable {
    public var seasonNumber: Int
    public var name: String?
    public var overview: String?
    public var airDate: String?
    public var poster: TMDBDetailImage?
    public var episodes: [TMDBEpisodeDetails] = []
}

/// One candidate theatrical film returned by a TMDB movie search for a series' matched title.
public struct TMDBMovieCandidate: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var originalTitle: String?
    public var overview: String?
    public var releaseDate: String?
    public var poster: TMDBDetailImage?
    public var backdrop: TMDBDetailImage?
    public var genreIDs: [Int] = []

    public init(
        id: String,
        title: String,
        originalTitle: String? = nil,
        overview: String? = nil,
        releaseDate: String? = nil,
        poster: TMDBDetailImage? = nil,
        backdrop: TMDBDetailImage? = nil,
        genreIDs: [Int] = []
    ) {
        self.id = id
        self.title = title
        self.originalTitle = originalTitle
        self.overview = overview
        self.releaseDate = releaseDate
        self.poster = poster
        self.backdrop = backdrop
        self.genreIDs = genreIDs
    }
}

public extension TMDBClient {
    static func validDetailProviderID(_ providerID: String) -> Bool {
        guard providerID.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(providerID), number > 0 else { return false }
        return providerID == String(number)
    }

    /// Enrich an existing match by its provider ID. Only missing translations use the next language.
    /// Requests `append_to_response=credits` on the title endpoint (D5.5) and falls back to `/credits`
    /// only when embedded credits were not returned.
    func titleDetails(media: TMDBMediaType, providerID: String, language: String,
                      isAllowed: @escaping @Sendable () async -> Bool = { true }) async throws -> TMDBTitleDetails {
        guard Self.validDetailProviderID(providerID) else { throw ArtworkOnlineError.badResponse }
        let endpoint = "/3/\(media.rawValue)/\(providerID)"
        let preferred = TMDBDetailLanguage.interfaceCode(language)
        let envelope = try await localizedDetails(
            preferred: preferred,
            originalLanguage: nil,
            path: endpoint,
            extraQuery: [("append_to_response", "credits")],
            isAllowed: isAllowed,
            parse: { try TMDBDetailJSON.titleEnvelope($0, media: media, providerID: providerID) },
            needsTranslation: { $0.needsTranslation },
            originalLanguageOf: { $0.details.originalLanguage }
        )
        guard let envelope else { throw ArtworkOnlineError.http(404) }
        var details = envelope.details
        if let embedded = envelope.embeddedCredits {
            var resolved = embedded
            if resolved.needsTranslation(media: media) {
                if let fallback = try await localizedDetails(
                    preferred: preferred == TMDBDetailLanguage.english ? (TMDBDetailLanguage.code(details.originalLanguage) ?? preferred) : TMDBDetailLanguage.english,
                    originalLanguage: details.originalLanguage,
                    path: endpoint + "/credits",
                    isAllowed: isAllowed,
                    parse: { TMDBDetailJSON.credits($0) },
                    needsTranslation: { $0.needsTranslation(media: media) }
                ) {
                    resolved = resolved.fillingMissing(from: fallback)
                }
            }
            details.cast = resolved.cast
            details.directors = resolved.directors
        } else if let credits = try await localizedDetails(
            preferred: preferred,
            originalLanguage: details.originalLanguage,
            path: endpoint + "/credits",
            isAllowed: isAllowed,
            parse: { TMDBDetailJSON.credits($0) },
            needsTranslation: { $0.needsTranslation(media: media) }
        ) {
            details.cast = credits.cast
            details.directors = credits.directors
        }
        details.title = details.title ?? details.originalTitle
        return details
    }

    /// Call as a season is opened. The title request contains season summaries and fetches no episodes.
    func seasonDetails(providerID: String, seasonNumber: Int, language: String, originalLanguage: String?,
                       isAllowed: @escaping @Sendable () async -> Bool = { true }) async throws -> TMDBSeasonDetails {
        guard Self.validDetailProviderID(providerID), seasonNumber >= 0 else { throw ArtworkOnlineError.badResponse }
        let endpoint = "/3/tv/\(providerID)/season/\(seasonNumber)"
        let preferred = TMDBDetailLanguage.interfaceCode(language)
        guard let result = try await localizedDetails(preferred: preferred, originalLanguage: originalLanguage, path: endpoint, isAllowed: isAllowed,
                                                      parse: { try TMDBDetailJSON.season($0, number: seasonNumber) },
                                                      needsTranslation: { $0.needsTranslation }) else { throw ArtworkOnlineError.http(404) }
        return result
    }

    /// Searches TMDB movies using ONLY the series' own matched title (and original title when distinct), never a file
    /// or folder name. Fetches up to `maxPages` pages per query through the shared queue, merges hits by ID, and
    /// filters results using Rule B's series-title matching guards (boundary, min length, year, animation consistency).
    func searchSeriesMovies(
        titles: [String],
        language: String,
        seriesYear: Int? = nil,
        seriesFacts: PosterContentFacts? = nil,
        maxPages: Int = 3,
        isAllowed: @escaping @Sendable () async -> Bool = { true }
    ) async throws -> [TMDBMovieCandidate] {
        guard isAvailable else { throw ArtworkOnlineError.unavailable }
        var queries: [String] = []
        var seenQueries = Set<String>()
        for raw in titles {
            let cleaned = Self.cleanedTitle(raw)
            guard !cleaned.isEmpty, SeriesFilmRules.meetsMinimumSeriesTitleLength(cleaned) else { continue }
            let key = cleaned.lowercased()
            if seenQueries.insert(key).inserted { queries.append(cleaned) }
        }
        guard !queries.isEmpty else { return [] }
        let preferred = TMDBDetailLanguage.interfaceCode(language)
        let pageCap = max(1, maxPages)
        var byID: [String: TMDBMovieCandidate] = [:]
        var order: [String] = []
        for query in queries {
            var lastPage = 1
            for page in 1...pageCap {
                guard page <= lastPage else { break }
                guard await isAllowed() else { throw ArtworkOnlineError.disabled }
                guard let root = try await detailSearchJSON(
                    path: "/3/search/movie",
                    query: query,
                    language: preferred,
                    page: page,
                    maySend: isAllowed
                ) else { break }
                if page == 1, let totalPages = ArtworkJSON.int(root["total_pages"]), totalPages > 1 {
                    lastPage = min(pageCap, totalPages)
                }
                let parsed = TMDBDetailJSON.movieCandidates(root)
                if parsed.isEmpty { break }
                let filtered = SeriesFilmMatcher.filterCandidates(
                    parsed,
                    seriesTitles: queries,
                    seriesYear: seriesYear,
                    seriesFacts: seriesFacts
                )
                for candidate in filtered {
                    if var existing = byID[candidate.id] {
                        if existing.overview == nil { existing.overview = candidate.overview }
                        if existing.poster == nil { existing.poster = candidate.poster }
                        if existing.backdrop == nil { existing.backdrop = candidate.backdrop }
                        if existing.releaseDate == nil { existing.releaseDate = candidate.releaseDate }
                        if existing.genreIDs.isEmpty { existing.genreIDs = candidate.genreIDs }
                        byID[candidate.id] = existing
                    } else {
                        byID[candidate.id] = candidate
                        order.append(candidate.id)
                    }
                }
            }
        }
        return order.compactMap { byID[$0] }
    }

    /// Searches TMDB movies or TV series for unit resolution and returns typed `UnitSearchCandidate` records
    /// so `SeriesUnitResolver` stays pure and free of concrete HTTP clients or raw JSON dictionaries (A1).
    func searchUnitCandidates(
        media: TMDBMediaType,
        query: String,
        language: String,
        isAllowed: @escaping @Sendable () async -> Bool = { true }
    ) async throws -> [UnitSearchCandidate] {
        guard isAvailable else { throw ArtworkOnlineError.unavailable }
        let cleaned = Self.cleanedTitle(query)
        guard !cleaned.isEmpty, PreparedTitle.looksLikeATitle(cleaned) else { return [] }
        let preferred = TMDBDetailLanguage.interfaceCode(language)
        let path = media == .movie ? "/3/search/movie" : "/3/search/tv"
        guard let root = try await detailSearchJSON(
            path: path,
            query: cleaned,
            language: preferred,
            page: 1,
            maySend: isAllowed
        ) else { return [] }
        return TMDBDetailJSON.unitSearchCandidates(root, media: media)
    }

    /// Fetches TMDB movie collection parts (`GET /3/collection/{id}`) so a film anchor's collection parts join
    /// candidate films for film-like subfolder units (A3).
    func collectionParts(
        collectionID: String,
        language: String,
        isAllowed: @escaping @Sendable () async -> Bool = { true }
    ) async throws -> [TMDBMovieCandidate] {
        guard isAvailable, Self.validDetailProviderID(collectionID) else { return [] }
        let preferred = TMDBDetailLanguage.interfaceCode(language)
        guard let root = try await detailJSON(
            path: "/3/collection/\(collectionID)",
            language: preferred,
            maySend: isAllowed
        ) else { return [] }
        return TMDBDetailJSON.collectionParts(root)
    }

    /// Asks `/3/movie/{id}` (no credits, no fallback fan-out) solely for `belongs_to_collection` and `release_date`
    /// during bounded lowest-priority film collection enrichment (070-decision §5).
    /// Sends only the numeric movie ID from an earlier match and the interface language.
    func movieCollectionReference(
        movieID: String,
        language: String,
        isAllowed: @escaping @Sendable () async -> Bool = { true }
    ) async throws -> TMDBMovieCollectionRef? {
        guard Self.validDetailProviderID(movieID) else { throw ArtworkOnlineError.badResponse }
        guard isAvailable else { return nil }
        let preferred = TMDBDetailLanguage.interfaceCode(language)
        guard let root = try await detailJSON(
            path: "/3/movie/\(movieID)",
            language: preferred,
            maySend: isAllowed
        ) else { return nil }
        return try TMDBDetailJSON.movieCollectionRef(root, movieID: movieID)
    }

    /// Fetches TMDB movie collection name and parts (`GET /3/collection/{id}`) for film collection enrichment (070-decision §5).
    /// Sends only the numeric collection ID returned by an earlier `/3/movie/{id}` answer and the interface language.
    func collectionDetails(
        collectionID: String,
        language: String,
        isAllowed: @escaping @Sendable () async -> Bool = { true }
    ) async throws -> TMDBCollectionDetails? {
        guard Self.validDetailProviderID(collectionID) else { throw ArtworkOnlineError.badResponse }
        guard isAvailable else { return nil }
        let preferred = TMDBDetailLanguage.interfaceCode(language)
        guard let root = try await detailJSON(
            path: "/3/collection/\(collectionID)",
            language: preferred,
            maySend: isAllowed
        ) else { return nil }
        var details = try TMDBDetailJSON.collectionDetails(root, id: collectionID)
        if details.name.isEmpty, preferred != TMDBDetailLanguage.english,
           await isAllowed(),
           let fallbackRoot = try await detailJSON(
               path: "/3/collection/\(collectionID)",
               language: TMDBDetailLanguage.english,
               maySend: isAllowed
           ),
           let fallback = try? TMDBDetailJSON.collectionDetails(fallbackRoot, id: collectionID),
           !fallback.name.isEmpty {
            details.name = fallback.name
        }
        return details
    }

    func detailImage(_ image: TMDBDetailImage, isAllowed: (@Sendable () async -> Bool)? = nil) async throws -> NormalizedArtwork {
        guard let url = image.url else { throw ArtworkOnlineError.badResponse }
        do {
            let data = try await fetchImage(at: url, maySend: isAllowed)
            return try ArtworkImageNormalizer.normalize(data)
        } catch let error as ArtworkOnlineError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch is ArtworkImageError {
            throw ArtworkOnlineError.badResponse
        } catch {
            throw ArtworkOnlineError.network
        }
    }

    func largeStill(_ image: TMDBDetailImage, isAllowed: @escaping @Sendable () async -> Bool) async throws -> NormalizedArtwork {
        guard let original = image.originalStillURL else { throw ArtworkOnlineError.badResponse }
        func load(_ url: URL) async throws -> NormalizedArtwork {
            try Task.checkCancellation()
            guard await isAllowed() else { throw ArtworkOnlineError.disabled }
            let data = try await fetchImage(at: url, maySend: isAllowed)
            try Task.checkCancellation()
            guard await isAllowed() else { throw ArtworkOnlineError.disabled }
            return try ArtworkImageNormalizer.normalize(data, boxWidth: 2400, boxHeight: 2400)
        }
        // The bounded HTTP transport reports .tooLarge, and the decoder reports byte / pixel limits.
        // Malformed bytes, ordinary HTTP failures and cancellation must not trigger an extra request.
        do { return try await load(original) }
        catch ArtworkOnlineError.tooLarge {}
        catch ArtworkImageError.tooLarge {}
        catch ArtworkImageError.dimensionsTooLarge {}
        guard let smaller = image.largeBackdropURL(size: "w1280") else { throw ArtworkOnlineError.badResponse }
        do { return try await load(smaller) }
        catch ArtworkOnlineError.http(404) { throw ArtworkOnlineError.tooLarge } // original exists
    }

    private func localizedDetails<Value: TMDBLocalized>(preferred: String, originalLanguage: String?, path: String,
                                                         extraQuery: [(String, String)] = [],
                                                         isAllowed: @escaping @Sendable () async -> Bool,
                                                         parse: ([String: Any]) throws -> Value,
                                                         needsTranslation: (Value) -> Bool, originalLanguageOf: (Value) -> String? = { _ in nil }) async throws -> Value? {
        func read(_ language: String) async throws -> Value? {
            guard await isAllowed() else { throw ArtworkOnlineError.disabled }
            return try await detailJSON(path: path, language: language, extraQuery: extraQuery, maySend: isAllowed).map(parse)
        }
        var value = try await read(preferred)
        if value.map(needsTranslation) != false, preferred != TMDBDetailLanguage.english,
           let fallback = try await read(TMDBDetailLanguage.english) {
            value = value.map { $0.fillingMissing(from: fallback) } ?? fallback
        }
        let original = value.flatMap(originalLanguageOf) ?? originalLanguage
        if value.map(needsTranslation) != false,
           let code = TMDBDetailLanguage.code(original), code != preferred, code != TMDBDetailLanguage.english,
           let fallback = try await read(code) {
            value = value.map { $0.fillingMissing(from: fallback) } ?? fallback
        }
        return value
    }
}

/// A later translation supplements a higher-priority result field by field.
private protocol TMDBLocalized {
    func fillingMissing(from fallback: Self) -> Self
}

extension TMDBTitleDetails: TMDBLocalized {
    /// D5.5: translation fallback only when title or overview is missing (never for tagline or season overview).
    fileprivate var needsTranslation: Bool {
        title == nil || overview == nil
    }

    fileprivate func fillingMissing(from fallback: TMDBTitleDetails) -> TMDBTitleDetails {
        var result = self
        result.title = title ?? fallback.title
        result.originalTitle = originalTitle ?? fallback.originalTitle
        result.originalLanguage = originalLanguage ?? fallback.originalLanguage
        result.overview = overview ?? fallback.overview
        result.tagline = tagline ?? fallback.tagline
        result.runtimeMinutes = runtimeMinutes ?? fallback.runtimeMinutes
        result.releaseDate = releaseDate ?? fallback.releaseDate
        result.voteAverage = voteAverage ?? fallback.voteAverage
        result.genres = genres.isEmpty ? fallback.genres : genres
        result.productionCountries = productionCountries.isEmpty ? fallback.productionCountries : productionCountries
        result.creators = creators.isEmpty ? fallback.creators : creators
        result.seasons = mergeNumbered(seasons, fallback.seasons, by: \.seasonNumber)
        result.poster = poster ?? fallback.poster
        result.backdrop = backdrop ?? fallback.backdrop
        result.collectionID = collectionID ?? fallback.collectionID
        result.collectionName = collectionName ?? fallback.collectionName
        return result
    }
}

extension TMDBSeasonSummary: TMDBLocalized {
    fileprivate func fillingMissing(from fallback: TMDBSeasonSummary) -> TMDBSeasonSummary {
        TMDBSeasonSummary(seasonNumber: seasonNumber, name: name ?? fallback.name, overview: overview ?? fallback.overview,
                          airDate: airDate ?? fallback.airDate, episodeCount: episodeCount ?? fallback.episodeCount, poster: poster ?? fallback.poster)
    }
}

extension TMDBSeasonDetails: TMDBLocalized {
    /// D5.5: season fallback only when empty or more than half the episodes lack an overview.
    fileprivate var needsTranslation: Bool {
        guard !episodes.isEmpty else { return true }
        let missingOverview = episodes.reduce(into: 0) { count, ep in
            if ep.overview == nil { count += 1 }
        }
        return missingOverview * 2 > episodes.count
    }

    fileprivate func fillingMissing(from fallback: TMDBSeasonDetails) -> TMDBSeasonDetails {
        TMDBSeasonDetails(seasonNumber: seasonNumber, name: name ?? fallback.name, overview: overview ?? fallback.overview,
                          airDate: airDate ?? fallback.airDate, poster: poster ?? fallback.poster,
                          episodes: mergeNumbered(episodes, fallback.episodes, by: \.number))
    }
}

extension TMDBEpisodeDetails: TMDBLocalized {
    fileprivate func fillingMissing(from fallback: TMDBEpisodeDetails) -> TMDBEpisodeDetails {
        TMDBEpisodeDetails(number: number, name: name ?? fallback.name, overview: overview ?? fallback.overview,
                           airDate: airDate ?? fallback.airDate, runtimeMinutes: runtimeMinutes ?? fallback.runtimeMinutes, still: still ?? fallback.still)
    }
}

private func mergeNumbered<Value: TMDBLocalized>(_ primary: [Value], _ fallback: [Value], by number: KeyPath<Value, Int>) -> [Value] {
    var items: [Int: Value] = [:]
    for item in fallback { items[item[keyPath: number]] = item }
    for item in primary {
        let key = item[keyPath: number]
        items[key] = items[key].map { item.fillingMissing(from: $0) } ?? item
    }
    return items.values.sorted { $0[keyPath: number] < $1[keyPath: number] }
}

private struct TMDBTitleCredits: TMDBLocalized {
    var cast: [TMDBCastMember]
    var directors: [TMDBPerson]

    /// D5.5: credits fallback only when cast is empty (or movie directors missing); never for missing character names.
    func needsTranslation(media: TMDBMediaType) -> Bool {
        cast.isEmpty || (media == .movie && directors.isEmpty)
    }

    func fillingMissing(from fallback: TMDBTitleCredits) -> TMDBTitleCredits {
        let cast = cast.map { member in
            guard let alternate = fallback.cast.first(where: { alternate in
                member.id.map { $0 == alternate.id } ?? (member.name == alternate.name)
            }) else { return member }
            return TMDBCastMember(id: member.id ?? alternate.id, name: member.name,
                                  character: member.character ?? alternate.character, profile: member.profile ?? alternate.profile)
        }
        return TMDBTitleCredits(cast: cast.isEmpty ? fallback.cast : cast, directors: directors.isEmpty ? fallback.directors : directors)
    }
}

private struct TMDBTitleEnvelope: TMDBLocalized {
    var details: TMDBTitleDetails
    var embeddedCredits: TMDBTitleCredits?

    var needsTranslation: Bool { details.needsTranslation }

    func fillingMissing(from fallback: TMDBTitleEnvelope) -> TMDBTitleEnvelope {
        let mergedDetails = details.fillingMissing(from: fallback.details)
        let mergedCredits: TMDBTitleCredits?
        switch (embeddedCredits, fallback.embeddedCredits) {
        case let (a?, b?): mergedCredits = a.fillingMissing(from: b)
        case let (a?, nil): mergedCredits = a
        case let (nil, b?): mergedCredits = b
        case (nil, nil): mergedCredits = nil
        }
        return TMDBTitleEnvelope(details: mergedDetails, embeddedCredits: mergedCredits)
    }
}

private enum TMDBDetailJSON {
    private typealias Object = [String: Any]

    private static func text(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(16_384))
    }

    private static func rows(_ value: Any?) -> [Object] { (value as? [Any] ?? []).compactMap { $0 as? Object } }

    private static func nonnegative(_ value: Any?) -> Int? { ArtworkJSON.int(value).flatMap { $0 >= 0 ? $0 : nil } }

    private static func positive(_ value: Any?) -> Int? { ArtworkJSON.int(value).flatMap { $0 > 0 ? $0 : nil } }

    private static func image(_ value: Any?, _ kind: TMDBDetailImage.Kind) -> TMDBDetailImage? {
        text(value).flatMap { TMDBDetailImage(kind: kind, path: $0) }
    }

    private static func person(_ row: Object) -> TMDBPerson? {
        guard let name = text(row["name"]) ?? text(row["original_name"]) else { return nil }
        return TMDBPerson(id: positive(row["id"]), name: name, profile: image(row["profile_path"], .profile))
    }

    fileprivate static func titleEnvelope(_ root: [String: Any], media: TMDBMediaType, providerID: String) throws -> TMDBTitleEnvelope {
        let details = try title(root, media: media, providerID: providerID)
        let embedded = (root["credits"] as? [String: Any]).map { credits($0) }
        return TMDBTitleEnvelope(details: details, embeddedCredits: embedded)
    }

    fileprivate static func title(_ root: [String: Any], media: TMDBMediaType, providerID: String) throws -> TMDBTitleDetails {
        if let returnedID = root["id"], positive(returnedID) != Int(providerID) { throw ArtworkOnlineError.badResponse }
        let movie = media == .movie
        let genres = rows(root["genres"]).compactMap { row -> TMDBGenre? in
            guard let id = positive(row["id"]), let name = text(row["name"]) else { return nil }
            return TMDBGenre(id: id, name: name)
        }
        let vote = ArtworkJSON.bool(root["vote_average"]) == nil ? (root["vote_average"] as? NSNumber)?.doubleValue : nil
        let episodeRuntime = (root["episode_run_time"] as? [Any] ?? []).lazy.compactMap { positive($0) }.first
        let collectionObj = movie ? (root["belongs_to_collection"] as? [String: Any]) : nil
        let collectionID = collectionObj.flatMap { positive($0["id"]).map(String.init) }
        let collectionName = collectionObj.flatMap { text($0["name"]) }
        return TMDBTitleDetails(title: text(root[movie ? "title" : "name"]), originalTitle: text(root[movie ? "original_title" : "original_name"]),
                                originalLanguage: ArtworkJSON.string(root["original_language"]).flatMap { TMDBDetailLanguage.code($0) == nil ? nil : $0 },
                                overview: text(root["overview"]), tagline: text(root["tagline"]), runtimeMinutes: movie ? positive(root["runtime"]) : episodeRuntime,
                                releaseDate: text(root[movie ? "release_date" : "first_air_date"]), voteAverage: vote.flatMap { (0...10).contains($0) ? $0 : nil },
                                genres: genres, productionCountries: productionCountries(root), creators: rows(root["created_by"]).compactMap(person),
                                seasons: movie ? [] : rows(root["seasons"]).compactMap(seasonSummary).sorted { $0.seasonNumber < $1.seasonNumber },
                                poster: image(root["poster_path"], .poster), backdrop: image(root["backdrop_path"], .backdrop),
                                collectionID: collectionID, collectionName: collectionName)
    }

    private static func productionCountries(_ root: Object) -> [TMDBProductionCountry] {
        let countries = rows(root["production_countries"]).compactMap { row -> TMDBProductionCountry? in
            guard let code = text(row["iso_3166_1"]) else { return nil }
            return TMDBProductionCountry(code: code, name: text(row["name"]))
        }
        if !countries.isEmpty { return countries }
        return (root["origin_country"] as? [Any] ?? []).compactMap { text($0).map { TMDBProductionCountry(code: $0, name: nil) } }
    }

    private static func seasonSummary(_ row: Object) -> TMDBSeasonSummary? {
        guard let number = nonnegative(row["season_number"]) else { return nil }
        return TMDBSeasonSummary(seasonNumber: number, name: text(row["name"]), overview: text(row["overview"]), airDate: text(row["air_date"]),
                                 episodeCount: nonnegative(row["episode_count"]), poster: image(row["poster_path"], .poster))
    }

    fileprivate static func season(_ root: [String: Any], number: Int) throws -> TMDBSeasonDetails {
        if let returnedNumber = root["season_number"], nonnegative(returnedNumber) != number { throw ArtworkOnlineError.badResponse }
        let episodes = rows(root["episodes"]).compactMap { row -> TMDBEpisodeDetails? in
            guard let number = nonnegative(row["episode_number"]) else { return nil }
            return TMDBEpisodeDetails(number: number, name: text(row["name"]), overview: text(row["overview"]), airDate: text(row["air_date"]),
                                      runtimeMinutes: positive(row["runtime"]), still: image(row["still_path"], .still))
        }.sorted { $0.number < $1.number }
        return TMDBSeasonDetails(seasonNumber: number, name: text(root["name"]), overview: text(root["overview"]), airDate: text(root["air_date"]),
                                 poster: image(root["poster_path"], .poster), episodes: episodes)
    }

    fileprivate static func credits(_ root: [String: Any]) -> TMDBTitleCredits {
        let cast = rows(root["cast"]).enumerated().sorted { lhs, rhs in
            let left = nonnegative(lhs.element["order"]) ?? Int.max, right = nonnegative(rhs.element["order"]) ?? Int.max
            return left == right ? lhs.offset < rhs.offset : left < right
        }.lazy.compactMap { _, row -> TMDBCastMember? in
            guard let person = person(row) else { return nil }
            return TMDBCastMember(id: person.id, name: person.name, character: text(row["character"]), profile: person.profile)
        }.prefix(12)
        let directors = rows(root["crew"]).filter { text($0["job"]) == "Director" }.compactMap(person)
        return TMDBTitleCredits(cast: Array(cast), directors: directors)
    }

    fileprivate static func movieCandidates(_ root: [String: Any]) -> [TMDBMovieCandidate] {
        movieCandidates(from: rows(root["results"]))
    }

    fileprivate static func collectionParts(_ root: [String: Any]) -> [TMDBMovieCandidate] {
        movieCandidates(from: rows(root["parts"]))
    }

    fileprivate static func movieCollectionRef(_ root: [String: Any], movieID: String) throws -> TMDBMovieCollectionRef {
        if let returnedID = root["id"], positive(returnedID) != Int(movieID) { throw ArtworkOnlineError.badResponse }
        let collectionObj = root["belongs_to_collection"] as? [String: Any]
        return TMDBMovieCollectionRef(
            movieID: movieID,
            collectionID: collectionObj.flatMap { positive($0["id"]).map(String.init) },
            collectionName: collectionObj.flatMap { text($0["name"]) },
            releaseDate: text(root["release_date"])
        )
    }

    fileprivate static func collectionDetails(_ root: [String: Any], id: String) throws -> TMDBCollectionDetails {
        if let returnedID = root["id"], positive(returnedID) != Int(id) { throw ArtworkOnlineError.badResponse }
        return TMDBCollectionDetails(
            id: id,
            name: text(root["name"]) ?? "",
            parts: collectionParts(root)
        )
    }

    private static func movieCandidates(from list: [Object]) -> [TMDBMovieCandidate] {
        list.compactMap { row -> TMDBMovieCandidate? in
            guard let id = positive(row["id"]), ArtworkJSON.bool(row["adult"]) != true else { return nil }
            let title = text(row["title"])
            let original = text(row["original_title"])
            guard let shown = title ?? original else { return nil }
            return TMDBMovieCandidate(
                id: String(id),
                title: shown,
                originalTitle: original,
                overview: text(row["overview"]),
                releaseDate: text(row["release_date"]),
                poster: image(row["poster_path"], .poster),
                backdrop: image(row["backdrop_path"], .backdrop),
                genreIDs: PosterContentFacts.genreIDs(from: row["genre_ids"])
            )
        }
    }

    fileprivate static func unitSearchCandidates(_ root: [String: Any], media: TMDBMediaType) -> [UnitSearchCandidate] {
        let titleKey = media == .movie ? "title" : "name"
        let origKey = media == .movie ? "original_title" : "original_name"
        let dateKey = media == .movie ? "release_date" : "first_air_date"
        return rows(root["results"]).compactMap { row -> UnitSearchCandidate? in
            guard let idInt = positive(row["id"]), ArtworkJSON.bool(row["adult"]) != true else { return nil }
            let title = text(row[titleKey])
            let original = text(row[origKey])
            guard let primary = title ?? original else { return nil }
            let posterPath = ArtworkJSON.string(row["poster_path"]).flatMap { TMDBClient.validPosterPath($0) ? $0 : nil }
            let backdropPath = ArtworkJSON.string(row["backdrop_path"]).flatMap { TMDBClient.validPosterPath($0) ? $0 : nil }
            let origLang = ArtworkJSON.string(row["original_language"]).flatMap { TMDBDetailLanguage.code($0) == nil ? nil : $0 }
            return UnitSearchCandidate(
                media: media,
                id: String(idInt),
                title: primary,
                originalTitle: original,
                year: ArtworkJSON.year(row[dateKey]),
                posterPath: posterPath,
                backdropPath: backdropPath,
                overview: text(row["overview"]),
                originalLanguage: origLang,
                genreIDs: PosterContentFacts.genreIDs(from: row["genre_ids"])
            )
        }
    }
}
