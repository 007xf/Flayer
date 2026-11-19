import AppKit
import Foundation

/// WebDAV listing and subtitle download. Requests go through BoundedHTTPTransfer: no cookies, cache
/// or stored credentials, same-origin redirects only, capped bodies. The `Authorization` value comes
/// from `authorization` for each request and is never kept, logged or placed in an error.
public struct WebDAVClient: Sendable {
    public static let listingLimit = 8 * 1024 * 1024
    public static let subtitleLimit = 20 * 1024 * 1024
    public static let entryLimit = 20_000

    private static let proxyLock = NSLock()
    nonisolated(unsafe) private static var proxy: URL?
    /// The app's configured HTTP proxy (the one mpv uses); applied to listings, probes and subtitle
    /// downloads except for loopback servers.
    public static var proxyURL: URL? {
        get { proxyLock.lock(); defer { proxyLock.unlock() }; return proxy }
        set { proxyLock.lock(); proxy = newValue; proxyLock.unlock() }
    }

    /// The proxy decision for one request: the configured proxy, unless the request carries the drive's
    /// `Authorization` over plain http (`RemoteDriveProxyPolicy`), which gets no proxy at all (the empty
    /// dictionary also overrides the system settings).
    static func applyProxy(_ proxy: URL?, to configuration: URLSessionConfiguration, for request: URLRequest) {
        let carries = request.value(forHTTPHeaderField: "Authorization") != nil
        if let url = request.url, !RemoteDriveProxyPolicy.mayUseProxy(to: url, carriesAuthorization: carries) {
            configuration.connectionProxyDictionary = [:]
        } else {
            applyProxy(proxy, to: configuration)
        }
    }

    static func applyProxy(_ proxy: URL?, to configuration: URLSessionConfiguration) {
        guard let proxy, let host = proxy.host else { return }
        let scheme = proxy.scheme?.lowercased() ?? "http"
        let port = proxy.port ?? (scheme == "https" ? 443 : (scheme == "socks5" ? 1080 : 80))
        var dictionary: [AnyHashable: Any] = ["ExceptionsList": ["localhost", "127.0.0.1", "::1"]]
        if scheme == "socks5" {
            dictionary["SOCKSEnable"] = 1; dictionary["SOCKSProxy"] = host; dictionary["SOCKSPort"] = port
        } else {
            dictionary["HTTPEnable"] = 1; dictionary["HTTPProxy"] = host; dictionary["HTTPPort"] = port
            dictionary["HTTPSEnable"] = 1; dictionary["HTTPSProxy"] = host; dictionary["HTTPSPort"] = port
        }
        configuration.connectionProxyDictionary = dictionary
    }

    public let baseURL: URL
    private let authorization: @Sendable (URL) -> String?
    private let makeConfiguration: @Sendable () -> URLSessionConfiguration
    private let timeout: TimeInterval
    private let downloadDirectory: @Sendable () -> URL

    public init(baseURL: URL, authorization: @escaping @Sendable (URL) -> String?,
                configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
                timeout: TimeInterval = 20,
                downloadDirectory: @escaping @Sendable () -> URL = { WebDAVClient.runDirectory }) {
        self.baseURL = baseURL; self.authorization = authorization; self.makeConfiguration = configuration
        self.timeout = timeout; self.downloadDirectory = downloadDirectory
    }

    // MARK: Listing

    /// PROPFIND Depth 1: the folder's children, filtered and sorted like an SMB folder.
    public func list(_ folder: URL) async throws -> [NetworkShareEntry] {
        guard Self.isInside(folder, base: baseURL) else { throw Self.outside() }
        let folder = Self.directoryURL(folder)
        var request = URLRequest(url: folder)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml, text/xml", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.propfindBody.utf8)
        let response = try await run(request, limit: Self.listingLimit)
        let status = response.http.statusCode
        guard status == 207 else { throw Self.error(forStatus: status) }
        let parsed = WebDAVMultistatus.parse(response.data)
        guard let rows = parsed else {
            throw FlayerError(category: .network, message: FL("服务器返回了无法识别的 WebDAV 数据"), recoveries: [.retry])
        }
        guard rows.count <= Self.entryLimit else {
            throw FlayerError(category: .network, message: FL("这个文件夹的条目太多，无法列出"))
        }
        var entries: [NetworkShareEntry] = []
        var outside = 0, inside = 0
        for row in rows {
            guard let url = Self.resolve(row.href, relativeTo: folder), Self.sameOrigin(url, folder),
                  Self.isInside(url, base: baseURL) else { outside += 1; continue }
            inside += 1
            if Self.pathComponents(url) == Self.pathComponents(folder) { continue }
            let name = url.lastPathComponent
            // Playlist files (cue, m3u, ...) are not offered: they would pull other addresses into the queue.
            guard !name.isEmpty, !NetworkShareBrowser.isIgnored(name: name), !PlaylistStore.isPlaylistFile(url),
                  let kind = NetworkShareBrowser.kind(of: url, isFolder: row.isCollection) else { continue }
            let entryURL = row.isCollection ? Self.directoryURL(url) : url
            entries.append(NetworkShareEntry(url: entryURL, name: name, kind: kind, size: row.isCollection ? nil : row.size,
                                             modified: row.modified))
        }
        // Every row pointing outside the server's folder is a broken or hostile answer, not an empty folder.
        if outside > 0, inside == 0 {
            throw FlayerError(category: .network, message: FL("服务器返回的条目不在这个文件夹内"), recoveries: [.retry])
        }
        return NetworkShareBrowser.sorted(entries)
    }

    /// One authenticated PROPFIND (Depth 0) on the root: the server is up and accepts the credentials.
    public func ping() async throws {
        var request = URLRequest(url: Self.directoryURL(baseURL))
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.propfindBody.utf8)
        let status = try await run(request, limit: Self.listingLimit).http.statusCode
        guard status == 207 else { throw Self.error(forStatus: status) }
    }

    private static let propfindBody = """
        <?xml version="1.0" encoding="utf-8"?><D:propfind xmlns:D="DAV:"><D:prop>\
        <D:resourcetype/><D:getcontentlength/><D:getlastmodified/></D:prop></D:propfind>
        """

    // MARK: Subtitle download

    /// A subtitle file, saved into this run's temporary folder under the app's caches.
    public func download(_ file: URL, maxBytes: Int = WebDAVClient.subtitleLimit) async throws -> URL {
        guard Self.isInside(file, base: baseURL) else { throw Self.outside() }
        let folder = downloadDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { throw FlayerError(category: .internalError, message: FL("无法写入临时字幕文件")) }
        let destination = folder.appendingPathComponent(Self.safeFileName(file.lastPathComponent))
        do {
            // The same resolve step as playback: a redirect to a CDN is followed to its signed URL, and the
            // header goes only to URLs of this server (the authorization closure answers nil for others).
            var request = URLRequest(url: try await resolve(file).url)
            request.httpMethod = "GET"
            let response = try await run(request, limit: min(max(1, maxBytes), Self.subtitleLimit), destination: destination)
            guard (200...299).contains(response.http.statusCode) else { throw Self.error(forStatus: response.http.statusCode) }
            return destination
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    // MARK: Open-time resolution

    public struct Resolution: Equatable, Sendable {
        public let url: URL
        /// True when `url` is on this server's origin, so the Basic header goes with it.
        public let sendsAuthorization: Bool
    }

    /// GET with `Range: bytes=0-` (as a player asks) and the body cancelled as soon as the headers arrive, redirects not followed. 200, 206 and 416 (an empty file) mean the stable
    /// URL works as it is; a redirect on the same origin is followed by hand (three hops at most) with the
    /// header; a redirect to another origin must be https (http only when this server is on loopback) and
    /// ends the probe: that URL is used without the header. Errors never contain a URL.
    public func resolve(_ url: URL) async throws -> Resolution {
        guard Self.isInside(url, base: baseURL) else { throw Self.outside() }
        var current = url
        for _ in 0...3 {
            var request = URLRequest(url: current)
            request.httpMethod = "GET"
            request.setValue("bytes=0-", forHTTPHeaderField: "Range")
            if let value = authorization(current) { request.setValue(value, forHTTPHeaderField: "Authorization") }
            let result: WebDAVProbe.Result
            let configuration = BoundedHTTPTransfer.hardenedConfiguration(makeConfiguration(), timeout: timeout)
            Self.applyProxy(Self.proxyURL, to: configuration, for: request)
            do { result = try await WebDAVProbe().run(request, configuration: configuration) }
            catch { throw Self.map(error) }
            switch result.status {
            case 200, 206, 416: return Resolution(url: current, sendsAuthorization: Self.sameOrigin(current, baseURL))
            case 301, 302, 303, 307, 308:
                guard let location = result.location, let next = URL(string: location, relativeTo: current)?.absoluteURL,
                      ["http", "https"].contains(next.scheme?.lowercased() ?? "") else {
                    throw FlayerError(category: .network, message: FL("服务器的跳转地址无效"), detail: "HTTP \(result.status)")
                }
                if Self.sameOrigin(next, current) {
                    guard Self.isInside(next, base: baseURL) else {
                        throw FlayerError(category: .network, message: FL("服务器把文件转到了它的文件夹之外，已拒绝"), detail: "HTTP \(result.status)")
                    }
                    current = next; continue
                }
                guard next.scheme?.lowercased() == "https" || (next.scheme?.lowercased() == "http" && Self.isLoopback(baseURL.host)) else {
                    throw FlayerError(category: .network, message: FL("服务器把文件转到了不安全的地址，已拒绝"), detail: "HTTP \(result.status)")
                }
                return Resolution(url: next, sendsAuthorization: false)
            default: throw Self.error(forStatus: result.status)
            }
        }
        throw FlayerError(category: .network, message: FL("服务器的跳转次数过多"), recoveries: [.retry])
    }

    static func isLoopback(_ host: String?) -> Bool {
        guard let host = host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    /// One folder per app run, removed when the app terminates. At creation only run folders older than
    /// 24 hours (left by a crash) are removed. Tests pass their own directory instead.
    public static let runDirectory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let parent = caches.appendingPathComponent("Flayer/WebDAV", isDirectory: true)
        let fm = FileManager.default
        if let old = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for item in old where item.lastPathComponent.hasPrefix("run-")
                && ((try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantFuture).timeIntervalSinceNow < -86_400 {
                try? fm.removeItem(at: item)
            }
        }
        let run = parent.appendingPathComponent("run-" + UUID().uuidString, isDirectory: true)
        try? fm.createDirectory(at: run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            try? FileManager.default.removeItem(at: run)
        }
        return run
    }()

    /// A file name safe to create: no separators or control characters, at most 200 UTF-8 bytes
    /// (the extension is kept).
    static func safeFileName(_ name: String) -> String {
        let cleaned = String(name.unicodeScalars.map { $0.value < 32 || $0 == "/" || $0 == ":" || $0 == "\\" ? "_" : Character($0) })
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return "subtitle.srt" }
        guard cleaned.utf8.count > 200 else { return cleaned }
        let ext = (cleaned as NSString).pathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 16 ? "" : "." + ext
        var stem = String(cleaned.dropLast(suffix.count))
        while (stem + suffix).utf8.count > 200 { stem.removeLast() }
        return stem.isEmpty ? "subtitle" + suffix : stem + suffix
    }

    // MARK: Transport

    private func run(_ request: URLRequest, limit: Int, destination: URL? = nil) async throws -> BoundedHTTPTransfer.Response {
        var request = request
        if let url = request.url, let value = authorization(url) { request.setValue(value, forHTTPHeaderField: "Authorization") }
        let configuration = BoundedHTTPTransfer.hardenedConfiguration(makeConfiguration(), timeout: timeout)
        Self.applyProxy(Self.proxyURL, to: configuration, for: request)
        let transfer = BoundedHTTPTransfer(configuration: configuration, maximumBytes: limit,
                                           redirects: .sameOrigin(maximum: 3), destination: destination)
        do { return try await transfer.run(request) }
        catch { throw Self.map(error) }
    }

    static func map(_ error: Error) -> Error {
        if error is CancellationError || error is FlayerError { return error }
        switch error as? BoundedHTTPTransfer.TransferError {
        case .timeout: return FlayerError(category: .timeout, message: FL("连接服务器超时"), recoveries: [.retry])
        case .redirectRefused: return FlayerError(category: .network, message: FL("服务器把请求转到了其他地址，已拒绝"))
        case .tooLarge: return FlayerError(category: .network, message: FL("服务器返回的数据超过允许的大小"))
        case .invalidResponse: return FlayerError(category: .network, message: FL("服务器返回了无法识别的响应"), recoveries: [.retry])
        case .file: return FlayerError(category: .internalError, message: FL("无法写入临时字幕文件"))
        case .network, .none: return FlayerError(category: .network, message: FL("无法连接到服务器"), recoveries: [.retry])
        }
    }

    static func error(forStatus status: Int) -> FlayerError {
        switch status {
        case 401, 403: return FlayerError(category: .permissionDenied, message: FL("服务器拒绝了访问，请检查用户名和密码"), detail: "HTTP \(status)")
        case 404: return FlayerError(category: .fileNotFound, message: FL("服务器上找不到这个文件夹"), detail: "HTTP 404")
        default: return FlayerError(category: .network, message: FL("服务器没有按 WebDAV 应答"), detail: "HTTP \(status)", recoveries: [.retry])
        }
    }

    private static func outside() -> FlayerError {
        FlayerError(category: .permissionDenied, message: FL("这个地址不在已保存的服务器范围内"))
    }

    // MARK: URLs

    static func directoryURL(_ url: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        if !parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath += "/" }
        return parts.url ?? url
    }

    /// Decoded path components without empty ones; nil-safe.
    static func pathComponents(_ url: URL) -> [String] {
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        return path.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
    }

    static func effectivePort(_ url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() { case "http": return 80; case "https": return 443; default: return nil }
    }

    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        guard let scheme = a.scheme?.lowercased(), scheme == b.scheme?.lowercased(),
              let host = a.host?.lowercased(), host == b.host?.lowercased() else { return false }
        return effectivePort(a) == effectivePort(b)
    }

    /// Same origin and a path at or below the base path; any ".." component fails.
    static func isInside(_ url: URL, base: URL) -> Bool {
        guard sameOrigin(url, base) else { return false }
        guard !hasEncodedSeparatorOrDot(url), !hasEncodedSeparatorOrDot(base) else { return false }
        let path = pathComponents(url), root = pathComponents(base)
        guard !path.contains(".."), !path.contains("."), path.count >= root.count else { return false }
        return Array(path.prefix(root.count)) == root
    }

    /// A path segment with an encoded slash or backslash, or one that decodes to "." or "..".
    static func hasEncodedSeparatorOrDot(_ url: URL) -> Bool {
        let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        return raw.split(separator: "/", omittingEmptySubsequences: true).contains { segment in
            let lower = segment.lowercased()
            return lower.contains("%2f") || lower.contains("%5c") || lower.removingPercentEncoding == "." || lower.removingPercentEncoding == ".."
        }
    }

    /// An href is an absolute URL or a path; names may be percent-encoded or plain Unicode.
    static func resolve(_ href: String, relativeTo folder: URL) -> URL? {
        let text = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("?"), !text.contains("#"), !text.contains("\0"),
              !text.lowercased().contains("%2f"), !text.lowercased().contains("%5c") else { return nil }
        var parts = URLComponents()
        var path = text
        if let range = text.range(of: "://") {
            let scheme = String(text[..<range.lowerBound]).lowercased()
            guard ["http", "https"].contains(scheme) else { return nil }
            let rest = text[range.upperBound...]
            let slash = rest.firstIndex(of: "/") ?? rest.endIndex
            let authority = String(rest[..<slash])
            guard !authority.contains("@"), var comps = URLComponents(string: scheme + "://" + authority) else { return nil }
            comps.percentEncodedPath = ""
            parts = comps
            path = String(rest[slash...])
        } else {
            guard path.hasPrefix("/") else { return nil }
            parts.scheme = folder.scheme; parts.host = folder.host; parts.port = folder.port
        }
        let decoded = path.removingPercentEncoding ?? path
        guard let encoded = decoded.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        parts.percentEncodedPath = encoded
        return parts.url
    }
}

/// One `response` of a 207 Multi-Status body.
struct WebDAVMultistatusRow: Equatable {
    var href = ""
    var isCollection = false
    var size: Int64?
    var modified: Date?
}

/// Namespace-aware parser: `D:`, `d:`, other prefixes and a default namespace all read the same.
/// External entities are not resolved.
final class WebDAVMultistatus: NSObject, XMLParserDelegate {
    static func parse(_ data: Data) -> [WebDAVMultistatusRow]? {
        let parser = XMLParser(data: data)
        let handler = WebDAVMultistatus()
        parser.delegate = handler
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), handler.sawMultistatus else { return nil }
        return handler.rows
    }

    private var rows: [WebDAVMultistatusRow] = []
    private var sawMultistatus = false
    private var row: WebDAVMultistatusRow?
    private var propstat: WebDAVMultistatusRow?
    private var propstatOK = true
    private var text = ""
    private var inResourceType = false
    private var depth = 0

    private static let dav = "DAV:"

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        depth += 1
        guard namespaceURI == Self.dav else { return }
        text = ""
        switch name {
        case "multistatus": sawMultistatus = true
        case "response": row = WebDAVMultistatusRow()
        case "propstat": propstat = WebDAVMultistatusRow(); propstatOK = true
        case "resourcetype": inResourceType = true
        case "collection": if inResourceType { propstat?.isCollection = true }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        defer { depth -= 1 }
        guard namespaceURI == Self.dav else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "href": if row != nil, propstat == nil, row?.href.isEmpty == true { row?.href = value }
        case "getcontentlength": propstat?.size = Int64(value)
        case "getlastmodified": propstat?.modified = Self.date(value)
        case "resourcetype": inResourceType = false
        case "status":
            // "HTTP/1.1 200 OK" inside a propstat; a failed propstat carries no usable properties.
            if propstat != nil { propstatOK = value.split(separator: " ").dropFirst().first.map { $0.hasPrefix("2") } ?? true }
        case "propstat":
            if let found = propstat, propstatOK, row != nil {
                if found.isCollection { row?.isCollection = true }
                if let size = found.size { row?.size = size }
                if let date = found.modified { row?.modified = date }
            }
            propstat = nil
        case "response":
            if let finished = row, !finished.href.isEmpty { rows.append(finished) }
            row = nil
        default: break
        }
        text = ""
    }

    private static func date(_ text: String) -> Date? {
        let rfc = DateFormatter()
        rfc.locale = Locale(identifier: "en_US_POSIX"); rfc.timeZone = TimeZone(identifier: "GMT")
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            rfc.dateFormat = format
            if let date = rfc.date(from: text) { return date }
        }
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: text)
    }
}

/// One request whose redirects are not followed: the first response (a redirect included) is the answer,
/// and no body is read.
final class WebDAVProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Result { let status: Int; let location: String? }

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result, Error>?
    private var session: URLSession?

    func run(_ request: URLRequest, configuration: URLSessionConfiguration) async throws -> Result {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                self.continuation = continuation
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                self.session = session
                lock.unlock()
                session.dataTask(with: request).resume()
            }
        }, onCancel: { self.finish(.failure(CancellationError())) })
    }

    private func finish(_ result: Swift.Result<Result, Error>) {
        lock.lock(); let continuation = self.continuation, session = self.session; self.continuation = nil; self.session = nil; lock.unlock()
        session?.invalidateAndCancel()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.cancel)
        guard let http = response as? HTTPURLResponse else { finish(.failure(BoundedHTTPTransfer.TransferError.invalidResponse)); return }
        finish(.success(Result(status: http.statusCode, location: http.value(forHTTPHeaderField: "Location"))))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let code = (error as? URLError)?.code
        finish(.failure(code == .cancelled ? CancellationError() : (code == .timedOut ? BoundedHTTPTransfer.TransferError.timeout : BoundedHTTPTransfer.TransferError.network)))
    }
}
