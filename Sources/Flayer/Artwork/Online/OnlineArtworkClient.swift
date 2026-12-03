import Foundation

/// What a client found for a query: which service, its id for the title, the title and year as the service has them, and
/// where its picture is (already checked against the image host of the service).
public struct ArtworkMatch: Equatable, Sendable {
    public var provider: String
    public var providerID: String
    public var title: String
    public var year: Int?
    public var imageURL: URL
    public var similarity: Double
    /// TMDB only: the movie / tv flag and genre ids of the answer row (already in the response; nothing extra is requested).
    public var contentFacts: PosterContentFacts? = nil
    /// TMDB poster path (e.g. `"/abc.jpg"`), or nil for non-TMDB providers (which use `imageURL`).
    public var posterPath: String? = nil
    /// TMDB backdrop path (e.g. `"/wide.jpg"`) already present in `/search` results (D5.5).
    public var backdropPath: String? = nil
    /// Overview already present in `/search` results (D5.5).
    public var overview: String? = nil
    /// Original language code already present in `/search` results.
    public var originalLanguage: String? = nil
}

/// The part the three services share: a lookup that ends in a match, and the picture download that follows it. Every
/// request goes through the injected `ArtworkRequestQueue`, which carries the transport, the rate rules and the switch.
public protocol OnlineArtworkClient: ArtworkCandidateSearching {
    var service: ArtworkService { get }
    var queue: ArtworkRequestQueue { get }
    var clock: any ArtworkClock { get }
    /// `Flayer/<version> (+https://github.com/007xf/Flayer)`
    var userAgent: String { get }
    func match(for query: ArtworkQuery) async throws -> ArtworkMatch?
}

public extension OnlineArtworkClient {
    var identifier: String { service.rawValue }

    /// The match, then its picture. A picture the service no longer has (404) means "no poster from this service".
    func poster(for query: ArtworkQuery) async throws -> ProviderPoster? {
        guard let match = try await match(for: query) else { return nil }
        let data: Data
        do { data = try await fetchImage(at: match.imageURL) } catch ArtworkOnlineError.http(404) { return nil }
        return ProviderPoster(data: data, provider: identifier, providerID: match.providerID,
                              expiresAt: clock.now().addingTimeInterval(ArtworkExpiry.tmdb),
                              contentFacts: match.contentFacts, title: match.title, year: match.year,
                              posterPath: match.posterPath ?? match.imageURL.absoluteString,
                              backdropPath: match.backdropPath, overview: match.overview,
                              originalLanguage: match.originalLanguage)
    }

    /// The picture of a listed candidate (the same download as after an automatic match). Only the address the service gave is
    /// requested, and only when it is on the image host of this service.
    func poster(for candidate: ArtworkSearchCandidate) async throws -> ProviderPoster? {
        guard candidate.service == service else { return nil }
        let data: Data
        do { data = try await fetchImage(at: candidate.posterURL) } catch ArtworkOnlineError.http(404) { return nil }
        return ProviderPoster(data: data, provider: identifier, providerID: candidate.providerID,
                              expiresAt: clock.now().addingTimeInterval(ArtworkExpiry.tmdb),
                              contentFacts: candidate.contentFacts, title: candidate.title, year: candidate.year)
    }
}

/// Internal extension protocol for online clients that accept a per-request live policy gate (`maySend`)
/// re-checked by `ArtworkRequestQueue` after rate-limit sleeps and slot waits.
protocol OnlineArtworkMatchGating: OnlineArtworkClient {
    func match(for query: ArtworkQuery, maySend: (@Sendable () async -> Bool)?) async throws -> ArtworkMatch?
}

extension OnlineArtworkClient {
    func fetchImage(at url: URL, maySend: (@Sendable () async -> Bool)? = nil) async throws -> Data {
        let request = ArtworkHTTPRequest(service: service, url: url, headers: ["User-Agent": userAgent, "Accept": "image/jpeg,image/png,image/*;q=0.8"], isImage: true)
        let response = try await queue.send(request, maySend: maySend)
        guard !response.body.isEmpty else { throw ArtworkOnlineError.badResponse }
        return response.body
    }

    /// A JSON call. `body` is already encoded. Returns the parsed document, or throws `badResponse`.
    func fetchJSON(_ url: URL, method: String = "GET", body: Data? = nil, maySend: (@Sendable () async -> Bool)? = nil) async throws -> Any {
        var headers = ["User-Agent": userAgent, "Accept": "application/json"]
        if body != nil { headers["Content-Type"] = "application/json" }
        let response = try await queue.send(ArtworkHTTPRequest(service: service, url: url, method: method, headers: headers, body: body), maySend: maySend)
        guard let root = ArtworkJSON.root(response.body) else { throw ArtworkOnlineError.badResponse }
        return root
    }

    /// The query a service sees is cut to a sensible length.
    static func cleanedTitle(_ query: ArtworkQuery) -> String { cleanedTitle(query.title) }

    static func cleanedTitle(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
    }
}

enum ArtworkURL {
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// `https://host/path?name=value&...` with every value percent-encoded (a `+` or `&` in a title cannot change the
    /// meaning of the query).
    static func make(host: String, path: String, query: [(String, String)] = []) -> URL? {
        var text = "https://" + host + path
        if !query.isEmpty {
            text += "?" + query.map { name, value in
                name.addingPercentEncoding(withAllowedCharacters: unreserved)! + "=" + (value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")
            }.joined(separator: "&")
        }
        return URL(string: text)
    }
}
