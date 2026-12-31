import Darwin
import Foundation

/// Where media server access tokens are kept. The default store is the Keychain;
/// tests use an in-memory store.
public protocol MediaServerTokenStoring: Sendable {
    func token(for account: String) throws -> String?
    func hasToken(for account: String) -> Bool
    func setToken(_ token: String?, for account: String) throws
}

public extension MediaServerTokenStoring {
    func hasToken(for account: String) -> Bool {
        guard let token = try? token(for: account) else { return false }
        return MediaServerClient.isUsableToken(token)
    }
}

public struct MediaServerKeychainStore: MediaServerTokenStoring {
    public let service: String
    public init(service: String = "org.flayer.mediaserver") { self.service = service }
    public func token(for account: String) throws -> String? { try TranslationCredentialStore(service: service).token(for: account) }
    public func hasToken(for account: String) -> Bool { TranslationCredentialStore(service: service).hasToken(for: account) }
    public func setToken(_ token: String?, for account: String) throws { try TranslationCredentialStore(service: service).setToken(token, for: account) }
}

/// Jellyfin / Emby HTTP API client. Every request goes through BoundedHTTPTransfer
/// (no cookies, cache or stored credentials; same-origin redirects only; capped
/// bodies). The token is read from `tokens` for each request and is sent only in a
/// header, never in a URL. Errors carry no URL or response text.
public actor MediaServerClient {
    public static let clientName = "Flayer"
    public static let clientVersion = "0.8.0"
    public static let deviceName = "Mac"
    static let jsonLimit = 8 * 1024 * 1024
    static let imageLimit = 4 * 1024 * 1024
    static let backdropLimit = 8 * 1024 * 1024
    public static let subtitleLimit = 16 * 1024 * 1024

    public nonisolated let account: MediaServerAccount
    private let tokens: any MediaServerTokenStoring
    private let deviceID: String
    private let configuration: URLSessionConfiguration
    private let maximumSubtitleBytes: Int

    public init(account: MediaServerAccount, tokens: any MediaServerTokenStoring = MediaServerKeychainStore(),
                deviceID: String, configuration: URLSessionConfiguration? = nil, timeout: TimeInterval = 30,
                maximumSubtitleBytes: Int = MediaServerClient.subtitleLimit) {
        self.account = account; self.tokens = tokens
        self.deviceID = MediaServerAccount.isSafeIdentifier(deviceID) ? deviceID : UUID().uuidString
        self.configuration = BoundedHTTPTransfer.hardenedConfiguration(configuration, timeout: timeout)
        self.maximumSubtitleBytes = min(max(1, maximumSubtitleBytes), Self.subtitleLimit)
    }

    // MARK: Discovery and sign-in

    public struct ServerInfo: Sendable, Equatable {
        public let kind: MediaServerKind
        public let baseURL: URL
        public let name: String
        public let serverID: String
    }

    /// Anonymous GET /System/Info/Public. A ProductName mentioning Jellyfin means
    /// Jellyfin, anything else Emby. Emby servers behind the /emby prefix are found
    /// by a second try.
    public static func probe(_ baseURL: URL, configuration: URLSessionConfiguration? = nil, timeout: TimeInterval = 15) async throws -> ServerInfo {
        let config = BoundedHTTPTransfer.hardenedConfiguration(configuration, timeout: timeout)
        var candidates = [baseURL]
        if !baseURL.path.lowercased().hasSuffix("/emby") { candidates.append(baseURL.appendingPathComponent("emby")) }
        var lastError: Error = FlayerError(category: .network, message: FL("没有在这个地址找到 Jellyfin 或 Emby 服务器"), recoveries: [.retry])
        for base in candidates {
            do {
                var request = URLRequest(url: try endpoint(base, "/System/Info/Public"))
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                let response = try await transfer(config, limit: 1 << 20).run(request)
                guard response.http.statusCode == 200 else { continue }
                struct Info: Decodable { let ServerName: String?; let ProductName: String?; let Id: String? }
                guard let info = try? JSONDecoder().decode(Info.self, from: response.data) else { continue }
                let kind: MediaServerKind = (info.ProductName ?? "").lowercased().contains("jellyfin") ? .jellyfin : .emby
                let id = info.Id.flatMap { MediaServerAccount.isSafeIdentifier($0) ? $0 : nil } ?? ""
                return ServerInfo(kind: kind, baseURL: base, name: info.ServerName ?? base.host ?? kind.displayName, serverID: id)
            } catch is CancellationError { throw CancellationError() }
            catch { lastError = map(error) }
        }
        throw lastError
    }

    /// POST /Users/AuthenticateByName. The access token goes straight into the
    /// token store; the returned account does not contain it.
    public func authenticate(userName: String, password: String) async throws -> MediaServerAccount {
        struct Body: Encodable { let Username: String; let Pw: String }
        struct Result: Decodable {
            struct User: Decodable { let Id: String; let Name: String?; let ServerId: String? }
            let User: User
            let AccessToken: String
            let ServerId: String?
        }
        let body = try JSONEncoder().encode(Body(Username: userName, Pw: password))
        let response = try await send("POST", url("/Users/AuthenticateByName"), body: body, token: nil)
        if [401, 403].contains(response.http.statusCode) {
            throw FlayerError(category: .permissionDenied, message: FL("用户名或密码不正确"))
        }
        try Self.check(response)
        guard let result = try? JSONDecoder().decode(Result.self, from: response.data),
              MediaServerAccount.isSafeIdentifier(result.User.Id), Self.isUsableToken(result.AccessToken) else {
            throw Self.invalidResponse()
        }
        var signedIn = account
        signedIn.userID = result.User.Id
        signedIn.userName = result.User.Name ?? userName
        let serverID = result.ServerId ?? result.User.ServerId ?? account.serverID
        signedIn.serverID = MediaServerAccount.isSafeIdentifier(serverID) ? serverID : account.serverID
        // A sign-in cancelled while the server answered stores nothing.
        try Task.checkCancellation()
        do { try tokens.setToken(result.AccessToken, for: signedIn.keychainAccount) }
        catch { throw FlayerError(category: .permissionDenied, message: FL("无法把登录凭据保存到钥匙串")) }
        return signedIn
    }

    /// The Keychain item is deleted first, so quitting while an unreachable server times out
    /// leaves no token behind; then POST /Sessions/Logout with the token held in memory (best effort).
    /// The session ends on the server even when the Keychain delete fails, since the account is gone
    /// from the app either way; that failure is thrown afterwards.
    public func logout() async throws {
        let token = try? storedToken()
        let deleted = Result { try tokens.setToken(nil, for: account.keychainAccount) }
        if let token { await endSession(token: token) }
        if case .failure = deleted { throw FlayerError(category: .permissionDenied, message: FL("无法从钥匙串删除登录凭据")) }
    }

    /// POST /Sessions/Logout with a token already taken out of the store (best effort).
    public func endSession(token: String) async {
        guard Self.isUsableToken(token) else { return }
        _ = try? await send("POST", url("/Sessions/Logout"), token: token)
    }

    public var hasToken: Bool { tokens.hasToken(for: account.keychainAccount) }

    // MARK: Browsing

    /// Top-level libraries. Jellyfin 10.9+ serves /UserViews; older Jellyfin and Emby use /Users/{id}/Views.
    public func views() async throws -> [MediaServerItem] {
        let uid = try userID()
        if account.kind == .jellyfin {
            let response = try await authorized("GET", url("/UserViews", [.init(name: "userId", value: uid)]))
            if response.http.statusCode != 404 { return try Self.decodePage(response).items }
        }
        return try Self.decodePage(await authorized("GET", url("/Users/\(uid)/Views"))).items
    }

    public func items(parentID: String?, start: Int = 0, limit: Int = 200) async throws -> MediaServerItemsPage {
        let uid = try userID()
        if let parentID, !MediaServerAccount.isSafeIdentifier(parentID) { throw Self.invalidResponse() }
        var query: [URLQueryItem] = [
            .init(name: "sortBy", value: "SortName"), .init(name: "sortOrder", value: "Ascending"),
            .init(name: "startIndex", value: String(max(0, start))), .init(name: "limit", value: String(min(max(1, limit), 500))),
            .init(name: "enableImageTypes", value: "Primary,Backdrop"), .init(name: "imageTypeLimit", value: "1"),
            .init(name: "enableUserData", value: "true"), .init(name: "fields", value: "Genres"),
        ]
        if let parentID { query.append(.init(name: "parentId", value: parentID)) }
        if account.kind == .jellyfin {
            let response = try await authorized("GET", url("/Items", [.init(name: "userId", value: uid)] + query))
            if response.http.statusCode != 404 { return try Self.decodePage(response) }
        }
        return try Self.decodePage(await authorized("GET", url("/Users/\(uid)/Items", query)))
    }

    /// 继续观看: partially played videos.
    public func resumeItems(limit: Int = 12) async throws -> [MediaServerItem] {
        let uid = try userID()
        let query: [URLQueryItem] = [.init(name: "limit", value: String(min(max(1, limit), 50))),
                                     .init(name: "mediaTypes", value: "Video"), .init(name: "enableImageTypes", value: "Primary,Backdrop"),
                                     .init(name: "imageTypeLimit", value: "1"), .init(name: "fields", value: "Genres")]
        if account.kind == .jellyfin {
            let response = try await authorized("GET", url("/UserItems/Resume", [.init(name: "userId", value: uid)] + query))
            if response.http.statusCode != 404 { return try Self.decodePage(response).items }
        }
        return try Self.decodePage(await authorized("GET", url("/Users/\(uid)/Items/Resume", query))).items
    }

    public func image(itemID: String, tag: String?, width: Int = 320,
                      kind: MediaServerImageKind = .primary) async throws -> Data {
        guard MediaServerAccount.isSafeIdentifier(itemID) else { throw Self.invalidResponse() }
        let route: String, maxWidth: Int, limit: Int
        switch kind {
        case .primary:
            (route, maxWidth, limit) = ("Primary", 1920, Self.imageLimit)
        case .backdrop:
            guard let tag, MediaServerAccount.isSafeIdentifier(tag) else { throw Self.invalidResponse() }
            (route, maxWidth, limit) = ("Backdrop/0", 2400, Self.backdropLimit)
        }
        var query: [URLQueryItem] = [.init(name: "maxWidth", value: String(min(max(32, width), maxWidth))), .init(name: "quality", value: "85")]
        if let tag, MediaServerAccount.isSafeIdentifier(tag) { query.append(.init(name: "tag", value: tag)) }
        let response = try await authorized("GET", url("/Items/\(itemID)/Images/\(route)", query), limit: limit)
        try Self.check(response)
        return response.data
    }

    // MARK: Playback

    /// POST /Items/{id}/PlaybackInfo with the max-quality device profile, then the
    /// URL mpv should open and the headers it needs.
    public func playbackPlan(for item: MediaServerItemRef) async throws -> MediaServerPlaybackPlan {
        let uid = try userID()
        guard MediaServerAccount.isSafeIdentifier(item.id) else { throw Self.invalidResponse() }
        struct Body: Encodable {
            let UserId: String
            let DeviceProfile: MediaServerDeviceProfile
            let MaxStreamingBitrate: Int
            let EnableDirectPlay = true, EnableDirectStream = true, EnableTranscoding = true
            let AllowVideoStreamCopy = true, AllowAudioStreamCopy = true, AutoOpenLiveStream = true
        }
        let body = try JSONEncoder().encode(Body(UserId: uid, DeviceProfile: .maxQuality, MaxStreamingBitrate: MediaServerDeviceProfile.maximumBitrate))
        let userKey = account.kind == .jellyfin ? "userId" : "UserId"
        let response = try await authorized("POST", url("/Items/\(item.id)/PlaybackInfo", [.init(name: userKey, value: uid)]), body: body)
        try Self.check(response)
        guard let info = try? JSONDecoder().decode(MediaServerPlaybackInfo.self, from: response.data) else { throw Self.invalidResponse() }
        if let code = info.errorCode, !code.isEmpty {
            switch code {
            case "NotAllowed": throw FlayerError(category: .permissionDenied, message: FL("媒体服务器不允许此账户播放该媒体"))
            case "RateLimitExceeded": throw FlayerError(category: .network, message: FL("媒体服务器暂时拒绝了播放请求，请稍后重试"), recoveries: [.retry])
            default: throw FlayerError(category: .unsupportedFormat, message: FL("媒体服务器无法为此媒体提供可播放的流"))
            }
        }
        return try plan(item: item, info: info, token: storedToken())
    }

    func plan(item: MediaServerItemRef, info: MediaServerPlaybackInfo, token: String) throws -> MediaServerPlaybackPlan {
        let candidates = info.mediaSources.filter { MediaServerAccount.isSafeIdentifier($0.id) }
        guard !candidates.isEmpty else {
            throw FlayerError(category: .unsupportedFormat, message: FL("媒体服务器没有返回可播放的版本"))
        }
        let session = info.playSessionID.flatMap { MediaServerAccount.isSafeIdentifier($0) ? $0 : nil }
        // Preserve server order within a delivery method. Prefer original quality to transcoding.
        let order = candidates.filter(\.supportsDirectPlay)
            + candidates.filter { !$0.supportsDirectPlay && $0.supportsDirectStream }
            + candidates.filter { !$0.supportsDirectPlay && !$0.supportsDirectStream }
        for source in order {
            if let result = try plan(item: item, source: source, session: session, token: token) { return result }
        }
        throw FlayerError(category: .unsupportedFormat, message: FL("媒体服务器无法为此媒体提供可播放的流"))
    }

    private func plan(item: MediaServerItemRef, source: MediaServerMediaSource, session: String?,
                      token: String) throws -> MediaServerPlaybackPlan? {
        let streamURL: URL
        var headers: [String: String] = [:]
        let method: MediaServerPlaybackPlan.Method
        if source.supportsDirectPlay || source.supportsDirectStream {
            method = source.supportsDirectPlay ? .directPlay : .directStream
            let local = !source.isRemote && (source.transport ?? "File").caseInsensitiveCompare("File") == .orderedSame
            if !local, let path = source.path, let remote = URL(string: path), ["http", "https"].contains(remote.scheme?.lowercased() ?? "") {
                // A remote or .strm source is fetched from where it lives; the server token never goes there.
                streamURL = remote
            } else {
                var query: [URLQueryItem] = [.init(name: "static", value: "true"), .init(name: "mediaSourceId", value: source.id)]
                if let session { query.append(.init(name: "playSessionId", value: session)) }
                query.append(.init(name: "deviceId", value: deviceID))
                streamURL = try url("/Videos/\(item.id)/stream.\(Self.streamExtension(source.container))", query)
                headers = mediaHeaders(token: token)
            }
        } else if let transcoding = source.transcodingURL, transcoding.hasPrefix("/"),
                  let absolute = URL(string: account.baseURL.absoluteString + transcoding),
                  let sanitized = Self.sanitizedStreamURL(absolute) {
            method = .transcode
            streamURL = sanitized
            headers = mediaHeaders(token: token)
        } else { return nil }
        let subtitles = source.mediaStreams.compactMap { stream -> MediaServerSubtitleStream? in
            guard stream.type == "Subtitle", stream.index >= 0,
                  stream.isExternal || stream.deliveryMethod?.caseInsensitiveCompare("External") == .orderedSame,
                  let format = MediaServerSubtitleStream.format(forCodec: stream.codec) else { return nil }
            return MediaServerSubtitleStream(index: stream.index, format: format, language: Self.languageTag(stream.language))
        }
        return MediaServerPlaybackPlan(itemID: item.id, mediaSourceID: source.id, playSessionID: session, title: item.title,
                                       streamURL: streamURL, headers: headers, method: method, startSeconds: item.startSeconds,
                                       subtitles: method == .transcode ? [] : subtitles)
    }

    /// Downloads the plan's external text subtitles into `directory` as 0600 files
    /// named "NN.<lang>.<fmt>". A subtitle that fails or exceeds the size cap is skipped.
    public func downloadSubtitles(_ plan: MediaServerPlaybackPlan, into directory: URL) async throws -> [URL] {
        guard !plan.subtitles.isEmpty else { return [] }
        let token = try storedToken()
        var files: [URL] = []
        for (offset, subtitle) in plan.subtitles.enumerated() {
            try Task.checkCancellation()
            let name = String(format: "%02d", offset + 1) + (subtitle.language.isEmpty ? "" : "." + subtitle.language) + "." + subtitle.format
            let file = directory.appendingPathComponent(name, isDirectory: false)
            let path = "/Videos/\(plan.itemID)/\(plan.mediaSourceID)/Subtitles/\(subtitle.index)/Stream.\(subtitle.format)"
            do {
                let response = try await send("GET", url(path), token: token, limit: maximumSubtitleBytes, destination: file)
                if (200...299).contains(response.http.statusCode) { files.append(file) }
                else { try? FileManager.default.removeItem(at: file) }
            } catch is CancellationError { throw CancellationError() }
            catch { continue }
        }
        return files
    }

    /// The language tag in a file name downloadSubtitles chose ("NN.<lang>.<fmt>"), if any.
    public static func subtitleLanguage(of file: URL) -> String? {
        let parts = file.lastPathComponent.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let tag = languageTag(String(parts[1]))
        return tag.isEmpty ? nil : tag
    }

    /// A fresh private (0700) directory for one item's subtitle files.
    public static func makeSubtitleDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-mediaserver-" + UUID().uuidString, isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { throw FlayerError(category: .internalError, message: FL("无法创建临时字幕目录")) }
        return directory
    }

    public enum PlaybackEvent: Sendable { case start, progress, stopped }

    /// POST /Sessions/Playing[/Progress|/Stopped] so the server keeps 继续观看 and 已播放 up to date.
    public func report(_ event: PlaybackEvent, plan: MediaServerPlaybackPlan, position: Double, paused: Bool) async throws {
        struct Body: Encodable {
            let ItemId: String, MediaSourceId: String, PlaySessionId: String?, PositionTicks: Int64
            let IsPaused: Bool, CanSeek: Bool, PlayMethod: String
        }
        let ticks = position.isFinite ? Int64(max(0, position) * 10_000_000) : 0
        let body = try JSONEncoder().encode(Body(ItemId: plan.itemID, MediaSourceId: plan.mediaSourceID, PlaySessionId: plan.playSessionID,
                                                 PositionTicks: ticks, IsPaused: paused, CanSeek: true, PlayMethod: plan.method.rawValue))
        let path: String
        switch event {
        case .start: path = "/Sessions/Playing"
        case .progress: path = "/Sessions/Playing/Progress"
        case .stopped: path = "/Sessions/Playing/Stopped"
        }
        try Self.check(await authorized("POST", url(path), body: body, limit: 1 << 20))
    }

    // MARK: Headers

    /// The header set mpv sends with every media request of a server-hosted stream.
    func mediaHeaders(token: String) -> [String: String] {
        switch account.kind {
        case .jellyfin: return ["Authorization": authorization(token: token)]
        case .emby: return ["X-Emby-Token": token]
        }
    }

    func requestHeaders(token: String?) -> [String: String] {
        switch account.kind {
        case .jellyfin: return ["Authorization": authorization(token: token)]
        case .emby:
            var headers = ["X-Emby-Authorization": authorization(token: nil)]
            if let token { headers["X-Emby-Token"] = token }
            return headers
        }
    }

    private func authorization(token: String?) -> String {
        var fields: [String] = []
        if account.kind == .emby, !account.userID.isEmpty { fields.append("UserId=\"\(account.userID)\"") }
        fields += ["Client=\"\(Self.clientName)\"", "Device=\"\(Self.deviceName)\"", "DeviceId=\"\(deviceID)\"", "Version=\"\(Self.clientVersion)\""]
        if account.kind == .jellyfin, let token { fields.append("Token=\"\(token)\"") }
        return (account.kind == .jellyfin ? "MediaBrowser " : "Emby ") + fields.joined(separator: ", ")
    }

    // MARK: URLs

    /// Removes access tokens a server may have put into a transcoding URL; the
    /// header carries authorization instead.
    public static func sanitizedStreamURL(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let secret: Set<String> = ["api_key", "apikey", "x-emby-token", "token", "accesstoken", "access_token"]
        if let items = parts.queryItems {
            let kept = items.filter { !secret.contains($0.name.lowercased()) }
            parts.queryItems = kept.isEmpty ? nil : kept
        }
        parts.user = nil; parts.password = nil; parts.fragment = nil
        return parts.url
    }

    /// A real media extension for /Videos/{id}/stream.<ext>; the server serves the
    /// original file regardless, and the extension keeps the URL recognisable as media.
    static func streamExtension(_ container: String?) -> String {
        let first = container?.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        switch first {
        case "mov", "mp4", "m4a", "m4v", "3gp", "3g2", "mj2": return "mp4"
        case "matroska", "mkv": return "mkv"
        case "mpegts", "ts": return "ts"
        case "m2ts", "webm", "avi", "flv", "ogg", "wmv", "asf", "mpeg", "mpg": return first
        default: return "mkv"
        }
    }

    static func languageTag(_ raw: String?) -> String {
        let letters = (raw ?? "").lowercased().filter { $0.isASCII && ($0.isLetter || $0 == "-") }
        return String(letters.prefix(8))
    }

    private func url(_ path: String, _ query: [URLQueryItem] = []) throws -> URL { try Self.endpoint(account.baseURL, path, query) }

    private static func endpoint(_ base: URL, _ path: String, _ query: [URLQueryItem] = []) throws -> URL {
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw invalidResponse() }
        var prefix = parts.percentEncodedPath
        while prefix.hasSuffix("/") { prefix.removeLast() }
        parts.percentEncodedPath = prefix + path
        parts.queryItems = query.isEmpty ? nil : query
        parts.fragment = nil
        guard let url = parts.url else { throw invalidResponse() }
        return url
    }

    // MARK: Transport

    private func userID() throws -> String {
        guard MediaServerAccount.isSafeIdentifier(account.userID) else { throw Self.signedOut() }
        return account.userID
    }

    private func storedToken() throws -> String {
        guard let token = try? tokens.token(for: account.keychainAccount), Self.isUsableToken(token) else { throw Self.signedOut() }
        return token
    }

    private func authorized(_ method: String, _ url: URL, body: Data? = nil, limit: Int = jsonLimit) async throws -> BoundedHTTPTransfer.Response {
        let response = try await send(method, url, body: body, token: storedToken(), limit: limit)
        if response.http.statusCode == 401 { throw Self.signedOut() }
        return response
    }

    private func send(_ method: String, _ url: URL, body: Data? = nil, token: String?, limit: Int = jsonLimit,
                      destination: URL? = nil) async throws -> BoundedHTTPTransfer.Response {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in requestHeaders(token: token) { request.setValue(value, forHTTPHeaderField: name) }
        if let body { request.httpBody = body; request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        do { return try await Self.transfer(configuration, limit: limit, destination: destination).run(request) }
        catch { throw Self.map(error) }
    }

    private static func transfer(_ configuration: URLSessionConfiguration, limit: Int, destination: URL? = nil) -> BoundedHTTPTransfer {
        BoundedHTTPTransfer(configuration: configuration, maximumBytes: limit, redirects: .sameOrigin(maximum: 3), destination: destination)
    }

    private static func decodePage(_ response: BoundedHTTPTransfer.Response) throws -> MediaServerItemsPage {
        try check(response)
        guard let page = try? JSONDecoder().decode(MediaServerItemsPage.self, from: response.data) else { throw invalidResponse() }
        return page
    }

    private static func check(_ response: BoundedHTTPTransfer.Response) throws {
        let status = response.http.statusCode
        switch status {
        case 200...299: return
        case 401: throw signedOut()
        case 403: throw FlayerError(category: .permissionDenied, message: FL("媒体服务器拒绝了此账户的请求"), detail: "HTTP 403")
        case 404: throw FlayerError(category: .fileNotFound, message: FL("媒体服务器上找不到此项目"), detail: "HTTP 404")
        default: throw FlayerError(category: .network, message: FL("媒体服务器返回错误"), detail: "HTTP \(status)", recoveries: [.retry])
        }
    }

    static func isUsableToken(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.count <= 4096
            && token.unicodeScalars.allSatisfy { $0.value > 32 && $0.value < 127 && $0 != "\"" && $0 != "," && $0 != "\\" }
    }

    static func signedOut() -> FlayerError {
        FlayerError(category: .permissionDenied, message: FL("媒体服务器登录已失效，请重新登录"), recoveries: [.openSettings(.network)])
    }

    static func invalidResponse() -> FlayerError {
        FlayerError(category: .network, message: FL("媒体服务器返回了无法识别的数据"), recoveries: [.retry])
    }

    static func map(_ error: Error) -> Error {
        if error is CancellationError || error is FlayerError { return error }
        switch error as? BoundedHTTPTransfer.TransferError {
        case .timeout: return FlayerError(category: .timeout, message: FL("连接媒体服务器超时"), recoveries: [.retry])
        case .redirectRefused: return FlayerError(category: .network, message: FL("媒体服务器把请求转到了其他地址，已拒绝"))
        case .tooLarge: return FlayerError(category: .network, message: FL("媒体服务器返回的数据超过允许的大小"))
        case .invalidResponse: return invalidResponse()
        case .file: return FlayerError(category: .internalError, message: FL("无法写入临时字幕文件"))
        case .network, .none: return FlayerError(category: .network, message: FL("无法连接到媒体服务器"), recoveries: [.retry])
        }
    }
}

extension MediaServerClient: CustomStringConvertible, CustomReflectable {
    /// Reflection shows the server kind only: never the token store, device identity or address.
    public nonisolated var description: String { "MediaServerClient(\(account.kind.rawValue))" }
    public nonisolated var customMirror: Mirror { Mirror(self, children: ["kind": account.kind.rawValue]) }
}
