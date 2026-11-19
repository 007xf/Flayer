import Foundation

/// One request of a short-link resolution: the status and the `Location` header, never a redirect followed.
public protocol LinkRedirectTransport: Sendable {
    /// Requests `url` once without following redirects, without cookies and without credentials.
    func request(_ url: URL) async throws -> (status: Int, location: String?)
}

/// Resolves a platform's redirector (b23.tv, v.douyin.com) to the page it points at. The chain is followed
/// by hand, a few hops at most, and only to the platform's own domains; no cookie is ever sent.
public struct ShortLinkResolver: Sendable {
    public static let maximumHops = 4
    private let transport: any LinkRedirectTransport
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    public let timeout: TimeInterval

    public init(
        transport: any LinkRedirectTransport = URLSessionRedirectTransport(),
        timeout: TimeInterval = 8,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { remaining in
            try await Task.sleep(nanoseconds: UInt64(max(0.05, remaining) * 1_000_000_000))
        }
    ) {
        self.transport = transport
        self.timeout = timeout.isFinite ? max(0.5, min(30, timeout)) : 8
        self.now = now
        self.sleep = sleep
    }

    /// The cleaned address the short link leads to. A link that is not a short link is returned unchanged.
    public func resolve(_ url: URL) async throws -> URL {
        guard case .shortLink(let platform) = LinkClassifier.classify(url) else { return url }
        let deadline = now().addingTimeInterval(timeout)
        var current = try LiveURLPolicy.validatedURL(url.absoluteString)
        for _ in 0...Self.maximumHops {
            try Task.checkCancellation()
            guard deadline > now() else { throw LiveResolverError.timedOut }
            let response: (status: Int, location: String?)
            let target = current, transport = self.transport
            do { response = try await withDeadline(deadline) { try await transport.request(target) } }
            catch is CancellationError { throw LiveResolverError.cancelled }
            catch let error as LiveResolverError { throw error }
            catch { throw LiveResolverError.shortLinkFailed }
            // A redirector that does not redirect has nothing to resolve.
            guard (300...399).contains(response.status) else { throw LiveResolverError.shortLinkFailed }
            guard let location = response.location, let next = URL(string: location, relativeTo: current)?.absoluteURL,
                  let validated = try? LiveURLPolicy.validatedURL(next.absoluteString) else { throw LiveResolverError.shortLinkFailed }
            // Only the platform's own domains: a redirector that points elsewhere is never followed.
            guard let host = validated.host, LinkPlatforms.owns(platformID: platform, host: host) else { throw LiveResolverError.redirectNotAllowed }
            current = validated
            if case .shortLink = LinkClassifier.classify(current) { continue }
            return try Self.cleaned(current)
        }
        throw LiveResolverError.shortLinkFailed
    }

    private static func cleaned(_ url: URL) throws -> URL {
        switch LinkExtractor.extract(from: url.absoluteString) {
        case .address(let clean): return clean
        case .rejected(let error): throw error
        case .noAddress: throw LiveResolverError.shortLinkFailed
        }
    }

    private func withDeadline<T: Sendable>(_ deadline: Date, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await sleep(deadline.timeIntervalSince(now()))
                throw LiveResolverError.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw LiveResolverError.shortLinkFailed }
            return first
        }
    }
}

/// An ephemeral URLSession with no cookie storage, no cache and no automatic redirect; the response body is
/// never read (the request is cancelled once the headers are in).
public struct URLSessionRedirectTransport: LinkRedirectTransport {
    public init() {}
    public func request(_ url: URL) async throws -> (status: Int, location: String?) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
        configuration.urlCache = nil; configuration.timeoutIntervalForRequest = 8; configuration.timeoutIntervalForResource = 8
        let reader = HeaderReader()
        let session = URLSession(configuration: configuration, delegate: reader, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue(LiveNativeUtilities.browserUserAgent, forHTTPHeaderField: "User-Agent")
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reader.start(task, continuation: $0) }
        } onCancel: { reader.cancel() }
    }

    private final class HeaderReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<(status: Int, location: String?), Error>?
        private var task: URLSessionDataTask?
        private var cancelled = false
        func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<(status: Int, location: String?), Error>) {
            lock.lock()
            if cancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
            self.task = task; self.continuation = continuation
            lock.unlock()
            task.resume()
        }
        func cancel() { lock.lock(); cancelled = true; let task = self.task; lock.unlock(); finish(.failure(CancellationError())); task?.cancel() }
        private func finish(_ result: Result<(status: Int, location: String?), Error>) {
            lock.lock(); let continuation = self.continuation; self.continuation = nil; lock.unlock()
            continuation?.resume(with: result)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            finish(.success((response.statusCode, response.value(forHTTPHeaderField: "Location"))))
            completionHandler(nil)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let http = response as? HTTPURLResponse
            finish(.success((http?.statusCode ?? 0, http?.value(forHTTPHeaderField: "Location"))))
            completionHandler(.cancel)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finish(.failure(error ?? LiveResolverError.shortLinkFailed))
        }
    }
}
