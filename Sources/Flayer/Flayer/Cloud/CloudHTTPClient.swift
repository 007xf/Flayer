import Foundation

extension CloudError {
    /// A transfer failure as a cloud error. The result carries no address.
    static func map(transferError error: Error, service: CloudService?) -> Error {
        if error is CancellationError { return error }
        switch error as? BoundedHTTPTransfer.TransferError {
        case .tooLarge?: return CloudError(.tooLarge, service: service)
        case .redirectRefused?: return CloudError(.redirectRefused, service: service)
        case .timeout?: return CloudError(.timeout, service: service)
        case .invalidResponse?: return CloudError(.invalidResponse, service: service)
        default: return CloudError(.network, service: service)
        }
    }

    /// The category of a non-success HTTP status.
    static func forStatus(_ status: Int, service: CloudService?, retryAfter: TimeInterval? = nil) -> CloudError {
        let category: Category
        switch status {
        case 401: category = .unauthorized
        case 403: category = .forbidden
        case 404, 410: category = .notFound
        case 408: category = .timeout
        case 429: category = .rateLimited
        case 500...599: category = .server
        case 400...499: category = .rejected
        default: category = .invalidResponse
        }
        return CloudError(category, status: status, service: service, retryAfter: retryAfter)
    }
}

/// One request of a cloud account.
struct CloudRequest: Sendable {
    enum Authorization: Sendable { case bearer, none }
    enum Redirects: Sendable, Equatable {
        /// Same scheme, host and port only.
        case sameOrigin
        /// The documented redirect of a download request: HTTPS to the request's own host and these hosts only. The
        /// `Authorization` header is removed before any request to another origin.
        case download(hosts: Set<String>)
    }

    var url: URL
    var method = "GET"
    var headers: [String: String] = [:]
    var body: Data?
    var authorization: Authorization = .bearer
    var redirects: Redirects = .sameOrigin
    /// Cap of the answer body.
    var maximumBytes = 4 * 1024 * 1024
    /// Statuses whose headers are enough (for example 200 on a one-byte Range probe).
    var discardBodyForStatuses: Set<Int> = []
    /// Optional cap on total `Retry-After` / rate-limit sleep for this request (nil = uncapped).
    var maximumRetryWait: TimeInterval? = nil

    init(url: URL, method: String = "GET", headers: [String: String] = [:], body: Data? = nil,
         authorization: Authorization = .bearer, redirects: Redirects = .sameOrigin, maximumBytes: Int = 4 * 1024 * 1024,
         discardBodyForStatuses: Set<Int> = [], maximumRetryWait: TimeInterval? = nil) {
        self.url = url; self.method = method; self.headers = headers; self.body = body
        self.authorization = authorization; self.redirects = redirects; self.maximumBytes = maximumBytes
        self.discardBodyForStatuses = discardBodyForStatuses; self.maximumRetryWait = maximumRetryWait
    }
}

struct CloudHTTPResponse: Sendable {
    let status: Int
    /// Header names lowercased.
    let headers: [String: String]
    let data: Data
}

/// The one HTTP client of the cloud drives, on `BoundedHTTPTransfer` (no cookies, no credential storage, body cap, timeout).
///
/// - Adds the bearer token of the account (not when the request says `.none`, as for a pre-authenticated download address).
/// - Refreshes once on 401 and repeats the request once.
/// - Retries at most three times on 429, and on 403 whose body names the reason `rateLimitExceeded` or `userRateLimitExceeded`
///   (Google), waiting `Retry-After` when given and 1, 2, 4 seconds otherwise.
/// - Follows same-origin redirects only (plus the documented redirect of a download request).
/// - Fails with a `CloudError`: a category and a localized message, never an address or a body.
struct CloudHTTPClient: Sendable {
    static let maximumRetries = 3

    let service: CloudService
    let tokens: any CloudAccessTokenProviding
    var clock: CloudClock = .system
    var timeout: TimeInterval = 30

    init(service: CloudService, tokens: any CloudAccessTokenProviding, clock: CloudClock = .system, timeout: TimeInterval = 30) {
        self.service = service; self.tokens = tokens; self.clock = clock; self.timeout = timeout
    }

    /// The answer of a 2xx status; any other status throws.
    func send(_ request: CloudRequest) async throws -> CloudHTTPResponse {
        var budget = request.maximumRetryWait
        return try await send(request, remainingRetryWait: &budget)
    }

    func send(_ request: CloudRequest, remainingRetryWait: inout TimeInterval?) async throws -> CloudHTTPResponse {
        guard Self.isHTTPAddress(request.url) else { throw CloudError(.rejected, service: service) }
        var token: String? = request.authorization == .bearer ? try await tokens.accessToken() : nil
        var refreshed = false
        var retries = 0
        while true {
            try Task.checkCancellation()
            let response = try await attempt(request, token: token)
            if (200...299).contains(response.status) { return response }
            if response.status == 401, let used = token, !refreshed {
                refreshed = true
                token = try await tokens.accessToken(replacing: used)
                continue
            }
            let retryAfter = Self.retryAfter(response, now: clock.now())
            let reasons = Self.googleForbiddenReasons(response, service: service)
            if response.status == 429 || !Self.rateLimitReasons.isDisjoint(with: reasons) {
                guard retries < Self.maximumRetries else {
                    throw CloudError(.rateLimited, status: response.status, service: service, retryAfter: retryAfter)
                }
                let wait = retryAfter ?? pow(2, Double(retries))
                if let remaining = remainingRetryWait {
                    guard wait <= remaining else {
                        throw CloudError(.rateLimited, status: response.status, service: service, retryAfter: retryAfter)
                    }
                    remainingRetryWait = remaining - wait
                }
                retries += 1
                try await clock.sleep(wait)
                continue
            }
            if reasons == ["insufficientFilePermissions"] {
                throw CloudError(.forbidden, status: response.status, service: service, retryAfter: retryAfter,
                                 filePermissionDenied: true)
            }
            throw CloudError.forStatus(response.status, service: service, retryAfter: retryAfter)
        }
    }

    /// `send`, decoded as JSON.
    func json<T: Decodable>(_ type: T.Type, _ request: CloudRequest, decoder: JSONDecoder = JSONDecoder()) async throws -> T {
        var budget = request.maximumRetryWait
        return try await json(type, request, decoder: decoder, remainingRetryWait: &budget)
    }

    func json<T: Decodable>(_ type: T.Type, _ request: CloudRequest, decoder: JSONDecoder = JSONDecoder(),
                            remainingRetryWait: inout TimeInterval?) async throws -> T {
        let response = try await send(request, remainingRetryWait: &remainingRetryWait)
        do { return try decoder.decode(T.self, from: response.data) } catch { throw CloudError(.invalidResponse, status: response.status, service: service) }
    }

    // MARK: One attempt

    private func attempt(_ request: CloudRequest, token: String?) async throws -> CloudHTTPResponse {
        var urlRequest = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        urlRequest.setValue(token.map { "Bearer " + $0 }, forHTTPHeaderField: "Authorization")
        let origin = request.url
        let policy: BoundedHTTPTransfer.RedirectPolicy
        switch request.redirects {
        case .sameOrigin:
            policy = .sameOrigin(maximum: 5)
        case .download(let hosts):
            var allowed = Set(hosts.map { $0.lowercased() })
            if let own = origin.host?.lowercased() { allowed.insert(own) }
            policy = .httpsHosts(allowed, maximum: 5)
        }
        let transfer = BoundedHTTPTransfer(
            configuration: Self.transferConfiguration(for: origin, timeout: timeout), maximumBytes: request.maximumBytes,
            redirects: policy, errorBodyLimit: service == .googleDrive ? 16 * 1024 : 0,
            discardBodyForStatuses: request.discardBodyForStatuses.union([401, 429]),
            prepareRedirect: { next in
                guard let url = next.url, Self.isHTTPAddress(url) else { throw BoundedHTTPTransfer.TransferError.redirectRefused }
                return Self.strippingCredentialsAcrossOrigins(next, from: origin, token: token)
            })
        do {
            let response = try await transfer.run(urlRequest)
            var headers: [String: String] = [:]
            for (name, value) in response.http.allHeaderFields {
                if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
            }
            return CloudHTTPResponse(status: response.http.statusCode, headers: headers, data: response.data)
        } catch {
            throw CloudError.map(transferError: error, service: service)
        }
    }

    /// Production requests use HTTPS. Plain HTTP is limited to the injected loopback endpoints.
    static func isHTTPAddress(_ url: URL) -> Bool {
        guard let host = url.host(percentEncoded: false)?.lowercased(),
              url.user == nil, url.password == nil, url.fragment == nil else { return false }
        switch url.scheme?.lowercased() {
        case "https": return !host.isEmpty
        case "http": return ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host)
        default: return false
        }
    }

    static func transferConfiguration(for url: URL, timeout: TimeInterval) -> URLSessionConfiguration {
        let configuration = BoundedHTTPTransfer.hardenedConfiguration(timeout: timeout)
        configuration.timeoutIntervalForResource = configuration.timeoutIntervalForRequest
        if url.scheme == "http" { configuration.connectionProxyDictionary = [:] }
        return configuration
    }

    /// A redirect to another origin never carries the bearer token; one to the same origin keeps it (URLSession may have dropped it).
    static func strippingCredentialsAcrossOrigins(_ request: URLRequest, from origin: URL, token: String? = nil) -> URLRequest {
        guard let next = request.url else { return request }
        let same = next.scheme?.lowercased() == origin.scheme?.lowercased() && next.host?.lowercased() == origin.host?.lowercased()
            && next.port == origin.port
        if same {
            guard let token, request.value(forHTTPHeaderField: "Authorization") == nil else { return request }
            var kept = request
            kept.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            return kept
        }
        var stripped = request
        stripped.setValue(nil, forHTTPHeaderField: "Authorization")
        return stripped
    }

    // MARK: Rate limits

    static let rateLimitReasons: Set<String> = ["rateLimitExceeded", "userRateLimitExceeded"]

    private static func googleForbiddenReasons(_ response: CloudHTTPResponse, service: CloudService) -> Set<String> {
        guard service == .googleDrive, response.status == 403,
              let object = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
              let error = object["error"] as? [String: Any] else { return [] }
        // Raw reasons are used only here. Errors exposed to callers contain no body or server text.
        return Set(["errors", "details"].flatMap { key in
            (error[key] as? [[String: Any]] ?? []).compactMap { $0["reason"] as? String }
        })
    }

    /// `Retry-After` as seconds: a number of seconds or an HTTP date.
    static func retryAfter(_ response: CloudHTTPResponse, now: Date) -> TimeInterval? {
        guard let value = response.headers["retry-after"]?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = UInt64(value) { return TimeInterval(seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }
}
