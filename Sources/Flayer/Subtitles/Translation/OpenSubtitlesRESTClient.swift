import Foundation

public struct OpenSubtitlesRESTConfiguration: Sendable {
    public var endpoint: URL
    public var apiKeyAccount: String
    public var tokenAccount: String?
    public var userAgent: String
    public init(endpoint: URL = URL(string: "https://api.opensubtitles.com/api/v1")!,
                apiKeyAccount: String = "opensubtitles.apiKey", tokenAccount: String? = "opensubtitles.token",
                userAgent: String = "Flayer v0.2.0") {
        self.endpoint = endpoint; self.apiKeyAccount = apiKeyAccount
        self.tokenAccount = tokenAccount; self.userAgent = userAgent
    }
}

public enum OpenSubtitlesRESTError: LocalizedError {
    case missingAPIKey, unauthorized, rateLimited, http(Int), invalidResponse, unsafeDownload, tooLarge
    public var errorDescription: String? {
        switch self {
        case .missingAPIKey: return FL("请先在字幕设置中填写 OpenSubtitles API Key。")
        case .unauthorized: return FL("OpenSubtitles 凭证无效或没有下载权限，请检查 API Key 与登录 Token。")
        case .rateLimited: return FL("OpenSubtitles 请求或下载额度已用完，请稍后重试。")
        case .http(let code): return FL("OpenSubtitles 请求失败（HTTP \(code)）。")
        case .invalidResponse: return FL("OpenSubtitles 返回了无法识别的数据。")
        case .unsafeDownload: return FL("字幕下载地址不符合安全规则，已停止下载。")
        case .tooLarge: return FL("字幕服务响应超过大小限制。")
        }
    }
}

/// Official REST search/download API. Legacy XML-RPC is no longer used by public
/// SubtitleOnlineService entry points. API keys/tokens live only in Keychain.
public final class OpenSubtitlesRESTClient {
    private let configuration: OpenSubtitlesRESTConfiguration
    private let credentials: any TranslationCredentialStoring
    private let session: URLSession
    private let downloadHosts: [String]
    public init(configuration: OpenSubtitlesRESTConfiguration = .init(),
                credentials: any TranslationCredentialStoring = TranslationCredentialStore(service: "org.flayer.subtitles"),
                session: URLSession? = nil, allowedDownloadHosts: [String] = ["opensubtitles.com", "opensubtitles.org", "osdb.link"]) throws {
        let endpoint = configuration.endpoint
        guard endpoint.scheme == "https", endpoint.host != nil, endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil,
              !configuration.userAgent.contains(where: { $0.isNewline || $0 == "\0" }) else {
            throw OpenSubtitlesRESTError.invalidResponse
        }
        self.configuration = configuration; self.credentials = credentials; self.downloadHosts = allowedDownloadHosts
        if let session { self.session = session }
        else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 25; config.timeoutIntervalForResource = 45
            config.httpCookieStorage = nil; config.urlCache = nil
            self.session = URLSession(configuration: config, delegate: OpenSubtitlesRedirectDelegate(), delegateQueue: nil)
        }
    }
    public func saveAPIKey(_ key: String?) throws { try credentials.setToken(key, for: configuration.apiKeyAccount) }
    public func saveLoginToken(_ token: String?) throws {
        guard let account = configuration.tokenAccount else { throw OpenSubtitlesRESTError.unauthorized }
        try credentials.setToken(token, for: account)
    }
    public func search(mediaURL: URL, languages: [String] = []) async throws -> [OnlineSubtitleHit] {
        let hash = try SubtitleOnlineService.openSubtitlesHash(for: mediaURL).hash
        var components = URLComponents(url: configuration.endpoint.appendingPathComponent("subtitles"), resolvingAgainstBaseURL: false)!
        var parameters = [URLQueryItem(name: "moviehash", value: hash)]
        // A file whose fingerprint is unknown still finds subtitles by title; hash matches sort first.
        if let query = Self.titleQuery(for: mediaURL) { parameters.append(.init(name: "query", value: query)) }
        if !languages.isEmpty {
            guard languages.allSatisfy({ $0.range(of: #"^[A-Za-z]{2,3}(?:-[A-Za-z]{2,4})?$"#, options: .regularExpression) != nil }) else {
                throw OpenSubtitlesRESTError.invalidResponse
            }
            parameters.append(.init(name: "languages", value: languages.sorted().joined(separator: ",")))
        }
        components.queryItems = parameters.sorted { $0.name < $1.name }
        let data = try await requestJSON(components.url!, method: "GET")
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["data"] as? [[String: Any]], rows.count <= 10000 else { throw OpenSubtitlesRESTError.invalidResponse }
        var results: [(OnlineSubtitleHit, Bool)] = []
        for row in rows {
            guard let attributes = row["attributes"] as? [String: Any],
                  let files = attributes["files"] as? [[String: Any]] else { continue }
            for file in files {
                guard let id = file["file_id"] as? Int, id > 0,
                      let name = file["file_name"] as? String, name.utf8.count <= 4096 else { continue }
                let hit = OnlineSubtitleHit(id: String(id), language: attributes["language"] as? String ?? "",
                    fileName: (name as NSString).lastPathComponent, release: attributes["release"] as? String ?? "",
                    rating: (attributes["ratings"] as? NSNumber)?.doubleValue ?? 0,
                    downloads: (attributes["download_count"] as? NSNumber)?.intValue ?? 0,
                    format: URL(fileURLWithPath: name).pathExtension.isEmpty ? "srt" : URL(fileURLWithPath: name).pathExtension.lowercased(), downloadID: String(id))
                results.append((hit, attributes["moviehash_match"] as? Bool ?? false))
            }
        }
        return results.sorted {
            if $0.1 != $1.1 { return $0.1 }
            if $0.0.rating != $1.0.rating { return $0.0.rating > $1.0.rating }
            if $0.0.downloads != $1.0.downloads { return $0.0.downloads > $1.0.downloads }
            return $0.0.id < $1.0.id
        }.map(\.0)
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
        let cache = FlayerSubtitleCaches.application
        let generation = cache.downloadGeneration
        guard let id = Int(hit.downloadID), id > 0 else { throw OpenSubtitlesRESTError.invalidResponse }
        let body = try JSONSerialization.data(withJSONObject: ["file_id": id])
        let data = try await requestJSON(configuration.endpoint.appendingPathComponent("download"), method: "POST", body: body)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let link = root["link"] as? String, let url = URL(string: link),
              url.scheme == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), downloadHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else {
            throw OpenSubtitlesRESTError.unsafeDownload
        }
        // The signed download link never receives Api-Key or Authorization headers.
        var request = URLRequest(url: url)
        request.setValue(configuration.userAgent, forHTTPHeaderField: "User-Agent")
        let payload = try await boundedData(for: request, maximumBytes: SubtitleTranslationService.maximumInputBytes)
        guard !payload.isEmpty else { throw OpenSubtitlesRESTError.invalidResponse }
        guard generation == cache.downloadGeneration else { throw CancellationError() }
        return payload
    }
    private func requestJSON(_ url: URL, method: String, body: Data? = nil) async throws -> Data {
        guard let key = try credentials.token(for: configuration.apiKeyAccount), Self.validCredential(key) else { throw OpenSubtitlesRESTError.missingAPIKey }
        var request = URLRequest(url: url)
        request.httpMethod = method; request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(configuration.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(key, forHTTPHeaderField: "Api-Key")
        if let account = configuration.tokenAccount, let token = try credentials.token(for: account) {
            guard Self.validCredential(token) else { throw OpenSubtitlesRESTError.unauthorized }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        return try await boundedData(for: request, maximumBytes: 4 * 1024 * 1024)
    }
    private func boundedData(for request: URLRequest, maximumBytes: Int) async throws -> Data {
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw OpenSubtitlesRESTError.invalidResponse }
        switch http.statusCode {
        case 200..<300: break
        case 401, 403: throw OpenSubtitlesRESTError.unauthorized
        case 406, 429: throw OpenSubtitlesRESTError.rateLimited
        default: throw OpenSubtitlesRESTError.http(http.statusCode)
        }
        guard response.expectedContentLength <= maximumBytes else { throw OpenSubtitlesRESTError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < maximumBytes else { throw OpenSubtitlesRESTError.tooLarge }
            data.append(byte)
        }
        return data
    }
    private static func validCredential(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 8192 && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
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
