import Foundation

/// TVmaze (api.tvmaze.com; pictures from static.tvmaze.com): one show search per title (a second one with the alternate title when
/// the first finds nothing). TVmaze has no films, so a film is never asked about. The request carries the cleaned title only.
public struct TVmazeClient: OnlineArtworkClient, OnlineArtworkMatchGating {
    public let service = ArtworkService.tvmaze
    public let queue: ArtworkRequestQueue
    public let clock: any ArtworkClock
    public let userAgent: String

    public init(queue: ArtworkRequestQueue, clock: any ArtworkClock = SystemArtworkClock(), userAgent: String) {
        self.queue = queue
        self.clock = clock
        self.userAgent = userAgent
    }

    public func match(for query: ArtworkQuery) async throws -> ArtworkMatch? {
        try await match(for: query, maySend: nil)
    }

    func match(for query: ArtworkQuery, maySend: (@Sendable () async -> Bool)?) async throws -> ArtworkMatch? {
        guard query.kind != .film, !Self.cleanedTitle(query).isEmpty else { return nil }
        // The title, and once more the alternate title when the first answer holds no acceptable candidate.
        for title in query.titles {
            let text = Self.cleanedTitle(title)
            guard !text.isEmpty, let url = ArtworkURL.make(host: service.apiHost, path: "/search/shows", query: [("q", text)]) else { continue }
            let root = try await fetchJSON(url, maySend: maySend)
            guard let rows = root as? [Any] else { throw ArtworkOnlineError.badResponse }
            if let match = Self.choose(from: rows, for: query, service: service) { return match }
        }
        return nil
    }

    /// What the service's search answers, for the match dialog: the same request as `match`, without the confidence rule. TVmaze has
    /// no films, so a film search lists nothing.
    public func candidates(for query: ArtworkQuery) async throws -> [ArtworkSearchCandidate] {
        guard query.kind != .film, !Self.cleanedTitle(query).isEmpty else { return [] }
        for title in query.titles {
            let text = Self.cleanedTitle(title)
            guard !text.isEmpty, let url = ArtworkURL.make(host: service.apiHost, path: "/search/shows", query: [("q", text)]) else { continue }
            guard let rows = try await fetchJSON(url) as? [Any] else { throw ArtworkOnlineError.badResponse }
            let found = Self.candidates(from: rows, service: service)
            if !found.isEmpty { return found }
        }
        return []
    }

    static func candidates(from rows: [Any], service: ArtworkService) -> [ArtworkSearchCandidate] {
        var list: [ArtworkSearchCandidate] = []
        for case let row as [String: Any] in rows {
            guard let show = row["show"] as? [String: Any], let id = ArtworkJSON.int(show["id"]), let name = ArtworkJSON.string(show["name"]) else { continue }
            let image = show["image"] as? [String: Any]
            guard let poster = ["original", "medium"].compactMap({ ArtworkJSON.string(image?[$0]) }).compactMap({ ArtworkNetworkPolicy.imageURL(from: $0, service: service) }).first else { continue }
            list.append(ArtworkSearchCandidate(service: service, providerID: String(id), title: name, year: ArtworkJSON.year(show["premiered"]), kind: .series, posterURL: poster))
            if list.count == ArtworkCandidateLimit.perService { break }
        }
        return list
    }

    static func choose(from rows: [Any], for query: ArtworkQuery, service: ArtworkService) -> ArtworkMatch? {
        var candidates: [ArtworkCandidate] = []
        var shown: [String: (String, Int?)] = [:]
        for case let row as [String: Any] in rows {
            guard let show = row["show"] as? [String: Any], let id = ArtworkJSON.int(show["id"]), let name = ArtworkJSON.string(show["name"]) else { continue }
            let image = show["image"] as? [String: Any]
            let picture = ["original", "medium"].compactMap { ArtworkJSON.string(image?[$0]) }.first
            let year = ArtworkJSON.year(show["premiered"])
            candidates.append(ArtworkCandidate(providerID: String(id), names: [name], year: year, imageText: picture, kindMatches: true, isSeries: true))
            shown[String(id)] = (name, year)
        }
        let usable = candidates.filter { $0.imageText.flatMap { ArtworkNetworkPolicy.imageURL(from: $0, service: service) } != nil }
        guard let best = ArtworkTitleMatcher.best(for: query, among: usable),
              let url = best.candidate.imageText.flatMap({ ArtworkNetworkPolicy.imageURL(from: $0, service: service) }) else { return nil }
        return ArtworkMatch(provider: service.rawValue, providerID: best.candidate.providerID, title: shown[best.candidate.providerID]?.0 ?? best.candidate.names[0],
                            year: shown[best.candidate.providerID]?.1, imageURL: url, similarity: best.similarity)
    }
}
