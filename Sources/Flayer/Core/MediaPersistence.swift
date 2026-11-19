import Foundation

/// Persist local media, stable public webpage identities and the stable address of a remote drive file
/// (a source marked with its `driveID`, whose URL has no query, fragment or user info; the decision never
/// asks the live drive registry, so a removed drive's items stay in the saved lists). Derived CDN
/// addresses, headers, cookies and auxiliary audio URLs remain in memory.
public enum MediaPersistence {
    /// Whether the address is the page of one on-demand video of a platform; its position is remembered like a file's.
    public static func isVideoPage(_ url: URL) -> Bool {
        if case .videoPage = LinkClassifier.classify(url) { return true }
        return false
    }

    /// A source for a bare URL (recents, bookmarks, history lookups): a drive file gets its `driveID`
    /// from the registry at that moment.
    public static func source(forURL url: URL, drives: any RemoteDriveResolving = RemoteDriveRegistry.live) -> MediaSource? {
        var input = MediaSource(url: url)
        if !url.isFileURL { input.driveID = drives.driveID(of: url) }
        return source(input)
    }

    public static func source(_ input: MediaSource) -> MediaSource? {
        guard input.kind != .virtual else { return nil }
        var output = input
        if !input.url.isFileURL, input.driveID != nil {
            guard let parts = URLComponents(url: input.url, resolvingAgainstBaseURL: false), parts.query == nil, parts.fragment == nil,
                  parts.user == nil, parts.password == nil else { return nil }
        } else if !input.url.isFileURL {
            // A live room, or a video page of a platform (a Bilibili video, a YouTube watch page, a Douyin video).
            let kind = LinkClassifier.classify(input.url)
            let isVideo = isVideoPage(input.url)
            guard isVideo || LiveSiteRegistry.standard.detect(input.url) != nil,
                  var parts = URLComponents(url: isVideo ? LinkClassifier.helperAddress(for: input.url, kind: kind) ?? input.url : input.url,
                                            resolvingAgainstBaseURL: false) else { return nil }
            parts.user = nil; parts.password = nil; parts.fragment = nil
            let host = parts.host?.lowercased() ?? ""
            let videoID = parts.queryItems?.first { $0.name == "v" }?.value
            if (host == "youtube.com" || host.hasSuffix(".youtube.com")), let videoID,
               videoID.count == 11, videoID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) {
                parts.queryItems = [URLQueryItem(name: "v", value: videoID)]
            } else if isVideo, let platform = kind.platformID {
                // Only what selects the content (a Bilibili part); tracking parameters never persist.
                let keep = LinkTrackingFilter.persistentQuery[platform] ?? []
                let items = (parts.queryItems ?? []).filter { keep.contains($0.name) && !($0.value ?? "").isEmpty }
                parts.queryItems = items.isEmpty ? nil : items
            } else { parts.query = nil }
            guard let url = parts.url else { return nil }
            output.url = url
        }
        output.headers = [:]; output.userAgent = nil; output.referer = nil; output.audioURL = nil
        if output.subtitleURL?.isFileURL == false { output.subtitleURL = nil }
        return output
    }
}
