import Foundation

/// One answer of a service to a title search, as the match dialog lists it: no confidence rule applied, the user chooses.
public struct ArtworkSearchCandidate: Equatable, Sendable, Identifiable {
    public var service: ArtworkService
    public var providerID: String
    /// The title as the service gives it (the Chinese name where there is one).
    public var title: String
    public var year: Int?
    /// What the service says it is: a film, a series or an anime.
    public var kind: MediaKindGuess
    /// Where the poster is, already checked against the image host of the service.
    public var posterURL: URL
    /// TMDB only: flag and genre ids of the answer row, kept with the chosen candidate.
    public var contentFacts: PosterContentFacts?

    public var id: String { service.rawValue + ":" + providerID }
    public var serviceName: String { service.displayName }

    public init(service: ArtworkService, providerID: String, title: String, year: Int? = nil, kind: MediaKindGuess, posterURL: URL, contentFacts: PosterContentFacts? = nil) {
        self.service = service
        self.providerID = providerID
        self.title = title
        self.year = year
        self.kind = kind
        self.posterURL = posterURL
        self.contentFacts = contentFacts
    }
}

/// A provider that can list what its search finds and fetch the picture of one of those answers. The three online clients are.
public protocol ArtworkCandidateSearching: ArtworkProvider {
    /// The answers of the service's own title search (the same requests as an automatic match, nothing more is sent).
    /// At most `ArtworkCandidateLimit.perService` entries, those without a usable poster left out.
    func candidates(for query: ArtworkQuery) async throws -> [ArtworkSearchCandidate]
    /// The picture of one candidate, through the same queue as every other request.
    func poster(for candidate: ArtworkSearchCandidate) async throws -> ProviderPoster?
}

public enum ArtworkCandidateLimit {
    public static let perService = 8
}

/// Why a candidate search has no list.
public enum ArtworkCandidateState: Equatable, Sendable {
    /// The search ran (some services may have failed; see `failedServices`).
    case searched
    /// Online matching is switched off: nothing was asked.
    case matchingOff
    /// 记录播放历史 is off: nothing is identified, stored or asked, so the dialog asks nothing either.
    case historyOff
    /// Matching is on but no service can be asked for this kind (or none is installed).
    case noServices
}

public struct ArtworkCandidateSearch: Equatable, Sendable {
    public var state: ArtworkCandidateState
    public var candidates: [ArtworkSearchCandidate]
    /// Services that could not be asked (network trouble, rate limit); the others' answers are still listed.
    public var failedServices: [ArtworkService]
}

/// Why choosing a candidate did not work.
public enum ArtworkChoiceError: Error, Equatable, Sendable {
    case matchingOff
    case historyOff
    case noPicture
    case unusablePicture
    case storeFailed
}
