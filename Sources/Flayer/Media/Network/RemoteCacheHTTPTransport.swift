import Foundation

struct RemoteCacheUpstream: Sendable, Equatable {
    enum Proxy: Sendable, Equatable {
        /// Follows `WebDAVClient.proxyURL` at the time of each request.
        case configured
        /// Uses a coordinator-supplied proxy URL (nil means no configured proxy).
        case override(URL?)

        var resolvedURL: URL? {
            let candidate: URL? = switch self {
            case .configured: WebDAVClient.proxyURL
            case .override(let url): url
            }
            return candidate?.host?.isEmpty == false ? candidate : nil
        }
    }

    /// Re-verifies the destination and returns the `Authorization` header value (or nil for an
    /// anonymous request) immediately before each same-origin hop. Compared by reference identity.
    struct Authorizer: Sendable, Equatable {
        // Only opt-in providers receive their own rejected request credential. Never persisted or logged.
        typealias Recovery = @Sendable (_ requestURL: URL, _ rejectedAuthorization: String) async throws -> Void
        private final class Box: Sendable {
            let run: @Sendable (URL) throws -> String?
            let onUnauthorized: Recovery?
            init(_ run: @escaping @Sendable (URL) throws -> String?, onUnauthorized: Recovery?) {
                self.run = run
                self.onUnauthorized = onUnauthorized
            }
        }

        private let box: Box

        let quarkFSReadScope: QuarkFSBridge.ReadScope?

        init(onUnauthorized: Recovery? = nil, quarkFSReadScope: QuarkFSBridge.ReadScope? = nil,
             _ run: @escaping @Sendable (URL) throws -> String?) {
            self.quarkFSReadScope = quarkFSReadScope
            box = Box(run, onUnauthorized: onUnauthorized)
        }

        var onUnauthorized: Recovery? { box.onUnauthorized }

        func callAsFunction(_ url: URL) throws -> String? {
            try box.run(url)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.box === rhs.box
        }
    }

    let url: URL
    let headers: [String: String]
    let proxy: Proxy
    let authorize: Authorizer?

    init(url: URL, headers: [String: String] = [:], proxy: Proxy = .configured,
         authorize: Authorizer? = nil) {
        self.url = url
        self.headers = headers
        self.proxy = proxy
        self.authorize = authorize
    }

    init(url: URL, headers: [String: String] = [:], proxy: Proxy = .configured,
         authorize: @escaping @Sendable (URL) throws -> String?) {
        self.init(url: url, headers: headers, proxy: proxy, authorize: Authorizer(authorize))
    }
}

enum RemoteCacheFetchError: Error, Equatable {
    case upstream, timedOut, unauthorized, invalidResponse, redirectRefused, changed, endedEarly
    case refreshFailed, nonNetwork, quarkFSReadRefused
}

/// Links an in-flight upstream attempt with its `RemoteCacheHostScheduler.Permit` and `Body`
/// cancellation callback so scheduler preemption (M6) can free a slot synchronously even while
/// the request is still awaiting headers or suspended.
final class RemoteCacheRequestHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var permit: RemoteCacheHostScheduler.Permit?
    private var cancelBody: (@Sendable () -> Void)?
    private var preemptionKind: RemoteCacheHostScheduler.PreemptionKind
    private var onPreemptHandler: (@Sendable () -> Void)?
    private var preempted = false
    private var cancelled = false

    init(kind: RemoteCacheHostScheduler.PreemptionKind,
         onPreempt: (@Sendable () -> Void)? = nil) {
        self.preemptionKind = kind
        self.onPreemptHandler = onPreempt
    }

    var wasPreempted: Bool { lock.withLock { preempted } }

    var kind: RemoteCacheHostScheduler.PreemptionKind { lock.withLock { preemptionKind } }

    func setPreemptionKind(_ kind: RemoteCacheHostScheduler.PreemptionKind) {
        let (currentPermit, aborted): (RemoteCacheHostScheduler.Permit?, Bool) = lock.withLock {
            preemptionKind = kind
            return (permit, preempted || cancelled)
        }
        if !aborted {
            currentPermit?.updatePreemption(kind, onPreempt: { [weak self] in self?.preempt() })
        }
    }

    func attach(permit: RemoteCacheHostScheduler.Permit) -> Bool {
        let (kind, aborted): (RemoteCacheHostScheduler.PreemptionKind, Bool) = lock.withLock {
            if preempted || cancelled { return (preemptionKind, true) }
            self.permit = permit
            return (preemptionKind, false)
        }
        if aborted {
            permit.release()
            return false
        }
        permit.updatePreemption(kind, onPreempt: { [weak self] in self?.preempt() })
        return true
    }

    func detachHop() {
        lock.withLock {
            permit = nil
            cancelBody = nil
        }
    }

    func attach(cancel: @escaping @Sendable () -> Void) {
        let shouldCancel = lock.withLock { () -> Bool in
            if preempted || cancelled { return true }
            cancelBody = cancel
            return false
        }
        if shouldCancel { cancel() }
    }

    func preempt() {
        let (cancel, notify): ((@Sendable () -> Void)?, (@Sendable () -> Void)?) = lock.withLock {
            guard !preempted else { return (nil, nil) }
            preempted = true
            let cancel = cancelBody
            cancelBody = nil
            permit = nil
            return (cancel, onPreemptHandler)
        }
        cancel?()
        notify?()
    }

    func cancel() {
        let cancel: (@Sendable () -> Void)? = lock.withLock {
            cancelled = true
            let cancel = cancelBody
            cancelBody = nil
            permit = nil
            onPreemptHandler = nil
            return cancel
        }
        cancel?()
    }
}

/// One exchange, with backpressure controlled by the consumer of the HTTP body.
struct RemoteCacheHTTPExchange: Sendable {
    let response: HTTPURLResponse
    let next: @Sendable () async throws -> Data?
    let cancel: @Sendable () -> Void
    let setSuspended: @Sendable (Bool) -> Void
    // Set by dispatch only on an authenticated 401 from the permitted origin.
    // The fetcher invokes it only before its single normal renewal + replay.
    var recoverUnauthorizedRequest: (@Sendable () async throws -> Void)? = nil
    // A raw transcription request has no Run to retain its cooperative preemption handle.
    var retainedTranscriptionHandle: RemoteCacheRequestHandle? = nil
    // Set only for the actual first-hop authenticated GET, never for redirects or a bare status.
    var quarkFSReadRefused = false
    // Set only for a verified first-hop playback GET. Never carry an origin's trust over a redirect.
    var quarkFSOriginRead = false

    init(response: HTTPURLResponse,
         next: @escaping @Sendable () async throws -> Data?,
         cancel: @escaping @Sendable () -> Void,
         setSuspended: @escaping @Sendable (Bool) -> Void = { _ in }) {
        self.response = response
        self.next = next
        self.cancel = cancel
        self.setSuspended = setSuspended
    }
}

struct RemoteCacheHTTPTransport: Sendable {
    private enum Sender: Sendable {
        case live(RemoteCacheSessionPool)
        case injected(@Sendable (URLRequest, RemoteCacheUpstream.Proxy) async throws -> RemoteCacheHTTPExchange)
    }
    private let sender: Sender

    init(send: @escaping @Sendable (URLRequest) async throws -> RemoteCacheHTTPExchange) {
        self.init(sendWithProxy: { request, _ in try await send(request) })
    }

    init(sendWithProxy: @escaping @Sendable (URLRequest, RemoteCacheUpstream.Proxy) async throws -> RemoteCacheHTTPExchange) {
        sender = .injected(sendWithProxy)
    }

    private init(pool: RemoteCacheSessionPool) {
        sender = .live(pool)
    }

    static let playerIdleTimeout: TimeInterval = 65
    static let backgroundIdleTimeout: TimeInterval = 30

    static func idleTimeout(for priority: RemoteCachePriority) -> TimeInterval {
        priority == .player ? playerIdleTimeout : backgroundIdleTimeout
    }

    /// Called by `Body.cancel()` right after it decided the cancellation under its lock; the argument is that body's
    /// `setSuspended`. Test seam only.
    typealias CancelSeam = @Sendable (_ setSuspended: @Sendable (Bool) -> Void) -> Void

    /// `dropDataCallbacksForTesting` is a test seam (default off, never passed by the app): the delegate then
    /// ignores `didReceive data`, so the library has the body bytes (task metrics) but none reach the reader.
    /// `afterCancelDecisionForTesting` is a test seam too (nil, never passed by the app): see `CancelSeam`.
    static func live(playerIdleTimeout: TimeInterval = RemoteCacheHTTPTransport.playerIdleTimeout,
                     backgroundIdleTimeout: TimeInterval = RemoteCacheHTTPTransport.backgroundIdleTimeout,
                     dropDataCallbacksForTesting: Bool = false,
                     afterCancelDecisionForTesting: CancelSeam? = nil) -> Self {
        Self(pool: RemoteCacheSessionPool(playerIdleTimeout: playerIdleTimeout,
                                          backgroundIdleTimeout: backgroundIdleTimeout,
                                          dropDataCallbacksForTesting: dropDataCallbacksForTesting,
                                          afterCancelDecisionForTesting: afterCancelDecisionForTesting))
    }

    var hostScheduler: RemoteCacheHostScheduler? {
        if case .live(let pool) = sender { return pool.scheduler }
        return nil
    }

    func registerPlayer(_ reader: UUID, at url: URL, exclusive: Bool = false) {
        if case .live(let pool) = sender, let origin = RemoteCacheHostScheduler.originKey(for: url) {
            pool.scheduler.register(reader, host: origin, exclusive: exclusive)
        }
    }

    func unregisterPlayer(_ reader: UUID) {
        if case .live(let pool) = sender { pool.scheduler.unregister(reader) }
    }

    func beginPlayerFirstByteWait(_ token: UUID, at url: URL) {
        if case .live(let pool) = sender, let origin = RemoteCacheHostScheduler.originKey(for: url) {
            pool.scheduler.beginPlayerFirstByteWait(token, host: origin)
        }
    }

    func endPlayerFirstByteWait(_ token: UUID) {
        if case .live(let pool) = sender { pool.scheduler.endPlayerFirstByteWait(token) }
    }

    func hostWaiterCount(for url: URL) -> Int {
        guard case .live(let pool) = sender, let origin = RemoteCacheHostScheduler.originKey(for: url) else { return 0 }
        return pool.scheduler.waiterCount(for: origin)
    }

    /// Builds the `URLSessionConfiguration` for `request`, applying `proxy` per request via
    /// `RemoteDriveProxyPolicy` (`WebDAVClient.applyProxy(_:to:for:)`): plain-http requests carrying
    /// `Authorization` get an empty proxy dictionary; all other requests honour `proxy` when set.
    /// Player requests use a 65 s idle timeout (above mpv's 60 s network-timeout); background stays 30 s (M2).
    static func sessionConfiguration(for request: URLRequest, proxy: URL?,
                                     timeout: TimeInterval = backgroundIdleTimeout) -> URLSessionConfiguration {
        let configuration = BoundedHTTPTransfer.hardenedConfiguration(timeout: timeout)
        // Large sequential bodies can play for hours without an idle interval.
        configuration.timeoutIntervalForResource = URLSessionConfiguration.ephemeral.timeoutIntervalForResource
        // The pool reserves a host slot before authorization and holds it until URLSession task
        // completion. Every session can therefore dispatch the newly checked request immediately.
        configuration.httpMaximumConnectionsPerHost = RemoteCacheHostScheduler.connectionLimit
        WebDAVClient.applyProxy(proxy, to: configuration, for: request)
        return configuration
    }

    /// Classifies an upstream transport error into `RemoteCacheFetchError`.
    /// Only genuine timeout, failed connection, lost connection, or DNS failure of the upstream
    /// request itself map to `.timedOut`/`.upstream` (retried and suppressing direct fallback).
    /// TLS trust errors, local URL/header errors, and unknown errors map to `.nonNetwork`.
    static func classifyTransportError(_ error: Error) -> RemoteCacheFetchError {
        if let fetchError = error as? RemoteCacheFetchError { return fetchError }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return .nonNetwork }
        switch ns.code {
        case NSURLErrorTimedOut:
            return .timedOut
        case NSURLErrorCannotConnectToHost,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorCannotFindHost,
             NSURLErrorDNSLookupFailed,
             NSURLErrorNotConnectedToInternet,
             NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff,
             NSURLErrorCallIsActive:
            return .upstream
        default:
            return .nonNetwork
        }
    }

    /// Re-verifies `upstream.authorize` against the clean origin URL (used at block boundaries inside a run, M7).
    static func verifyAuthorizer(_ upstream: RemoteCacheUpstream) throws {
        guard let authorize = upstream.authorize else { return }
        guard let components = URLComponents(url: upstream.url, resolvingAgainstBaseURL: true),
              let origin = cleanURL(components) else { throw RemoteCacheFetchError.nonNetwork }
        let fields = try originHeaders(upstream.headers, components: components)
        let hadAuthorization = fields["authorization"] != nil
        let value: String?
        do { value = try authorize(origin) }
        catch is CancellationError { throw CancellationError() }
        catch { throw RemoteCacheFetchError.unauthorized }
        if let value {
            guard !value.isEmpty,
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw RemoteCacheFetchError.unauthorized
            }
        } else if hadAuthorization {
            throw RemoteCacheFetchError.unauthorized
        }
    }

    /// Runs `verifyAuthorizer` off the caller's actor (and off the main thread) so slow process/socket
    /// checks never block other readers sharing the `RemoteRangeFetcher` actor (failures:F1).
    static func verifyAuthorizerOffActor(_ upstream: RemoteCacheUpstream) async throws {
        guard upstream.authorize != nil else { return }
        let task = Task.detached(priority: .utility) {
            try verifyAuthorizer(upstream)
        }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func open(_ upstream: RemoteCacheUpstream, method: String, range: String?,
              priority: RemoteCachePriority = .player, playerReader: UUID? = nil,
              firstByteToken: UUID? = nil,
              requestHandle: RemoteCacheRequestHandle? = nil,
              transcriptionScope: RemoteCacheHostScheduler.TranscriptionScope? = nil) async throws -> RemoteCacheHTTPExchange {
        guard let components = URLComponents(url: upstream.url, resolvingAgainstBaseURL: true),
              let origin = Self.cleanURL(components) else { throw RemoteCacheFetchError.nonNetwork }
        let fields = try Self.originHeaders(upstream.headers, components: components)
        let hadAuthorization = fields["authorization"] != nil
        var current = origin
        for hop in 0...4 {
            try Task.checkCancellation()
            if requestHandle?.wasPreempted == true { throw CancellationError() }
            let target = current
            let exchange = try await dispatch(to: target, proxy: upstream.proxy, priority: priority,
                                              playerReader: playerReader, firstByteToken: firstByteToken,
                                              requestHandle: requestHandle, transcriptionScope: transcriptionScope,
                                              quarkFSReadScope: hop == 0 && priority == .player ? upstream.authorize?.quarkFSReadScope : nil,
                                              onUnauthorized: Self.sameOrigin(origin, target) ? upstream.authorize?.onUnauthorized : nil) {
                try Task.checkCancellation()
                var request = URLRequest(url: target)
                request.httpMethod = method
                request.httpShouldHandleCookies = false
                if Self.sameOrigin(origin, target) {
                    var hopFields = fields
                    if let authorize = upstream.authorize {
                        let value: String?
                        do { value = try authorize(target) }
                        catch is CancellationError { throw CancellationError() }
                        catch { throw RemoteCacheFetchError.unauthorized }
                        if let value {
                            guard !value.isEmpty,
                                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                                throw RemoteCacheFetchError.unauthorized
                            }
                            hopFields["authorization"] = value
                        } else if hadAuthorization {
                            // An authenticated route must stay authenticated.
                            throw RemoteCacheFetchError.unauthorized
                        } else {
                            hopFields.removeValue(forKey: "authorization")
                        }
                    }
                    for (name, value) in hopFields { request.setValue(value, forHTTPHeaderField: name) }
                }
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                request.setValue(range, forHTTPHeaderField: "Range")
                return request
            }
            if Task.isCancelled || requestHandle?.wasPreempted == true {
                exchange.cancel()
                throw CancellationError()
            }
            guard [301, 302, 303, 307, 308].contains(exchange.response.statusCode) else { return exchange }
            exchange.cancel()
            requestHandle?.detachHop()
            guard hop < 4, let location = exchange.response.value(forHTTPHeaderField: "Location"),
                  let target = URL(string: location, relativeTo: current)?.absoluteURL,
                  let next = Self.redirect(target, from: current, origin: origin) else {
                throw RemoteCacheFetchError.redirectRefused
            }
            current = next
        }
        throw RemoteCacheFetchError.redirectRefused
    }

    private func dispatch(to target: URL, proxy: RemoteCacheUpstream.Proxy, priority: RemoteCachePriority,
                          playerReader: UUID?, firstByteToken: UUID?,
                          requestHandle: RemoteCacheRequestHandle?,
                          transcriptionScope: RemoteCacheHostScheduler.TranscriptionScope?,
                          quarkFSReadScope: QuarkFSBridge.ReadScope?,
                          onUnauthorized: RemoteCacheUpstream.Authorizer.Recovery?,
                          makeRequest: () throws -> URLRequest) async throws -> RemoteCacheHTTPExchange {
        let send: () async throws -> RemoteCacheHTTPExchange
        let request: URLRequest
        switch sender {
        case .live(let pool):
            guard let origin = RemoteCacheHostScheduler.originKey(for: target) else { throw RemoteCacheFetchError.nonNetwork }
            let onPreempt: (@Sendable () -> Void)? = requestHandle.map { handle in { @Sendable in handle.preempt() } }
            let permit: RemoteCacheHostScheduler.Permit
            if priority == .background, let transcriptionScope {
                permit = try await pool.scheduler.acquireTranscription(host: origin, scope: transcriptionScope, onPreempt: onPreempt)
            } else {
                permit = try await pool.scheduler.acquire(host: origin, priority: priority, playerReader: playerReader,
                                                          firstByteToken: firstByteToken, preemptionKind: requestHandle?.kind,
                                                          onPreempt: onPreempt)
            }
            if let requestHandle, !requestHandle.attach(permit: permit) {
                throw CancellationError()
            }
            do { request = try makeRequest() }
            catch {
                requestHandle?.detachHop()
                permit.release()
                throw error
            }
            send = { try await pool.send(request, proxy: proxy.resolvedURL, priority: priority,
                                         permit: permit, requestHandle: requestHandle) }
        case .injected(let handler):
            request = try makeRequest()
            send = { try await handler(request, proxy) }
        }
        do {
            var exchange = try await send()
            if transcriptionScope != nil { exchange.retainedTranscriptionHandle = requestHandle }
            if exchange.response.statusCode == 403, let quarkFSReadScope,
               exchange.response.url == target, QuarkFSBridge.readRefusal(for: request, status: 403) != nil,
               quarkFSReadScope(target) {
                exchange.quarkFSReadRefused = true
            }
            if let quarkFSReadScope, request.httpMethod == "GET",
               exchange.response.url == target, target.scheme == "http", target.host == "127.0.0.1",
               [200, 206, 503].contains(exchange.response.statusCode),
               let port = target.port, (1...65535).contains(port), target.user == nil, target.password == nil,
               let auth = request.value(forHTTPHeaderField: "Authorization"), auth.hasPrefix("Basic "), auth.count > 6,
               quarkFSReadScope(target) {
                exchange.quarkFSOriginRead = true
            }
            if exchange.response.statusCode == 401, let onUnauthorized,
               let issued = request.value(forHTTPHeaderField: "Authorization") {
                // Use the credential on this physical request, not the earlier resolution or
                // the manager's current token: either may have changed while this request was in flight.
                exchange.recoverUnauthorizedRequest = { try await onUnauthorized(target, issued) }
            }
            return exchange
        }
        catch is CancellationError { throw CancellationError() }
        catch let error as RemoteCacheFetchError { throw error }
        catch { throw Self.classifyTransportError(error) }
    }

    private static func originHeaders(_ headers: [String: String], components: URLComponents) throws -> [String: String] {
        let fieldName = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        let reserved: Set<String> = ["host", "range", "connection", "content-length", "transfer-encoding",
                                     "accept-encoding", "proxy-authorization", "upgrade", "te", "trailer",
                                     "if-range", "if-match", "if-none-match", "if-modified-since", "if-unmodified-since"]
        var fields: [String: String] = [:]
        for (name, value) in headers {
            guard !name.isEmpty, name.unicodeScalars.allSatisfy(fieldName.contains),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw RemoteCacheFetchError.nonNetwork
            }
            let lower = name.lowercased()
            if !reserved.contains(lower) { fields[lower] = value }
        }
        if let user = components.user, fields["authorization"] == nil {
            fields["authorization"] = "Basic " + Data((user + ":" + (components.password ?? "")).utf8).base64EncodedString()
        }
        return fields
    }

    private static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        let scheme = lhs.scheme?.lowercased()
        let port = scheme == "https" ? 443 : 80
        return scheme == rhs.scheme?.lowercased() && lhs.host?.lowercased() == rhs.host?.lowercased()
            && (lhs.port ?? port) == (rhs.port ?? port)
    }

    private static func cleanURL(_ components: URLComponents) -> URL? {
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.host?.isEmpty == false else { return nil }
        var cleaned = components
        cleaned.user = nil
        cleaned.password = nil
        cleaned.fragment = nil
        return cleaned.url
    }

    private static func redirect(_ target: URL, from current: URL, origin: URL) -> URL? {
        guard let components = URLComponents(url: target, resolvingAgainstBaseURL: true),
              components.user == nil, components.password == nil,
              let url = cleanURL(components),
              !(current.scheme?.lowercased() == "https" && url.scheme?.lowercased() == "http"),
              LoopbackAudioRelay.admits(url, origin: origin, current: current) else { return nil }
        return url
    }
}

/// Session pooling preserves HTTP keep-alive while applying per-request proxy policy: plain HTTP
/// carrying Authorization uses an unproxied session; other requests honour the configured proxy.
/// Sessions and their delegates are created only on the first network read.
private final class RemoteCacheSessionPool: @unchecked Sendable {
    private static let proxiedSessionLimit = 8

    private struct SessionGroup {
        let timeout: TimeInterval
        let dropData: Bool
        let cancelSeam: RemoteCacheHTTPTransport.CancelSeam?
        var unproxied: Session?
        var standard: Session?
        var proxied: [URL: Session] = [:]

        mutating func session(for request: URLRequest, mayProxy: Bool, activeProxy: URL?) -> (Session, Session?) {
            var evicted: Session?
            let session: Session
            if !mayProxy {
                if let unproxied { session = unproxied }
                else {
                    let created = Session(configuration: RemoteCacheHTTPTransport.sessionConfiguration(
                        for: request, proxy: activeProxy, timeout: timeout
                    ), dropData: dropData, cancelSeam: cancelSeam)
                    unproxied = created
                    session = created
                }
            } else if let activeProxy {
                if let existing = proxied[activeProxy] {
                    session = existing
                } else {
                    if proxied.count >= RemoteCacheSessionPool.proxiedSessionLimit, let oldestKey = proxied.keys.first {
                        evicted = proxied.removeValue(forKey: oldestKey)
                    }
                    let created = Session(configuration: RemoteCacheHTTPTransport.sessionConfiguration(
                        for: request, proxy: activeProxy, timeout: timeout
                    ), dropData: dropData, cancelSeam: cancelSeam)
                    proxied[activeProxy] = created
                    session = created
                }
            } else {
                if let standard { session = standard }
                else {
                    let created = Session(configuration: RemoteCacheHTTPTransport.sessionConfiguration(
                        for: request, proxy: nil, timeout: timeout
                    ), dropData: dropData, cancelSeam: cancelSeam)
                    standard = created
                    session = created
                }
            }
            return (session, evicted)
        }

        mutating func drainAll() -> [Session] {
            defer { unproxied = nil; standard = nil; proxied.removeAll() }
            return [unproxied, standard].compactMap { $0 } + Array(proxied.values)
        }
    }

    let scheduler = RemoteCacheHostScheduler()
    private let lock = NSLock()
    private var playerSessions: SessionGroup
    private var backgroundSessions: SessionGroup

    init(playerIdleTimeout: TimeInterval = RemoteCacheHTTPTransport.playerIdleTimeout,
         backgroundIdleTimeout: TimeInterval = RemoteCacheHTTPTransport.backgroundIdleTimeout,
         dropDataCallbacksForTesting: Bool = false,
         afterCancelDecisionForTesting: RemoteCacheHTTPTransport.CancelSeam? = nil) {
        self.playerSessions = SessionGroup(timeout: playerIdleTimeout, dropData: dropDataCallbacksForTesting,
                                           cancelSeam: afterCancelDecisionForTesting)
        self.backgroundSessions = SessionGroup(timeout: backgroundIdleTimeout, dropData: dropDataCallbacksForTesting,
                                               cancelSeam: afterCancelDecisionForTesting)
    }

    deinit {
        let all = lock.withLock { () -> [Session] in
            playerSessions.drainAll() + backgroundSessions.drainAll()
        }
        for session in all { session.invalidate() }
    }

    func send(_ request: URLRequest, proxy: URL?, priority: RemoteCachePriority,
              permit: RemoteCacheHostScheduler.Permit,
              requestHandle: RemoteCacheRequestHandle? = nil) async throws -> RemoteCacheHTTPExchange {
        let carries = request.value(forHTTPHeaderField: "Authorization") != nil
        let mayProxy = request.url.map { RemoteDriveProxyPolicy.mayUseProxy(to: $0, carriesAuthorization: carries) } ?? true
        let activeProxy = mayProxy && proxy?.host?.isEmpty == false ? proxy : nil
        let (body, retired) = lock.withLock { () -> (Body, Session?) in
            let (session, evicted) = priority == .player
                ? playerSessions.session(for: request, mayProxy: mayProxy, activeProxy: activeProxy)
                : backgroundSessions.session(for: request, mayProxy: mayProxy, activeProxy: activeProxy)
            return (session.prepare(request, permit: permit), evicted)
        }
        retired?.finishWhenIdle()
        requestHandle?.attach(cancel: { body.cancel() })
        let response = try await body.start()
        return RemoteCacheHTTPExchange(response: response, next: { try await body.next() }, cancel: { body.cancel() },
                                       setSuspended: { body.setSuspended($0) })
    }

    private final class Session: @unchecked Sendable {
        private let delegate: Delegate
        private let session: URLSession
        private let stateLock = NSLock()
        private var finished = false

        init(configuration: URLSessionConfiguration, dropData: Bool = false,
             cancelSeam: RemoteCacheHTTPTransport.CancelSeam? = nil) {
            delegate = Delegate(dropData: dropData, cancelSeam: cancelSeam)
            session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        }

        deinit {
            let shouldCancel = stateLock.withLock { !finished }
            if shouldCancel { session.invalidateAndCancel() }
        }

        func finishWhenIdle() {
            let shouldFinish = stateLock.withLock {
                guard !finished else { return false }
                finished = true
                return true
            }
            if shouldFinish { session.finishTasksAndInvalidate() }
        }

        func invalidate() {
            stateLock.withLock { finished = true }
            session.invalidateAndCancel()
        }

        func prepare(_ request: URLRequest, permit: RemoteCacheHostScheduler.Permit) -> Body {
            let task = session.dataTask(with: request)
            let body = Body(task: task, owner: self, delegate: delegate, permit: permit)
            delegate.insert(body, task: task)
            return body
        }
    }

    private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [Int: Body] = [:]
        /// Test seam, see `RemoteCacheHTTPTransport.live`; false in the app.
        private let dropData: Bool
        /// Test seam, see `RemoteCacheHTTPTransport.CancelSeam`; nil in the app.
        let cancelSeam: RemoteCacheHTTPTransport.CancelSeam?

        init(dropData: Bool = false, cancelSeam: RemoteCacheHTTPTransport.CancelSeam? = nil) {
            self.dropData = dropData
            self.cancelSeam = cancelSeam
        }

        func insert(_ body: Body, task: URLSessionTask) {
            lock.withLock { bodies[task.taskIdentifier] = body }
        }

        func remove(_ task: URLSessionTask) {
            _ = lock.withLock { bodies.removeValue(forKey: task.taskIdentifier) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            // Never forward Foundation's proposed request, which can carry origin headers.
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let isTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(isTrust ? .performDefaultHandling : .rejectProtectionSpace, nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse,
                  let body = lock.withLock({ bodies[dataTask.taskIdentifier] }) else {
                completionHandler(.cancel)
                return
            }
            let continuation = body.prepareResponse(http)
            completionHandler(.allow)
            continuation?.resume(returning: http)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !dropData else { return }
            lock.withLock { bodies[dataTask.taskIdentifier] }?.receive(data)
        }

        /// Body bytes the library received for the task's last transaction (the same count the poster transfer
        /// uses). URLSession can report the headers and then the end of the stream without ever calling
        /// `didReceive data` for bytes it did receive; `Body.complete` needs this count to tell that loss from a
        /// server that sent no body. It is delivered before `didCompleteWithError`; if it were not, the count stays 0
        /// and the decision is the delivered-bytes one.
        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            guard let wire = metrics.transactionMetrics.last?.countOfResponseBodyBytesReceived, wire > 0 else { return }
            lock.withLock { bodies[task.taskIdentifier] }?.recordWireBytes(wire)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let body = lock.withLock { bodies.removeValue(forKey: task.taskIdentifier) }
            body?.permit.release()
            body?.complete(error: error)
        }
    }

    private final class Body: @unchecked Sendable {
        private static let bufferSuspendThreshold = 256 * 1024
        private let lock = NSLock()
        private let task: URLSessionDataTask
        private let owner: AnyObject
        private let delegate: Delegate
        let permit: RemoteCacheHostScheduler.Permit
        private var headers: CheckedContinuation<HTTPURLResponse, Error>?
        private var reader: CheckedContinuation<Data?, Error>?
        private var buffered = Data()
        private var started = false
        private var bufferSuspended = false
        private var externalSuspended = false
        private var requiredPrefix = 0
        private var receivedBytes = 0
        /// Body bytes the library received on the wire (task metrics); used only for the "ended early" decision.
        private var wireBytes: Int64 = 0
        private var result: Result<Data?, Error>?

        private var isTaskSuspendedLocked: Bool { bufferSuspended || externalSuspended }

        init(task: URLSessionDataTask, owner: AnyObject, delegate: Delegate, permit: RemoteCacheHostScheduler.Permit) {
            self.task = task
            self.owner = owner
            self.delegate = delegate
            self.permit = permit
        }

        func setSuspended(_ value: Bool) {
            lock.withLock {
                guard result == nil, externalSuspended != value else { return }
                let wasSuspended = isTaskSuspendedLocked
                externalSuspended = value
                guard started else { return }
                let nowSuspended = isTaskSuspendedLocked
                if !wasSuspended && nowSuspended { task.suspend() }
                else if wasSuspended && !nowSuspended { task.resume() }
            }
        }

        func start() async throws -> HTTPURLResponse {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let aborted = lock.withLock { () -> Bool in
                        guard result == nil else { return true }
                        headers = continuation
                        started = true
                        if !isTaskSuspendedLocked { task.resume() }
                        return false
                    }
                    if aborted {
                        // Cancelled before task.resume(): URLSession may never fire didCompleteWithError.
                        delegate.remove(task)
                        permit.release()
                        continuation.resume(throwing: CancellationError())
                    }
                }
            } onCancel: { cancel() }
        }

        /// What `next()` decided under the lock; the continuation is resumed only after the lock is gone.
        private enum NextStep {
            case deliver(Data)
            case finished(Result<Data?, Error>)
            case waiting
        }

        func next() async throws -> Data? {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    // Lock discipline: never resume a continuation while `lock` is held. Resuming takes the
                    // Swift task's status-record lock, which the runtime holds while it runs `onCancel`
                    // (-> `cancel()` -> `lock`): resuming under `lock` is a lock-order inversion. `cancel()` itself
                    // runs inside that handler and resumes the cancelled task's own continuation from there, after
                    // it released `lock`; that path is exercised by the parked-reader cancel tests and is known to
                    // work. The rule is about resuming while holding a lock of this file.
                    let step: NextStep = lock.withLock {
                        if !buffered.isEmpty {
                            let bytes = buffered
                            buffered = Data()
                            if bufferSuspended && result == nil {
                                let wasSuspended = isTaskSuspendedLocked
                                bufferSuspended = false
                                if started && wasSuspended && !isTaskSuspendedLocked {
                                    task.resume()
                                }
                            }
                            return .deliver(bytes)
                        } else if let result {
                            return .finished(result)
                        } else {
                            reader = continuation
                            return .waiting
                        }
                    }
                    switch step {
                    case .deliver(let bytes): continuation.resume(returning: bytes)
                    case .finished(let result): continuation.resume(with: result)
                    case .waiting: break
                    }
                }
            } onCancel: { cancel() }
        }

        func prepareResponse(_ response: HTTPURLResponse) -> CheckedContinuation<HTTPURLResponse, Error>? {
            let isHead = task.originalRequest?.httpMethod == "HEAD"
            let required = isHead ? 0 : DriveFileBodyFailure.minimumPrefix(in: response)
            return lock.withLock {
                requiredPrefix = required
                let continuation = headers
                headers = nil
                return continuation
            }
        }

        func receive(_ data: Data) {
            guard !data.isEmpty else { return }
            // The waiting reader (if any) is taken out under the lock and resumed after it is released (see
            // `next()`). Ordering is unchanged: URLSession calls the delegate on one serial queue, so the next
            // `receive` or `complete` only runs after this call returned; and there is one reader at a time, which
            // is only registered again by a later `next()` call after this resume. A chunk or the end that arrives
            // after the reader was taken is buffered / recorded and handed out by that later `next()`, so it cannot
            // overtake the resumed bytes. A racing `cancel()` finds no reader and cannot resume it twice.
            let waiting: CheckedContinuation<Data?, Error>? = lock.withLock {
                guard result == nil else { return nil }
                receivedBytes += data.count
                if let reader {
                    self.reader = nil
                    return reader
                }
                buffered.append(data)
                if !bufferSuspended && buffered.count >= Self.bufferSuspendThreshold {
                    let wasSuspended = isTaskSuspendedLocked
                    bufferSuspended = true
                    if started && !wasSuspended { task.suspend() }
                }
                return nil
            }
            waiting?.resume(returning: data)
        }

        func recordWireBytes(_ count: Int64) {
            lock.withLock { wireBytes = max(wireBytes, count) }
        }

        func complete(error: Error?) {
            let outcome: Result<Data?, Error> = lock.withLock {
                // Bytes that arrived but were never handed over are a lost connection, not "no data".
                let seen = max(receivedBytes, Int(clamping: wireBytes))
                if DriveFileBodyFailure.endedEarly(received: seen, required: requiredPrefix, error: error) {
                    return .failure(RemoteCacheFetchError.endedEarly)
                }
                if let error {
                    return .failure(RemoteCacheHTTPTransport.classifyTransportError(error))
                }
                return .success(nil)
            }
            finish(outcome)
        }

        func cancel() {
            // One lock block decides everything: the suspension flags are cleared and, if nothing ended the request
            // yet, the cancellation is stored as its result. `receive()`, `setSuspended()` and `next()` guard on
            // `result == nil`, so nothing can suspend the task again after this block. Clearing the flags in one
            // block and storing the result in a second one left a window in which a late `receive()` or an outside
            // `setSuspended(true)` suspended the task once more than the single balancing resume below undid.
            let (needsResume, headers, reader): (Bool, CheckedContinuation<HTTPURLResponse, Error>?,
                                                 CheckedContinuation<Data?, Error>?) = lock.withLock {
                let needsResume = started && isTaskSuspendedLocked
                bufferSuspended = false
                externalSuspended = false
                guard result == nil else { return (needsResume, nil, nil) }
                result = .failure(CancellationError())
                let taken = (self.headers, self.reader)
                self.headers = nil
                self.reader = nil
                return (needsResume, taken.0, taken.1)
            }
            delegate.cancelSeam?({ [self] in setSuspended($0) })
            // Continuations are resumed after the lock is released (see `next()`).
            headers?.resume(throwing: CancellationError())
            reader?.resume(throwing: CancellationError())
            task.cancel()
            // Balance any outstanding suspend() on a cancelled URLSessionDataTask so CFNetwork
            // delivers didCompleteWithError and releases the host permit immediately.
            if needsResume { task.resume() }
        }

        func finish(_ result: Result<Data?, Error>) {
            // Only take the continuations out under the lock; resume them after it is released (see `next()`).
            let (headers, reader): (CheckedContinuation<HTTPURLResponse, Error>?, CheckedContinuation<Data?, Error>?) =
                lock.withLock {
                    guard self.result == nil else { return (nil, nil) }
                    self.result = result
                    let taken = (self.headers, self.reader)
                    self.headers = nil
                    self.reader = nil
                    return taken
                }
            if let headers {
                let headerError: Error = switch result {
                case .failure(let error): error
                case .success: RemoteCacheFetchError.upstream
                }
                headers.resume(throwing: headerError)
            }
            reader?.resume(with: result)
        }
    }
}
