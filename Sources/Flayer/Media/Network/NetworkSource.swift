import Foundation

/// Helpers for opening network media the way the classic WinINet/FFmpeg stack did:
/// URL normalization, custom headers, User-Agent/Referer, ASX channel lists and
/// protocol-handler validation (flayer://, playinfo://, acestream://).
public enum NetworkSource {
    public static let supportedSchemes: Set<String> = [
        "http", "https", "ftp", "rtsp", "rtmp", "rtmps", "mms", "mmsh",
        "udp", "rtp", "srt", "file"
    ]

    public static func isNetworkURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return supportedSchemes.contains(scheme) && scheme != "file"
    }

    public static func makeSource(from text: String, settings: NetworkSettings = NetworkSettings()) -> MediaSource? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            let path = (trimmed as NSString).expandingTildeInPath
            return MediaSource(url: URL(fileURLWithPath: path))
        }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              supportedSchemes.contains(scheme) else { return nil }
        var source = MediaSource(url: url, kind: .url)
        source.isLiveStream = isLiveStream(url: url)
        if !settings.userAgent.isEmpty { source.userAgent = settings.userAgent }
        if !settings.referer.isEmpty { source.referer = settings.referer }
        source.headers = headers(from: settings)
        return source
    }

    public static func headers(from settings: NetworkSettings) -> [String: String] {
        var headers: [String: String] = [:]
        if !settings.userAgent.isEmpty { headers["User-Agent"] = settings.userAgent }
        if !settings.referer.isEmpty { headers["Referer"] = settings.referer }
        for line in settings.extraHeaders.components(separatedBy: .newlines) {
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                headers[parts[0].trimmingCharacters(in: .whitespaces)] = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return headers
    }

    public static func isLiveStream(url: URL) -> Bool {
        // HLS/DASH may be on-demand. A manifest extension alone does not prove live status.
        guard let scheme = url.scheme?.lowercased() else { return false }
        return ["rtsp", "rtmp", "rtmps", "mms", "mmsh", "udp", "rtp", "srt"].contains(scheme)
    }

    /// Parses an ASX 3.0 playlist (used by classic default radio/TV lists).
    public static func parseASX(_ data: Data) -> [URL] {
        let text = String(decoding: data, as: UTF8.self)
        var urls: [URL] = []
        let patterns = ["<ref href=\"([^\"]+)\"", "<Ref href='([^']+)'", "<entryref href=\"([^\"]+)\""]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: range) {
                if let r = Range(match.range(at: 1), in: text), let url = URL(string: String(text[r])) {
                    urls.append(url)
                }
            }
        }
        if urls.isEmpty {
            for line in text.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if let url = URL(string: trimmed), url.scheme != nil { urls.append(url) }
            }
        }
        return urls
    }

    public static func protocolHandler(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "flayer", "playinfo", "acestream": return scheme
        default: return nil
        }
    }
}
