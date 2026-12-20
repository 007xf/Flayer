import Foundation

/// A single ephemeral connection pool per logical live API session. Each task owns its
/// private response/limit and completes once even when its caller cancels before resume.
final class LiveHTTPBodyPool: @unchecked Sendable {
    private let router = Router()
    private let session: URLSession
    init(configuration: URLSessionConfiguration) {
        let config = configuration.copy() as! URLSessionConfiguration
        config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil; config.urlCache = nil
        session = URLSession(configuration: config, delegate: router, delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }

    struct Reply: @unchecked Sendable { let http: HTTPURLResponse; let data: Data }
    private struct Job {
        let limit: Int
        let prefix: Bool
        let continuation: CheckedContinuation<Reply, Error>
        var http: HTTPURLResponse?
        var data = Data()
    }
    private final class Router: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var jobs: [Int: Job] = [:]
        func install(_ id: Int, limit: Int, prefix: Bool, continuation: CheckedContinuation<Reply, Error>) {
            lock.lock(); jobs[id] = Job(limit: limit, prefix: prefix, continuation: continuation); lock.unlock()
        }
        func complete(_ id: Int, error: Error? = nil) {
            lock.lock(); let job = jobs.removeValue(forKey: id); lock.unlock()
            guard let job else { return }
            if let error { job.continuation.resume(throwing: error) }
            else if let http = job.http { job.continuation.resume(returning: Reply(http: http, data: job.data)) }
            else { job.continuation.resume(throwing: NativeLiveError(.network, FL("直播接口响应无效"))) }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            // The caller validates, filters headers and applies its own finite hop budget.
            completionHandler(nil)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let id = dataTask.taskIdentifier
            guard let http = response as? HTTPURLResponse else {
                complete(id, error: NativeLiveError(.network, FL("直播接口响应无效"))); completionHandler(.cancel); return
            }
            lock.lock()
            guard let limit = jobs[id]?.limit else { lock.unlock(); completionHandler(.cancel); return }
            let prefix = jobs[id]?.prefix == true
            jobs[id]?.http = http; lock.unlock()
            if !(200...299).contains(http.statusCode) { complete(id); completionHandler(.cancel) }
            else if !prefix && http.expectedContentLength > Int64(limit) {
                complete(id, error: NativeLiveError(.livePlatformChanged, FL("直播响应超过大小限制"))); completionHandler(.cancel)
            } else { completionHandler(.allow) }
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let id = dataTask.taskIdentifier
            lock.lock()
            guard let size = jobs[id]?.data.count, let limit = jobs[id]?.limit else { lock.unlock(); return }
            if jobs[id]?.prefix == true, data.count >= limit - size {
                jobs[id]?.data.append(data.prefix(limit - size))
                lock.unlock(); complete(id); dataTask.cancel()
            } else if data.count > limit - size {
                lock.unlock(); complete(id, error: NativeLiveError(.livePlatformChanged, FL("直播响应超过大小限制"))); dataTask.cancel()
            } else { jobs[id]?.data.append(data); lock.unlock() }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            complete(task.taskIdentifier, error: error)
        }
    }
    func load(_ request: URLRequest, limit: Int, prefix: Bool = false) async throws -> Reply {
        // Foundation's per-request timeout is an idle timeout, not a deadline for a trickling body.
        try await withThrowingTaskGroup(of: Reply.self) { group in
            group.addTask { try await self.transfer(request, limit: limit, prefix: prefix) }
            group.addTask { try await Task.sleep(nanoseconds: UInt64(max(0.001, min(60, request.timeoutInterval)) * 1e9)); throw URLError(.timedOut) }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }
    private func transfer(_ request: URLRequest, limit: Int, prefix: Bool) async throws -> Reply {
        let task = session.dataTask(with: request), router = self.router
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                router.install(task.taskIdentifier, limit: limit, prefix: prefix, continuation: continuation)
                if Task.isCancelled {
                    router.complete(task.taskIdentifier, error: CancellationError()); task.cancel()
                } else { task.resume() }
            }
        } onCancel: {
            router.complete(task.taskIdentifier, error: CancellationError()); task.cancel()
        }
    }
}
