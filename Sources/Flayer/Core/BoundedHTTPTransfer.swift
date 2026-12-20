import CryptoKit
import Darwin
import Foundation

/// One bounded, cancellable HTTP exchange without cookies, cache or stored
/// credentials. Redirects follow an explicit policy, the body is capped, and it
/// can stream into a private file while its SHA-256 is computed. Nothing here
/// logs URLs, headers or bodies.
public final class BoundedHTTPTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public enum RedirectPolicy: Sendable, Equatable {
        case refuse
        /// Same scheme, host and port as the original request.
        case sameOrigin(maximum: Int)
        /// HTTPS only, to exactly these hosts (lowercased).
        case httpsHosts(Set<String>, maximum: Int)
    }

    public enum TransferError: Error, Equatable, LocalizedError {
        case invalidResponse, tooLarge, redirectRefused, timeout, network, file
        public var errorDescription: String? {
            switch self {
            case .invalidResponse: return FL("服务器返回了无法识别的响应")
            case .tooLarge: return FL("下载内容超过允许的大小")
            case .redirectRefused: return FL("服务器把请求转到了不被允许的地址")
            case .timeout: return FL("网络请求超时")
            case .network: return FL("网络连接失败")
            case .file: return FL("无法写入下载文件")
            }
        }
    }

    public struct Response: Sendable {
        public let http: HTTPURLResponse
        /// Empty for file output, discarded statuses, and non-2xx responses unless errorBodyLimit was requested.
        public let data: Data
        public let sha256: String
        public let byteCount: Int
    }

    /// An ephemeral configuration with cookies, cache and credential storage off.
    public static func hardenedConfiguration(_ base: URLSessionConfiguration? = nil, timeout: TimeInterval) -> URLSessionConfiguration {
        let config = base ?? .ephemeral
        config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        config.urlCache = nil; config.urlCredentialStorage = nil; config.httpAdditionalHeaders = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let seconds = timeout.isFinite ? min(600, max(0.1, timeout)) : 30
        // Request timeout is the idle limit; large downloads get a longer total budget.
        config.timeoutIntervalForRequest = seconds
        config.timeoutIntervalForResource = max(seconds * 4, 600)
        return config
    }

    private let configuration: URLSessionConfiguration
    private let maximumBytes: Int
    private let redirects: RedirectPolicy
    private let destination: URL?
    private let preserveURLErrorCode: Bool
    private let errorBodyLimit: Int
    private let discardBodyForStatuses: Set<Int>
    private let prepareRedirect: (@Sendable (URLRequest) throws -> URLRequest)?
    // Setup, delegate callbacks, cancellation and final cleanup have one owner. In
    // particular a cancel cannot close a descriptor on another thread while it is written.
    private let state = DispatchQueue(label: "Flayer.BoundedHTTPTransfer")
    private var started = false
    private var continuation: CheckedContinuation<Response, Error>?
    private var session: URLSession?
    private var original: URL?
    private var redirectCount = 0
    private var response: HTTPURLResponse?
    private var data = Data()
    private var received = 0
    private var hasher = SHA256()
    private var handle: FileHandle?
    private var cancelled = false

    /// `destination` must not exist yet; it is created 0600 and removed again
    /// when the transfer fails.
    /// With `preserveURLErrorCode`, callers can classify transport failures by code without exposing the original URL error.
    /// `prepareRedirect` can reauthorize an allowed redirect before any follow-up request is sent.
    public init(configuration: URLSessionConfiguration, maximumBytes: Int, redirects: RedirectPolicy = .refuse,
                destination: URL? = nil, preserveURLErrorCode: Bool = false, errorBodyLimit: Int = 0,
                discardBodyForStatuses: Set<Int> = [],
                prepareRedirect: (@Sendable (URLRequest) throws -> URLRequest)? = nil) {
        self.configuration = configuration
        self.maximumBytes = max(1, maximumBytes)
        self.redirects = redirects
        self.destination = destination
        self.preserveURLErrorCode = preserveURLErrorCode
        // File sinks never receive non-success responses. Cloud status classification is bounded in memory.
        self.errorBodyLimit = destination == nil ? min(max(1, maximumBytes), max(0, errorBodyLimit)) : 0
        self.discardBodyForStatuses = destination == nil ? discardBodyForStatuses : []
        self.prepareRedirect = prepareRedirect
    }

    public func run(_ request: URLRequest) async throws -> Response {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                state.async {
                    guard !self.cancelled else { continuation.resume(throwing: CancellationError()); return }
                    guard !self.started else { continuation.resume(throwing: TransferError.invalidResponse); return }
                    self.started = true; self.continuation = continuation; self.original = request.url
                    let callbacks = OperationQueue(); callbacks.maxConcurrentOperationCount = 1
                    callbacks.underlyingQueue = self.state
                    let session = URLSession(configuration: self.configuration, delegate: self, delegateQueue: callbacks)
                    self.session = session; session.dataTask(with: request).resume()
                }
            }
        }, onCancel: {
            self.state.async { self.cancelled = true; self.finish(.failure(CancellationError())) }
        })
    }

    private func finish(_ result: Result<Response, Error>) {
        guard let continuation else { return }
        let session = self.session, handle = self.handle
        self.continuation = nil; self.session = nil; self.handle = nil
        var answer = result
        if let handle {
            do { if case .success = answer { try handle.synchronize() }; try handle.close() }
            catch { try? handle.close(); answer = .failure(TransferError.file) }
            if case .failure = answer, let destination { try? FileManager.default.removeItem(at: destination) }
        }
        session?.invalidateAndCancel()
        continuation.resume(with: answer)
    }

    static func allows(_ policy: RedirectPolicy, from original: URL?, to next: URL?, count: Int) -> Bool {
        guard let original, let next, let host = next.host?.lowercased(), next.user == nil, next.password == nil else { return false }
        func port(_ url: URL) -> Int? {
            url.port ?? (url.scheme?.lowercased() == "https" ? 443 : (url.scheme?.lowercased() == "http" ? 80 : nil))
        }
        switch policy {
        case .refuse: return false
        case .sameOrigin(let maximum):
            return count < maximum && next.scheme?.lowercased() == original.scheme?.lowercased()
                && host == original.host?.lowercased() && port(next) == port(original)
        case .httpsHosts(let hosts, let maximum):
            return count < maximum && next.scheme?.lowercased() == "https" && hosts.contains(host)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard continuation != nil else { completionHandler(nil); return }
        let allowed = Self.allows(redirects, from: original, to: request.url, count: redirectCount)
        if allowed { redirectCount += 1 }
        guard allowed else { completionHandler(nil); finish(.failure(TransferError.redirectRefused)); return }
        do { completionHandler(try prepareRedirect?(request) ?? request) }
        catch { completionHandler(nil); finish(.failure(error)) }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); finish(.failure(TransferError.invalidResponse)); return
        }
        let isSuccess = (200...299).contains(http.statusCode)
        if discardBodyForStatuses.contains(http.statusCode) || (!isSuccess && errorBodyLimit == 0) {
            completionHandler(.cancel)
            finish(.success(.init(http: http, data: Data(), sha256: "", byteCount: 0)))
            return
        }
        guard !isSuccess || response.expectedContentLength <= Int64(maximumBytes) else {
            completionHandler(.cancel); finish(.failure(TransferError.tooLarge)); return
        }
        guard continuation != nil else { completionHandler(.cancel); return }
        // No failure can remove a pre-existing destination, or leave a naked empty file on HTTP error.
        if let destination, handle == nil {
            let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { finish(.failure(TransferError.file)); completionHandler(.cancel); return }
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        self.response = http; completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard continuation != nil else { return }
        if let response, !(200...299).contains(response.statusCode) {
            data.append(contentsOf: chunk.prefix(errorBodyLimit - data.count))
            if data.count == errorBodyLimit {
                finish(.success(.init(http: response, data: data, sha256: "", byteCount: data.count)))
            }
            return
        }
        guard chunk.count <= maximumBytes - received else { finish(.failure(TransferError.tooLarge)); return }
        received += chunk.count
        hasher.update(data: chunk)
        var writeFailed = false
        if let handle {
            do { try handle.write(contentsOf: chunk) } catch { writeFailed = true }
        } else {
            data.append(chunk)
        }
        if writeFailed { finish(.failure(TransferError.file)) }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            let code = (error as? URLError)?.code
            if code == .cancelled { finish(.failure(CancellationError())) }
            else if preserveURLErrorCode, let code { finish(.failure(URLError(code))) }
            else { finish(.failure(code == .timedOut ? TransferError.timeout : TransferError.network)) }
            return
        }
        guard continuation != nil else { return }
        let response = self.response, data = self.data
        let isError = response.map { !(200...299).contains($0.statusCode) } ?? false
        let count = isError ? data.count : received
        let digest = isError ? "" : hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard let response else { finish(.failure(TransferError.invalidResponse)); return }
        finish(.success(.init(http: response, data: data, sha256: digest, byteCount: count)))
    }
}
