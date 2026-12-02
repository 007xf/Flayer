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
    func titleDetails(media: TMDBMediaType, providerID: String, language: String,
                      isAllowed: @escaping @Sendable () async -> Bool = { true }) async throws -> TMDBTitleDetails {
        guard Self.validDetailProviderID(providerID) else { throw ArtworkOnlineError.badResponse }
        let endpoint = "/3/\(media.rawValue)/\(providerID)"
        let preferred = TMDBDetailLanguage.interfaceCode(language)
        let title = try await localizedDetails(preferred: preferred, originalLanguage: nil, path: endpoint, isAllowed: isAllowed,
                                               parse: { try TMDBDetailJSON.title($0, media: media, providerID: providerID) },
                                               needsTranslation: { $0.needsTranslation }, originalLanguageOf: { $0.originalLanguage })
        guard var details = title else { throw ArtworkOnlineError.http(404) }
        if let credits = try await localizedDetails(preferred: preferred, originalLanguage: details.originalLanguage, path: endpoint + "/credits",
                                                     isAllowed: isAllowed,
                                                     parse: { TMDBDetailJSON.credits($0) }, needsTranslation: { $0.needsTranslation(media: media) }) {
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

    private func localizedDetails<Value: TMDBLocalized>(preferred: String, originalLanguage: String?, path: String,
                                                         isAllowed: @escaping @Sendable () async -> Bool,
                                                         parse: ([String: Any]) throws -> Value,
                                                         needsTranslation: (Value) -> Bool, originalLanguageOf: (Value) -> String? = { _ in nil }) async throws -> Value? {
        func read(_ language: String) async throws -> Value? {
            guard await isAllowed() else { throw ArtworkOnlineError.disabled }
            return try await detailJSON(path: path, language: language, maySend: isAllowed).map(parse)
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
    fileprivate var needsTranslation: Bool {
        title == nil || overview == nil || tagline == nil || genres.isEmpty || seasons.contains { $0.name == nil || $0.overview == nil }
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
    fileprivate var needsTranslation: Bool {
        name == nil || overview == nil || episodes.isEmpty || episodes.contains { $0.name == nil || $0.overview == nil }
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

    func needsTranslation(media: TMDBMediaType) -> Bool {
        cast.isEmpty || cast.contains { $0.character == nil } || (media == .movie && directors.isEmpty)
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

    fileprivate static func title(_ root: [String: Any], media: TMDBMediaType, providerID: String) throws -> TMDBTitleDetails {
        if let returnedID = root["id"], positive(returnedID) != Int(providerID) { throw ArtworkOnlineError.badResponse }
        let movie = media == .movie
        let genres = rows(root["genres"]).compactMap { row -> TMDBGenre? in
            guard let id = positive(row["id"]), let name = text(row["name"]) else { return nil }
            return TMDBGenre(id: id, name: name)
        }
        let vote = ArtworkJSON.bool(root["vote_average"]) == nil ? (root["vote_average"] as? NSNumber)?.doubleValue : nil
        let episodeRuntime = (root["episode_run_time"] as? [Any] ?? []).lazy.compactMap { positive($0) }.first
        return TMDBTitleDetails(title: text(root[movie ? "title" : "name"]), originalTitle: text(root[movie ? "original_title" : "original_name"]),
                                originalLanguage: ArtworkJSON.string(root["original_language"]).flatMap { TMDBDetailLanguage.code($0) == nil ? nil : $0 },
                                overview: text(root["overview"]), tagline: text(root["tagline"]), runtimeMinutes: movie ? positive(root["runtime"]) : episodeRuntime,
                                releaseDate: text(root[movie ? "release_date" : "first_air_date"]), voteAverage: vote.flatMap { (0...10).contains($0) ? $0 : nil },
                                genres: genres, productionCountries: productionCountries(root), creators: rows(root["created_by"]).compactMap(person),
                                seasons: movie ? [] : rows(root["seasons"]).compactMap(seasonSummary).sorted { $0.seasonNumber < $1.seasonNumber },
                                poster: image(root["poster_path"], .poster), backdrop: image(root["backdrop_path"], .backdrop))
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
        rows(root["results"]).compactMap { row -> TMDBMovieCandidate? in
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
}
