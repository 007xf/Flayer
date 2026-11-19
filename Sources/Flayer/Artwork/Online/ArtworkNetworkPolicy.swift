import Foundation

/// The three online services and the only hosts Flayer talks to for each of them.
public enum ArtworkService: String, CaseIterable, Sendable, Hashable {
    case bangumi, tvmaze, tmdb

    /// Exact host names, no sub-domains and no suffix matching: `evil.api.bgm.tv` and `api.bgm.tv.example.com` are not
    /// `api.bgm.tv`.
    public var apiHost: String {
        switch self {
        case .bangumi: return "api.bgm.tv"
        case .tvmaze: return "api.tvmaze.com"
        case .tmdb: return "api.themoviedb.org"
        }
    }

    public var imageHost: String {
        switch self {
        case .bangumi: return "lain.bgm.tv"
        case .tvmaze: return "static.tvmaze.com"
        case .tmdb: return "image.tmdb.org"
        }
    }

    public var displayName: String {
        switch self {
        case .bangumi: return "Bangumi"
        case .tvmaze: return "TVmaze"
        case .tmdb: return "TMDB"
        }
    }
}

/// The network rules of the poster services, in one place: every client and the image download go through them.
///
/// - HTTPS only; a service that hands out an `http://` image address gets it upgraded to `https://`, never fetched as
///   plain HTTP.
/// - A request goes to the API host or the image host of its own service and to nothing else (exact host names).
/// - Redirects are followed only between those two hosts, at most twice, over HTTPS.
/// - Bodies are capped: 2 MiB for a JSON answer (a search answer is some tens of KB), 8 MiB for a picture (the same
///   limit the image normaliser enforces).
public enum ArtworkNetworkPolicy {
    public static let jsonByteLimit = 2 * 1024 * 1024
    public static let imageByteLimit = 8 * 1024 * 1024
    public static let maximumRedirects = 2
    public static let idleTimeout: TimeInterval = 15
    public static let totalTimeout: TimeInterval = 40

    public static func hosts(of service: ArtworkService) -> Set<String> { [service.apiHost, service.imageHost] }

    public static func byteLimit(isImage: Bool) -> Int { isImage ? imageByteLimit : jsonByteLimit }

    /// Whether `url` may be requested for `service`: HTTPS, the exact API host (or the image host for a picture), no
    /// credentials in the address, no port other than the default one.
    public static func permits(_ url: URL, service: ArtworkService, isImage: Bool) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(),
              parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443 else { return false }
        return host == (isImage ? service.imageHost : service.apiHost)
    }

    /// The address of a picture a service named: `http` becomes `https`, then it must be on the service's image host.
    /// Protocol-relative (`//host/path`) addresses are read as HTTPS. Anything else is refused.
    public static func imageURL(from text: String, service: ArtworkService) -> URL? {
        var candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty, candidate.count <= 2048 else { return nil }
        if candidate.hasPrefix("//") { candidate = "https:" + candidate }
        if candidate.lowercased().hasPrefix("http://") { candidate = "https://" + candidate.dropFirst("http://".count) }
        guard let url = URL(string: candidate), permits(url, service: service, isImage: true) else { return nil }
        return url
    }
}

/// What can go wrong with an online lookup. The descriptions are fixed texts: they never carry an address, a header, a
/// body or a key.
public enum ArtworkOnlineError: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
    /// Online matching is switched off, or this is a UI-test or snapshot run.
    case disabled
    /// The provider cannot be asked at the moment (no key, or the service refused the key in this session).
    case unavailable
    case hostNotAllowed
    case redirectRefused
    case tooLarge
    case network
    case timeout
    /// 429 or 503: the service is backed off until the time passes. This is not an answer about the title.
    case rateLimited
    case backedOff
    case unauthorized
    case http(Int)
    case badResponse

    public var description: String {
        switch self {
        case .disabled: return "online poster matching is off"
        case .unavailable: return "the poster service is not available"
        case .hostNotAllowed: return "the address is not on the list of allowed hosts"
        case .redirectRefused: return "a redirect left the allowed hosts"
        case .tooLarge: return "the answer was larger than allowed"
        case .network: return "the network request failed"
        case .timeout: return "the network request timed out"
        case .rateLimited: return "the service asked for fewer requests"
        case .backedOff: return "the service is backed off"
        case .unauthorized: return "the service refused the credentials"
        case .http(let status): return "the service answered with status \(status)"
        case .badResponse: return "the answer could not be read"
        }
    }

    public var errorDescription: String? { description }
}
