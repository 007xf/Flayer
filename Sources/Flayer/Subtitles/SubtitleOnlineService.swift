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
        case .notLocalFile: return "Online subtitle search requires a local video file"
        case .fileTooSmall: return "File is too small for OpenSubtitles hashing (<128 KB)"
        case .http(let code, _): return FL("字幕服务请求失败（HTTP \(code)）。")
        case .service: return FL("字幕服务暂不可用，请稍后重试。")
        case .noResults: return "No subtitles found"
        case .invalidResponse: return FL("字幕服务返回了无法识别的数据。")
        case .translation: return FL("字幕翻译服务未能完成请求。")
        }
    }
}

/// OpenSubtitles REST compatibility entry points + legacy local translation clients.
public enum SubtitleOnlineService {
    public static let openSubtitlesEndpoint = "https://api.opensubtitles.com/api/v1"
    public static let defaultUserAgent = "Flayer v0.2.0"
    /// Optional proxy ("host:port") from Network settings; applied to all HTTP requests.
    nonisolated(unsafe) public static var proxy: String?

    private static func session() -> URLSession {
        guard let proxy = proxy?.trimmingCharacters(in: .whitespacesAndNewlines), !proxy.isEmpty else {
            return .shared
        }
        var host = proxy
        var port = 8080
        if let url = URL(string: proxy.hasPrefix("http") ? proxy : "http://\(proxy)") {
            host = url.host ?? proxy
            port = url.port ?? 8080
        }
        let configuration = URLSessionConfiguration.default
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port,
            "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port
        ]
        return URLSession(configuration: configuration)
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

    /// User-provided keys are stored in org.flayer.subtitles Keychain service.
    public static func searchOpenSubtitles(mediaURL: URL,
                                           userAgent: String = SubtitleOnlineService.defaultUserAgent) async throws -> [OnlineSubtitleHit] {
        let agent = userAgent == "TemporaryUserAgent" ? "Flayer v0.2.0" : userAgent
        return try await OpenSubtitlesRESTClient(configuration: .init(userAgent: agent)).search(mediaURL: mediaURL)
    }

    @MainActor public static func download(_ hit: OnlineSubtitleHit,
                                userAgent: String = SubtitleOnlineService.defaultUserAgent) async throws -> Data {
        let agent = userAgent == "TemporaryUserAgent" ? "Flayer v0.2.0" : userAgent
        return try await OpenSubtitlesRESTClient(configuration: .init(userAgent: agent)).download(hit)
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
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SubtitleOnlineError.translation("HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let translated = object["translatedText"] as? String {
            return translated
        }
        throw SubtitleOnlineError.translation(String(decoding: data, as: UTF8.self).prefix(160).description)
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
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SubtitleOnlineError.translation("HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let choices = object["choices"] as? [[String: Any]],
           let message = choices.first?["message"] as? [String: Any],
           let content = message["content"] as? String {
            return content
        }
        throw SubtitleOnlineError.translation(String(decoding: data, as: UTF8.self).prefix(160).description)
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

