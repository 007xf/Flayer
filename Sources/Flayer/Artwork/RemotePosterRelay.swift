import Foundation
import Network
import os

/// Thread-safe progress and failure state for one remote poster sample, readable even after the
/// sampling task is cancelled by its deadline.
final class RemotePosterReadState: @unchecked Sendable {
    struct Snapshot: Sendable, Equatable {
        var bytesRead: Int64 = 0
        var requiredPrefix: Int = 0
        var headersArrivedAt: Date? = nil
        var elapsedSinceHeaders: TimeInterval? = nil
        var lastFailure: String?
        var lastFailureKind: PosterFrameFailure?
        var isAuthFailure = false

        var sawHeadersExpectingBody: Bool { requiredPrefix > 0 }

        /// True when the file read as a whole delivered fewer body bytes than the required initial prefix
        /// (`min(length, 4)`, or `1` when encoded / metrics-only). Enforces the file-level rule that once
        /// earlier chunks delivered usable body bytes, a later range EOF never marks the file `.noData` (N-b).
        var hasNoUsableBodyBytes: Bool {
            bytesRead < Int64(max(1, requiredPrefix))
        }

        func elapsedSinceHeaders(at now: Date) -> TimeInterval? {
            let fromTimestamp = headersArrivedAt.map { max(0, now.timeIntervalSince($0)) }
            switch (elapsedSinceHeaders, fromTimestamp) {
            case (let a?, let b?): return max(a, b)
            case (let a?, nil): return a
            case (nil, let b?): return b
            case (nil, nil): return nil
            }
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: Snapshot())
    private let stickyTimedOut: Bool
    private let onBytesReceived: (@Sendable (Int64) -> Void)?

    init(stickyTimedOut: Bool = false, onBytesReceived: (@Sendable (Int64) -> Void)? = nil) {
        self.stickyTimedOut = stickyTimedOut
        self.onBytesReceived = onBytesReceived
    }

    func noteHeadersExpectingBody(requiredPrefix: Int, at date: Date) {
        guard requiredPrefix > 0 else { return }
        state.withLock {
            $0.requiredPrefix = max($0.requiredPrefix, requiredPrefix)
            if $0.headersArrivedAt == nil { $0.headersArrivedAt = date }
        }
    }

    func noteHeadersMetrics(responseStartDate: Date, elapsed: TimeInterval) {
        state.withLock {
            guard $0.bytesRead == 0 else { return }
            $0.requiredPrefix = max($0.requiredPrefix, 1)
            if $0.headersArrivedAt == nil { $0.headersArrivedAt = responseStartDate }
            $0.elapsedSinceHeaders = max($0.elapsedSinceHeaders ?? 0, max(0, elapsed))
        }
    }

    func addBytes(_ count: Int64) {
        guard count > 0 else { return }
        let total = state.withLock { snapshot -> Int64 in
            snapshot.bytesRead += count
            return snapshot.bytesRead
        }
        onBytesReceived?(total)
    }

    func recordFailure(_ reason: String, kind: PosterFrameFailure, isAuthFailure: Bool = false) {
        state.withLock {
            if isAuthFailure { $0.isAuthFailure = true }
            // reads:F6 + reads:F1: keep a recorded `.timedOut` sticky on drive-browser reads only;
            // legacy poster-wall reads preserve last-writer-wins failure classification.
            if stickyTimedOut && $0.lastFailureKind == .timedOut && kind != .timedOut && kind != .deferredForPlayback {
                return
            }
            $0.lastFailure = reason
            $0.lastFailureKind = kind
        }
    }

    func markDeferredForPlayback() {
        recordFailure("remote sampling deferred during playback", kind: .deferredForPlayback)
    }

    func snapshot() -> Snapshot {
        state.withLock { $0 }
    }
}

/// Byte and request budget for a remote frame read: 12 MiB (24 chunks) below 1 GiB or unknown size,
/// 24 MiB (48 chunks) for files of 1 GiB and above (large keyframes and attachments before the first cluster).
struct RemotePosterReadBudget: Equatable, Sendable {
    static let largeFileThreshold: Int64 = 1 << 30 // 1 GiB
    static let standard = RemotePosterReadBudget(byteLimit: 12 * 1024 * 1024, requestLimit: 24)
    static let large = RemotePosterReadBudget(byteLimit: 24 * 1024 * 1024, requestLimit: 48)

    let byteLimit: Int
    let requestLimit: Int

    static func forFileSize(_ fileSize: Int64?) -> RemotePosterReadBudget {
        if let fileSize, fileSize >= largeFileThreshold { return .large }
        return .standard
    }
}

/// Bounded HTTP transfer for a single remote poster range chunk that delegates no-data classification
/// to the shared `DriveFileBodyFailure` helpers (`minimumPrefix`, `endedEarly`, `timedOutWithoutBody`),
/// counts body bytes as they arrive, and enforces an optional per-request stall watchdog (resetting on
/// every body byte chunk, or firing at `firstByteNoDataTimeout` when headers arrive without body bytes).
final class RemotePosterChunkTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias SleepFunction = @Sendable (Duration) async throws -> Void

    enum TransferFailure: Error, Equatable, Sendable {
        case noData
        /// Headers expecting body bytes arrived, then zero body bytes arrived across the full stall window.
        /// Callers classify whole-read 0 bytes as `.noData`, or any earlier bytes as `.timedOut`.
        case stalledWithoutBody
        case timedOut
        case metered
        case invalidResponse
        case tooLarge
        case network
    }

    private enum InternalStop {
        case stall
        case firstByteNoData
    }

    private let configuration: URLSessionConfiguration
    private let maximumBytes: Int
    private let stallTimeout: TimeInterval?
    private let firstByteNoDataTimeout: TimeInterval?
    private let clock: @Sendable () -> Date
    private let sleep: SleepFunction
    private let onHeadersExpectingBody: @Sendable (Int, Date) -> Void
    private let onHeadersMetrics: @Sendable (Date, TimeInterval) -> Void
    private let onBytesReceived: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<BoundedHTTPTransfer.Response, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var response: HTTPURLResponse?
    private var requiredPrefix = 0
    private var requestStartedAt: Date?
    private var wallRequestStartedAt: Date?
    private var headersArrivedAt: Date?
    private var sawHeadersInMetrics = false
    private var sawBodyInMetrics = false
    private var metricsBodyBytes: Int64 = 0
    private var metricsElapsedSinceHeaders: TimeInterval?
    private var data = Data()
    private var received = 0
    private var reportedBytes: Int64 = 0
    private var cancelled = false
    private var watchdogGeneration: UInt64 = 0
    private var watchdogTask: Task<Void, Never>?
    private var internalStop: InternalStop?

    init(configuration: URLSessionConfiguration, maximumBytes: Int,
         stallTimeout: TimeInterval? = nil,
         firstByteNoDataTimeout: TimeInterval? = nil,
         clock: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping SleepFunction = { try await Task.sleep(for: $0) },
         onHeadersExpectingBody: @escaping @Sendable (Int, Date) -> Void = { _, _ in },
         onHeadersMetrics: @escaping @Sendable (Date, TimeInterval) -> Void = { _, _ in },
         onBytesReceived: @escaping @Sendable (Int64) -> Void = { _ in }) {
        self.configuration = configuration
        self.maximumBytes = max(1, maximumBytes)
        self.stallTimeout = stallTimeout.map { $0.isFinite ? max(0.05, $0) : 12.0 }
        self.firstByteNoDataTimeout = firstByteNoDataTimeout
        self.clock = clock
        self.sleep = sleep
        self.onHeadersExpectingBody = onHeadersExpectingBody
        self.onHeadersMetrics = onHeadersMetrics
        self.onBytesReceived = onBytesReceived
    }

    func run(_ request: URLRequest) async throws -> BoundedHTTPTransfer.Response {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !cancelled else { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                self.requestStartedAt = clock()
                self.wallRequestStartedAt = Date()
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                let task = session.dataTask(with: request)
                self.session = session
                self.task = task
                if let stallTimeout {
                    armWatchdogLocked(after: stallTimeout, reason: .stall)
                }
                task.resume()
                lock.unlock()
            }
        }, onCancel: { self.cancel() })
    }

    private func armWatchdogLocked(after seconds: TimeInterval, reason: InternalStop) {
        guard continuation != nil, !cancelled, internalStop == nil else { return }
        watchdogTask?.cancel()
        watchdogGeneration &+= 1
        let generation = watchdogGeneration
        let sleeper = sleep
        let clamped = seconds.isFinite ? max(0.001, seconds) : 12.0
        let duration = Duration.seconds(clamped)
        watchdogTask = Task.detached(priority: .utility) { [weak self] in
            do { try await sleeper(duration) } catch { return }
            guard !Task.isCancelled else { return }
            self?.watchdogFired(generation: generation, reason: reason)
        }
    }

    private func watchdogFired(generation: UInt64, reason: InternalStop) {
        let runningTask: URLSessionDataTask? = lock.withLock {
            guard continuation != nil, !cancelled, watchdogGeneration == generation, internalStop == nil else {
                return nil
            }
            internalStop = reason
            watchdogTask = nil
            return task
        }
        // Cancelling the data task triggers CFNetwork's `didFinishCollecting` (exposing buffered
        // responseStartDate & header/body byte counts) right before `didCompleteWithError`.
        runningTask?.cancel()
    }

    private func cancel() {
        let runningTask: URLSessionDataTask? = lock.withLock {
            cancelled = true
            watchdogTask?.cancel()
            watchdogTask = nil
            return task
        }
        if let runningTask {
            // Cancelling the data task lets CFNetwork deliver `didFinishCollecting` (which records
            // `responseStartDate` and header/body byte counts even when CFNetwork buffered `didReceive response`)
            // immediately before `didCompleteWithError` resumes the continuation.
            runningTask.cancel()
        } else {
            finish(.failure(CancellationError()))
        }
    }

    private func finish(_ result: Result<BoundedHTTPTransfer.Response, Error>) {
        lock.lock()
        let continuation = self.continuation
        let session = self.session
        let watchdog = self.watchdogTask
        self.continuation = nil
        self.session = nil
        self.task = nil
        self.watchdogTask = nil
        lock.unlock()
        watchdog?.cancel()
        guard let continuation else { return }
        session?.invalidateAndCancel()
        continuation.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
        finish(.failure(TransferFailure.invalidResponse))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(.failure(TransferFailure.invalidResponse))
            return
        }
        if !(200...299).contains(http.statusCode) {
            completionHandler(.cancel)
            finish(.success(.init(http: http, data: Data(), sha256: "", byteCount: 0)))
            return
        }
        guard response.expectedContentLength <= Int64(maximumBytes) else {
            completionHandler(.cancel)
            finish(.failure(TransferFailure.tooLarge))
            return
        }
        let required = DriveFileBodyFailure.minimumPrefix(in: http)
        let now = clock()
        lock.withLock {
            recordResponseLocked(http, required: required, at: now)
        }
        if required > 0 { onHeadersExpectingBody(required, now) }
        completionHandler(.allow)
    }

    private func recordResponseLocked(_ http: HTTPURLResponse, required: Int, at now: Date) {
        self.response = http
        self.requiredPrefix = required
        if required > 0 && self.headersArrivedAt == nil { self.headersArrivedAt = now }
        if required > 0 && self.received == 0 {
            if let stall = self.stallTimeout {
                // whole:F4: drive-browser reads use a single silence rule (`stallTimeout`, 12 s) for every
                // range including the head, counted from headers once headers arrive.
                armWatchdogLocked(after: stall, reason: .stall)
            } else if let fb = self.firstByteNoDataTimeout, fb.isFinite {
                armWatchdogLocked(after: max(0.05, fb), reason: .firstByteNoData)
            }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        let delta: Int64 = lock.withLock {
            guard continuation != nil else { return -1 }
            guard chunk.count <= maximumBytes - received else { return -2 }
            received += chunk.count
            data.append(chunk)
            if !chunk.isEmpty, let stallTimeout {
                armWatchdogLocked(after: stallTimeout, reason: .stall)
            }
            let target = max(Int64(received), metricsBodyBytes)
            let d = max(0, target - reportedBytes)
            reportedBytes += d
            return d
        }
        if delta == -2 {
            finish(.failure(TransferFailure.tooLarge))
            return
        }
        if delta > 0 { onBytesReceived(delta) }
    }

    struct MetricsTransaction: Sendable {
        let response: HTTPURLResponse?
        let headerBytesReceived: Int64
        let bodyBytesReceived: Int64
        let responseStartDate: Date?
    }

    static func isBodyBearingResponse(_ response: HTTPURLResponse?) -> Bool {
        if let http = response {
            return DriveFileBodyFailure.minimumPrefix(in: http) > 0
        }
        return true
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let summaries = metrics.transactionMetrics.map { tx in
            MetricsTransaction(
                response: tx.response as? HTTPURLResponse,
                headerBytesReceived: tx.countOfResponseHeaderBytesReceived,
                bodyBytesReceived: tx.countOfResponseBodyBytesReceived,
                responseStartDate: tx.responseStartDate
            )
        }
        processMetrics(summaries)
    }

    /// Inspects only the final transaction (when it is a body-bearing 2xx response or an aborted final hop
    /// without an attached response) so 3xx redirect bodies ahead of a headers-only answer never count as
    /// file body bytes or suppress `.noData` classification (core:S-2).
    func processMetrics(_ transactions: [MetricsTransaction]) {
        let now = clock()
        let finalTx = transactions.last
        let finalIsBodyBearing = finalTx.map { Self.isBodyBearingResponse($0.response) } ?? false
        let finalBodyBytes: Int64 = finalIsBodyBearing ? max(0, finalTx?.bodyBytesReceived ?? 0) : 0
        let sawBody = finalBodyBytes > 0
        let eligibleHeaderTransaction: MetricsTransaction? = {
            guard let tx = finalTx, finalIsBodyBearing,
                  tx.headerBytesReceived > 0, tx.bodyBytesReceived == 0 else {
                return nil
            }
            return tx
        }()
        let (metricsNotification, bodyDelta): ((Date, TimeInterval)?, Int64) = lock.withLock {
            var delta: Int64 = 0
            if sawBody {
                self.sawBodyInMetrics = true
                if finalBodyBytes > self.metricsBodyBytes {
                    self.metricsBodyBytes = finalBodyBytes
                }
                let target = max(Int64(self.received), self.metricsBodyBytes)
                if target > self.reportedBytes {
                    delta = target - self.reportedBytes
                    self.reportedBytes = target
                }
            }
            // Also skip if `didReceive response` already classified this response as non-2xx / 0-length.
            if let http = self.response, DriveFileBodyFailure.minimumPrefix(in: http) == 0 {
                return (nil, delta)
            }
            if !sawBody, self.received == 0, let tx = eligibleHeaderTransaction {
                let inferredStart: Date? = {
                    guard let reqStart = self.requestStartedAt else { return tx.responseStartDate }
                    if let respStart = tx.responseStartDate, let wallStart = self.wallRequestStartedAt {
                        return reqStart.addingTimeInterval(max(0, respStart.timeIntervalSince(wallStart)))
                    }
                    return reqStart
                }()
                let start = self.headersArrivedAt ?? inferredStart ?? now
                let elapsed = max(0, now.timeIntervalSince(start))
                self.sawHeadersInMetrics = true
                if self.headersArrivedAt == nil { self.headersArrivedAt = start }
                self.metricsElapsedSinceHeaders = max(self.metricsElapsedSinceHeaders ?? 0, elapsed)
                return ((start, elapsed), delta)
            }
            return (nil, delta)
        }
        if bodyDelta > 0 { onBytesReceived(bodyDelta) }
        if let (start, elapsed) = metricsNotification {
            onHeadersMetrics(start, elapsed)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(classifyCompletion(error: error))
    }

    private func classifyCompletion(error: Error?) -> Result<BoundedHTTPTransfer.Response, Error> {
        let now = clock()
        lock.lock()
        let response = self.response
        let data = self.data
        let count = self.received
        let effectiveCount = Int(min(Int64(Int.max), max(Int64(self.received), self.metricsBodyBytes)))
        let required = self.requiredPrefix
        let metricsSawHeadersOnly = self.sawHeadersInMetrics && !self.sawBodyInMetrics
        let headersAt = self.headersArrivedAt
        let metricsElapsed = self.metricsElapsedSinceHeaders
        let externalCancel = self.cancelled
        let watchdogStop = self.internalStop
        lock.unlock()

        let effectiveRequired = required > 0 ? required : (metricsSawHeadersOnly ? 1 : 0)
        let elapsedSinceHeaders: TimeInterval? = {
            let fromDate = headersAt.map { max(0, now.timeIntervalSince($0)) }
            switch (metricsElapsed, fromDate) {
            case (let a?, let b?): return max(a, b)
            case (let a?, nil): return a
            case (nil, let b?): return b
            case (nil, nil): return nil
            }
        }()

        if let error {
            let urlError = error as? URLError
            let nsError = error as NSError
            let code = urlError?.code
            let isCancelledError = code == .cancelled
                || (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled)
            if isCancelledError && (externalCancel || watchdogStop == nil) {
                return .failure(CancellationError())
            }
            if let reason = urlError?.networkUnavailableReason,
               reason == .expensive || reason == .constrained || reason == .cellular {
                return .failure(TransferFailure.metered)
            }
            // Shared DriveFileBodyFailure rule (N-1 / pct:S7):
            // 1. Connection ended before the required prefix (`min(length, 4)` bytes) -> .noData.
            //    Use `effectiveCount` (including body bytes reported in URLSessionTaskMetrics for the
            //    final body-bearing transaction) so a drop after real body bytes arrived is never
            //    misclassified as `.noData` if CFNetwork aborted before delivering buffered bytes.
            if DriveFileBodyFailure.endedEarly(received: effectiveCount, required: effectiveRequired, error: error) {
                return .failure(TransferFailure.noData)
            }
            let timedOut = (isCancelledError && watchdogStop != nil)
                || code == .timedOut
                || (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut)
            if timedOut {
                // 2. Drive-browser unified silence rule (whole:F4): when headers expecting body bytes arrived
                //    and zero body bytes came across the stall window, signal `.stalledWithoutBody` so the
                //    byte source / sampler classifies whole-read 0 bytes as `.noData` and any prior bytes as `.timedOut`.
                if watchdogStop == .firstByteNoData && effectiveCount == 0 && effectiveRequired > 0 {
                    return .failure(TransferFailure.noData)
                }
                if watchdogStop == .stall && effectiveCount == 0 && effectiveRequired > 0 {
                    return .failure(TransferFailure.stalledWithoutBody)
                }
                if let stall = stallTimeout,
                   DriveFileBodyFailure.timedOutWithoutBody(received: effectiveCount, required: effectiveRequired,
                                                            elapsedSinceHeaders: elapsedSinceHeaders,
                                                            firstByteDeadline: stall) {
                    return .failure(TransferFailure.stalledWithoutBody)
                }
                if stallTimeout == nil, let firstByteLimit = firstByteNoDataTimeout,
                   DriveFileBodyFailure.timedOutWithoutBody(received: effectiveCount, required: effectiveRequired,
                                                            elapsedSinceHeaders: elapsedSinceHeaders,
                                                            firstByteDeadline: firstByteLimit) {
                    return .failure(TransferFailure.noData)
                }
                return .failure(TransferFailure.timedOut)
            }
            return .failure(TransferFailure.network)
        }

        guard let response else {
            return .failure(TransferFailure.invalidResponse)
        }
        if DriveFileBodyFailure.endedEarly(received: count, required: required, error: nil) {
            return .failure(TransferFailure.noData)
        }
        return .success(.init(http: response, data: data, sha256: "", byteCount: count))
    }

    // MARK: - Testing Hooks

    /// Test-only: injects a received HTTP response while `run(_:)` is in flight (mirroring `didReceive response:`
    /// without CFNetwork's header buffering) so tests can verify the exact `firstByteNoDataTimeout` timer.
    func deliverResponseForTesting(_ http: HTTPURLResponse) {
        let required = DriveFileBodyFailure.minimumPrefix(in: http)
        let now = clock()
        lock.withLock {
            recordResponseLocked(http, required: required, at: now)
        }
        if required > 0 { onHeadersExpectingBody(required, now) }
    }

    func evaluateMetricsForTesting(_ transactions: [MetricsTransaction], receivedResponse: HTTPURLResponse? = nil,
                                   error: Error?) -> Result<BoundedHTTPTransfer.Response, Error> {
        if let receivedResponse {
            let required = DriveFileBodyFailure.minimumPrefix(in: receivedResponse)
            let now = clock()
            lock.withLock {
                self.response = receivedResponse
                self.requiredPrefix = required
                if required > 0 && self.headersArrivedAt == nil { self.headersArrivedAt = now }
            }
            if required > 0 { onHeadersExpectingBody(required, now) }
        }
        processMetrics(transactions)
        return classifyCompletion(error: error)
    }
}

/// A bounded, read-only view of one playable drive source. The cache and all request details
/// live only as long as this artwork attempt. Range responses are validated before forwarding.
actor RemotePosterByteSource {
    struct Chunk: Sendable {
        let start: Int64
        let total: Int64
        let data: Data
    }

    typealias Transfer = @Sendable (URLRequest, Int) async throws -> BoundedHTTPTransfer.Response
    typealias Authorizer = @Sendable (MediaSource) throws -> MediaSource

    private struct InFlightTracking {
        var closed = false
        var deferredOrigins: Set<String> = []
        var tasks: [Int64: (origin: String?, task: Task<Chunk?, Never>)] = [:]
        var originObservers: [String: UUID] = [:]
    }

    private let source: MediaSource
    private let authorize: Authorizer?
    private let transfer: Transfer?
    private let allowMetered: Bool
    private let requestTimeout: TimeInterval
    private let stallTimeout: TimeInterval?
    private let stopAfterTimeout: Bool
    private let remainingTimeout: (@Sendable () -> TimeInterval)?
    private let firstByteNoDataTimeout: TimeInterval?
    private let hostScheduler: RemoteCacheHostScheduler?
    private let clock: @Sendable () -> Date
    private let sleep: RemotePosterChunkTransfer.SleepFunction
    let readState: RemotePosterReadState
    /// Leaf lock (never nested with `hostScheduler` or actor state) so player registration on an origin
    /// can synchronously cancel in-flight picture chunks and free origin lanes immediately (R2-S2).
    private let inFlight = OSAllocatedUnfairLock(initialState: InFlightTracking())
    private let chunkSize: Int
    private var bytesLeft: Int
    private var requestsLeft: Int
    private var total: Int64?
    private var chunks: [Int64: Chunk] = [:]
    private var pending: [Int64: Task<Chunk?, Never>] = [:]
    private var closed = false
    private(set) var lastFailure: String?
    private(set) var lastFailureKind: PosterFrameFailure?
    private(set) var bytesRead: Int64 = 0

    init?(source: MediaSource, chunkSize: Int = 512 * 1024, byteLimit: Int = 12 * 1024 * 1024,
          requestLimit: Int = 24, authorize: Authorizer? = nil,
          allowMetered: Bool = false, requestTimeout: TimeInterval = 3,
          stallTimeout: TimeInterval? = nil,
          stopAfterTimeout: Bool? = nil,
          remainingTimeout: (@Sendable () -> TimeInterval)? = nil,
          firstByteNoDataTimeout: TimeInterval? = nil,
          hostScheduler: RemoteCacheHostScheduler? = nil,
          clock: @escaping @Sendable () -> Date = { Date() },
          sleep: @escaping RemotePosterChunkTransfer.SleepFunction = { try await Task.sleep(for: $0) },
          readState: RemotePosterReadState = RemotePosterReadState(),
          transfer: Transfer? = nil) {
        guard chunkSize > 0, byteLimit > 0, requestLimit > 0,
              let scheme = source.url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              source.url.host != nil, source.url.user == nil, source.url.password == nil else { return nil }
        self.source = source
        self.authorize = authorize
        self.allowMetered = allowMetered
        self.requestTimeout = max(0.05, requestTimeout)
        self.stallTimeout = stallTimeout.map { max(0.05, $0) }
        self.stopAfterTimeout = stopAfterTimeout ?? (stallTimeout != nil)
        self.remainingTimeout = remainingTimeout
        self.firstByteNoDataTimeout = firstByteNoDataTimeout
        self.hostScheduler = hostScheduler
        self.clock = clock
        self.sleep = sleep
        self.readState = readState
        self.chunkSize = chunkSize
        bytesLeft = byteLimit
        requestsLeft = requestLimit
        self.transfer = transfer
    }

    deinit {
        let observers = inFlight.withLock { state -> [UUID] in
            state.closed = true
            let ids = Array(state.originObservers.values)
            state.originObservers.removeAll()
            state.tasks.removeAll()
            return ids
        }
        if let hostScheduler {
            for id in observers { hostScheduler.removeOriginPlayerObserver(id) }
        }
    }

    private nonisolated func ensureOriginObserver(for origin: String) {
        guard let hostScheduler else { return }
        let alreadyRegistered = inFlight.withLock { state -> Bool in
            state.closed || state.originObservers[origin] != nil
        }
        guard !alreadyRegistered else { return }
        let observerID = hostScheduler.observePlayerRegistered(for: origin) { [weak self] in
            self?.cancelInFlightForPlayback(origin: origin)
        }
        let keep = inFlight.withLock { state -> Bool in
            guard !state.closed, state.originObservers[origin] == nil else { return false }
            state.originObservers[origin] = observerID
            return true
        }
        if !keep { hostScheduler.removeOriginPlayerObserver(observerID) }
    }

    private nonisolated func cancelInFlightForPlayback(origin: String) {
        let (marked, toCancel): (Bool, [Task<Chunk?, Never>]) = inFlight.withLock { state in
            guard !state.closed else { return (false, []) }
            state.deferredOrigins.insert(origin)
            let tasks = state.tasks.values.compactMap { $0.origin == origin ? $0.task : nil }
            return (true, tasks)
        }
        guard marked else { return }
        // core:N-2: mark readState deferred whenever this byte source's origin becomes deferred (even if
        // no chunk is currently in flight while ffmpeg decodes) so a firing deadline is never remembered as .timedOut.
        readState.markDeferredForPlayback()
        for task in toCancel { task.cancel() }
    }

    func read(at offset: Int64) async -> Chunk? {
        guard !closed, !Task.isCancelled, offset >= 0, offset < (total ?? Int64.max) else { return nil }
        // Once the drive already returned headers with no usable body bytes on this file, stop issuing
        // further range seeks so ffprobe exits immediately without hammering the drive (N-b).
        if lastFailureKind == .noData && readState.snapshot().hasNoUsableBodyBytes { return nil }
        // R2-B1 / F1: once deferred for playback on this origin, stop issuing further chunks with typed deferral.
        if let hostScheduler, let origin = RemoteCacheHostScheduler.originKey(for: source.url),
           hostScheduler.hasActivePlayer(for: origin) {
            recordFailure("remote sampling deferred during playback", kind: .deferredForPlayback)
            return nil
        }
        if lastFailureKind == .deferredForPlayback { return nil }
        let start = offset - offset % Int64(chunkSize)
        // whole:F1: already-cached and in-flight chunks remain readable even after another range timed out.
        if let chunk = chunks[start] { return chunk }
        if let task = pending[start] { return await task.value }
        // whole:F1 + reads:F1: only drive-browser reads (`stopAfterTimeout`) stop issuing new upstream ranges
        // after `.timedOut` or `.metered`; the poster wall's legacy path keeps requesting later ranges as before.
        if stopAfterTimeout && (lastFailureKind == .timedOut || lastFailureKind == .metered) { return nil }
        let count = Int(min(Int64(chunkSize), (total ?? Int64.max) - start))
        guard requestsLeft > 0, bytesLeft >= count else {
            recordFailure("drive byte budget exhausted", kind: .budgetExhausted)
            return nil
        }
        requestsLeft -= 1
        // Reserve the full requested range, including for failed or cancelled reads.
        bytesLeft -= count
        let initialOrigin = RemoteCacheHostScheduler.originKey(for: source.url)
        let task = Task { await self.fetch(start: start, count: count) }
        pending[start] = task
        inFlight.withLock { state in
            if !state.closed { state.tasks[start] = (initialOrigin, task) }
        }
        return await task.value
    }

    func close() async {
        closed = true
        let observers = inFlight.withLock { state -> [UUID] in
            state.closed = true
            let ids = Array(state.originObservers.values)
            state.originObservers.removeAll()
            state.tasks.removeAll()
            return ids
        }
        if let hostScheduler {
            for id in observers { hostScheduler.removeOriginPlayerObserver(id) }
        }
        let tasks = Array(pending.values)
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.value }
    }

    private func recordFailure(_ reason: String, kind: PosterFrameFailure, isAuthFailure: Bool = false) {
        // reads:F6 + reads:F1: on drive-browser reads (`stopAfterTimeout`), do not let a later failure of
        // another kind overwrite a recorded `.timedOut` (playback deferral still supersedes); legacy poster-wall
        // reads keep last-writer-wins so a later range failure preserves its pre-package reason and retry class.
        if stopAfterTimeout && lastFailureKind == .timedOut && kind != .timedOut && kind != .deferredForPlayback {
            if isAuthFailure { readState.recordFailure(reason, kind: kind, isAuthFailure: true) }
            return
        }
        lastFailure = reason
        lastFailureKind = kind
        readState.recordFailure(reason, kind: kind, isAuthFailure: isAuthFailure)
    }

    private func fetch(start: Int64, count: Int) async -> Chunk? {
        defer {
            pending[start] = nil
            _ = inFlight.withLock { $0.tasks.removeValue(forKey: start) }
        }
        let authorizedSource: MediaSource
        if let authorize {
            do { authorizedSource = try authorize(source) }
            catch {
                recordFailure("drive access expired or denied", kind: .unavailable, isAuthFailure: true)
                return nil
            }
        } else {
            authorizedSource = source
        }
        let origin = RemoteCacheHostScheduler.originKey(for: authorizedSource.url)
        if let origin {
            inFlight.withLock { state in
                if let existing = state.tasks[start] {
                    state.tasks[start] = (origin, existing.task)
                }
            }
            ensureOriginObserver(for: origin)
        }
        var permit: RemoteCacheHostScheduler.Permit?
        if let hostScheduler, let origin {
            // Core:S-1 & R2-B1 / R2-S2: never issue another chunk once a player is registered for this
            // origin, acquire a `.background` permit before sending, and cancel immediately if a player
            // registers while waiting or transferring.
            if hostScheduler.hasActivePlayer(for: origin) || inFlight.withLock({ $0.deferredOrigins.contains(origin) }) {
                recordFailure("remote sampling deferred during playback", kind: .deferredForPlayback)
                return nil
            }
            do {
                permit = try await hostScheduler.acquire(host: origin, priority: .background)
            } catch {
                if !closed, (hostScheduler.hasActivePlayer(for: origin) || inFlight.withLock({ $0.deferredOrigins.contains(origin) })) {
                    recordFailure("remote sampling deferred during playback", kind: .deferredForPlayback)
                }
                return nil
            }
            if closed || Task.isCancelled {
                permit?.release()
                if !closed, (hostScheduler.hasActivePlayer(for: origin) || inFlight.withLock({ $0.deferredOrigins.contains(origin) })) {
                    recordFailure("remote sampling deferred during playback", kind: .deferredForPlayback)
                }
                return nil
            }
            if hostScheduler.hasActivePlayer(for: origin) || inFlight.withLock({ $0.deferredOrigins.contains(origin) }) {
                permit?.release()
                recordFailure("remote sampling deferred during playback", kind: .deferredForPlayback)
                return nil
            }
        }
        defer { permit?.release() }

        let request = Self.request(for: authorizedSource, start: start, count: count)
        let response: BoundedHTTPTransfer.Response
        do {
            if let transfer {
                response = try await transfer(request, count)
                let required = DriveFileBodyFailure.minimumPrefix(in: response.http)
                if !response.data.isEmpty {
                    let received = Int64(response.data.count)
                    bytesRead += received
                    readState.addBytes(received)
                }
                if DriveFileBodyFailure.endedEarly(received: response.data.count, required: required, error: nil) {
                    recordFailure("drive sent no data", kind: .noData)
                    return nil
                }
            } else {
                let state = readState
                let remaining = remainingTimeout?() ?? requestTimeout
                response = try await Self.fetchLive(
                    request, limit: count, allowMetered: allowMetered,
                    timeout: requestTimeout,
                    stallTimeout: stallTimeout,
                    remainingTimeout: remaining,
                    firstByteNoDataTimeout: firstByteNoDataTimeout,
                    clock: clock,
                    sleep: sleep,
                    onHeadersExpectingBody: { required, at in state.noteHeadersExpectingBody(requiredPrefix: required, at: at) },
                    onHeadersMetrics: { start, elapsed in state.noteHeadersMetrics(responseStartDate: start, elapsed: elapsed) },
                    onBytesReceived: { state.addBytes($0) })
                bytesRead = state.snapshot().bytesRead
            }
        } catch let error as RemotePosterChunkTransfer.TransferFailure {
            bytesRead = readState.snapshot().bytesRead
            guard !closed else { return nil }
            switch error {
            case .noData:
                recordFailure("drive sent no data", kind: .noData)
            case .stalledWithoutBody:
                // whole:F4: whole-read classification — 0 body bytes ever -> `.noData`; any prior bytes -> `.timedOut`.
                if bytesRead == 0 {
                    recordFailure("drive sent no data", kind: .noData)
                } else {
                    recordFailure("drive sample timed out", kind: .timedOut)
                }
            case .timedOut:
                recordFailure("drive sample timed out", kind: .timedOut)
            case .metered:
                recordFailure("network unavailable or metered", kind: .metered)
            case .invalidResponse, .tooLarge, .network:
                recordFailure("drive range request failed", kind: .unavailable)
            }
            return nil
        } catch is CancellationError {
            bytesRead = readState.snapshot().bytesRead
            if !closed, let origin,
               (hostScheduler?.hasActivePlayer(for: origin) == true || inFlight.withLock({ $0.deferredOrigins.contains(origin) })) {
                recordFailure("remote sampling deferred during playback", kind: .deferredForPlayback)
            }
            return nil
        } catch let error as URLError {
            bytesRead = readState.snapshot().bytesRead
            guard !closed else { return nil }
            if error.code == .cancelled, let origin,
               (hostScheduler?.hasActivePlayer(for: origin) == true || inFlight.withLock({ $0.deferredOrigins.contains(origin) })) {
                recordFailure("remote sampling deferred during playback", kind: .deferredForPlayback)
            } else if error.code == .timedOut {
                recordFailure("drive sample timed out", kind: .timedOut)
            } else if let reason = error.networkUnavailableReason,
                      reason == .expensive || reason == .constrained || reason == .cellular {
                recordFailure("network unavailable or metered", kind: .metered)
            } else {
                recordFailure("drive range request failed", kind: .unavailable)
            }
            return nil
        } catch {
            bytesRead = readState.snapshot().bytesRead
            guard !closed else { return nil }
            recordFailure("drive range request failed", kind: .unavailable)
            return nil
        }
        guard !closed else { return nil }
        guard let chunk = Self.chunk(from: response, start: start, count: count),
              total == nil || total == chunk.total else {
            let isAuth = [401, 403].contains(response.http.statusCode)
            let reason = isAuth ? "drive access expired or denied" : "drive byte range unavailable"
            recordFailure(reason, kind: .unavailable, isAuthFailure: isAuth)
            return nil
        }
        total = chunk.total
        chunks[start] = chunk
        return chunk
    }

    static func request(for source: MediaSource, start: Int64, count: Int) -> URLRequest {
        var request = URLRequest(url: source.url)
        let sanitized = PlaybackSourceOverride(userAgent: source.userAgent, referer: source.referer, headers: source.headers)
        let reserved = ["range", "host", "content-length", "accept-encoding", "connection", "transfer-encoding", "proxy-authorization", "upgrade", "te"]
        for (name, value) in sanitized.headers where !reserved.contains(name.lowercased()) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let agent = sanitized.userAgent { request.setValue(agent, forHTTPHeaderField: "User-Agent") }
        if let referer = sanitized.referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(start)-\(start + Int64(count) - 1)", forHTTPHeaderField: "Range")
        return request
    }

    private static func fetchLive(_ request: URLRequest, limit: Int, allowMetered: Bool,
                                  timeout: TimeInterval,
                                  stallTimeout: TimeInterval?,
                                  remainingTimeout: TimeInterval,
                                  firstByteNoDataTimeout: TimeInterval?,
                                  clock: @escaping @Sendable () -> Date,
                                  sleep: @escaping RemotePosterChunkTransfer.SleepFunction,
                                  onHeadersExpectingBody: @escaping @Sendable (Int, Date) -> Void,
                                  onHeadersMetrics: @escaping @Sendable (Date, TimeInterval) -> Void,
                                  onBytesReceived: @escaping @Sendable (Int64) -> Void) async throws -> BoundedHTTPTransfer.Response {
        let configuration: URLSessionConfiguration
        if let stallTimeout {
            let stall = stallTimeout.isFinite ? max(0.05, stallTimeout) : 12.0
            let remaining = remainingTimeout.isFinite ? max(0.05, remainingTimeout) : max(stall, 45.0)
            configuration = BoundedHTTPTransfer.hardenedConfiguration(timeout: stall)
            // The app-level stall watchdog enforces `stallTimeout` (12 s silence window, counted from headers
            // once headers arrive); keep URLSession's idle timer slightly above `stall` as a net and never
            // cap `timeoutIntervalForResource` at 12 s so steadily trickling chunks can complete.
            configuration.timeoutIntervalForRequest = max(stall + 0.5, 0.1)
            configuration.timeoutIntervalForResource = min(600, max(stall + 2.0, remaining + 2.0))
        } else {
            // Legacy poster-wall path (`chooseRemote`): preserve exact 3 s per-chunk/resource timeouts.
            let clamped = timeout.isFinite ? min(12, max(0.05, timeout)) : 3
            configuration = BoundedHTTPTransfer.hardenedConfiguration(timeout: clamped)
            if let fb = firstByteNoDataTimeout {
                let clampedFB = fb.isFinite ? min(12, max(0.05, fb)) : DriveFileBodyFailure.firstByteTimeout
                configuration.timeoutIntervalForRequest = clampedFB + 0.05
                configuration.timeoutIntervalForResource = max(clamped, clampedFB + 2)
            } else {
                configuration.timeoutIntervalForRequest = clamped
                configuration.timeoutIntervalForResource = clamped
            }
        }
        configuration.allowsCellularAccess = allowMetered
        configuration.allowsExpensiveNetworkAccess = allowMetered
        configuration.allowsConstrainedNetworkAccess = allowMetered
        if request.url?.scheme?.lowercased() == "http" {
            // A plain-HTTP request may carry more than Authorization (e.g. cookies).
            configuration.connectionProxyDictionary = [:]
        } else {
            WebDAVClient.applyProxy(WebDAVClient.proxyURL, to: configuration, for: request)
        }
        return try await RemotePosterChunkTransfer(
            configuration: configuration, maximumBytes: limit,
            stallTimeout: stallTimeout,
            firstByteNoDataTimeout: firstByteNoDataTimeout,
            clock: clock,
            sleep: sleep,
            onHeadersExpectingBody: onHeadersExpectingBody,
            onHeadersMetrics: onHeadersMetrics,
            onBytesReceived: onBytesReceived
        ).run(request)
    }

    static func chunk(from response: BoundedHTTPTransfer.Response, start: Int64, count: Int) -> Chunk? {
        let data = response.data
        let encoding = response.http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard encoding == nil || encoding == "identity", !data.isEmpty, data.count <= count else { return nil }
        // A small file that fits wholly in the first request needs no upstream Range support.
        if response.http.statusCode == 200, start == 0 { return Chunk(start: 0, total: Int64(data.count), data: data) }
        guard response.http.statusCode == 206,
              let header = response.http.value(forHTTPHeaderField: "Content-Range"), header.hasPrefix("bytes ") else { return nil }
        let range = header.dropFirst(6).split(separator: "/")
        guard range.count == 2, let total = Int64(range[1]), total > start else { return nil }
        let ends = range[0].split(separator: "-", omittingEmptySubsequences: false)
        guard ends.count == 2, Int64(ends[0]) == start,
              let end = Int64(ends[1]), end == start + min(Int64(count), total - start) - 1,
              end - start + 1 == Int64(data.count) else { return nil }
        return Chunk(start: start, total: total, data: data)
    }
}

/// A short-lived HTTP listener bound to IPv4 loopback. It serves one randomly named route
/// and accepts only GET with at most one byte range. It synthesizes its response headers so
/// FFmpeg can seek without access to the drive's address, headers or errors.
final class RemotePosterRelay: @unchecked Sendable {
    struct RangeRequest: Equatable, Sendable {
        let start: Int64
        let end: Int64?
    }

    private struct Client {
        let order: UInt64
        let connection: NWConnection
        let headDeadline: DispatchWorkItem
        var task: Task<Void, Never>?
    }

    private static let maxClients = 4
    private static let requestHeadTimeout: DispatchTimeInterval = .seconds(2)
    private static let requestHeadLimit = 8 * 1024
    private static let headerEnd = Data("\r\n\r\n".utf8)
    private let path: String
    private let bytes: RemotePosterByteSource
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Flayer.RemotePosterRelay", qos: .utility)
    // Confined to queue. The budget includes only parsed requests for this relay.
    private var stopped = false
    private var startContinuation: CheckedContinuation<UInt16?, Never>?
    private var requestsLeft: Int
    private var nextClientOrder: UInt64 = 0
    private var clients: [UUID: Client] = [:]

    init?(bytes: RemotePosterByteSource, requestLimit: Int = 32) {
        let parameters = NWParameters.tcp
        guard let port = try? RelayListenPort.next(.poster) else { return nil }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        self.listener = listener
        self.bytes = bytes
        self.requestsLeft = max(1, requestLimit)
        var random = SystemRandomNumberGenerator()
        let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &random)) }
        path = "/" + token.joined() + "/media"
    }

    func address(port: UInt16) -> String { "http://\(Self.host(port: port))\(path)" }

    private static func host(port: UInt16) -> String { "127.0.0.1:\(port)" }

    func start() async -> UInt16? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<UInt16?, Never>) in
                queue.async {
                    guard !self.stopped else {
                        continuation.resume(returning: nil)
                        return
                    }
                    self.startContinuation = continuation
                    self.listener.stateUpdateHandler = { [weak self] state in
                        self?.listenerState(state)
                    }
                    self.listener.newConnectionHandler = { [weak self] connection in
                        guard let self, !self.stopped else { connection.cancel(); return }
                        self.accept(connection)
                    }
                    self.listener.start(queue: self.queue)
                }
            }
        } onCancel: {
            queue.async {
                // A cancellation that lands before the start block has run finds no continuation to answer; the mark makes
                // that block answer nil itself instead of starting a listener that was already cancelled.
                self.stopped = true
                self.listener.cancel()
                self.finishStart(nil)
            }
        }
    }

    private func listenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            finishStart(listener.port?.rawValue)
        case .waiting, .failed, .cancelled:
            listener.cancel()
            finishStart(nil)
        default:
            break
        }
    }

    private func finishStart(_ port: UInt16?) {
        guard let continuation = startContinuation else { return }
        startContinuation = nil
        continuation.resume(returning: port)
    }

    func stop() async {
        await bytes.close()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.stopped = true
                self.listener.cancel()
                self.finishStart(nil)
                for id in Array(self.clients.keys) { self.close(id) }
                continuation.resume()
            }
        }
    }

    func clientCounts() async -> (total: Int, active: Int) {
        await withCheckedContinuation { continuation in
            queue.async {
                let active = self.clients.values.filter { $0.task != nil }.count
                continuation.resume(returning: (self.clients.count, active))
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        guard requestsLeft > 0, let port = listener.port?.rawValue else { connection.cancel(); return }
        if clients.count >= Self.maxClients {
            // Evict the oldest socket that has not yet parsed a complete request header so
            // idle loopback connections cannot starve legitimate ffprobe/ffmpeg requests.
            guard let victim = clients
                .filter({ $0.value.task == nil })
                .min(by: { $0.value.order < $1.value.order })?.key else {
                connection.cancel()
                return
            }
            close(victim)
        }
        let id = UUID()
        let order = nextClientOrder
        nextClientOrder &+= 1
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.clients[id]?.task == nil else { return }
            self.close(id)
        }
        clients[id] = Client(order: order, connection: connection, headDeadline: deadline)
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.requestHeadTimeout, execute: deadline)
        receiveHeader(on: connection, id: id, port: port, pending: Data())
    }

    private func close(_ id: UUID) {
        guard let client = clients.removeValue(forKey: id) else { return }
        client.headDeadline.cancel()
        client.task?.cancel()
        client.connection.cancel()
    }

    private func receiveHeader(on connection: NWConnection, id: UUID, port: UInt16, pending: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.requestHeadLimit - pending.count) {
            [weak self] fragment, _, complete, error in
            guard let self, let client = self.clients[id] else { return }
            guard error == nil, let fragment, !fragment.isEmpty else { self.close(id); return }
            let data = pending + fragment
            if let end = data.range(of: Self.headerEnd) {
                guard let header = String(data: data[..<end.lowerBound], encoding: .utf8),
                      let range = self.parse(header, port: port), self.requestsLeft > 0 else { self.close(id); return }
                client.headDeadline.cancel()
                self.requestsLeft -= 1
                self.clients[id]?.task = Task {
                    await self.serve(connection, range: range)
                    self.queue.async { self.close(id) }
                }
            } else if !complete, data.count < Self.requestHeadLimit {
                self.receiveHeader(on: connection, id: id, port: port, pending: data)
            } else {
                self.close(id)
            }
        }
    }

    private func serve(_ connection: NWConnection, range: RangeRequest) async {
        guard var chunk = await bytes.read(at: range.start), range.start < chunk.total else {
            _ = await Self.send(Data("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8), on: connection, final: true)
            return
        }
        let end = min(range.end ?? chunk.total - 1, chunk.total - 1)
        let headers = "HTTP/1.1 206 Partial Content\r\nAccept-Ranges: bytes\r\n" +
            "Content-Range: bytes \(range.start)-\(end)/\(chunk.total)\r\nContent-Length: \(end - range.start + 1)\r\n" +
            "Content-Type: application/octet-stream\r\nConnection: close\r\n\r\n"
        guard await Self.send(Data(headers.utf8), on: connection) else { return }
        var offset = range.start
        while !Task.isCancelled {
            let start = Int(offset - chunk.start)
            let count = Int(min(Int64(chunk.data.count - start), end - offset + 1))
            guard count > 0 else { return }
            offset += Int64(count)
            let final = offset > end
            guard await Self.send(chunk.data.subdata(in: start..<(start + count)), on: connection, final: final),
                  !final, let next = await bytes.read(at: offset) else { return }
            chunk = next
        }
    }

    func parse(_ header: String, port: UInt16) -> RangeRequest? {
        let lines = header.components(separatedBy: "\r\n")
        guard let request = lines.first, request == "GET \(path) HTTP/1.1" || request == "GET \(path) HTTP/1.0" else { return nil }
        let fields = lines.dropFirst()
        let hosts = fields.filter { $0.lowercased().hasPrefix("host:") }
        guard hosts.count == 1, let host = hosts.first,
              host.dropFirst(5).trimmingCharacters(in: .whitespaces) == Self.host(port: port) else { return nil }
        let ranges = fields.filter { $0.lowercased().hasPrefix("range:") }
        guard let value = ranges.first else { return RangeRequest(start: 0, end: nil) }
        let text = value.dropFirst(6).trimmingCharacters(in: .whitespaces).lowercased()
        let edges = text.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard ranges.count == 1, text.hasPrefix("bytes="), edges.count == 2, let start = Int64(edges[0]), start >= 0 else { return nil }
        if edges[1].isEmpty { return RangeRequest(start: start, end: nil) }
        guard let end = Int64(edges[1]), end >= start else { return nil }
        return RangeRequest(start: start, end: end)
    }

    private static func send(_ data: Data, on connection: NWConnection, final: Bool = false) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }
}
