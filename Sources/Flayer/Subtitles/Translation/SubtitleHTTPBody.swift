import Foundation

/// A task-scoped delegate keeps the caller's connection pool and injected protocols.
final class SubtitleHTTPBody: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Failure: Error { case invalidResponse, tooLarge(Int) }
    typealias Reply = (Data, HTTPURLResponse)
    private let maxOK: Int
    private let maxError: Int
    private let ignore: Set<Int>
    private let redirects: BoundedHTTPTransfer.RedirectPolicy
    private let lock = NSLock()
    private var original: URL?
    private var hops = 0
    private var continuation: CheckedContinuation<Reply, Error>?
    private var response: HTTPURLResponse?
    private var data = Data()
    private var cancelled = false
    private weak var task: URLSessionDataTask?

    init(maximum: Int, errorBytes: Int = 0, ignore: Set<Int> = [],
         redirects: BoundedHTTPTransfer.RedirectPolicy = .refuse) {
        self.maxOK = maximum; self.maxError = errorBytes; self.ignore = ignore; self.redirects = redirects
    }

    func read(_ request: URLRequest, using session: URLSession) async throws -> Reply {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                task.delegate = self
                lock.lock()
                if cancelled {
                    lock.unlock(); task.cancel(); continuation.resume(throwing: CancellationError()); return
                }
                original = request.url; self.continuation = continuation; self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            let task = self.lock.withLock { self.cancelled = true; return self.task }
            task?.cancel()
            self.finish(.failure(CancellationError()))
        }
    }

    private func finish(_ result: Result<Reply, Error>) {
        let cont = lock.withLock { let c = continuation; continuation = nil; return c }
        cont?.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let allow = lock.withLock {
            guard !cancelled, BoundedHTTPTransfer.allows(redirects, from: original, to: request.url, count: hops) else { return false }
            hops += 1; return true
        }
        completionHandler(allow ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            finish(.failure(Failure.invalidResponse)); completionHandler(.cancel); return
        }
        let ok = (200..<300).contains(http.statusCode)
        if ignore.contains(http.statusCode) || (!ok && maxError == 0) {
            finish(.success((Data(), http))); completionHandler(.cancel); return
        }
        if ok, http.expectedContentLength > Int64(maxOK) {
            finish(.failure(Failure.tooLarge(http.statusCode))); completionHandler(.cancel); return
        }
        lock.withLock { self.response = http }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        let early: Result<Reply, Error>? = lock.withLock {
            guard continuation != nil, let http = response else { return nil }
            let ok = (200..<300).contains(http.statusCode)
            let remaining = (ok ? maxOK : maxError) - data.count
            if chunk.count > remaining, ok { return .failure(Failure.tooLarge(http.statusCode)) }
            data.append(contentsOf: chunk.prefix(remaining))
            return !ok && data.count == maxError ? .success((data, http)) : nil
        }
        if let early { finish(early); dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)); return }
        let result: Result<Reply, Error> = lock.withLock {
            response.map { .success((data, $0)) } ?? .failure(Failure.invalidResponse)
        }
        finish(result)
    }

    static func retryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let s = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if let n = Double(s) { return n.isFinite && n >= 0 ? n : nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss zzz"
        return f.date(from: s).map { max(0, $0.timeIntervalSince(now)) }
    }
}
