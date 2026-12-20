import Foundation

/// Request queue lane priority (D5.4, 070-decision §5): interactive page work takes the next slot ahead of
/// background poster/still work, which in turn takes priority ahead of lowest-priority enrichment (film collections).
public enum ArtworkRequestPriority: Int, Sendable, Equatable {
    case lowest = -1
    case background = 0
    case interactive = 1
}

/// Task-local lane binding so an opened page's requests run in `.interactive` without threading priority through every API.
public enum ArtworkRequestLane {
    @TaskLocal public static var current: ArtworkRequestPriority = .background
    /// Optional flight token so a coalesced background request can be promoted to `.interactive` when an interactive caller joins (N1).
    @TaskLocal public static var priorityToken: UUID? = nil
}

public struct ArtworkHTTPRequest: Equatable, Sendable {
    public var service: ArtworkService
    public var url: URL
    public var method = "GET"
    public var headers: [String: String]
    public var body: Data?
    /// A picture download (the larger body cap, dedicated CDN pool and image host apply) rather than a JSON API call.
    public var isImage: Bool
    /// Detail metadata uses exact API endpoints. A redirect must not carry its authenticated request elsewhere.
    public var followsRedirects: Bool
    /// Explicit priority override; nil inherits `ArtworkRequestLane.current`.
    public var priority: ArtworkRequestPriority?

    public init(service: ArtworkService, url: URL, method: String = "GET", headers: [String: String] = [:], body: Data? = nil,
                isImage: Bool = false, followsRedirects: Bool = true, priority: ArtworkRequestPriority? = nil) {
        self.service = service
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.isImage = isImage
        self.followsRedirects = followsRedirects
        self.priority = priority
    }
}

public struct ArtworkHTTPResponse: Sendable {
    public var status: Int
    public var body: Data
    public var retryAfter: String?

    public init(status: Int, body: Data = Data(), retryAfter: String? = nil) {
        self.status = status
        self.body = body
        self.retryAfter = retryAfter
    }
}

/// Sends one request. Tests install their own; the real one is `BoundedArtworkTransport`.
public protocol ArtworkTransport: Sendable {
    func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse
}

/// The real transport: one `BoundedHTTPTransfer` per request (HTTPS only, no cookies, no cache, no stored credentials,
/// capped body, redirects only between the two hosts of the service).
public struct BoundedArtworkTransport: ArtworkTransport {
    public init() {}

    public func send(_ request: ArtworkHTTPRequest) async throws -> ArtworkHTTPResponse {
        guard ArtworkNetworkPolicy.permits(request.url, service: request.service, isImage: request.isImage) else { throw ArtworkOnlineError.hostNotAllowed }
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        let configuration = BoundedHTTPTransfer.hardenedConfiguration(timeout: ArtworkNetworkPolicy.idleTimeout)
        configuration.timeoutIntervalForResource = ArtworkNetworkPolicy.totalTimeout
        let redirects: BoundedHTTPTransfer.RedirectPolicy = request.followsRedirects
            ? .httpsHosts(ArtworkNetworkPolicy.hosts(of: request.service), maximum: ArtworkNetworkPolicy.maximumRedirects) : .refuse
        let transfer = BoundedHTTPTransfer(configuration: configuration, maximumBytes: ArtworkNetworkPolicy.byteLimit(isImage: request.isImage), redirects: redirects)
        do {
            let response = try await transfer.run(urlRequest)
            return ArtworkHTTPResponse(status: response.http.statusCode, body: response.data, retryAfter: response.http.value(forHTTPHeaderField: "Retry-After"))
        } catch let error as BoundedHTTPTransfer.TransferError {
            switch error {
            case .tooLarge: throw ArtworkOnlineError.tooLarge
            case .redirectRefused: throw ArtworkOnlineError.redirectRefused
            case .timeout: throw ArtworkOnlineError.timeout
            case .invalidResponse: throw ArtworkOnlineError.badResponse
            case .network, .file: throw ArtworkOnlineError.network
            }
        }
    }
}

/// Time for the queue and the clients, so tests can move it by hand.
public protocol ArtworkClock: Sendable {
    func now() -> Date
    /// Returns when `date` has come (at once when it has).
    func sleep(until date: Date) async throws
}

public struct SystemArtworkClock: ArtworkClock {
    public init() {}
    public func now() -> Date { Date() }
    public func sleep(until date: Date) async throws {
        let seconds = date.timeIntervalSinceNow
        guard seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(min(seconds, 3_600) * 1_000_000_000))
    }
}

/// Counts the requests a lookup really sent, per service. A lookup binds one of these to its task; the queue adds to it
/// when a request goes out, so concurrent lookups never see each other's requests.
public final class ArtworkRequestTally: @unchecked Sendable {
    @TaskLocal public static var current: ArtworkRequestTally?
    private let lock = NSLock()
    private var counts: [ArtworkService: Int] = [:]

    public init() {}

    func add(_ service: ArtworkService) { lock.lock(); counts[service, default: 0] += 1; lock.unlock() }

    public var byService: [ArtworkService: Int] { lock.lock(); defer { lock.unlock() }; return counts }
    public var total: Int { byService.values.reduce(0, +) }
}

/// The one queue every poster request goes through.
///
/// - API requests: at most two requests per second for Bangumi/TVmaze (`minimumInterval` 0.5 s) and ten per second for
///   TMDB (`tmdbMinimumInterval` 0.1 s), with at most `maximumInFlight` (3) API requests in flight overall.
/// - Image CDN downloads (`isImage == true`): dedicated pool of `maximumImageInFlight` (6) concurrent requests with no
///   API rate spacing.
/// - Priority lanes: `.interactive` waiters always receive the next slot ahead of `.background` waiters.
/// - A 429 or 503 backs the service off: no request goes to it until the pause has passed (the `Retry-After` value, at
///   most `maximumBackoff` = 10 minutes; without one 30 s, doubling for each answer in a row). While it is backed off
///   requests fail at once with `backedOff`; the title is not marked as a miss.
/// - Nothing is sent when `isEnabled` says no (the privacy switch, UI-test and snapshot runs), checked again after any wait.
/// - Nothing is logged. The only record is a request counter per service.
public actor ArtworkRequestQueue {
    public static let minimumInterval: TimeInterval = 0.5
    public static let tmdbMinimumInterval: TimeInterval = 0.1
    public static let maximumInFlight = 3
    public static let maximumImageInFlight = 6
    public static let maximumBackoff: TimeInterval = 600
    public static let defaultBackoff: TimeInterval = 30

    private struct Waiter {
        let id: UUID
        let token: UUID?
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let transport: any ArtworkTransport
    private let clock: any ArtworkClock
    private let isEnabled: @Sendable () -> Bool
    private let interval: TimeInterval
    private let tmdbInterval: TimeInterval
    private let inFlightLimit: Int
    private let imageInFlightLimit: Int
    private var nextSlot: [ArtworkService: Date] = [:]
    private var backoff: [ArtworkService: Date] = [:]
    private var streaks: [ArtworkService: Int] = [:]
    private var inFlight = 0
    private var imageInFlight = 0
    private var interactiveWaiting: [Waiter] = []
    private var backgroundWaiting: [Waiter] = []
    private var lowestWaiting: [Waiter] = []
    private var interactiveImageWaiting: [Waiter] = []
    private var backgroundImageWaiting: [Waiter] = []
    private var lowestImageWaiting: [Waiter] = []
    private var promotedTokens: Set<UUID> = []

    // Synchronous, opt-in test signal after the waiter is in its actual lane. No request data.
    private var apiEnqueueHook: (@Sendable (ArtworkRequestPriority) -> Void)?
    func setAPIEnqueueHookForTesting(_ hook: @escaping @Sendable (ArtworkRequestPriority) -> Void) {
        apiEnqueueHook = hook
    }

    public private(set) var requestCounts: [ArtworkService: Int] = [:]

    public init(transport: any ArtworkTransport = BoundedArtworkTransport(), clock: any ArtworkClock = SystemArtworkClock(),
                minimumInterval: TimeInterval = ArtworkRequestQueue.minimumInterval,
                tmdbMinimumInterval: TimeInterval? = nil,
                maximumInFlight: Int = ArtworkRequestQueue.maximumInFlight,
                maximumImageInFlight: Int = ArtworkRequestQueue.maximumImageInFlight,
                isEnabled: @escaping @Sendable () -> Bool = { true }) {
        self.transport = transport
        self.clock = clock
        self.interval = minimumInterval
        self.tmdbInterval = tmdbMinimumInterval ?? (minimumInterval == ArtworkRequestQueue.minimumInterval ? Self.tmdbMinimumInterval : minimumInterval)
        self.inFlightLimit = max(1, maximumInFlight)
        self.imageInFlightLimit = max(1, maximumImageInFlight)
        self.isEnabled = isEnabled
    }

    public var totalRequests: Int { requestCounts.values.reduce(0, +) }

    private func spacing(for service: ArtworkService) -> TimeInterval {
        service == .tmdb ? tmdbInterval : interval
    }

    /// Whether the service is backed off at the moment (for tests and for the interface).
    public func isBackedOff(_ service: ArtworkService) -> Bool {
        guard let until = backoff[service] else { return false }
        return until > clock.now()
    }

    /// Promotes any queued background waiters belonging to `token` into the `.interactive` lane and remembers
    /// the promotion for subsequent requests under `token` (N1).
    public func promote(token: UUID) {
        promotedTokens.insert(token)
        var promotedAPI: [Waiter] = []
        backgroundWaiting.removeAll { waiter in
            if waiter.token == token {
                promotedAPI.append(waiter)
                return true
            }
            return false
        }
        lowestWaiting.removeAll { waiter in
            if waiter.token == token {
                promotedAPI.append(waiter)
                return true
            }
            return false
        }
        interactiveWaiting.append(contentsOf: promotedAPI)

        var promotedImages: [Waiter] = []
        backgroundImageWaiting.removeAll { waiter in
            if waiter.token == token {
                promotedImages.append(waiter)
                return true
            }
            return false
        }
        lowestImageWaiting.removeAll { waiter in
            if waiter.token == token {
                promotedImages.append(waiter)
                return true
            }
            return false
        }
        interactiveImageWaiting.append(contentsOf: promotedImages)
    }

    /// Releases a finished flight's promotion token.
    public func releasePromotion(token: UUID) {
        promotedTokens.remove(token)
    }

    /// Sends a request and returns an answer with a 2xx status. Everything else is an error that names no address.
    public func send(_ request: ArtworkHTTPRequest, maySend: (@Sendable () async -> Bool)? = nil) async throws -> ArtworkHTTPResponse {
        try Task.checkCancellation()
        guard isEnabled() else { throw ArtworkOnlineError.disabled }
        guard ArtworkNetworkPolicy.permits(request.url, service: request.service, isImage: request.isImage) else { throw ArtworkOnlineError.hostNotAllowed }
        if let maySend, !(await maySend()) { throw ArtworkOnlineError.disabled }
        let service = request.service
        let token = ArtworkRequestLane.priorityToken
        let priority: ArtworkRequestPriority = {
            if let explicit = request.priority { return explicit }
            if let token, promotedTokens.contains(token) { return .interactive }
            return ArtworkRequestLane.current
        }()
        if let until = backoff[service], until > clock.now() { throw ArtworkOnlineError.backedOff }

        if request.isImage {
            try await acquireImage(priority: priority, token: token)
            defer { releaseImage() }
            if let maySend, !(await maySend()) { throw ArtworkOnlineError.disabled }
            try Task.checkCancellation()
            guard isEnabled() else { throw ArtworkOnlineError.disabled }
            if let until = backoff[service], until > clock.now() { throw ArtworkOnlineError.backedOff }
            return try await performSend(request, service: service)
        } else {
            try await acquireAPI(priority: priority, token: token)
            defer { releaseAPI() }
            try Task.checkCancellation()
            guard isEnabled() else { throw ArtworkOnlineError.disabled }
            var now = clock.now()
            if let until = backoff[service], until > now { throw ArtworkOnlineError.backedOff }
            let start = max(now, nextSlot[service] ?? now)
            nextSlot[service] = start.addingTimeInterval(spacing(for: service))
            if start > now { try await clock.sleep(until: start) }
            if let maySend, !(await maySend()) { throw ArtworkOnlineError.disabled }
            try Task.checkCancellation()
            guard isEnabled() else { throw ArtworkOnlineError.disabled }
            now = clock.now()
            if let until = backoff[service], until > now { throw ArtworkOnlineError.backedOff }
            return try await performSend(request, service: service)
        }
    }

    private func performSend(_ request: ArtworkHTTPRequest, service: ArtworkService) async throws -> ArtworkHTTPResponse {
        requestCounts[service, default: 0] += 1
        ArtworkRequestTally.current?.add(service)
        let response = try await transport.send(request)
        switch response.status {
        case 200..<300:
            streaks[service] = 0
            return response
        case 429, 503:
            let streak = streaks[service, default: 0]
            streaks[service] = streak + 1
            let pause = Self.pause(retryAfter: response.retryAfter, streak: streak, now: clock.now())
            backoff[service] = clock.now().addingTimeInterval(pause)
            throw ArtworkOnlineError.rateLimited
        case 401, 403:
            throw ArtworkOnlineError.unauthorized
        default:
            throw ArtworkOnlineError.http(response.status)
        }
    }

    /// The pause after a 429 or 503: the `Retry-After` header (seconds or an HTTP date), capped; otherwise 30 s doubling.
    static func pause(retryAfter: String?, streak: Int, now: Date) -> TimeInterval {
        if let text = retryAfter?.trimmingCharacters(in: .whitespaces), !text.isEmpty {
            if let seconds = Double(text), seconds.isFinite { return min(maximumBackoff, max(1, seconds)) }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = formatter.date(from: text) { return min(maximumBackoff, max(1, date.timeIntervalSince(now))) }
        }
        return min(maximumBackoff, defaultBackoff * pow(2, Double(min(streak, 5))))
    }

    private func acquireAPI(priority: ArtworkRequestPriority, token: UUID?) async throws {
        if inFlight < inFlightLimit { inFlight += 1; return }
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let effective: ArtworkRequestPriority = (priority == .interactive || (token.map { promotedTokens.contains($0) } ?? false)) ? .interactive : priority
                let waiter = Waiter(id: id, token: token, continuation: continuation)
                switch effective {
                case .interactive: interactiveWaiting.append(waiter)
                case .background: backgroundWaiting.append(waiter)
                case .lowest: lowestWaiting.append(waiter)
                }
                apiEnqueueHook?(effective)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id, isImage: false) }
        }
    }

    private func releaseAPI() {
        if !interactiveWaiting.isEmpty {
            interactiveWaiting.removeFirst().continuation.resume()
        } else if !backgroundWaiting.isEmpty {
            backgroundWaiting.removeFirst().continuation.resume()
        } else if !lowestWaiting.isEmpty {
            lowestWaiting.removeFirst().continuation.resume()
        } else {
            inFlight -= 1
        }
    }

    private func acquireImage(priority: ArtworkRequestPriority, token: UUID?) async throws {
        if imageInFlight < imageInFlightLimit { imageInFlight += 1; return }
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let effective: ArtworkRequestPriority = (priority == .interactive || (token.map { promotedTokens.contains($0) } ?? false)) ? .interactive : priority
                let waiter = Waiter(id: id, token: token, continuation: continuation)
                switch effective {
                case .interactive: interactiveImageWaiting.append(waiter)
                case .background: backgroundImageWaiting.append(waiter)
                case .lowest: lowestImageWaiting.append(waiter)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id, isImage: true) }
        }
    }

    private func releaseImage() {
        if !interactiveImageWaiting.isEmpty {
            interactiveImageWaiting.removeFirst().continuation.resume()
        } else if !backgroundImageWaiting.isEmpty {
            backgroundImageWaiting.removeFirst().continuation.resume()
        } else if !lowestImageWaiting.isEmpty {
            lowestImageWaiting.removeFirst().continuation.resume()
        } else {
            imageInFlight -= 1
        }
    }

    private func cancelWaiter(id: UUID, isImage: Bool) {
        if isImage {
            if let idx = interactiveImageWaiting.firstIndex(where: { $0.id == id }) {
                interactiveImageWaiting.remove(at: idx).continuation.resume(throwing: CancellationError())
            } else if let idx = backgroundImageWaiting.firstIndex(where: { $0.id == id }) {
                backgroundImageWaiting.remove(at: idx).continuation.resume(throwing: CancellationError())
            } else if let idx = lowestImageWaiting.firstIndex(where: { $0.id == id }) {
                lowestImageWaiting.remove(at: idx).continuation.resume(throwing: CancellationError())
            }
        } else {
            if let idx = interactiveWaiting.firstIndex(where: { $0.id == id }) {
                interactiveWaiting.remove(at: idx).continuation.resume(throwing: CancellationError())
            } else if let idx = backgroundWaiting.firstIndex(where: { $0.id == id }) {
                backgroundWaiting.remove(at: idx).continuation.resume(throwing: CancellationError())
            } else if let idx = lowestWaiting.firstIndex(where: { $0.id == id }) {
                lowestWaiting.remove(at: idx).continuation.resume(throwing: CancellationError())
            }
        }
    }
}
