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
        /// Empty when the body went to `destination` or the status was not 2xx.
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
    private let prepareRedirect: (@Sendable (URLRequest) throws -> URLRequest)?
    private let lock = NSLock()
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
                destination: URL? = nil, preserveURLErrorCode: Bool = false,
                prepareRedirect: (@Sendable (URLRequest) throws -> URLRequest)? = nil) {
        self.configuration = configuration
        self.maximumBytes = max(1, maximumBytes)
        self.redirects = redirects
        self.destination = destination
        self.preserveURLErrorCode = preserveURLErrorCode
        self.prepareRedirect = prepareRedirect
    }

    public func run(_ request: URLRequest) async throws -> Response {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            if let destination {
                let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw TransferError.file }
                handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            }
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !cancelled else { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                self.original = request.url
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                let task = session.dataTask(with: request)
                self.session = session
                lock.unlock(); task.resume()
            }
        }, onCancel: { self.cancel() })
    }

    private func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<Response, Error>) {
        lock.lock()
        let continuation = self.continuation, session = self.session, handle = self.handle
        self.continuation = nil; self.session = nil; self.handle = nil
        lock.unlock()
        guard let continuation else { return }
        try? handle?.close()
        if case .failure = result, let destination { try? FileManager.default.removeItem(at: destination) }
        session?.invalidateAndCancel()
        continuation.resume(with: result)
    }

    static func allows(_ policy: RedirectPolicy, from original: URL?, to next: URL?, count: Int) -> Bool {
        guard let original, let next, let host = next.host?.lowercased() else { return false }
        switch policy {
        case .refuse: return false
        case .sameOrigin(let maximum):
            return count < maximum && next.scheme?.lowercased() == original.scheme?.lowercased()
                && host == original.host?.lowercased() && next.port == original.port
        case .httpsHosts(let hosts, let maximum):
            return count < maximum && next.scheme?.lowercased() == "https" && hosts.contains(host)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        lock.lock()
        let allowed = Self.allows(redirects, from: original, to: request.url, count: redirectCount)
        if allowed { redirectCount += 1 }
        lock.unlock()
        guard allowed else { completionHandler(nil); finish(.failure(TransferError.redirectRefused)); return }
        do { completionHandler(try prepareRedirect?(request) ?? request) }
        catch { completionHandler(nil); finish(.failure(error)) }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); finish(.failure(TransferError.invalidResponse)); return
        }
        if !(200...299).contains(http.statusCode) {
            completionHandler(.cancel)
            finish(.success(.init(http: http, data: Data(), sha256: "", byteCount: 0)))
            return
        }
        guard response.expectedContentLength <= Int64(maximumBytes) else {
            completionHandler(.cancel); finish(.failure(TransferError.tooLarge)); return
        }
        lock.lock(); self.response = http; lock.unlock(); completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        guard continuation != nil else { lock.unlock(); return }
        guard chunk.count <= maximumBytes - received else { lock.unlock(); finish(.failure(TransferError.tooLarge)); return }
        received += chunk.count
        hasher.update(data: chunk)
        var writeFailed = false
        if let handle {
            do { try handle.write(contentsOf: chunk) } catch { writeFailed = true }
        } else {
            data.append(chunk)
        }
        lock.unlock()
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
        lock.lock()
        let response = self.response, data = self.data, count = received
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if let handle { try? handle.synchronize() }
        lock.unlock()
        guard let response else { finish(.failure(TransferError.invalidResponse)); return }
        finish(.success(.init(http: response, data: data, sha256: digest, byteCount: count)))
    }
}
