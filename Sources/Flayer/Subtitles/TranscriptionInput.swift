import CryptoKit
import Foundation

/// The panel-facing item. Playable URLs and request headers are obtained only when extraction starts.
struct TranscriptionInput: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case localFile, driveFile, directURL, webVideo, mediaServer }

    let kind: Kind
    let displayName: String
    let playbackGeneration: UInt64

    static func kind(of source: MediaSource, webVideo: Bool) throws -> Kind {
        let scheme = source.url.scheme?.lowercased() ?? ""
        if isLive(source, webVideo: webVideo) { throw AudioExtractionError.live }
        if source.isLocalFile, !source.isImage { return .localFile }
        guard ["http", "https"].contains(scheme) else {
            throw TranscriptionInputError.unsupported
        }
        if webVideo { return .webVideo }
        if source.driveID != nil { return .driveFile }
        if source.kind == .virtual { return .mediaServer }
        return .directURL
    }

    static func isLive(_ source: MediaSource, webVideo: Bool) -> Bool {
        let scheme = source.url.scheme?.lowercased() ?? ""
        if source.isLiveStream || ["rtsp", "rtsps", "rtmp", "rtmps", "udp", "srt"].contains(scheme) { return true }
        if case .liveRoom = LinkClassifier.classify(source.url), !webVideo { return true }
        return false
    }
}

enum TranscriptionInputError: LocalizedError, Equatable {
    case noMedia, loading, failed, unsupported
    var errorDescription: String? {
        switch self {
        case .noMedia: return FL("请先播放一个媒体文件或视频。")
        case .loading: return FL("正在载入，载入后可用")
        case .failed: return FL("媒体未能载入，无法使用")
        case .unsupported: return FL("此媒体来源不支持语音转写。")
        }
    }
}

/// Only a digest crosses the cache boundary. Remote URLs are sanitized before hashing.
struct TranscriptIdentity: Hashable, Codable, Sendable {
    let digest: String

    static func local(_ url: URL) -> Self? {
        // Read from the file system each time: a URL value caches its resource values, so a file that changed
        // after the URL was created would keep its old identity and reuse a transcript of the old content.
        let file = url.resolvingSymlinksInPath()
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return make("local", url.standardizedFileURL.path, String(size), stamp(modified))
    }

    static func drive(_ url: URL, version: RemoteDriveVersion) -> Self? {
        guard let address = stripped(url),
              version.size != nil || version.etag != nil || version.modified != nil else { return nil }
        return make("drive", address, version.size.map(String.init) ?? "", version.etag ?? "", version.modified.map(stamp) ?? "")
    }

    static func direct(_ url: URL, size: Int64, mediaServer: Bool = false) -> Self? {
        guard size > 0, let address = stripped(url) else { return nil }
        return make(mediaServer ? "server" : "direct", address, String(size))
    }

    static func web(_ page: URL) -> Self? {
        let canonical = MediaPersistence.source(MediaSource(url: page, kind: .url))?.url ?? page
        guard var parts = URLComponents(url: canonical, resolvingAgainstBaseURL: false) else { return nil }
        let platform = LinkClassifier.classify(page).platformID
        if platform == "youtube" {
            let path = page.pathComponents.filter { $0 != "/" }
            let id: String?
            if page.host?.lowercased() == "youtu.be" { id = path.first }
            else if let route = path.first, ["shorts", "embed", "v"].contains(route) { id = path.dropFirst().first }
            else { id = parts.queryItems?.first { $0.name == "v" }?.value }
            if let id, validYouTubeID(id) { return make("web", "https://www.youtube.com/watch?v=" + id) }
            // Without a video id a YouTube page (a playlist, a channel) does not name one video.
            return nil
        }
        let query = parts.percentEncodedQuery
        parts.percentEncodedQuery = nil
        parts.user = nil; parts.password = nil; parts.fragment = nil
        var items: [String]
        if platform == "bilibili" {
            // Explicit rule: the part number and the BV id select the video, nothing else does.
            items = (query ?? "").split(separator: "&").compactMap { pair -> String? in
                let halves = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard halves.count == 2 else { return nil }
                let name = String(halves[0]), value = String(halves[1])
                switch name {
                case "p": return value.utf8.allSatisfy { (48...57).contains($0) } && !value.isEmpty ? "\(name)=\(value)" : nil
                case "bvid": return value.hasPrefix("BV") && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? "\(name)=\(value)" : nil
                default: return nil
                }
            }
        } else {
            // No canonical rule for this site: a query item may be what selects the video (?modal_id=, ?id=), so every
            // item except known tracking parameters stays. Empty values select nothing and are dropped.
            let remaining = LinkTrackingFilter.filtered(query: query, host: page.host ?? "") ?? ""
            items = remaining.split(separator: "&").compactMap { pair -> String? in
                let halves = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard halves.count == 2, !halves[1].isEmpty else { return nil }
                return String(pair)
            }
        }
        items.sort()
        if !items.isEmpty { parts.percentEncodedQuery = items.joined(separator: "&") }
        guard let url = parts.url else { return nil }
        return make("web", url.absoluteString)
    }

    static func stripped(_ url: URL) -> String? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.user = nil; parts.password = nil; parts.query = nil; parts.fragment = nil
        return parts.url?.absoluteString
    }

    private static func validYouTubeID(_ value: String) -> Bool {
        value.count == 11 && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    private static func stamp(_ date: Date) -> String { String(date.timeIntervalSinceReferenceDate) }

    private static func make(_ parts: String...) -> Self {
        .init(digest: transcriptDigest(parts: parts))
    }
}

func transcriptDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func transcriptDigest(parts: [String]) -> String {
    let framed = parts.map { "\($0.utf8.count):\($0)" }.joined()
    return transcriptDigest(Data(framed.utf8))
}
