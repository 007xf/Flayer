import Foundation

/// The only things an online provider is ever told about a title. No path, no raw file name, no hash of the
/// file, no account detail.
public struct ArtworkQuery: Equatable, Sendable {
    public var title: String
    /// The second title of a dual-title name ("中文名 / English Name"). Matched against a candidate's names like the
    /// first, and asked for once when the first title finds nothing.
    public var alternateTitle: String?
    public var year: Int?
    public var kind: MediaKindGuess
    /// Explicit ids from the name or an NFO file (`tmdb`, `imdb`, `tvdb`, `bangumi`).
    public var providerIDs: [String: String]
    /// Composite folder context (`<enclosing> <unit>`) when the title came from a subfolder under a series root (D2.4).
    public var composite: CompositeTitleContext? = nil

    public init(title: String, alternateTitle: String? = nil, year: Int? = nil, kind: MediaKindGuess = .unknown,
                providerIDs: [String: String] = [:], composite: CompositeTitleContext? = nil) {
        self.title = title
        self.alternateTitle = alternateTitle
        self.year = year
        self.kind = kind
        self.providerIDs = providerIDs
        self.composite = composite
    }
}

/// A picture an online provider found (the raw bytes; the resolver validates and scales them like any other image).
public struct ProviderPoster: Sendable {
    public var data: Data
    public var provider: String
    public var providerID: String
    /// When the picture must be fetched again (TMDB allows six months at most); nil keeps it.
    public var expiresAt: Date?
    /// What the provider's answer said about the title (TMDB: movie / tv flag and genre ids); nil for the others.
    public var contentFacts: PosterContentFacts?
    /// Localized title as returned by the provider (stored on `artwork.matched_title`).
    public var title: String?
    /// Release or first-air year as returned by the provider (stored on `artwork.matched_year`).
    public var year: Int?
    /// Provider poster path or URL (cached in `online_match_cache`, D5.2).
    public var posterPath: String?
    /// Provider backdrop path (cached in `online_match_cache`, D5.5).
    public var backdropPath: String?
    /// Provider overview text from search response (D5.5).
    public var overview: String?
    /// Provider original language code from search response.
    public var originalLanguage: String?

    public init(data: Data, provider: String, providerID: String, expiresAt: Date? = nil,
                contentFacts: PosterContentFacts? = nil, title: String? = nil, year: Int? = nil,
                posterPath: String? = nil, backdropPath: String? = nil, overview: String? = nil,
                originalLanguage: String? = nil) {
        self.data = data
        self.provider = provider
        self.providerID = providerID
        self.expiresAt = expiresAt
        self.contentFacts = contentFacts
        self.title = title
        self.year = year
        self.posterPath = posterPath
        self.backdropPath = backdropPath
        self.overview = overview
        self.originalLanguage = originalLanguage
    }
}

/// The contract of the online providers (`BangumiClient`, `TVmazeClient`, `TMDBClient`). The resolver and the producer are
/// built with none, so by default they cannot make a request.
public protocol ArtworkProvider: Sendable {
    /// Stable short name stored in the artwork record (`bangumi`, `tvmaze`, `tmdb`).
    var identifier: String { get }
    /// False when the provider cannot be asked at the moment (TMDB after a 401 in this session). Such a provider is
    /// skipped without being counted as a miss.
    var isAvailable: Bool { get }
    /// The best match above the provider's own confidence rule, or nil for "no match". A thrown error means the
    /// answer is unknown (network trouble, rate limit) and is not remembered as a miss. `ArtworkOnlineError.unavailable`
    /// and `.disabled` mean "skipped": nothing was asked.
    func poster(for query: ArtworkQuery) async throws -> ProviderPoster?
}

public extension ArtworkProvider {
    var isAvailable: Bool { true }
}

/// Which providers are asked, in which order (brief section 4). Providers that are not installed are skipped.
public enum ArtworkProviderChain {
    public static func order(for kind: MediaKindGuess) -> [String] {
        switch kind {
        case .anime: return ["bangumi", "tmdb"]
        case .film: return ["tmdb", "bangumi"]
        case .series, .unknown: return ["tmdb", "tvmaze", "bangumi"]
        }
    }
}
