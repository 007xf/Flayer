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
        guard input.kind != .virtual, !OfflinePlaybackSelection.isManagedBackingPath(input.url),
              CloudDriveAddress.matchesDeclaredAccount(of: input) else { return nil }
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
            guard isSafePath(parts.path.split(separator: "/"), platform: kind.platformID) else { return nil }
            parts.user = nil; parts.password = nil; parts.fragment = nil
            let host = parts.host?.lowercased() ?? ""
            let videoID = parts.queryItems?.first { $0.name == "v" }?.value
            if (host == "youtube.com" || host.hasSuffix(".youtube.com")), let videoID,
               videoID.count == 11, videoID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) {
                parts.queryItems = [URLQueryItem(name: "v", value: videoID)]
            } else if isVideo, let platform = kind.platformID {
                // Only what selects the content (a Bilibili part); tracking parameters never persist.
                let keep = LinkTrackingFilter.persistentQuery[platform] ?? []
                let items = (parts.queryItems ?? []).filter {
                    keep.contains($0.name) && validSelector($0.value ?? "", name: $0.name, platform: platform)
                }
                parts.queryItems = items.isEmpty ? nil : items
            } else { parts.query = nil }
            guard let url = parts.url else { return nil }
            output.url = url
            // A title is kept for the playlist, favourites and history; only one that could carry a
            // secret or an address is dropped.
            if !isSafeTitle(output.title) { output.title = "" }
        }
        output.headers = [:]; output.userAgent = nil; output.referer = nil; output.audioURL = nil
        if output.subtitleURL?.isFileURL == false { output.subtitleURL = nil }
        return output
    }

    private static func isSafeTitle(_ title: String) -> Bool {
        guard title.utf8.count <= 2_048, !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        let lower = title.lowercased()
        return !["://", "bearer ", "basic ", "cookie:", "authorization:", "token=", "password=", "signature=", "x-amz-", "x-goog-"]
            .contains(where: lower.contains)
    }

    /// Whether the address carries credential evidence in its user info, a known signing or token
    /// query parameter (or `x-amz-` / `x-goog-` parameter), or its fragment.
    static func hasCredentialEvidence(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        if parts.user != nil || parts.password != nil { return true }
        if (parts.queryItems ?? []).contains(where: {
            let name = $0.name.lowercased()
            return signatureNames.contains(name) || name.hasPrefix("x-amz-") || name.hasPrefix("x-goog-")
        }) { return true }
        if let fragment = parts.fragment?.lowercased(),
           ["token=", "signature=", "password=", "access_token", "sig="].contains(where: fragment.contains) { return true }
        return false
    }

    /// Whether a request header carries a credential.
    static func isCredentialHeader(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["authorization", "cookie", "token", "secret", "api-key", "apikey", "auth"].contains { lower.contains($0) }
    }

    /// Identity for playback history. The original source is the user input or the drive's stable
    /// source, before any redirects, resolution or injection of request headers.
    static func resumeSource(_ input: MediaSource, webVideoURL: URL? = nil) -> MediaSource? {
        guard !input.isLiveStream, input.kind == .file || input.kind == .url else { return nil }
        if input.isLocalFile || input.driveID != nil { return source(input) }
        guard !input.url.isFileURL else { return nil }
        let url: URL?
        if let webVideoURL {
            url = canonicalWebVideoURL(webVideoURL)
        } else {
            switch LinkClassifier.classify(input.url) {
            case .videoPage: url = canonicalWebVideoURL(input.url)
            case .directMedia: url = cleanNetworkURL(input.url)
            default: url = nil
            }
        }
        guard let url else { return nil }
        // A resolver's media titles and the original source's hints can contain raw addresses.
        // A network history row only needs the clean URL and a label derived from it.
        return MediaSource(url: url, kind: .url)
    }

    /// A generic page reaches this function after the resolver identifies an on-demand video.
    static func canonicalWebVideoURL(_ url: URL) -> URL? {
        switch LinkClassifier.classify(url) {
        case .videoPage(let platform):
            let canonical = LinkClassifier.helperAddress(for: url, kind: .videoPage(platform)) ?? url
            guard let cleaned = cleanNetworkURL(canonical, platform: platform) else { return nil }
            return platform == "youtube" ? canonicalYouTubeVideo(cleaned) : cleaned
        case .webPage:
            guard LiveSiteRegistry.standard.detect(url) == nil else { return nil }
            return cleanNetworkURL(url)
        case .liveRoom, .shortLink, .directMedia:
            return nil
        }
    }

    private static func canonicalYouTubeVideo(_ url: URL) -> URL? {
        let path = url.path.split(separator: "/").map(String.init)
        let candidate: String?
        if url.host == "youtu.be", path.count == 1 {
            candidate = path.first
        } else if path == ["watch"] {
            candidate = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value
        } else if path.count == 2, ["shorts", "embed", "v"].contains(path[0]) {
            candidate = path[1]
        } else { candidate = nil }
        guard let candidate, validSelector(candidate, name: "v", platform: "youtube") else { return nil }
        return URL(string: "https://www.youtube.com/watch?v=" + candidate)
    }

    private static let trackingNames: Set<String> = [
        "fbclid", "gclid", "dclid", "gbraid", "wbraid", "msclkid", "igshid", "mc_cid", "mc_eid", "ref_src"
    ]
    private static let signatureNames: Set<String> = [
        "token", "access_token", "auth_token", "auth", "authorization", "api_key", "apikey", "password", "cookie",
        "sig", "sign", "signature", "expires", "expiry", "exp", "policy", "key-pair-id", "awsaccesskeyid",
        "hdnts", "hdnea", "__gda__", "x-emby-token", "x-mediabrowser-token", "playsessionid"
    ]
    private static let sasNames: Set<String> = ["sv", "sr", "sp", "se", "st", "spr", "si", "sip", "srt", "ss", "sig"]
    private static let genericVideoSelectors: Set<String> = ["v", "id", "video", "video_id", "episode", "episode_id"]
    private static let genericEndpointNames: Set<String> = [
        "stream", "video", "file", "media", "download", "master", "playlist", "index", "manifest", "playback", "live", "videoplayback", "watch"
    ]

    private static func cleanNetworkURL(_ url: URL, platform: String? = nil) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        let path = parts.path.split(separator: "/")
        let hadUserInfo = parts.user != nil || parts.password != nil
        guard isSafePath(path, platform: platform),
              platform != nil || !ResolutionLease.hasCredentialPath(url) else { return nil }
        if platform == nil, parts.fragment?.hasPrefix("/") == true { return nil }
        parts.scheme = scheme
        parts.host = host
        if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) { parts.port = nil }
        parts.user = nil
        parts.password = nil
        parts.fragment = nil

        let query = parts.queryItems ?? []
        let names = Set(query.map { $0.name.lowercased() })
        let isSAS = names.contains("sig") && (names.contains("sv") || names.contains("sr"))
        var selectors: [URLQueryItem] = []
        var removedCredential = hadUserInfo
        for item in query {
            let name = item.name.lowercased()
            if signatureNames.contains(name) || name.hasPrefix("x-amz-") || name.hasPrefix("x-goog-") || isSAS && sasNames.contains(name) {
                removedCredential = true
                continue
            }
            if name.hasPrefix("utm_") || trackingNames.contains(name) { continue }
            if let platform {
                let isID = (platform == "youtube" || platform == "facebook") && name == "v" && path.first == "watch"
                let isBilibiliSelector = platform == "bilibili" && (name == "p" || name == "bvid")
                guard isID || isBilibiliSelector else { continue }
                guard let value = item.value, validSelector(value, name: name, platform: platform), item.name == name else { return nil }
            } else {
                guard genericVideoSelectors.contains(name), let value = item.value,
                      validSelector(value, name: name, platform: nil) else { return nil }
            }
            guard !selectors.contains(where: { $0.name == item.name }) else { return nil }
            selectors.append(item)
        }
        if platform == "youtube" || platform == "facebook", path.first == "watch", selectors.isEmpty { return nil }
        if platform == nil, selectors.isEmpty {
            guard let stem = path.last.map({ (String($0) as NSString).deletingPathExtension.lowercased() }), !stem.isEmpty,
                  !removedCredential || path.count > 1 || !genericEndpointNames.contains(stem) else { return nil }
        }
        parts.queryItems = selectors.isEmpty ? nil : selectors.sorted { $0.name < $1.name }
        return parts.url
    }

    private static func isSafePath(_ path: [Substring], platform: String?) -> Bool {
        // An unlisted Vimeo video can carry its access hash as the segment after its numeric ID.
        if platform == "vimeo", path.count > 1, path.first?.allSatisfy(\.isNumber) == true { return false }
        // A credential embedded in a path cannot safely be removed without guessing the route.
        return !path.contains { component in
            let name = component.lowercased()
            return signatureNames.contains(name) || (name.hasPrefix("eyj") && component.filter { $0 == "." }.count == 2)
                || name.contains("token=") || name.contains("signature=") || name.contains("password=")
        }
    }

    private static func validSelector(_ value: String, name: String, platform: String?) -> Bool {
        let safeID = !value.isEmpty && value.unicodeScalars.allSatisfy {
            LinkExtractor.isASCIILetter($0) || LinkExtractor.isASCIIDigit($0) || $0 == "_" || $0 == "-"
        }
        if platform == "youtube" { return value.count == 11 && safeID }
        if name == "bvid" { return value.count == 12 && value.hasPrefix("BV") && safeID }
        return !value.isEmpty && value.count <= 24 && value.unicodeScalars.allSatisfy(LinkExtractor.isASCIIDigit)
    }
}
