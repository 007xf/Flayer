import Foundation
import os

/// A subtitle request describes the film, never its transport, catalogue paths or accounts.
struct OpenSubtitleSearchMetadata: Equatable, Sendable {
    var title: String
    var year: Int?
    var season: Int?
    var episode: Int?

    static func parsed(_ name: String?, for url: URL) -> Self? {
        guard let name else { return nil }
        guard name.utf8.count <= 512 else { return nil }
        if let address = URLComponents(string: name), address.scheme != nil, address.host != nil { return nil }
        var title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isLocal(url) {
            let pathSeparators = CharacterSet(charactersIn: "/\\")
            let parts = title.components(separatedBy: pathSeparators)
            if parts.count > 1, let last = parts.last {
                let head = parts[0]
                let drivePath = head.count == 2 && head.last == ":" && head.first.map { $0.isASCII && $0.isLetter } == true
                let absolute = title.hasPrefix("/") || title.hasPrefix("~/") || title.hasPrefix("\\\\") || drivePath
                if absolute || (!last.isEmpty && SubtitleLocator.isVideoFile(URL(fileURLWithPath: last, isDirectory: false))) {
                    guard !last.isEmpty, last != ".", last != ".." else { return nil }
                    title = last
                }
            }
        }
        let separators = CharacterSet(charactersIn: "/\\@?#=%").union(.controlCharacters).union(.whitespacesAndNewlines)
        let leaf = title.components(separatedBy: separators).filter { !$0.isEmpty }.joined(separator: " ")
        guard !leaf.isEmpty else { return nil }
        if let host = url.host, !host.isEmpty,
           leaf.caseInsensitiveCompare(host) == .orderedSame || (host.contains(".") && leaf.localizedCaseInsensitiveContains(host)) { return nil }
        if let user = url.user, !user.isEmpty, leaf.caseInsensitiveCompare(user) == .orderedSame { return nil }
        let parsed = MediaTitleParser.parse(name: leaf)
        guard !parsed.title.isEmpty else { return nil }
        return Self(title: String(parsed.title.prefix(120)), year: parsed.year, season: parsed.season, episode: parsed.episode)
    }

    static func forSource(_ title: String?, url: URL) -> Self? {
        let encodedPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath
        let leaf = encodedPath.flatMap { path in
            path.hasSuffix("/") ? nil : path.split(separator: "/").last.flatMap { String($0).removingPercentEncoding }
        }
        let file = leaf.flatMap { candidate -> Self? in
            guard !candidate.contains("/"), !candidate.contains("\\"), SubtitleLocator.isVideoFile(URL(fileURLWithPath: candidate)) else { return nil }
            return parsed(candidate, for: url)
        }
        // MediaSource uses the address leaf as its default display name, even for an opaque identifier.
        guard let title, title != url.absoluteString, title != url.lastPathComponent, title != leaf,
              title != url.query, title != url.fragment,
              var item = parsed(title, for: url) else { return file }
        if let file, item.title.caseInsensitiveCompare(file.title) == .orderedSame {
            item.year = item.year ?? file.year
            item.season = item.season ?? file.season
            item.episode = item.episode ?? file.episode
        }
        return item
    }

    static func isLocal(_ url: URL) -> Bool {
        url.isFileURL && ((url.host ?? "").isEmpty || url.host?.lowercased() == "localhost")
    }
}

public struct OpenSubtitlesRESTConfiguration: Sendable {
    public var endpoint: URL
    public var apiKeyAccount: String
    public var tokenAccount: String?
    public var userAgent: String
    public init(endpoint: URL = URL(string: "https://api.opensubtitles.com/api/v1")!,
                apiKeyAccount: String = "opensubtitles.apiKey", tokenAccount: String? = "opensubtitles.token",
                userAgent: String = SubtitleOnlineService.defaultUserAgent) {
        self.endpoint = endpoint; self.apiKeyAccount = apiKeyAccount
        self.tokenAccount = tokenAccount; self.userAgent = userAgent
    }
}

/// Intentionally opaque: the client already saved the bearer in the configured vault.
/// Neither interpolation, debug output, nor a recursive dump exposes the value.
public struct OpenSubtitlesToken: Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable {
    fileprivate let bearer: String
    public var description: String { "OpenSubtitlesToken(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// A settings client and the online panel can be separate instances. Fence late
/// login completions by Keychain slot, without keeping a second copy of the token.
private final class OpenSubtitlesSignIn: @unchecked Sendable {
    private struct Slot: Hashable, Sendable { let service: String; let account: String }
    private static let shared = OSAllocatedUnfairLock(initialState: [Slot: OpenSubtitlesSignIn]())

    static func state(for store: any TranslationCredentialStoring, account: String?) -> OpenSubtitlesSignIn {
        guard let vault = store as? TranslationCredentialStore, let account else { return .init() }
        let key = Slot(service: vault.service, account: account)
        return shared.withLock { slots in
            if let existing = slots[key] { return existing }
            let state = OpenSubtitlesSignIn()
            slots[key] = state
            return state
        }
    }

    enum LocalToken: Equatable, Sendable {
        case available, signedOut, logoutNeedsRetry, expired(UUID)
    }

    struct Snapshot: Sendable {
        // Issued requests belong to the installed bearer, not to a replacement login still in flight.
        var generation = UUID()
        var loginAttempt: UUID?
        var serviceHost: String?
        var localToken: LocalToken = .available
        var writing = false
    }

    // Mutations alone are serialized per slot. Never hold the metadata lock for
    // Keychain I/O. Async callers suspend instead of blocking a cooperative thread.
    let state = OSAllocatedUnfairLock(initialState: Snapshot())
    let mutations = DispatchQueue(label: "Flayer.OpenSubtitles.credentials")

    func ordered<T>(_ operation: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            mutations.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    func snapshot() async throws -> Snapshot {
        let current = state.withLock { $0 }
        // Do not pair a just-written bearer with the previous host. An ongoing
        // logout has already marked the slot unavailable to requests and does not delay key-only reads.
        if !current.writing { return current }
        return try await ordered { self.state.withLock { $0 } }
    }

    func isCurrent(_ generation: UUID) -> Bool {
        state.withLock { !$0.writing && $0.generation == generation }
    }

    func didExpire(_ generation: UUID) -> Bool {
        state.withLock { $0.localToken == .expired(generation) }
    }
}

public enum OpenSubtitlesRESTError: LocalizedError, Equatable {
    case invalidCredentials, network, credentialUnavailable, signInExpired, applicationRejected, quotaExceeded(Date?)
    case missingAPIKey, unauthorized, rateLimited, http(Int), invalidResponse, unsafeDownload, tooLarge
    public var errorDescription: String? {
        switch self {
        case .invalidCredentials: return FL("用户名或密码不正确")
        case .network: return FL("网络连接失败")
        case .credentialUnavailable: return FL("无法读写钥匙串中的 OpenSubtitles 凭据。")
        case .missingAPIKey: return FL("请先在字幕设置中填写 OpenSubtitles API Key。")
        case .unauthorized: return FL("OpenSubtitles 凭证无效或没有下载权限，请检查 API Key 与登录 Token。")
        case .signInExpired: return FL("登录已过期，请重新登录。")
        case .applicationRejected: return FL("OpenSubtitles 拒绝了这次请求，请稍后重试或更新 Flayer。")
        case .quotaExceeded(let reset):
            guard let reset else { return FL("下载额度已用完，请稍后再试。") }
            let time = Calendar.current.isDateInToday(reset) ? FlayerFileFacts.clock(reset) : FlayerFileFacts.date(reset)
            return FL("下载额度已用完，将在 \(time) 恢复。")
        case .rateLimited: return FL("请求过快，请稍后再试。")
        case .http(let code): return FL("OpenSubtitles 请求失败（HTTP \(code)）。")
        case .invalidResponse: return FL("OpenSubtitles 返回了无法识别的数据。")
        case .unsafeDownload: return FL("字幕下载地址不符合安全规则，已停止下载。")
        case .tooLarge: return FL("字幕服务响应超过大小限制。")
        }
    }
}

/// Official REST login/logout and search/download API. Legacy XML-RPC is no longer used by public
/// SubtitleOnlineService entry points. A release may include the application's registered key; user secrets stay in Keychain.
public final class OpenSubtitlesRESTClient {
    private let configuration: OpenSubtitlesRESTConfiguration
    private let credentials: any TranslationCredentialStoring
    private let session: URLSession
    private let signIn: OpenSubtitlesSignIn
    deinit { session.finishTasksAndInvalidate() }
    private let downloadHosts: [String]
    private let keys: MetadataKeyLookup
    private let allowsCredentials: Bool
    private let isolated: Bool
    private let now: () -> Date
    public init(configuration: OpenSubtitlesRESTConfiguration = .init(),
                credentials: (any TranslationCredentialStoring)? = nil,
                session: URLSession? = nil, allowedDownloadHosts: [String] = ["opensubtitles.com", "opensubtitles.org", "osdb.link"],
                keys: MetadataKeyLookup? = nil, isolated: Bool = ArtworkOnlineEnvironment.isIsolated,
                now: @escaping () -> Date = Date.init) throws {
        let endpoint = configuration.endpoint
        guard endpoint.scheme == "https", endpoint.host != nil, endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil,
              !configuration.userAgent.contains(where: { $0.isNewline || $0 == "\0" }) else {
            throw OpenSubtitlesRESTError.invalidResponse
        }
        let store = credentials ?? TranslationCredentialStore(service: "org.flayer.subtitles")
        self.configuration = configuration; self.credentials = store; self.downloadHosts = allowedDownloadHosts
        self.isolated = isolated; self.now = now
        // Neither an isolated run nor a test runner implicitly consults the installed bundle or system Keychain.
        self.keys = keys ?? MetadataKeyLookup(isolated: isolated || FlayerStorageLocations.isTestProcess)
        allowsCredentials = isolated ? (credentials != nil && !(store is TranslationCredentialStore))
            : (credentials != nil || !FlayerStorageLocations.isTestProcess)
        signIn = .state(for: store, account: configuration.tokenAccount)
        // The injected transport can provide URL protocols, never ambient authentication.
        // Otherwise session headers could silently add a bearer to the anonymous GET or signed CDN link.
        let config = BoundedHTTPTransfer.hardenedConfiguration(timeout: 25)
        config.timeoutIntervalForResource = 45
        if let session { config.protocolClasses = session.configuration.protocolClasses }
        self.session = URLSession(configuration: config, delegate: OpenSubtitlesRedirectDelegate(), delegateQueue: nil)
    }
    public func saveAPIKey(_ key: String?) throws {
        guard allowsCredentials else { throw OpenSubtitlesRESTError.credentialUnavailable }
        let keyIsUsedForRequests = builtInKey == nil
        try signIn.mutations.sync {
            if keyIsUsedForRequests {
                try publish(key, account: configuration.apiKeyAccount) { _ in }
            } else {
                // An explicit edit of the unused fallback is not a change of sign-in.
                try writeCredential(key, account: configuration.apiKeyAccount)
            }
        }
    }

    public func saveLoginToken(_ token: String?) throws {
        guard allowsCredentials else { throw OpenSubtitlesRESTError.credentialUnavailable }
        let account = try loginAccount()
        try signIn.mutations.sync {
            try publish(token, account: account) {
                $0.serviceHost = nil
                $0.localToken = token?.isEmpty != false ? .signedOut : .available
            }
        }
    }

    private func loginAccount() throws -> String {
        guard let account = configuration.tokenAccount, !account.isEmpty,
              account != configuration.apiKeyAccount else { throw OpenSubtitlesRESTError.unauthorized }
        return account
    }

    /// Called only on the slot's mutation queue. A failed write retains the
    /// previous generation and route; no bearer is copied into the slot state.
    private func publish(_ value: String?, account: String,
                         update: (inout OpenSubtitlesSignIn.Snapshot) -> Void) throws {
        dispatchPrecondition(condition: .onQueue(signIn.mutations))
        signIn.state.withLock { $0.writing = true }
        do { try writeCredential(value, account: account) }
        catch {
            signIn.state.withLock { $0.writing = false }
            throw error
        }
        signIn.state.withLock {
            $0.generation = UUID()
            $0.loginAttempt = nil
            update(&$0)
            $0.writing = false
        }
    }

    private func writeCredential(_ value: String?, account: String) throws {
        guard allowsCredentials else { throw OpenSubtitlesRESTError.credentialUnavailable }
        do { try credentials.setToken(value, for: account) }
        catch { throw OpenSubtitlesRESTError.credentialUnavailable }
    }

    private func readCredential(_ account: String) async throws -> String? {
        guard allowsCredentials else { return nil }
        do { return try await credentials.tokenForRequest(account) }
        catch {
            try Task.checkCancellation()
            throw OpenSubtitlesRESTError.credentialUnavailable
        }
    }

    private var builtInKey: MetadataSecret? { isolated ? nil : keys.builtInOpenSubtitlesKey() }

    var keyStatus: OpenSubtitlesKeyStatus {
        // A presence probe can read attributes, not the Keychain value.
        let saved = allowsCredentials && credentials.hasToken(for: configuration.apiKeyAccount)
        return .init(source: builtInKey != nil ? .builtIn : (saved ? .saved : nil), hasSavedKey: saved)
    }

    var hasLoginToken: Bool {
        guard allowsCredentials, let account = configuration.tokenAccount, !account.isEmpty,
              account != configuration.apiKeyAccount else { return false }
        switch signIn.state.withLock({ $0.localToken }) {
        case .available: return credentials.hasToken(for: account)
        case .logoutNeedsRetry: return true
        case .signedOut, .expired: return false
        }
    }

    private func apiKey() async throws -> ResolvedMetadataKey {
        if let builtIn = builtInKey {
            guard isOfficialEndpoint else { throw OpenSubtitlesRESTError.invalidResponse }
            return .init(secret: builtIn, origin: .builtIn)
        }
        guard allowsCredentials, let key = try await readCredential(configuration.apiKeyAccount),
              Self.validCredential(key) else { throw OpenSubtitlesRESTError.missingAPIKey }
        return .init(secret: MetadataSecret(key), origin: .saved)
    }

    /// Only the two documented API origins may receive sign-in credentials.
    /// A response may select an official host, never a URL, port or path.
    private static let serviceHosts: Set<String> = ["api.opensubtitles.com", "vip-api.opensubtitles.com"]
    private var isOfficialEndpoint: Bool {
        let endpoint = configuration.endpoint
        return Self.serviceHosts.contains(endpoint.host?.lowercased() ?? "") &&
            (endpoint.port ?? 443) == 443 && endpoint.path == "/api/v1"
    }

    private func routed(_ url: URL, to host: String?) throws -> URL {
        guard let host else { return url }
        guard isOfficialEndpoint, Self.serviceHosts.contains(host),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { throw OpenSubtitlesRESTError.invalidResponse }
        parts.host = host
        guard let routed = parts.url else { throw OpenSubtitlesRESTError.invalidResponse }
        return routed
    }

    /// One explicit request only. No cached bearer or username/password retry.
    @discardableResult
    public func login(username: String, password: String) async throws -> OpenSubtitlesToken {
        try Task.checkCancellation()
        guard allowsCredentials else { throw OpenSubtitlesRESTError.credentialUnavailable }
        let account = try loginAccount()
        guard isOfficialEndpoint else { throw OpenSubtitlesRESTError.invalidResponse }
        guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              username.utf8.count <= 256, !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !password.isEmpty, password.utf8.count <= 4096 else { throw OpenSubtitlesRESTError.invalidCredentials }
        let attempt = UUID()
        let slot = signIn
        try await slot.ordered { slot.state.withLock { $0.loginAttempt = attempt } }
        try Task.checkCancellation()
        let key = try await apiKey()
        guard try await slot.snapshot().loginAttempt == attempt else { throw CancellationError() }
        let url = configuration.endpoint.appendingPathComponent("login")
        guard let body = try? JSONSerialization.data(withJSONObject: ["username": username, "password": password])
        else { throw OpenSubtitlesRESTError.invalidCredentials }
        let request = Self.jsonRequest(url, method: "POST", body: body, agent: configuration.userAgent,
                                      key: key.secret.reveal(), bearer: nil)
        let data = try await Self.accountData(request, loggingIn: true, origin: key.origin, session: session)
        struct Reply: Decodable { let token: String; let base_url: String?; let status: Int? }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.status == nil || reply.status == 200,
              Self.validBearer(reply.token), reply.token != password, reply.token != key.secret.reveal() else {
            throw OpenSubtitlesRESTError.invalidResponse
        }
        guard reply.base_url.map(Self.serviceHosts.contains) ?? true else {
            // The POST succeeded but its proposed route is untrusted. Revoke
            // only at the original, validated login endpoint, never the reply.
            await discardUnpublished(reply.token, host: nil, key: key, account: account)
            throw OpenSubtitlesRESTError.invalidResponse
        }
        // Cancellation can arrive after the POST, including while waiting for a
        // previous mutation. The last generation check is the commit boundary.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        do {
            try await withTaskCancellationHandler {
                try await slot.ordered {
                    guard slot.state.withLock({ $0.loginAttempt == attempt && !$0.writing }), !cancelled.withLock({ $0 }) else { throw CancellationError() }
                    try self.publish(reply.token, account: account) {
                        $0.localToken = .available
                        $0.serviceHost = reply.base_url
                    }
                }
            } onCancel: { cancelled.withLock { $0 = true } }
        } catch {
            await discardUnpublished(reply.token, host: reply.base_url, key: key, account: account)
            try Task.checkCancellation()
            throw error
        }
        return OpenSubtitlesToken(bearer: reply.token)
    }

    /// Remove the local bearer first. A failed remote revocation is reported,
    /// never retried, and cannot erase a newer session or restore an old one.
    public func logout() async throws {
        try Task.checkCancellation()
        guard allowsCredentials else { throw OpenSubtitlesRESTError.credentialUnavailable }
        let account = try loginAccount()
        let slot = signIn
        let (token, host, localFailure) = try await slot.ordered { () -> (String?, String?, Bool) in
            let host = slot.state.withLock { state in
                let host = state.serviceHost
                state = .init(localToken: .signedOut)
                return host
            }
            var previous: String?
            var failed = false
            do { previous = try self.credentials.token(for: account) }
            catch { failed = true }
            do { try self.writeCredential(nil, account: account) }
            catch {
                failed = true
                slot.state.withLock {
                    // Keep the sign-out action visible, not the bearer available.
                    $0.localToken = .logoutNeedsRetry
                    $0.serviceHost = host
                }
            }
            return (previous, host, failed)
        }
        // Once the slot mutation has run, caller cancellation must not strand
        // the remote session. Await exactly one attempt using the captured
        // bearer and route; a newer login may already own the slot.
        if let token, !token.isEmpty {
            let revocation = await Task.detached { try await self.revoke(token: token, host: host) }.result
            if !localFailure { try revocation.get() }
        }
        if localFailure { throw OpenSubtitlesRESTError.credentialUnavailable }
    }

    private func revoke(token: String, host: String?) async throws {
        guard isOfficialEndpoint, Self.validBearer(token) else { throw OpenSubtitlesRESTError.unauthorized }
        let key = try await apiKey()
        let request = try logoutRequest(token: token, host: host, key: key)
        _ = try await Self.accountData(request, loggingIn: false, origin: key.origin, session: session)
    }

    private func logoutRequest(token: String, host: String?, key: ResolvedMetadataKey) throws -> URLRequest {
        guard isOfficialEndpoint, Self.validBearer(token) else { throw OpenSubtitlesRESTError.unauthorized }
        let url = try routed(configuration.endpoint.appendingPathComponent("logout"), to: host)
        return Self.jsonRequest(url, method: "DELETE", body: nil, agent: configuration.userAgent,
                                key: key.secret.reveal(), bearer: token)
    }

    /// One bounded DELETE with the issuing key and validated host, even when
    /// the parent was cancelled. Never sign out or overwrite the winning login.
    private func discardUnpublished(_ token: String, host: String?, key: ResolvedMetadataKey, account: String) async {
        guard let request = try? logoutRequest(token: token, host: host, key: key) else { return }
        let adopted = try? await signIn.ordered { try self.credentials.token(for: account) == token }
        // Unknown is not unadopted: the server may have reissued the active
        // bearer, and a failed vault read cannot rule out that case.
        guard adopted == false else { return }
        await Task.detached { [session] in
            _ = try? await Self.accountData(request, loggingIn: false, origin: key.origin, session: session)
        }.value
    }

    /// Inherit injected URL protocols, not ambient cookies, disk caches, credentials
    /// or session headers. Do not resend the password even on a same-host 307.
    private static func accountData(_ request: URLRequest, loggingIn: Bool, origin: MetadataKeyOrigin, session: URLSession) async throws -> Data {
        try Task.checkCancellation()
        let config = BoundedHTTPTransfer.hardenedConfiguration(timeout: 25)
        config.timeoutIntervalForResource = 45
        config.protocolClasses = session.configuration.protocolClasses
        let response: BoundedHTTPTransfer.Response
        do {
            response = try await BoundedHTTPTransfer(configuration: config, maximumBytes: 64 * 1024,
                                                     redirects: .refuse).run(request)
        } catch is CancellationError { throw CancellationError() }
        catch BoundedHTTPTransfer.TransferError.tooLarge { throw OpenSubtitlesRESTError.tooLarge }
        catch BoundedHTTPTransfer.TransferError.redirectRefused, BoundedHTTPTransfer.TransferError.invalidResponse {
            throw OpenSubtitlesRESTError.invalidResponse
        } catch { throw OpenSubtitlesRESTError.network }
        // A completed login must first decode its token, even on cancellation,
        // so the caller can revoke it instead of losing the only copy.
        if !loggingIn || !(200..<300).contains(response.http.statusCode) { try Task.checkCancellation() }
        switch response.http.statusCode {
        case 200..<300: return response.data
        case 401 where loggingIn: throw OpenSubtitlesRESTError.invalidCredentials
        case 403 where origin == .builtIn: throw OpenSubtitlesRESTError.applicationRejected
        case 401, 403: throw OpenSubtitlesRESTError.unauthorized
        case 429: throw OpenSubtitlesRESTError.rateLimited
        case 300..<400: throw OpenSubtitlesRESTError.invalidResponse
        default: throw OpenSubtitlesRESTError.http(response.http.statusCode)
        }
    }

    private static func validBearer(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.count <= 8192 && token.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0)
        }
    }

    public func search(mediaURL: URL, languages: [String] = []) async throws -> [OnlineSubtitleHit] {
        try await search(mediaURL: mediaURL, languages: languages, metadata: nil)
    }

    func search(mediaURL: URL, languages: [String], metadata: OpenSubtitleSearchMetadata?) async throws -> [OnlineSubtitleHit] {
        try await searchDetails(mediaURL: mediaURL, languages: languages, metadata: metadata).hits
    }

    func searchDetails(mediaURL: URL, languages: [String], metadata: OpenSubtitleSearchMetadata? = nil,
                       onExpiry: @MainActor () -> Void = {}) async throws -> OpenSubtitlesSearchResult {
        try Task.checkCancellation()
        let filter = try SubtitleSearchLanguages(languages)
        var components = URLComponents(url: configuration.endpoint.appendingPathComponent("subtitles"), resolvingAgainstBaseURL: false)!
        var parameters: [URLQueryItem] = []
        if OpenSubtitleSearchMetadata.isLocal(mediaURL) {
            if let fingerprint = try? SubtitleOnlineService.openSubtitlesHash(for: mediaURL) {
                parameters.append(.init(name: "moviehash", value: fingerprint.hash))
            }
            if let query = Self.titleQuery(for: mediaURL) { parameters.append(.init(name: "query", value: query)) }
        } else if let item = metadata ?? OpenSubtitleSearchMetadata.forSource(nil, url: mediaURL) {
            parameters.append(.init(name: "query", value: item.title))
            if let n = item.year { parameters.append(.init(name: "year", value: String(n))) }
            if let n = item.season { parameters.append(.init(name: "season_number", value: String(n))) }
            if let n = item.episode { parameters.append(.init(name: "episode_number", value: String(n))) }
        }
        guard !parameters.isEmpty else { throw SubtitleOnlineError.noResults }
        if let parameter = filter.parameter { parameters.append(.init(name: "languages", value: parameter)) }
        components.queryItems = parameters.sorted { $0.name < $1.name }
        let (data, expired, _) = try await requestJSON(components.url!, kind: .search, onExpiry: onExpiry)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["data"] as? [[String: Any]], rows.count <= 10000 else { throw OpenSubtitlesRESTError.invalidResponse }
        var results: [(OnlineSubtitleHit, Bool)] = []
        for row in rows {
            try Task.checkCancellation()
            guard let attributes = row["attributes"] as? [String: Any],
                  let language = filter.acceptedResult(attributes["language"] as? String),
                  let files = attributes["files"] as? [[String: Any]] else { continue }
            for file in files {
                guard let id = file["file_id"] as? Int, id > 0,
                      let name = file["file_name"] as? String, name.utf8.count <= 4096 else { continue }
                let hit = OnlineSubtitleHit(id: String(id), language: language,
                    fileName: (name as NSString).lastPathComponent, release: attributes["release"] as? String ?? "",
                    rating: (attributes["ratings"] as? NSNumber)?.doubleValue ?? 0,
                    downloads: (attributes["download_count"] as? NSNumber)?.intValue ?? 0,
                    format: URL(fileURLWithPath: name).pathExtension.isEmpty ? "srt" : URL(fileURLWithPath: name).pathExtension.lowercased(), downloadID: String(id))
                results.append((hit, attributes["moviehash_match"] as? Bool ?? false))
            }
        }
        let ranked = results.sorted {
            if $0.1 != $1.1 { return $0.1 }
            if $0.0.rating != $1.0.rating { return $0.0.rating > $1.0.rating }
            if $0.0.downloads != $1.0.downloads { return $0.0.downloads > $1.0.downloads }
            return $0.0.id < $1.0.id
        }.map(\.0)
        try Task.checkCancellation()
        return .init(hits: ranked, signInExpired: expired)
    }
    /// Search words from a release file name: separators become spaces, bracketed tags and
    /// everything from the year or a SxxExx/quality marker on is dropped, keeping title + episode.
    static func titleQuery(for mediaURL: URL) -> String? {
        var name = mediaURL.deletingPathExtension().lastPathComponent
        name = name.replacingOccurrences(of: #"[\[\(【［][^\]\)】］]*[\]\)】］]"#, with: " ", options: .regularExpression)  // l10n-ignore
        name = name.replacingOccurrences(of: #"[._]+"#, with: " ", options: .regularExpression)
        var words: [String] = []
        for word in name.split(separator: " ").map(String.init) {
            let lower = word.lowercased()
            if lower.range(of: #"^s\d{1,2}e\d{1,3}$"#, options: .regularExpression) != nil { words.append(word.uppercased()); break }
            if lower.range(of: #"^(19|20)\d{2}$"#, options: .regularExpression) != nil, !words.isEmpty { words.append(word); break }
            if ["2160p", "1080p", "720p", "480p", "bluray", "web-dl", "webrip", "hdtv", "x264", "x265", "h264", "h265", "hevc", "remux"].contains(lower) { break }
            words.append(word)
        }
        let query = words.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return query.count >= 2 ? String(query.prefix(120)) : nil
    }
    /// Finishes on the same actor as the caller's cache write and the history clear.
    @MainActor public func download(_ hit: OnlineSubtitleHit) async throws -> Data {
        try await downloadDetails(hit).data
    }

    @MainActor func downloadDetails(_ hit: OnlineSubtitleHit, onExpiry: @MainActor () -> Void = {}) async throws -> OpenSubtitlesDownloadResult {
        let cache = FlayerSubtitleCaches.application
        let generation = cache.downloadGeneration
        guard let id = Int(hit.downloadID), id > 0 else { throw OpenSubtitlesRESTError.invalidResponse }
        let body = try JSONSerialization.data(withJSONObject: ["file_id": id])
        let (data, _, keyOrigin) = try await requestJSON(configuration.endpoint.appendingPathComponent("download"), kind: .download, body: body, onExpiry: onExpiry)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let link = root["link"] as? String, let url = URL(string: link),
              url.scheme == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), downloadHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else {
            throw OpenSubtitlesRESTError.unsafeDownload
        }
        // The signed download link never receives Api-Key or Authorization headers.
        var request = URLRequest(url: url)
        request.setValue(configuration.userAgent, forHTTPHeaderField: "User-Agent")
        let quota = OpenSubtitlesQuota(root, now: now())
        let (payload, status) = try await response(for: request, maximumBytes: SubtitleTranslationService.maximumInputBytes)
        try checkStatus(status, data: payload, origin: keyOrigin)
        guard !payload.isEmpty else { throw OpenSubtitlesRESTError.invalidResponse }
        guard generation == cache.downloadGeneration else { throw CancellationError() }
        return .init(data: payload, remaining: quota.remaining, resetTime: quota.resetTime)
    }
    private static func jsonRequest(_ url: URL, method: String, body: Data?, agent: String,
                                    key: String, bearer: String?) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method; request.httpBody = body
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        request.setValue(key, forHTTPHeaderField: "Api-Key")
        if let bearer { request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
        return request
    }

    private enum APIRequest {
        case search, download
        var method: String { self == .search ? "GET" : "POST" }
    }

    /// Expiry is a per-slot mutation, not a logout request. A vault failure must
    /// not resurrect the rejected bearer for another call in this process.
    private func expire(_ generation: UUID) async throws -> Bool {
        guard let account = configuration.tokenAccount else { return false }
        let slot = signIn
        return try await slot.ordered {
            if slot.didExpire(generation) { return true }
            guard slot.isCurrent(generation) else { return false }
            slot.state.withLock {
                $0.generation = UUID(); $0.serviceHost = nil; $0.localToken = .expired(generation)
                // A replacement login may already be in flight. Only its eventual
                // successful publication can bring the slot out of this state.
            }
            try? self.writeCredential(nil, account: account)
            return true
        }
    }

    private func requestJSON(_ url: URL, kind: APIRequest, body: Data? = nil,
                             onExpiry: @MainActor () -> Void) async throws -> (Data, Bool, MetadataKeyOrigin) {
        // Retry only local preflight if a credential mutation interleaves it.
        let request: URLRequest, issued: UUID, key: ResolvedMetadataKey
        while true {
            try Task.checkCancellation()
            let snapshot = try await signIn.snapshot()
            do {
                let resolved = try await apiKey()
                var bearer: String?
                if let account = configuration.tokenAccount, !account.isEmpty, account != configuration.apiKeyAccount, snapshot.localToken == .available,
                   let value = try await readCredential(account) {
                    guard Self.validCredential(value) else { throw OpenSubtitlesRESTError.unauthorized }
                    bearer = value
                }
                guard signIn.isCurrent(snapshot.generation) else { continue }
                let route = try routed(url, to: bearer == nil ? nil : snapshot.serviceHost)
                request = Self.jsonRequest(route, method: kind.method, body: body, agent: configuration.userAgent,
                                           key: resolved.secret.reveal(), bearer: bearer)
                key = resolved; issued = snapshot.generation
                break
            } catch {
                try Task.checkCancellation()
                guard signIn.isCurrent(snapshot.generation) else { continue }
                throw error
            }
        }

        let (data, status) = try await response(for: request, maximumBytes: 4 * 1024 * 1024,
                                                errorBytes: kind == .download ? 16 * 1024 : 0)
        if status == 401, request.value(forHTTPHeaderField: "Authorization") != nil {
            let expired = try await expire(issued)
            if expired { await onExpiry() }
            guard kind == .search else {
                if expired { throw OpenSubtitlesRESTError.signInExpired }
                throw key.origin == .builtIn ? OpenSubtitlesRESTError.applicationRejected : .unauthorized
            }
            // Search is public. Repeat this same GET once on the standard origin, never /download or a VIP-only route.
            let standard = try routed(url, to: isOfficialEndpoint ? "api.opensubtitles.com" : nil)
            let anonymous = Self.jsonRequest(standard, method: "GET", body: nil, agent: configuration.userAgent,
                                             key: key.secret.reveal(), bearer: nil)
            let (retry, code) = try await response(for: anonymous, maximumBytes: 4 * 1024 * 1024)
            try checkStatus(code, data: retry, kind: .search, origin: key.origin)
            return (retry, expired && signIn.didExpire(issued), key.origin)
        }
        try checkStatus(status, data: data, kind: kind, origin: key.origin)
        return (data, false, key.origin)
    }

    private func checkStatus(_ code: Int, data: Data, kind: APIRequest? = nil, origin: MetadataKeyOrigin? = nil) throws {
        switch code {
        case 200..<300: return
        case 401, 403: throw origin == .builtIn ? OpenSubtitlesRESTError.applicationRejected : .unauthorized
        case 406 where kind == .download:
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  ["remaining", "reset_time", "reset_time_utc"].contains(where: { object[$0] != nil })
            else { throw OpenSubtitlesRESTError.http(code) }
            throw OpenSubtitlesRESTError.quotaExceeded(OpenSubtitlesQuota(object, now: now()).resetTime)
        case 429: throw OpenSubtitlesRESTError.rateLimited
        default: throw OpenSubtitlesRESTError.http(code)
        }
    }

    private func response(for request: URLRequest, maximumBytes: Int, errorBytes: Int = 0) async throws -> (Data, Int) {
        try Task.checkCancellation()
        let data: Data, http: HTTPURLResponse
        do {
            (data, http) = try await SubtitleHTTPBody(maximum: maximumBytes, errorBytes: errorBytes, ignore: [401, 403, 429],
                                                      redirects: .sameOrigin(maximum: 4)).read(request, using: session)
        }
        catch SubtitleHTTPBody.Failure.tooLarge { throw OpenSubtitlesRESTError.tooLarge }
        catch SubtitleHTTPBody.Failure.invalidResponse { throw OpenSubtitlesRESTError.invalidResponse }
        try Task.checkCancellation()
        return (data, http.statusCode)
    }
    private static func validCredential(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 8192 && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}

/// Mirrors the existing provider codes used by the online panel. Never silently
/// turn an invalid nonempty language selection into an unfiltered title search.
private struct SubtitleSearchLanguages {
    private static let chinese: Set<String> = ["zh-cn", "zh-tw"]
    private let requested: Set<String>

    init(_ languages: [String]) throws {
        guard languages.count <= 128 else { throw OpenSubtitlesRESTError.invalidResponse }
        var requested = Set<String>()
        for raw in languages {
            guard let code = Self.code(raw) else { throw OpenSubtitlesRESTError.invalidResponse }
            if code == "zh" { requested.formUnion(Self.chinese) }
            else { requested.insert(code) }
        }
        self.requested = requested
    }

    var parameter: String? { requested.isEmpty ? nil : requested.sorted().joined(separator: ",") }

    func acceptedResult(_ raw: String?) -> String? {
        guard let raw, let code = Self.code(raw) else { return nil }
        // An unspecified script is fine for "any Chinese", never for a single-script query.
        guard requested.isEmpty || requested.contains(code) || (code == "zh" && Self.chinese.isSubset(of: requested)) else { return nil }
        return code
    }

    private static func code(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.utf8.count <= 16,
              raw.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 })
        else { return nil }
        let code = raw.lowercased().replacingOccurrences(of: "_", with: "-")
        switch code {
        case "zh-hans", "zh-hans-cn", "zh-hans-sg", "zh-cn", "zh-sg": return "zh-cn"
        case "zh-hant", "zh-hant-tw", "zh-hant-hk", "zh-hant-mo", "zh-tw", "zh-hk", "zh-mo": return "zh-tw"
        default:
            let parts = code.split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), (2...3).contains(parts[0].count),
                  parts.count == 1 || (2...4).contains(parts[1].count) else { return nil }
            return code
        }
    }
}

private final class OpenSubtitlesRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Preserve API credentials only on a same-origin redirect. Downloads
        // carry none, but still require HTTPS and an official subtitle CDN host.
        guard let old = response.url, let next = request.url, next.scheme == "https",
              next.user == nil, next.password == nil, old.host == next.host,
              old.port == next.port else { completionHandler(nil); return }
        completionHandler(request)
    }
}
