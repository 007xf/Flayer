import Darwin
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
    private let authorization: @Sendable (URL) throws -> String?
    private let recheckRedirectAuthorization: Bool
    private let makeConfiguration: @Sendable () -> URLSessionConfiguration
    private let timeout: TimeInterval
    private let downloadDirectory: @Sendable () -> URL
    private let retryPolicy: WebDAVRetryPolicy
    private let checksQuarkFSRead: Bool
    private let makeFileBodyFailure: @Sendable () -> DriveFileBodyFailure
    private let firstByteTimeout: TimeInterval

    public init(baseURL: URL, authorization: @escaping @Sendable (URL) -> String?,
                configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
                timeout: TimeInterval = 20,
                downloadDirectory: @escaping @Sendable () -> URL = { WebDAVClient.runDirectory },
                retryPolicy: WebDAVRetryPolicy = .init()) {
        self.init(baseURL: baseURL, requestAuthorization: authorization, recheckRedirectAuthorization: false,
                  configuration: configuration,
                  timeout: timeout, downloadDirectory: downloadDirectory, retryPolicy: retryPolicy)
    }

    init(baseURL: URL, requestAuthorization: @escaping @Sendable (URL) throws -> String?,
         recheckRedirectAuthorization: Bool,
         configuration: @escaping @Sendable () -> URLSessionConfiguration,
         timeout: TimeInterval = 20, downloadDirectory: @escaping @Sendable () -> URL,
         retryPolicy: WebDAVRetryPolicy, isQuarkFS: Bool = false,
         quarkFSVersion: (@Sendable () -> String?)? = nil,
         firstByteTimeout: TimeInterval = DriveFileBodyFailure.firstByteTimeout) {
        self.baseURL = baseURL; self.authorization = requestAuthorization; self.makeConfiguration = configuration
        self.recheckRedirectAuthorization = recheckRedirectAuthorization
        self.timeout = timeout; self.downloadDirectory = downloadDirectory
        self.retryPolicy = retryPolicy
        self.checksQuarkFSRead = isQuarkFS && recheckRedirectAuthorization
        self.makeFileBodyFailure = { DriveFileBodyFailure(isQuarkFS: isQuarkFS, quarkFSVersion: quarkFSVersion?()) }
        self.firstByteTimeout = firstByteTimeout
    }

    // MARK: Listing

    /// PROPFIND Depth 1: the folder's children, filtered and sorted like an SMB folder.
    public func list(_ folder: URL) async throws -> [NetworkShareEntry] {
        try await list(folder, browsing: false, hostScheduler: nil)
    }

    func list(_ folder: URL, browsing: Bool = false, passiveRetry: Bool = false,
              hostScheduler: RemoteCacheHostScheduler? = nil,
              sidecarScope: RemoteCacheHostScheduler.SidecarScope? = nil) async throws -> [NetworkShareEntry] {
        guard Self.isInside(folder, base: baseURL) else { throw Self.outside() }
        let folder = Self.directoryURL(folder)
        let rows = try await properties(at: folder, depth: "1", context: .folder, browsing: browsing, passiveRetry: passiveRetry,
                                        hostScheduler: hostScheduler, sidecarScope: sidecarScope)
        var entries: [NetworkShareEntry] = []
        var outside = 0, inside = 0
        let parent = Self.pathComponents(folder)
        var seen = Set<[String]>()
        for row in rows {
            guard let url = Self.resolve(row.href, relativeTo: folder), Self.sameOrigin(url, folder),
                  Self.isInside(url, base: baseURL) else { outside += 1; continue }
            let path = Self.pathComponents(url)
            if path == parent {
                if let status = row.denial { throw Self.error(forStatus: status, context: .folder) }
                inside += 1; continue
            }
            guard path.count == parent.count + 1, path.dropLast().elementsEqual(parent) else { outside += 1; continue }
            inside += 1
            guard row.usable else { continue }
            let name = url.lastPathComponent
            // Playlist files (cue, m3u, ...) are not offered: they would pull other addresses into the queue.
            guard !name.isEmpty, !NetworkShareBrowser.isIgnored(name: name), !PlaylistStore.isPlaylistFile(url),
                  let kind = NetworkShareBrowser.kind(of: url, isFolder: row.isCollection) else { continue }
            guard seen.insert(path).inserted else { continue }
            let entryURL = row.isCollection ? Self.directoryURL(url) : url
            entries.append(NetworkShareEntry(url: entryURL, name: name, kind: kind, size: row.isCollection ? nil : row.size,
                                             modified: row.modified, etag: row.isCollection ? nil : row.etag))
        }
        // Every row pointing outside the server's folder is a broken or hostile answer, not an empty folder.
        if outside > 0, inside == 0 {
            throw FlayerError(category: .network, message: FL("服务器返回的条目不在这个文件夹内"), recoveries: [.retry])
        }
        return NetworkShareBrowser.sorted(entries)
    }

    /// PROPFIND Depth 1 for library scans: classifies raw transport/HTTP/parse errors and surfaces
    /// direct children named with a non-2xx status instead of silently dropping them.
    func listForScan(_ folder: URL, passiveRetry: Bool = false, timeoutOverride: TimeInterval? = nil) async throws -> RemoteDriveScanListing {
        guard Self.isInside(folder, base: baseURL) else { throw RemoteDriveScanError(reason: .forbidden) }
        let folder = Self.directoryURL(folder)
        var request = URLRequest(url: folder)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml, text/xml", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.propfindBody.utf8)
        let effectiveLimit: TimeInterval? = timeoutOverride.map { value in
            let cap = timeout.isFinite ? max(0.1, timeout) : 20
            return min(cap, max(0.05, value))
        }
        var budget: WebDAVRetryPolicy.Budget? = passiveRetry
            ? WebDAVRetryPolicy.Budget(policy: retryPolicy, knownFile: false, passive: true,
                                       passiveDeadline: effectiveLimit.map { .seconds($0) })
            : nil
        let response = try await requestWithRetry(&budget, mapError: Self.scanError(for:), response: {
            ($0.http.statusCode, $0.http.value(forHTTPHeaderField: "Retry-After"))
        }) { attemptTimeout in
            let chosenTimeout = attemptTimeout ?? effectiveLimit
            return try await run(request, limit: Self.listingLimit, attemptTimeout: chosenTimeout, preserveURLError: true)
        }
        let status = response.http.statusCode
        guard status == 207 else {
            throw RemoteDriveScanError(reason: Self.scanReason(forStatus: status), httpStatus: status)
        }
        guard let parsed = WebDAVMultistatus.parseForScan(response.data) else {
            throw RemoteDriveScanError(reason: .unreadable, httpStatus: status)
        }
        if let refusedEmpty = parsed.refusedEmptyHrefStatus {
            throw RemoteDriveScanError(reason: Self.scanReason(forStatus: refusedEmpty), httpStatus: refusedEmpty)
        }
        guard parsed.rows.count <= Self.entryLimit else {
            throw RemoteDriveScanError(reason: .tooLarge, httpStatus: status)
        }
        var entries: [NetworkShareEntry] = [], refused: [RemoteDriveRefusedChild] = []
        var preservedNames: [String] = [], inferredMediaNames: [String] = []
        let parent = Self.pathComponents(folder)
        // Parent components follow normal DAV canonical equality; only siblings keep raw identity.
        var seen = Set<[UInt8]>(), refusedNames = Set<[UInt8]>()
        var hasInsideRow = false, skippedRows = parsed.skippedEmptyHrefCount
        for row in parsed.rows {
            let rowDenial = row.scanDenial
            let isRefused = !row.scanUsable
            guard let url = Self.resolve(row.href, relativeTo: folder), Self.sameOrigin(url, folder),
                  Self.isInside(url, base: baseURL) else {
                if let denied = rowDenial { throw RemoteDriveScanError(reason: Self.scanReason(forStatus: denied), httpStatus: denied) }
                skippedRows += 1
                continue
            }
            let path = Self.pathComponents(url)
            if path == parent {
                if isRefused {
                    throw RemoteDriveScanError(reason: rowDenial.map(Self.scanReason(forStatus:)) ?? .unreadable,
                                               httpStatus: rowDenial ?? status)
                }
                hasInsideRow = true
                continue
            }
            guard path.count == parent.count + 1, path.dropLast().elementsEqual(parent), let name = path.last else {
                if let denied = rowDenial { throw RemoteDriveScanError(reason: Self.scanReason(forStatus: denied), httpStatus: denied) }
                skippedRows += 1
                continue
            }
            // Direct children, even ignored or refused rows, prove the reply refers to this folder.
            hasInsideRow = true
            guard !NetworkShareBrowser.isIgnored(name: name) else { continue }
            let rawName = Array(name.utf8)
            let slash = row.href.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/")
            if isRefused || (!row.resourceTypeSucceeded && slash) {
                let looksLikeFile = !row.isCollection && !slash && row.resourceTypeFailedStatus == nil
                    && NetworkShareBrowser.kind(of: url, isFolder: false) != nil
                if refusedNames.insert(rawName).inserted {
                    refused.append(RemoteDriveRefusedChild(name: name, isFolder: !looksLikeFile,
                                                           reason: rowDenial.map(Self.scanReason(forStatus:)) ?? .unreadable,
                                                           httpStatus: rowDenial))
                }
                continue
            }
            let isPlaylist = PlaylistStore.isPlaylistFile(url)
            let kind = NetworkShareBrowser.kind(of: url, isFolder: row.isCollection)
            if !row.resourceTypeSucceeded && (kind != .media || isPlaylist || PlaylistStore.isAudioFile(url)) {
                preservedNames.append(name)
                skippedRows += 1
                continue
            }
            guard !isPlaylist, let kind, seen.insert(rawName).inserted else { continue }
            if !row.resourceTypeSucceeded { inferredMediaNames.append(name) }
            let entryURL = row.isCollection ? Self.directoryURL(url) : url
            entries.append(NetworkShareEntry(url: entryURL, name: name, kind: kind, size: row.isCollection ? nil : row.size,
                                             modified: row.modified, etag: row.isCollection ? nil : row.etag))
        }
        // Some servers omit the self row. A response without even one in-folder row is not an empty folder.
        guard hasInsideRow else { throw RemoteDriveScanError(reason: .unreadable, httpStatus: status) }
        if !refusedNames.isEmpty { entries.removeAll { refusedNames.contains(Array($0.name.utf8)) } }
        return RemoteDriveScanListing(entries: NetworkShareBrowser.sorted(entries), refusedChildren: refused,
                                      skippedRows: skippedRows, preservedNames: preservedNames, inferredMediaNames: inferredMediaNames)
    }

    /// Fetches just the file's properties. Never resolves its signed download URL.
    public func version(of file: URL) async throws -> RemoteDriveVersion? {
        guard Self.isInside(file, base: baseURL) else { throw Self.outside() }
        let rows = try await properties(at: file, depth: "0", context: .file)
        let filePath = Self.pathComponents(file)
        guard let row = rows.first(where: { row in
            guard row.usable, !row.isCollection, let url = Self.resolve(row.href, relativeTo: file),
                  Self.isInside(url, base: baseURL) else { return false }
            return Self.pathComponents(url) == filePath
        }), row.size != nil || row.etag != nil || row.modified != nil else { return nil }
        return RemoteDriveVersion(size: row.size, etag: row.etag, modified: row.modified)
    }

    private func properties(at url: URL, depth: String, context: StatusContext,
                            browsing: Bool = false, passiveRetry: Bool = false,
                            hostScheduler: RemoteCacheHostScheduler? = nil,
                            sidecarScope: RemoteCacheHostScheduler.SidecarScope? = nil) async throws -> [WebDAVMultistatusRow] {
        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.setValue(depth, forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml, text/xml", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.propfindBody.utf8)
        var budget = (browsing || passiveRetry) ? WebDAVRetryPolicy.Budget(policy: retryPolicy, knownFile: false, passive: passiveRetry) : nil
        let response = try await requestWithRetry(&budget, response: {
            ($0.http.statusCode, $0.http.value(forHTTPHeaderField: "Retry-After"))
        }) { attemptTimeout in
            try await withHostPermit(for: url, scheduler: hostScheduler, sidecarScope: sidecarScope) {
                try await run(request, limit: Self.listingLimit, attemptTimeout: attemptTimeout)
            }
        }
        let status = response.http.statusCode
        guard status == 207 else { throw Self.error(forStatus: status, context: context) }
        guard let rows = WebDAVMultistatus.parse(response.data) else {
            throw FlayerError(category: .network, message: FL("服务器返回了无法识别的 WebDAV 数据"), recoveries: [.retry])
        }
        guard rows.count <= Self.entryLimit else {
            throw FlayerError(category: .network, message: FL("这个文件夹的条目太多，无法列出"))
        }
        return rows
    }

    /// One authenticated PROPFIND (Depth 0) on the root: the server is up and accepts the credentials.
    public func ping() async throws {
        let root = Self.directoryURL(baseURL)
        let rows = try await properties(at: root, depth: "0", context: .folder)
        guard let row = rows.first(where: {
            guard let url = Self.resolve($0.href, relativeTo: root) else { return false }
            return Self.isInside(url, base: root) && Self.pathComponents(url) == Self.pathComponents(root)
        }) else { throw FlayerError(category: .network, message: FL("服务器返回了无法识别的 WebDAV 数据")) }
        if let status = row.denial { throw Self.error(forStatus: status, context: .folder) }
        guard row.usable else { throw Self.error(forStatus: 403, context: .folder) }
    }

    private static let propfindBody = """
        <?xml version="1.0" encoding="utf-8"?><D:propfind xmlns:D="DAV:"><D:prop>\
        <D:resourcetype/><D:getcontentlength/><D:getlastmodified/><D:getetag/></D:prop></D:propfind>
        """

    // MARK: Subtitle download

    /// A subtitle file, saved into this run's temporary folder under the app's caches.
    public func download(_ file: URL, maxBytes: Int = WebDAVClient.subtitleLimit) async throws -> URL {
        try await download(file, maxBytes: maxBytes, hostScheduler: nil)
    }

    func download(_ file: URL, maxBytes: Int = WebDAVClient.subtitleLimit,
                  hostScheduler: RemoteCacheHostScheduler?,
                  sidecarScope: RemoteCacheHostScheduler.SidecarScope? = nil) async throws -> URL {
        guard Self.isInside(file, base: baseURL) else { throw Self.outside() }
        let folder = downloadDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { throw FlayerError(category: .internalError, message: FL("无法写入临时字幕文件")) }
        let destination = folder.appendingPathComponent(Self.safeFileName(SubtitleLocator.urlWithSubtitleExtension(file).lastPathComponent))
        do {
            // The same resolve step as playback: a redirect to a CDN is followed to its signed URL, and the
            // header goes only to URLs of this server (the authorization closure answers nil for others).
            let resolvedURL = try await resolve(file, retryBudget: nil, bodyFailure: nil,
                                                hostScheduler: hostScheduler, sidecarScope: sidecarScope).url
            var request = URLRequest(url: resolvedURL)
            request.httpMethod = "GET"
            let response = try await withHostPermit(for: resolvedURL, scheduler: hostScheduler, sidecarScope: sidecarScope) {
                try await run(request, limit: min(max(1, maxBytes), Self.subtitleLimit), destination: destination)
            }
            guard (200...299).contains(response.http.statusCode) else {
                throw Self.error(forStatus: response.http.statusCode, context: .file)
            }
            try Task.checkCancellation()
            // A 2xx response alone is not a complete subtitle. Accept chunked 200 responses and
            // tolerate a 206 only when it proves that the entire file reached the staging area.
            let count = Int64(response.byteCount)
            guard count > 0 else { throw BoundedHTTPTransfer.TransferError.invalidResponse }
            switch response.http.statusCode {
            case 200 where response.http.value(forHTTPHeaderField: "Content-Range") == nil:
                break
            case 206:
                guard let part = RemoteRangeFetcher.parseContentRange(response.http),
                      part.range == 0..<count, part.total == count else {
                    throw BoundedHTTPTransfer.TransferError.invalidResponse
                }
            default:
                throw BoundedHTTPTransfer.TransferError.invalidResponse
            }
            return destination
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw Self.map(error)
        }
    }

    // MARK: Open-time resolution

    public struct Resolution: Equatable, Sendable {
        public let url: URL
        /// True when `url` is on this server's origin, so the Basic header goes with it.
        public let sendsAuthorization: Bool
    }

    /// GET with `Range: bytes=0-3`. When `bodyFailure` is set, read only the initial prefix to
    /// distinguish an interrupted transfer from a slow one. A redirect on the same origin is followed by hand (three hops at most) with the
    /// header; a redirect to another origin must be https (http only when this server is on loopback) and
    /// ends the probe: that URL is used without the header. Errors never contain a URL.
    public func resolve(_ url: URL) async throws -> Resolution {
        try await resolve(url, retryBudget: nil, bodyFailure: makeFileBodyFailure)
    }

    func resolveForOpen(_ url: URL, knownFile: Bool, waitForBody: Bool = true) async throws -> Resolution {
        try await resolve(url, retryBudget: .init(policy: retryPolicy, knownFile: knownFile),
                          bodyFailure: waitForBody ? makeFileBodyFailure : nil)
    }

    private func resolve(_ url: URL, retryBudget: WebDAVRetryPolicy.Budget?,
                         bodyFailure: (@Sendable () -> DriveFileBodyFailure)?,
                         hostScheduler: RemoteCacheHostScheduler? = nil,
                         sidecarScope: RemoteCacheHostScheduler.SidecarScope? = nil) async throws -> Resolution {
        guard Self.isInside(url, base: baseURL) else { throw Self.outside() }
        var budget = retryBudget
        var current = url
        for hop in 0...3 {
            let hopURL = current
            let result = try await requestWithRetry(&budget, response: { ($0.status, $0.retryAfter) }) { attemptTimeout in
                try await withHostPermit(for: hopURL, scheduler: hostScheduler, sidecarScope: sidecarScope) {
                    try await probe(hopURL, firstHop: hop == 0, attemptTimeout: attemptTimeout, bodyFailure: bodyFailure)
                }
            }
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
            default: throw Self.error(forStatus: result.status, context: .file)
            }
        }
        throw FlayerError(category: .network, message: FL("服务器的跳转次数过多"), recoveries: [.retry])
    }

    private func probe(_ url: URL, firstHop: Bool, attemptTimeout: TimeInterval?,
                       bodyFailure: (@Sendable () -> DriveFileBodyFailure)?) async throws -> WebDAVProbe.Result {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("bytes=0-3", forHTTPHeaderField: "Range")
        request = try authorized(request)
        let configuration = self.configuration(for: request, attemptTimeout: attemptTimeout)
        let result = try await WebDAVProbe(makeBodyFailure: bodyFailure, firstByteTimeout: firstByteTimeout)
            .run(request, configuration: configuration)
        if firstHop, checksQuarkFSRead, let refusal = QuarkFSBridge.readRefusal(for: request, status: result.status) {
            throw refusal
        }
        return result
    }

    static func isLoopback(_ host: String?) -> Bool {
        guard let host = host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    /// One folder per app run, removed when the app terminates. At creation only run folders older than
    /// 24 hours (left by a crash) are removed. Tests pass their own directory instead.
    public static let runDirectory: URL = {
        let parent = FlayerStorageLocations.caches.appendingPathComponent("WebDAV", isDirectory: true)
        let fm = FileManager.default
        if let old = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for item in old where item.lastPathComponent.hasPrefix("run-")
                && ((try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantFuture).timeIntervalSinceNow < -86_400 {
                try? fm.removeItem(at: item)
            }
        }
        let run = parent.appendingPathComponent("run-" + UUID().uuidString, isDirectory: true)
        try? fm.createDirectory(at: run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NotificationCenter.default.addObserver(forName: FlayerPlatformActions.appWillTerminateNotification, object: nil, queue: nil) { _ in
            try? FileManager.default.removeItem(at: run)
        }
        return run
    }()

    private static let maximumSubtitleStagingBytes = 64 * 1024 * 1024

    static func stageSubtitleForPlayback(for file: URL, in directory: URL? = nil,
                                        afterValidation: (@Sendable () throws -> Void)? = nil) async throws -> URL {
        try Task.checkCancellation()
        guard SubtitleLocator.urlWithSubtitleExtension(file) != file else { return file }
        let worker = Task.detached(priority: .userInitiated) {
            try subtitlePlaybackURL(for: file, in: directory, afterValidation: afterValidation)
        }
        return try await withTaskCancellationHandler {
            let staged = try await worker.value
            if Task.isCancelled {
                removeStagedSubtitle(at: staged)
                throw CancellationError()
            }
            return staged
        } onCancel: {
            worker.cancel()
        }
    }

    /// Keep local subtitle copies in the same per-run directory as downloaded subtitles.
    static func subtitlePlaybackURL(for file: URL, in directory: URL? = nil,
                                    afterValidation: (() throws -> Void)? = nil) throws -> URL {
        let normalized = SubtitleLocator.urlWithSubtitleExtension(file)
        guard normalized != file else { return file }
        try Task.checkCancellation()
        let sourcePath = file.path
        guard file.isFileURL, !sourcePath.contains("\0") else { throw invalidSubtitleSource() }
        let inputDescriptor = sourcePath.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard inputDescriptor >= 0 else { throw invalidSubtitleSource() }
        let input = FileHandle(fileDescriptor: inputDescriptor, closeOnDealloc: true)
        defer { try? input.close() }

        var opened = stat()
        guard fstat(inputDescriptor, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG, opened.st_size >= 0 else {
            throw invalidSubtitleSource()
        }
        guard opened.st_size <= maximumSubtitleStagingBytes else { throw oversizedSubtitleSource() }
        try Task.checkCancellation()

        let fm = FileManager.default
        let parent = directory ?? runDirectory
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let folder = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard folder.path.withCString({ Darwin.mkdir($0, mode_t(0o700)) }) == 0 else {
            throw FlayerError(category: .internalError, message: FL("无法写入临时字幕文件"))
        }
        let destination = folder.appendingPathComponent(safeFileName(normalized.lastPathComponent))
        do {
            let outputDescriptor = destination.path.withCString {
                Darwin.open($0, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode_t(0o600))
            }
            guard outputDescriptor >= 0 else {
                throw FlayerError(category: .internalError, message: FL("无法写入临时字幕文件"))
            }
            let output = FileHandle(fileDescriptor: outputDescriptor, closeOnDealloc: true)
            try afterValidation?()
            try copySubtitle(input, to: output)
            try output.close()

            // The descriptor pins the bytes. Refuse a persistent path replacement during the copy.
            var current = stat()
            guard sourcePath.withCString({ Darwin.lstat($0, &current) }) == 0,
                  current.st_mode & S_IFMT == S_IFREG, current.st_dev == opened.st_dev, current.st_ino == opened.st_ino else {
                throw invalidSubtitleSource()
            }
            try Task.checkCancellation()
            return destination
        } catch {
            removeStagedSubtitle(at: destination)
            throw error
        }
    }

    /// Removes the private folder of a URL returned by a successful staging copy.
    static func removeStagedSubtitle(at url: URL) {
        let folder = url.deletingLastPathComponent()
        guard url.isFileURL, UUID(uuidString: folder.lastPathComponent) != nil else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    private static func copySubtitle(_ source: FileHandle, to destination: FileHandle) throws {
        var remaining = maximumSubtitleStagingBytes
        while true {
            try Task.checkCancellation()
            let bytes: Data?
            do { bytes = try source.read(upToCount: min(64 * 1024, remaining + 1)) }
            catch { throw invalidSubtitleSource() }
            try Task.checkCancellation()
            guard let bytes, !bytes.isEmpty else { return }
            guard bytes.count <= remaining else { throw oversizedSubtitleSource() }
            try destination.write(contentsOf: bytes)
            remaining -= bytes.count
        }
    }

    private static func invalidSubtitleSource() -> FlayerError {
        FlayerError(category: .unsupportedFormat, message: FL("字幕必须是有效的本地文件"))
    }

    private static func oversizedSubtitleSource() -> FlayerError {
        FlayerError(category: .unsupportedFormat, message: FL("字幕文件过大"))
    }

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

    private func withHostPermit<T>(for url: URL, scheduler: RemoteCacheHostScheduler?,
                                   sidecarScope: RemoteCacheHostScheduler.SidecarScope?, _ body: () async throws -> T) async throws -> T {
        guard let scheduler, let host = RemoteCacheHostScheduler.originKey(for: url) else {
            return try await body()
        }
        let permit = try await scheduler.acquireSidecar(host: host, scope: sidecarScope)
        defer { permit.release() }
        return try await body()
    }

    private func requestWithRetry<Response: Sendable>(
        _ budget: inout WebDAVRetryPolicy.Budget?,
        mapError: (Error) -> Error = WebDAVClient.map,
        response: (Response) -> (Int, String?),
        perform: (TimeInterval?) async throws -> Response
    ) async throws -> Response {
        while true {
            try Task.checkCancellation()
            let result: Response
            do {
                let maximum = timeout.isFinite ? max(0.1, timeout) : 30
                result = try await perform(budget?.attemptTimeout(maximum: maximum))
            } catch {
                try Task.checkCancellation()
                guard let delay = budget?.delay(for: error) else { throw mapError(error) }
                try await retryPolicy.sleep(delay)
                continue
            }
            try Task.checkCancellation()
            let (status, retryAfter) = response(result)
            guard let delay = budget?.delay(forStatus: status, retryAfter: retryAfter) else { return result }
            try await retryPolicy.sleep(delay)
        }
    }

    private func configuration(for request: URLRequest, attemptTimeout: TimeInterval?) -> URLSessionConfiguration {
        let configuration = BoundedHTTPTransfer.hardenedConfiguration(makeConfiguration(), timeout: timeout)
        if let attemptTimeout {
            configuration.timeoutIntervalForRequest = attemptTimeout
            configuration.timeoutIntervalForResource = attemptTimeout
        }
        Self.applyProxy(Self.proxyURL, to: configuration, for: request)
        return configuration
    }

    private func run(_ request: URLRequest, limit: Int, destination: URL? = nil,
                     attemptTimeout: TimeInterval? = nil, preserveURLError: Bool = false) async throws -> BoundedHTTPTransfer.Response {
        let request = try authorized(request)
        let configuration = self.configuration(for: request, attemptTimeout: attemptTimeout)
        let transfer = BoundedHTTPTransfer(configuration: configuration, maximumBytes: limit,
                                           redirects: .sameOrigin(maximum: 3), destination: destination,
                                           preserveURLErrorCode: preserveURLError || attemptTimeout != nil,
                                           prepareRedirect: { request in
                                               guard recheckRedirectAuthorization else { return request }
                                               return try authorized(request)
                                           })
        return try await transfer.run(request)
    }

    private func authorized(_ original: URLRequest) throws -> URLRequest {
        var request = original
        if let url = request.url {
            request.setValue(try authorization(url), forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func scanReason(forStatus status: Int) -> RemoteDriveScanReason {
        switch status {
        case 401: return .signInNeeded
        case 403: return .forbidden
        case 404, 410: return .vanished
        case 408: return .timedOut
        case 413: return .tooLarge
        case 429, 500...599: return .serverBusy
        case 200...399: return .unreadable
        default: return .other
        }
    }

    static func scanError(for error: Error) -> Error {
        if error is CancellationError || error is RemoteDriveScanError { return error }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled: return CancellationError()
            case .timedOut: return RemoteDriveScanError(reason: .timedOut)
            case .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
                 .notConnectedToInternet, .internationalRoamingOff, .dataNotAllowed, .cannotLoadFromNetwork,
                 .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                 .clientCertificateRejected, .clientCertificateRequired:
                return RemoteDriveScanError(reason: .unreachable)
            case .badServerResponse, .cannotDecodeRawData, .cannotDecodeContentData, .cannotParseResponse,
                 .zeroByteResource, .redirectToNonExistentLocation, .httpTooManyRedirects:
                return RemoteDriveScanError(reason: .unreadable)
            case .dataLengthExceedsMaximum:
                return RemoteDriveScanError(reason: .tooLarge)
            default:
                return RemoteDriveScanError(reason: .other)
            }
        }
        switch error as? BoundedHTTPTransfer.TransferError {
        case .timeout?: return RemoteDriveScanError(reason: .timedOut)
        case .network?: return RemoteDriveScanError(reason: .unreachable)
        case .redirectRefused?, .invalidResponse?: return RemoteDriveScanError(reason: .unreadable)
        case .tooLarge?: return RemoteDriveScanError(reason: .tooLarge)
        case .file?: return RemoteDriveScanError(reason: .other)
        case .none: return RemoteDriveScanError(reason: .other)
        }
    }

    static func map(_ error: Error) -> Error {
        if let error = error as? DriveFileBodyFailure { return error.flayerError }
        if error is CancellationError || error is FlayerError { return error }
        if (error as? URLError)?.code == .timedOut { return map(BoundedHTTPTransfer.TransferError.timeout) }
        switch error as? BoundedHTTPTransfer.TransferError {
        case .timeout: return FlayerError(category: .timeout, message: FL("连接服务器超时"), recoveries: [.retry])
        case .redirectRefused: return FlayerError(category: .network, message: FL("服务器把请求转到了其他地址，已拒绝"))
        case .tooLarge: return FlayerError(category: .network, message: FL("服务器返回的数据超过允许的大小"))
        case .invalidResponse: return FlayerError(category: .network, message: FL("服务器返回了无法识别的响应"), recoveries: [.retry])
        case .file: return FlayerError(category: .internalError, message: FL("无法写入临时字幕文件"))
        case .network, .none: return FlayerError(category: .network, message: FL("无法连接到服务器"), recoveries: [.retry])
        }
    }

    enum StatusContext: Equatable, Sendable { case file, folder }

    static func error(forStatus status: Int, context: StatusContext) -> FlayerError {
        switch status {
        case 401, 403: return FlayerError(category: .permissionDenied, message: FL("服务器拒绝了访问，请检查用户名和密码"), detail: "HTTP \(status)")
        case 404 where context == .file:
            return FlayerError(category: .fileNotFound, message: FL("服务器暂时找不到这个文件"), detail: "HTTP 404", recoveries: [.retry])
        case 404: return FlayerError(category: .fileNotFound, message: FL("服务器上找不到这个文件夹"), detail: "HTTP 404")
        default: return FlayerError(category: .network, message: FL("服务器没有按 WebDAV 应答"), detail: "HTTP \(status)", recoveries: [.retry])
        }
    }

    static func outside() -> FlayerError {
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
    var resourceStatus: Int?
    var successfulProperties = false
    var failedPropertiesStatus: Int?
    var resourceTypeSucceeded = false
    var resourceTypeFailedStatus: Int?
    var nonMissingPropstatFailure: Int?
    var denial: Int? {
        if let resourceStatus, !(200..<300).contains(resourceStatus) { return resourceStatus }
        return !successfulProperties && resourceStatus == nil ? failedPropertiesStatus : nil
    }
    var usable: Bool { denial == nil && (successfulProperties || resourceStatus.map { (200..<300).contains($0) } == true) }
    /// A missing type property is not a refused resource. A resource-level 404 still is.
    var scanDenial: Int? {
        if let resourceStatus, !(200..<300).contains(resourceStatus) { return resourceStatus }
        if !resourceTypeSucceeded, let status = resourceTypeFailedStatus, status != 404 { return status }
        if !successfulProperties, resourceStatus == nil, resourceTypeFailedStatus == 404 {
            return nonMissingPropstatFailure
        }
        return denial
    }
    var scanUsable: Bool { scanDenial == nil && (usable || resourceTypeFailedStatus == 404) }
    var isCollection = false
    var size: Int64?
    var modified: Date?
    var etag: String?
}

/// Namespace-aware parser: `D:`, `d:`, other prefixes and a default namespace all read the same.
/// External entities are not resolved.
final class WebDAVMultistatus: NSObject, XMLParserDelegate {
    static func parse(_ data: Data) -> [WebDAVMultistatusRow]? {
        parseForScan(data)?.rows
    }

    static func parseForScan(_ data: Data) -> (rows: [WebDAVMultistatusRow], refusedEmptyHrefStatus: Int?, skippedEmptyHrefCount: Int)? {
        let parser = XMLParser(data: data)
        let handler = WebDAVMultistatus()
        defer {
            if let formats = handler.dateFormats { datePool.recycle(formats) }
        }
        parser.delegate = handler
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), handler.sawMultistatus else { return nil }
        return (handler.rows, handler.refusedEmptyHrefStatus, handler.skippedEmptyHrefCount)
    }

    private var rows: [WebDAVMultistatusRow] = []
    private var sawMultistatus = false
    private var refusedEmptyHrefStatus: Int?
    private var skippedEmptyHrefCount = 0
    private var row: WebDAVMultistatusRow?
    private var propstat: WebDAVMultistatusRow?
    private var propstatStatus: Int?
    private var propstatSawResourceType = false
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
        case "propstat": propstat = WebDAVMultistatusRow(); propstatStatus = nil; propstatSawResourceType = false
        case "resourcetype": inResourceType = true; if propstat != nil { propstatSawResourceType = true }
        case "collection": if inResourceType { propstat?.isCollection = true }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, foundCDATA bytes: Data) {
        guard let value = String(data: bytes, encoding: .utf8) else { parser.abortParsing(); return }
        text += value
    }


    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        defer { depth -= 1 }
        guard namespaceURI == Self.dav else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "href": if row != nil, propstat == nil, row?.href.isEmpty == true { row?.href = value }
        case "getcontentlength": propstat?.size = Int64(value)
        case "getlastmodified": propstat?.modified = date(value)
        case "getetag": if !value.isEmpty { propstat?.etag = value }
        case "resourcetype": inResourceType = false
        case "status":
            // "HTTP/1.1 200 OK" inside a propstat; a failed propstat carries no usable properties.
            let status = value.split(whereSeparator: { $0.isWhitespace }).dropFirst().first.flatMap { Int($0) } ?? 500
            if propstat != nil { propstatStatus = status }
            else if depth == 3 { row?.resourceStatus = status }
        case "propstat":
            if let status = propstatStatus, !(200..<300).contains(status) {
                row?.failedPropertiesStatus = status
                if status != 404 { row?.nonMissingPropstatFailure = status }
                if propstatSawResourceType, row?.resourceTypeFailedStatus == nil || status != 404 {
                    row?.resourceTypeFailedStatus = status
                }
            }
            if let found = propstat, let status = propstatStatus, (200..<300).contains(status), row != nil {
                row?.successfulProperties = true
                if propstatSawResourceType { row?.resourceTypeSucceeded = true }
                if found.isCollection { row?.isCollection = true }
                if let size = found.size { row?.size = size }
                if let date = found.modified { row?.modified = date }
                if let etag = found.etag { row?.etag = etag }
            }
            propstat = nil
            propstatSawResourceType = false
        case "response":
            if let finished = row {
                if finished.href.isEmpty {
                    if let denied = finished.scanDenial {
                        refusedEmptyHrefStatus = refusedEmptyHrefStatus ?? denied

                    } else {
                        skippedEmptyHrefCount += 1
                    }
                } else {
                    rows.append(finished)
                }
            }
            row = nil
        default: break
        }
        text = ""
    }

    // Each synchronous XML parse exclusively owns one bundle. Only borrow it if a date occurs;
    // the pool lock is taken per document, never per entry, and no formatter is used concurrently.
    private static let datePool = WebDAVDatePool()
    private var dateFormats: WebDAVDateFormats?

    private func date(_ text: String) -> Date? {
        if let dateFormats { return dateFormats.date(text) }
        let formats = Self.datePool.borrow()
        dateFormats = formats
        return formats.date(text)
    }
}

private final class WebDAVDatePool: @unchecked Sendable {
    private let lock = NSLock()
    private var idle: [WebDAVDateFormats] = []

    func borrow() -> WebDAVDateFormats { lock.withLock { idle.popLast() } ?? WebDAVDateFormats() }

    func recycle(_ formats: WebDAVDateFormats) {
        lock.withLock { if idle.count < 4 { idle.append(formats) } }
    }
}

private final class WebDAVDateFormats {
    private lazy var httpDates: [DateFormatter] = [
        "EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"
    ].map { format in
        let d = DateFormatter()
        d.locale = Locale(identifier: "en_US_POSIX"); d.timeZone = TimeZone(identifier: "GMT")
        d.dateFormat = format
        return d
    }
    private lazy var isoDate = ISO8601DateFormatter()
    private lazy var fractionalISODate: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    func date(_ text: String) -> Date? {
        for format in httpDates { if let value = format.date(from: text) { return value } }
        return isoDate.date(from: text) ?? fractionalISODate.date(from: text)
    }

}

/// One request whose redirects are not followed: the first response (a redirect included) is the answer.
/// When `bodyFailure` is set and a 2xx response announces a non-zero length, keeps the request open
/// until the initial prefix arrives (bounded by `firstByteTimeout`), then cancels it.
final class WebDAVProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Result: Sendable { let status: Int; let location: String?; let retryAfter: String? }

    /// Test seam, default false and set by no app code: when true the probe ignores `didReceive data`, so the
    /// library has the body bytes (task metrics) but none are delivered. Read once when a probe is created.
    @TaskLocal static var dropDataCallbacksForTesting = false
    private let dropData = WebDAVProbe.dropDataCallbacksForTesting

    private let makeBodyFailure: (@Sendable () -> DriveFileBodyFailure)?
    private let firstByteTimeout: TimeInterval
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result, Error>?
    private var session: URLSession?
    private var cancelled = false
    private var pendingResult: Result?
    private var requiredBytes = 0
    private var receivedBytes = 0
    /// Body bytes the library received for the final transaction (task metrics, as `RemotePosterChunkTransfer`
    /// counts them). Used only to tell lost bytes from a body the server never sent.
    private var wireBytes = 0
    private var firstByteTimer: DispatchWorkItem?
    private let failOnFirstByteTimeout: Bool

    init(bodyFailure: DriveFileBodyFailure? = nil,
         firstByteTimeout: TimeInterval = DriveFileBodyFailure.firstByteTimeout,
         failOnFirstByteTimeout: Bool = false) {
        self.makeBodyFailure = bodyFailure.map { failure in { failure } }
        self.firstByteTimeout = firstByteTimeout
        self.failOnFirstByteTimeout = failOnFirstByteTimeout
    }

    init(makeBodyFailure: (@Sendable () -> DriveFileBodyFailure)?,
         firstByteTimeout: TimeInterval = DriveFileBodyFailure.firstByteTimeout,
         failOnFirstByteTimeout: Bool = false) {
        self.makeBodyFailure = makeBodyFailure
        self.firstByteTimeout = firstByteTimeout
        self.failOnFirstByteTimeout = failOnFirstByteTimeout
    }

    func run(_ request: URLRequest, configuration: URLSessionConfiguration) async throws -> Result {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !cancelled else {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                let task = session.dataTask(with: request)
                self.session = session
                lock.unlock()
                task.resume()
            }
        }, onCancel: {
            self.lock.withLock { self.cancelled = true }
            self.finish(.failure(CancellationError()))
        })
    }

    private func finish(_ result: Swift.Result<Result, Error>) {
        lock.lock()
        let continuation = self.continuation
        let session = self.session
        let timer = self.firstByteTimer
        self.continuation = nil
        self.session = nil
        self.firstByteTimer = nil
        self.pendingResult = nil
        lock.unlock()
        timer?.cancel()
        session?.invalidateAndCancel()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(.failure(BoundedHTTPTransfer.TransferError.invalidResponse))
            return
        }
        let result = Result(status: http.statusCode, location: http.value(forHTTPHeaderField: "Location"),
                            retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        let required = makeBodyFailure != nil ? DriveFileBodyFailure.minimumPrefix(in: http) : 0
        guard required > 0 else {
            completionHandler(.cancel)
            finish(.success(result))
            return
        }
        var timer: DispatchWorkItem?
        let shouldAllow: Bool = lock.withLock {
            guard continuation != nil, !cancelled else { return false }
            pendingResult = result
            requiredBytes = required
            receivedBytes = 0
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.failOnFirstByteTimeout, let makeBodyFailure = self.makeBodyFailure {
                    self.finish(.failure(makeBodyFailure()))
                } else {
                    self.finish(.success(result))
                }
            }
            firstByteTimer = work
            timer = work
            return true
        }
        guard shouldAllow else {
            completionHandler(.cancel)
            return
        }
        if let timer {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, firstByteTimeout), execute: timer)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let wire = metrics.transactionMetrics.last?.countOfResponseBodyBytesReceived, wire > 0 else { return }
        lock.withLock { wireBytes = max(wireBytes, Int(clamping: wire)) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !dropData, !data.isEmpty else { return }
        let completed: Result? = lock.withLock {
            guard let pending = pendingResult else { return nil }
            receivedBytes += data.count
            return receivedBytes >= requiredBytes ? pending : nil
        }
        if let completed { finish(.success(completed)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let state = lock.withLock { (pending: pendingResult, received: receivedBytes, required: requiredBytes, wire: wireBytes) }
        let urlCode: URLError.Code? = (error as? URLError)?.code ?? {
            guard let ns = error as NSError?, ns.domain == NSURLErrorDomain else { return nil }
            return URLError.Code(rawValue: ns.code)
        }()
        if let pending = state.pending {
            // Bytes that reached the library but were not handed over are a lost connection, not "no data".
            let seen = max(state.received, state.wire)
            if let makeBodyFailure, DriveFileBodyFailure.endedEarly(received: seen, required: state.required, error: error) {
                finish(.failure(makeBodyFailure()))
                return
            }
            if urlCode == .timedOut {
                if failOnFirstByteTimeout, let makeBodyFailure {
                    finish(.failure(makeBodyFailure()))
                    return
                }
                finish(.success(pending))
                return
            }
            if error == nil {
                finish(.success(pending))
                return
            }
            // The body started (the library received the prefix) and the connection was lost before it was
            // handed over: not proven empty, the same answer as a slow sample.
            if state.wire >= state.required, urlCode != .cancelled {
                finish(.success(pending))
                return
            }
        }
        guard let error else { return }
        if urlCode == .cancelled { finish(.failure(CancellationError())) }
        else if let urlCode { finish(.failure(URLError(urlCode))) }
        else { finish(.failure(BoundedHTTPTransfer.TransferError.network)) }
    }
}

extension WebDAVClient {
    /// Export metadata and the whole GET both refuse redirects. This deliberately does not use the
    /// playback resolver or the ordinary browsing client's permissible same-origin redirects.
    func offlinePersonalSource(id: UUID, permission: OfflineExportPermission) throws -> OfflinePersonalFileSource {
        try .init(id: id, savedDirectory: baseURL, permission: permission, version: { file in
            guard Self.isInside(file, base: self.baseURL) else { throw OfflineEpisodeError.permissionRequired }
            var request = URLRequest(url: file)
            request.httpMethod = "PROPFIND"
            request.setValue("0", forHTTPHeaderField: "Depth")
            request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(Self.propfindBody.utf8)
            request = try self.authorized(request)
            if request.value(forHTTPHeaderField: "Authorization") != nil, file.scheme?.lowercased() != "https" {
                throw OfflineEpisodeError.permissionRequired
            }
            let transfer = BoundedHTTPTransfer(configuration: self.configuration(for: request, attemptTimeout: nil),
                                               maximumBytes: 1_048_576, redirects: .refuse)
            let res = try await transfer.run(request)
            if res.http.statusCode == 401 || res.http.statusCode == 403 { throw OfflineEpisodeError.httpDenied }
            guard res.http.statusCode == 207, res.http.url == file, let rows = WebDAVMultistatus.parse(res.data) else {
                throw OfflineEpisodeError.identityUnavailable
            }
            let matches = rows.filter { row in
                guard row.usable, !row.isCollection, let u = Self.resolve(row.href, relativeTo: file),
                      Self.isInside(u, base: self.baseURL) else { return false }
                return Self.pathComponents(u) == Self.pathComponents(file)
            }
            guard matches.count == 1, let row = matches.first, let n = row.size, let size = Int(exactly: n) else {
                throw OfflineEpisodeError.identityUnavailable
            }
            return try OfflineFileVersion(bytes: size, strongETag: row.etag)
        }, authorization: { url in
            guard Self.isInside(url, base: self.baseURL) else { throw OfflineEpisodeError.permissionRequired }
            return try self.authorization(url)
        }, configuration: makeConfiguration)
    }
}
