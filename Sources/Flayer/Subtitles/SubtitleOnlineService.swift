import Foundation

/// Translation backend equivalent to the classic bundled translator extensions
/// (Extension/Subtitle/Translate: LibreTranslate, LM Studio local LLM, etc.).
public enum TranslationProviderKind: String, Codable, CaseIterable, Sendable {
    case libreTranslate
    case lmStudio
}

/// One subtitle file returned by the current OpenSubtitles REST API.
public struct OnlineSubtitleHit: Identifiable, Hashable, Sendable {
    public let id: String
    public let language: String
    public let fileName: String
    public let release: String
    public let rating: Double
    public let downloads: Int
    public let format: String
    public let downloadID: String

    public init(id: String, language: String, fileName: String, release: String,
                rating: Double, downloads: Int, format: String, downloadID: String) {
        self.id = id
        self.language = language
        self.fileName = fileName
        self.release = release
        self.rating = rating
        self.downloads = downloads
        self.format = format
        self.downloadID = downloadID
    }
}

public enum SubtitleOnlineError: LocalizedError {
    case notLocalFile
    case fileTooSmall
    case http(Int, String)
    case service(String)
    case noResults
    case invalidResponse(String)
    case translation(String)

    public var errorDescription: String? {
        switch self {
        case .notLocalFile: return FL("在线搜索字幕需要本地视频文件。")
        case .fileTooSmall: return FL("文件小于 128 KB，无法计算 OpenSubtitles 哈希值。")
        case .http(let code, _): return FL("字幕服务请求失败（HTTP \(code)）。")
        case .service: return FL("字幕服务暂不可用，请稍后重试。")
        case .noResults: return FL("没有找到匹配的字幕。")
        case .invalidResponse: return FL("字幕服务返回了无法识别的数据。")
        case .translation: return FL("字幕翻译服务未能完成请求。")
        }
    }
}

/// OpenSubtitles REST compatibility entry points + legacy local translation clients.
public enum SubtitleOnlineService {
    public static let openSubtitlesEndpoint = "https://api.opensubtitles.com/api/v1"
    public static let defaultUserAgent = "Flayer v\(AppInfo.version)"
    private static let sessions = LegacySubtitleHTTPSessions()
    /// Classic UI preference. A change replaces only the public HTTPS session. Local
    /// or plain-HTTP translation must never send private subtitle text to a proxy.
    public static var proxy: String? {
        get { sessions.proxy }
        set { sessions.proxy = newValue }
    }

    // MARK: - OpenSubtitles hash

    /// OpenSubtitles movie hash: 64-bit sum of the first and last 64 KiB of the
    /// file, added to the file size (little-endian 64-bit words).
    public static func openSubtitlesHash(for url: URL) throws -> (hash: String, bytes: Int64) {
        guard url.isFileURL else { throw SubtitleOnlineError.notLocalFile }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size >= 131_072 else { throw SubtitleOnlineError.fileTooSmall }
        var buffer = Data()
        try handle.seek(toOffset: 0)
        buffer.append(try handle.read(upToCount: 65_536) ?? Data())
        try handle.seek(toOffset: UInt64(size - 65_536))
        buffer.append(try handle.read(upToCount: 65_536) ?? Data())
        var hash: UInt64 = UInt64(size)
        buffer.withUnsafeBytes { raw in
            let words = raw.bindMemory(to: UInt64.self)
            for word in words { hash = hash &+ word }
        }
        return (String(format: "%016llx", hash), size)
    }

    // MARK: - Current OpenSubtitles REST transport

    // Scoped transport injection still exercises the public entry point used by the classic window.
    @TaskLocal static var openSubtitlesClient: (@Sendable (OpenSubtitlesRESTConfiguration) throws -> OpenSubtitlesRESTClient)? = nil

    /// The REST client chooses the release application key or, in a build without it, the user’s saved key.
    public static func searchOpenSubtitles(mediaURL: URL,
                                           userAgent: String = SubtitleOnlineService.defaultUserAgent,
                                           languages: [String] = [],
                                           onExpiry: @MainActor () -> Void = {}) async throws -> [OnlineSubtitleHit] {
        let agent = userAgent == "TemporaryUserAgent" ? defaultUserAgent : userAgent
        let configuration = OpenSubtitlesRESTConfiguration(userAgent: agent)
        let client = try openSubtitlesClient?(configuration) ?? OpenSubtitlesRESTClient(configuration: configuration)
        return try await client.searchDetails(mediaURL: mediaURL, languages: languages, onExpiry: onExpiry).hits
    }

    /// Preserve classic's unrestricted search in other interface languages. A Chinese
    /// interface asks for both scripts; explicit REST callers can request just one.
    static func classicSearchLanguages(interfaceLanguage: String) -> [String] {
        let language = interfaceLanguage.split(whereSeparator: { $0 == "-" || $0 == "_" }).first?.lowercased()
        return language == "zh" ? ["zh"] : []
    }

    @MainActor public static func download(_ hit: OnlineSubtitleHit,
                                userAgent: String = SubtitleOnlineService.defaultUserAgent) async throws -> Data {
        let agent = userAgent == "TemporaryUserAgent" ? defaultUserAgent : userAgent
        let configuration = OpenSubtitlesRESTConfiguration(userAgent: agent)
        let client = try openSubtitlesClient?(configuration) ?? OpenSubtitlesRESTClient(configuration: configuration)
        return try await client.download(hit)
    }

    // MARK: - Translation

    /// Translates subtitle line batches, preserving line count where possible.
    public static func translate(texts: [String],
                                 provider: TranslationProviderKind,
                                 endpoint: String,
                                 model: String = "",
                                 source: String = "auto",
                                 target: String = "zh-Hans") async throws -> [String] {
        let nonEmpty = texts.enumerated().filter { !$0.element.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !nonEmpty.isEmpty else { return texts }
        var translated = texts
        let chunkSize = 20
        var index = 0
        while index < nonEmpty.count {
            let slice = Array(nonEmpty[index..<min(index + chunkSize, nonEmpty.count)])
            let joined = slice.map(\.element).joined(separator: "\n")
            let output: String
            switch provider {
            case .libreTranslate:
                output = try await libreTranslate(joined, endpoint: endpoint, source: source, target: target)
            case .lmStudio:
                output = try await lmStudioTranslate(joined, endpoint: endpoint, model: model, source: source, target: target)
            }
            let lines = output.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            if lines.count == slice.count {
                for (offset, entry) in slice.enumerated() {
                    translated[entry.offset] = lines[offset]
                }
            } else {
                // Fallback: translate cues individually to keep timing.
                for entry in slice {
                    switch provider {
                    case .libreTranslate:
                        translated[entry.offset] = try await libreTranslate(entry.element, endpoint: endpoint, source: source, target: target)
                    case .lmStudio:
                        translated[entry.offset] = try await lmStudioTranslate(entry.element, endpoint: endpoint, model: model, source: source, target: target)
                    }
                }
            }
            index += chunkSize
        }
        return translated
    }

    private static func libreTranslate(_ text: String, endpoint: String, source: String, target: String) async throws -> String {
        guard var components = URLComponents(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "http://localhost:5000" : endpoint) else {
            throw SubtitleOnlineError.translation("invalid endpoint")
        }
        if !components.path.hasSuffix("/translate") { components.path += "/translate" }
        guard let url = components.url else { throw SubtitleOnlineError.translation("invalid endpoint") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["q": text, "source": source, "target": normalizedLanguage(target), "format": "text"]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 30
        let data = try await sessions.read(request)
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let translated = object["translatedText"] as? String {
            return translated
        }
        throw SubtitleOnlineError.translation("invalid service reply")
    }

    private static func lmStudioTranslate(_ text: String, endpoint: String, model: String,
                                          source: String, target: String) async throws -> String {
        guard var components = URLComponents(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "http://localhost:1234" : endpoint) else {
            throw SubtitleOnlineError.translation("invalid endpoint")
        }
        if !components.path.hasSuffix("/v1/chat/completions") { components.path = "/v1/chat/completions" }
        guard let url = components.url else { throw SubtitleOnlineError.translation("invalid endpoint") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let system = "You translate subtitle lines. Translate every line from \(source) to \(target). Output only the translated lines, one per input line, keeping the exact line count."
        let payload: [String: Any] = [
            "model": model.isEmpty ? "local-model" : model,
            "temperature": 0,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": text]
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        request.timeoutInterval = 90
        let data = try await sessions.read(request)
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let choices = object["choices"] as? [[String: Any]],
           let message = choices.first?["message"] as? [String: Any],
           let content = message["content"] as? String {
            return content
        }
        throw SubtitleOnlineError.translation("invalid service reply")
    }

    private static func normalizedLanguage(_ code: String) -> String {
        let lower = code.lowercased()
        if lower.hasPrefix("zh") { return "zh" }
        if lower.hasPrefix("en") { return "en" }
        if lower.hasPrefix("ja") { return "ja" }
        if lower.hasPrefix("ko") { return "ko" }
        return lower
    }
}


/// Request-scoped leases keep an in-flight task alive during a settings change.
/// The retired session finishes and invalidates as soon as the last lease drops.
final class LegacySubtitleHTTPSessions: @unchecked Sendable {
    final class Lease: @unchecked Sendable {
        let session: URLSession
        init(_ configuration: URLSessionConfiguration) { session = URLSession(configuration: configuration) }
        deinit { session.finishTasksAndInvalidate() }
    }

    private let lock = NSLock()
    private var preference: String?
    private var local: Lease?
    private var external: Lease?
    private let makeConfiguration: @Sendable () -> URLSessionConfiguration

    init(makeConfiguration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral }) {
        self.makeConfiguration = makeConfiguration
    }

    var proxy: String? {
        get { lock.withLock { preference } }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let next = trimmed.flatMap { $0.isEmpty ? nil : $0 }
            let old: Lease? = lock.withLock {
                guard next != preference else { return nil }
                preference = next
                let old = external; external = nil; return old
            }
            withExtendedLifetime(old) {} // invalidate off the settings lock
        }
    }

    func lease(for endpoint: URL) throws -> Lease {
        let scheme = endpoint.scheme?.lowercased()
        guard let host = endpoint.host, !host.isEmpty, endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil, scheme == "https" || scheme == "http" else {
            throw SubtitleOnlineError.translation("invalid endpoint")
        }
        // Plaintext local servers are common for LibreTranslate and LM Studio.
        // Never route them through CFNetwork's implicit system proxy. Public servers require TLS.
        let isLocal = LoopbackAudioRelay.isPrivateHost(host)
        guard scheme == "https" || isLocal else { throw SubtitleOnlineError.translation("public endpoint requires HTTPS") }
        return try lock.withLock {
            if let cached = isLocal ? local : external { return cached }
            let config = makeConfiguration()
            config.httpCookieStorage = nil; config.httpShouldSetCookies = false
            config.urlCredentialStorage = nil; config.urlCache = nil
            if isLocal {
                config.connectionProxyDictionary = [:]
            } else if let preference {
                guard let via = Self.parseProxy(preference) else {
                    throw SubtitleOnlineError.translation("invalid proxy setting")
                }
                WebDAVClient.applyProxy(via, to: config)
            }
            let lease = Lease(config)
            if isLocal { local = lease } else { external = lease }
            return lease
        }
    }

    private static func parseProxy(_ value: String) -> URL? {
        guard var c = URLComponents(string: value.contains("://") ? value : "http://" + value),
              let scheme = c.scheme?.lowercased(), ["http", "socks5"].contains(scheme),
              let host = c.host, !host.isEmpty, c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil, c.path.isEmpty || c.path == "/" else { return nil }
        c.scheme = scheme; c.port = c.port ?? (scheme == "socks5" ? 1080 : 8080)
        guard let port = c.port, (1...65535).contains(port) else { return nil }
        return c.url
    }

    func read(_ request: URLRequest) async throws -> Data {
        guard let url = request.url else { throw SubtitleOnlineError.translation("invalid endpoint") }
        let owner = try lease(for: url)
        defer { withExtendedLifetime(owner) {} }
        // A redirect may replay a POST containing user subtitle lines; never follow it.
        let (data, http) = try await SubtitleHTTPBody(maximum: 1 << 20).read(request, using: owner.session)
        guard (200..<300).contains(http.statusCode) else { throw SubtitleOnlineError.http(http.statusCode, "") }
        return data
    }
}
