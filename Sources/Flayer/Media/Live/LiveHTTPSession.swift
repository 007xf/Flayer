import Foundation

/// The native adapters use the cookies synchronized from each platform's Flayer WebKit store.
public actor LiveSessionStore {
    public static let shared = LiveSessionStore()
    private var cookies: [String: [HTTPCookie]] = [:]
    private var anonymousDeviceIDs: [String: String] = [:]
    public init() {}
    public func importCookies(_ values: [HTTPCookie], platformID: String) { cookies[platformID] = values }
    func restoreCookiesIfEmpty(_ values: [HTTPCookie], platformID: String) {
        guard !values.isEmpty, cookies[platformID, default: []].isEmpty else { return }
        cookies[platformID] = values
    }
    public func clear(platformID: String) { cookies.removeValue(forKey: platformID); anonymousDeviceIDs.removeValue(forKey: platformID) }
    public func clearAll() { cookies.removeAll(); anonymousDeviceIDs.removeAll() }
    /// Process/session-only anonymous identifier, never a shared hard-coded device.
    public func anonymousDeviceID(platformID: String) -> String {
        if let value = anonymousDeviceIDs[platformID] { return value }
        let value = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        anonymousDeviceIDs[platformID] = value
        return value
    }
    public func cookiesForPlatform(_ platformID: String) -> [HTTPCookie] { cookies[platformID, default: []] }
    public func header(for url: URL, platformID: String) -> String? {
        let host = url.host?.lowercased() ?? "", now = Date()
        let selected = cookies[platformID, default: []].filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return (host == domain || host.hasSuffix("." + domain)) && url.path.hasPrefix(cookie.path)
                && (cookie.expiresDate == nil || cookie.expiresDate! > now) && (!cookie.isSecure || url.scheme == "https")
        }
        return selected.isEmpty ? nil : HTTPCookie.requestHeaderFields(with: selected)["Cookie"]
    }
    public func absorb(_ values: [HTTPCookie], platformID: String) {
        var saved = cookies[platformID, default: []]
        for cookie in values { saved.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }; saved.append(cookie) }
        cookies[platformID] = Array(saved.suffix(128))
    }
}

/// Bounded, ephemeral HTTP. Redirects are followed explicitly so every hop is
/// validated and authentication is never copied to a new origin.
public struct LiveHTTPSession: Sendable {
    public struct Response: Sendable {
        public let data: Data
        public let status: Int
        public let url: URL
        public let serverDate: Date?
    }
    public let store: LiveSessionStore
    public let timeout: TimeInterval
    private let session: URLSession
    public init(store: LiveSessionStore = .shared, timeout: TimeInterval = 10, session: URLSession? = nil) {
        self.store = store; self.timeout = timeout.isFinite ? max(0.2, min(30, timeout)) : 10
        if let session { self.session = session }
        else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = self.timeout; config.timeoutIntervalForResource = self.timeout
            config.httpCookieStorage = nil; config.urlCache = nil
            self.session = URLSession(configuration: config, delegate: LiveNoAutomaticRedirect(), delegateQueue: nil)
        }
    }
    public func get(_ url: URL, platformID: String, headers: [String: String] = [:], maximumBytes: Int = 8 * 1024 * 1024) async throws -> Response {
        try await request(url, platformID: platformID, method: "GET", headers: headers, body: nil, maximumBytes: maximumBytes)
    }
    public func request(_ url: URL, platformID: String, method: String = "GET", headers: [String: String] = [:],
                        body: Data? = nil, maximumBytes: Int = 8 * 1024 * 1024) async throws -> Response {
        var current = try LiveURLPolicy.validatedURL(url.absoluteString)
        var currentMethod = method, currentBody = body
        let safe = try LiveURLPolicy.safeHeaders(headers)
        var attachedHeaders = safe
        let limit = max(1, min(maximumBytes, 16 * 1024 * 1024))
        let deadline = Date().addingTimeInterval(timeout)
        do {
            for _ in 0..<6 {
                try Task.checkCancellation()
                guard deadline > Date() else { throw NativeLiveError(.timeout, FL("直播接口请求超时，请重试")) }
                var request = URLRequest(url: current)
                request.httpMethod = currentMethod; request.httpBody = currentBody
                request.timeoutInterval = max(0.1, deadline.timeIntervalSinceNow)
                request.setValue(LiveNativeUtilities.browserUserAgent, forHTTPHeaderField: "User-Agent")
                for (key, value) in attachedHeaders { request.setValue(value, forHTTPHeaderField: key) }
                if request.value(forHTTPHeaderField: "Cookie") == nil, let cookie = await store.header(for: current, platformID: platformID) {
                    request.setValue(cookie, forHTTPHeaderField: "Cookie")
                }
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse else { throw NativeLiveError(.network, FL("直播接口响应无效")) }
                let cookieHeaders = http.allHeaderFields.reduce(into: [String: String]()) { result, item in
                    if let key = item.key as? String, let value = item.value as? String { result[key] = value }
                }
                await store.absorb(HTTPCookie.cookies(withResponseHeaderFields: cookieHeaders, for: current), platformID: platformID)
                if (300...399).contains(http.statusCode) {
                    guard let location = http.value(forHTTPHeaderField: "Location"), let nextURL = URL(string: location, relativeTo: current)?.absoluteURL else {
                        throw NativeLiveError(.network, FL("直播页面重定向无效"))
                    }
                    let next = try LiveURLPolicy.validatedURL(nextURL.absoluteString)
                    if next.scheme != current.scheme || next.host != current.host || next.port != current.port {
                        attachedHeaders = attachedHeaders.filter { !["authorization", "cookie", "origin"].contains($0.key.lowercased()) }
                    }
                    current = next
                    if http.statusCode == 303 || ((http.statusCode == 301 || http.statusCode == 302) && currentMethod == "POST") {
                        currentMethod = "GET"; currentBody = nil
                    }
                    continue
                }
                switch http.statusCode {
                case 401: throw NativeLiveError(.liveLoginRequired, FL("此直播需要登录，请先在“设置 › 账号”中登录"))
                case 403: throw NativeLiveError(.liveRegionBlocked, FL("平台拒绝当前访问，可能需要登录或受地区限制"))
                case 429: throw NativeLiveError(.network, FL("平台请求频率受限，请稍后重试"))
                case 404: throw NativeLiveError(.liveOffline, FL("直播间不存在或当前不可用"))
                case 200...299: break
                default: throw NativeLiveError(.network, FL("直播接口请求失败（HTTP \(http.statusCode)）"))
                }
                if response.expectedContentLength > Int64(limit) { throw NativeLiveError(.livePlatformChanged, FL("直播响应超过大小限制")) }
                var data = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    guard data.count < limit else { throw NativeLiveError(.livePlatformChanged, FL("直播响应超过大小限制")) }
                    data.append(byte)
                }
                let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
                return Response(data: data, status: http.statusCode, url: current,
                                serverDate: http.value(forHTTPHeaderField: "Date").flatMap(formatter.date))
            }
            throw NativeLiveError(.network, FL("直播页面重定向次数过多"))
        } catch is CancellationError { throw CancellationError() }
        catch let error as NativeLiveError { throw error }
        catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw NativeLiveError(error.code == .timedOut ? .timeout : .network, error.code == .timedOut ? FL("直播接口请求超时") : FL("无法连接直播平台，请检查网络后重试"))
        } catch { throw NativeLiveError(.network, FL("直播请求失败，请检查网络后重试")) }
    }
    public func json(_ url: URL, platformID: String, headers: [String: String] = [:]) async throws -> [String: Any] {
        try LiveNativeUtilities.object(await get(url, platformID: platformID, headers: headers).data)
    }
}

private final class LiveNoAutomaticRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
