import Foundation

/// One related subject returned by Bangumi `GET /v0/subjects/{subject_id}/subjects` (OpenAPI v0 `v0_subject_relation`, A3).
public struct BangumiRelatedSubject: Codable, Equatable, Hashable, Sendable {
    public var id: Int
    /// Bangumi subject type (`2` = anime, `6` = real/live-action).
    public var type: Int
    public var name: String
    public var nameCN: String
    /// Relation string from Bangumi (`前传`, `续集`, `番外篇`, `衍生`, `总集篇`, …).
    public var relation: String
    /// Optional release year when supplied.
    public var year: Int?
    public var posterURL: URL?

    public init(id: Int, type: Int, name: String, nameCN: String = "", relation: String, year: Int? = nil, posterURL: URL? = nil) {
        self.id = id
        self.type = type
        self.name = name
        self.nameCN = nameCN
        self.relation = relation
        self.year = year
        self.posterURL = posterURL
    }

    public var preferredTitle: String {
        let cn = nameCN.trimmingCharacters(in: .whitespacesAndNewlines)
        return cn.isEmpty ? name.trimmingCharacters(in: .whitespacesAndNewlines) : cn
    }

    public var alternateTitle: String? {
        let cn = nameCN.trimmingCharacters(in: .whitespacesAndNewlines)
        let orig = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return (!cn.isEmpty && !orig.isEmpty && cn != orig) ? orig : nil
    }
}

/// Bangumi (api.bgm.tv; pictures from lain.bgm.tv): one POST subject search per title, the Chinese name preferred, anime
/// first. The request carries the cleaned title and the subject types that fit the kind; the year is used on this side
/// only. Entries Bangumi marks `nsfw` are never used.
public struct BangumiClient: OnlineArtworkClient, OnlineArtworkMatchGating {
    public let service = ArtworkService.bangumi
    public let queue: ArtworkRequestQueue
    public let clock: any ArtworkClock
    public let userAgent: String

    public init(queue: ArtworkRequestQueue, clock: any ArtworkClock = SystemArtworkClock(), userAgent: String) {
        self.queue = queue
        self.clock = clock
        self.userAgent = userAgent
    }

    /// Bangumi subject types: 2 anime, 6 live action.
    static func subjectTypes(for kind: MediaKindGuess) -> [Int] {
        switch kind {
        case .anime: return [2]
        case .series, .film: return [6, 2]
        case .unknown: return [2, 6]
        }
    }

    static func requestBody(for query: ArtworkQuery, title: String? = nil) -> Data? {
        let body: [String: Any] = ["keyword": cleanedTitle(title ?? query.title), "filter": ["type": subjectTypes(for: query.kind), "nsfw": false] as [String: Any]]
        return try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    static func kindMatches(_ kind: MediaKindGuess, type: Int?, platform: String?) -> Bool {
        switch kind {
        case .anime: return type == 2
        case .series, .unknown: return type == 2 || type == 6
        case .film:
            if type == 6 { return true }
            guard type == 2 else { return false }
            let text = (platform ?? "").lowercased()
            return text.contains("剧场版") || text.contains("电影") || text.contains("movie")  // l10n-ignore
        }
    }

    /// A subject that is an anime film (a theatrical or movie platform) is a film for the year rule; every other subject is a series.
    static func isSeries(type: Int?, platform: String?) -> Bool {
        guard type == 2 else { return true }
        let text = (platform ?? "").lowercased()
        return !(text.contains("剧场版") || text.contains("电影") || text.contains("movie"))  // l10n-ignore
    }

    public func match(for query: ArtworkQuery) async throws -> ArtworkMatch? {
        try await match(for: query, maySend: nil)
    }

    func match(for query: ArtworkQuery, maySend: (@Sendable () async -> Bool)?) async throws -> ArtworkMatch? {
        guard !Self.cleanedTitle(query).isEmpty, let url = ArtworkURL.make(host: service.apiHost, path: "/v0/search/subjects", query: [("limit", "10")]) else { return nil }
        // The title, and once more the alternate title when the first answer holds no acceptable candidate.
        for title in query.titles {
            guard let body = Self.requestBody(for: query, title: title) else { continue }
            let root = try await fetchJSON(url, method: "POST", body: body, maySend: maySend)
            guard let object = root as? [String: Any], let rows = object["data"] as? [Any] else { throw ArtworkOnlineError.badResponse }
            if let match = Self.choose(from: rows, for: query, service: service) { return match }
        }
        return nil
    }

    /// What the service's search answers, for the match dialog: the same request as `match`, without the confidence rule.
    public func candidates(for query: ArtworkQuery) async throws -> [ArtworkSearchCandidate] {
        guard !Self.cleanedTitle(query).isEmpty, let url = ArtworkURL.make(host: service.apiHost, path: "/v0/search/subjects", query: [("limit", "10")]) else { return [] }
        for title in query.titles {
            guard let body = Self.requestBody(for: query, title: title) else { continue }
            let root = try await fetchJSON(url, method: "POST", body: body)
            guard let object = root as? [String: Any], let rows = object["data"] as? [Any] else { throw ArtworkOnlineError.badResponse }
            let found = Self.candidates(from: rows, service: service)
            if !found.isEmpty { return found }
        }
        return []
    }

    static func candidates(from rows: [Any], service: ArtworkService) -> [ArtworkSearchCandidate] {
        var list: [ArtworkSearchCandidate] = []
        for case let row as [String: Any] in rows {
            guard let id = ArtworkJSON.int(row["id"]), ArtworkJSON.bool(row["nsfw"]) != true else { continue }
            guard let name = [ArtworkJSON.string(row["name_cn"]), ArtworkJSON.string(row["name"])].compactMap({ $0 }).first else { continue }
            let images = row["images"] as? [String: Any]
            guard let poster = ["large", "common", "medium"].compactMap({ ArtworkJSON.string(images?[$0]) }).compactMap({ ArtworkNetworkPolicy.imageURL(from: $0, service: service) }).first else { continue }
            let type = ArtworkJSON.int(row["type"]), platform = ArtworkJSON.string(row["platform"])
            let kind: MediaKindGuess = type == 2 ? (isSeries(type: type, platform: platform) ? .anime : .film) : .series
            list.append(ArtworkSearchCandidate(service: service, providerID: String(id), title: name, year: ArtworkJSON.year(row["date"]), kind: kind, posterURL: poster))
            if list.count == ArtworkCandidateLimit.perService { break }
        }
        return list
    }

    /// Reads the rows defensively and applies the confidence rule. Exposed for tests.
    static func choose(from rows: [Any], for query: ArtworkQuery, service: ArtworkService) -> ArtworkMatch? {
        var candidates: [ArtworkCandidate] = []
        var shown: [String: (String, Int?)] = [:]
        for case let row as [String: Any] in rows {
            guard let id = ArtworkJSON.int(row["id"]), ArtworkJSON.bool(row["nsfw"]) != true else { continue }
            let chinese = ArtworkJSON.string(row["name_cn"]), original = ArtworkJSON.string(row["name"])
            let names = [chinese, original].compactMap { $0 }
            guard !names.isEmpty else { continue }
            let images = row["images"] as? [String: Any]
            let image = ["large", "common", "medium"].compactMap { ArtworkJSON.string(images?[$0]) }.first
            let year = ArtworkJSON.year(row["date"])
            let type = ArtworkJSON.int(row["type"]), platform = ArtworkJSON.string(row["platform"])
            candidates.append(ArtworkCandidate(providerID: String(id), names: names, year: year, imageText: image,
                                               kindMatches: kindMatches(query.kind, type: type, platform: platform), isSeries: query.kind == .film ? false : isSeries(type: type, platform: platform)))
            shown[String(id)] = (names[0], year)
        }
        // A candidate without a usable picture is no candidate.
        let usable = candidates.filter { $0.imageText.flatMap { ArtworkNetworkPolicy.imageURL(from: $0, service: service) } != nil }
        guard let best = ArtworkTitleMatcher.best(for: query, among: usable),
              let url = best.candidate.imageText.flatMap({ ArtworkNetworkPolicy.imageURL(from: $0, service: service) }) else { return nil }
        let title = shown[best.candidate.providerID]
        return ArtworkMatch(provider: service.rawValue, providerID: best.candidate.providerID, title: title?.0 ?? best.candidate.names[0], year: title?.1,
                            imageURL: url, similarity: best.similarity)
    }

    /// Fetches related subjects via Bangumi OpenAPI v0 `GET /v0/subjects/{subject_id}/subjects` (A3).
    /// Returns an empty list on 404; throws on transport/rate-limit errors so callers do not cache transient errors as misses.
    public func relatedSubjects(subjectID: String, maySend: (@Sendable () async -> Bool)? = nil) async throws -> [BangumiRelatedSubject] {
        guard TMDBClient.validDetailProviderID(subjectID),
              let url = ArtworkURL.make(host: service.apiHost, path: "/v0/subjects/\(subjectID)/subjects") else {
            throw ArtworkOnlineError.badResponse
        }
        let request = ArtworkHTTPRequest(
            service: service,
            url: url,
            method: "GET",
            headers: ["User-Agent": userAgent, "Accept": "application/json"],
            followsRedirects: false
        )
        do {
            let response = try await queue.send(request, maySend: maySend)
            guard let rows = ArtworkJSON.root(response.body) as? [Any] else {
                throw ArtworkOnlineError.badResponse
            }
            return Self.parseRelatedSubjects(from: rows, service: service)
        } catch ArtworkOnlineError.http(404) {
            return []
        }
    }

    /// Parses `v0_subject_relation` array rows defensively. Exposed for tests.
    static func parseRelatedSubjects(from rows: [Any], service: ArtworkService = .bangumi) -> [BangumiRelatedSubject] {
        var out: [BangumiRelatedSubject] = []
        var seen = Set<Int>()
        for case let row as [String: Any] in rows {
            guard let id = ArtworkJSON.int(row["id"]), id > 0,
                  let type = ArtworkJSON.int(row["type"]),
                  let relation = ArtworkJSON.string(row["relation"]),
                  seen.insert(id).inserted else { continue }
            let name = ArtworkJSON.string(row["name"]) ?? ""
            let nameCN = ArtworkJSON.string(row["name_cn"]) ?? ""
            guard !name.isEmpty || !nameCN.isEmpty else { continue }
            let images = row["images"] as? [String: Any]
            let imageText = ["large", "common", "medium", "small", "grid"]
                .compactMap { ArtworkJSON.string(images?[$0]) }
                .first ?? ArtworkJSON.string(row["image"])
            let posterURL = imageText.flatMap { ArtworkNetworkPolicy.imageURL(from: $0, service: service) }
            let year = ArtworkJSON.year(row["date"])
            out.append(BangumiRelatedSubject(
                id: id,
                type: type,
                name: name,
                nameCN: nameCN,
                relation: relation,
                year: year,
                posterURL: posterURL
            ))
        }
        return out
    }
}
