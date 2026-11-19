import Foundation

/// What an address is, decided from the address alone (no network).
public enum LinkKind: Equatable, Sendable {
    /// A live room of the platform (its id).
    case liveRoom(String)
    /// A video page (an on-demand video, a bangumi episode, a short, a clip).
    case videoPage(String)
    /// A redirector of the platform (b23.tv, v.douyin.com): live or video is unknown until it is resolved.
    case shortLink(String)
    /// An address of a media file or stream (.m3u8, .mp4 ...).
    case directMedia
    /// Any other page: a platform's home or channel page, or a site that is not a catalogue platform (nil).
    case webPage(String?)

    public var platformID: String? {
        switch self {
        case .liveRoom(let id), .videoPage(let id), .shortLink(let id): return id
        case .webPage(let id): return id
        case .directMedia: return nil
        }
    }
}

/// Which hosts belong to which catalogue platform. A suffix match on a registered domain, never a substring.
public enum LinkPlatforms {
    /// (platform id, domains). Ordered so that a more specific domain is listed before a shorter one it ends with.
    static let table: [(id: String, domains: [String])] = [
        ("bilibili", ["bilibili.com", "b23.tv", "bili2233.cn"]),
        ("douyin", ["douyin.com", "iesdouyin.com"]),
        ("youtube", ["youtube.com", "youtu.be", "youtube-nocookie.com"]),
        ("twitch", ["twitch.tv"]),
        ("douyu", ["douyu.com"]),
        ("huya", ["huya.com"]),
        ("kuaishou", ["kuaishou.com"]),
        ("kick", ["kick.com"]),
        ("tiktok", ["tiktok.com"]),
        ("niconico", ["nicovideo.jp", "nico.ms"]),
        ("vimeo", ["vimeo.com"]),
        ("dailymotion", ["dailymotion.com", "dai.ly"]),
        ("acfun", ["acfun.cn"]),
        ("weibo", ["weibo.com", "weibo.cn"]),
        ("x", ["x.com", "twitter.com"]),
        ("facebook", ["facebook.com", "fb.watch"]),
        ("soop", ["sooplive.co.kr", "sooplive.com", "afreecatv.com"]),
        ("chzzk", ["chzzk.naver.com"]),
        ("abema", ["abema.tv"]),
        ("showroom", ["showroom-live.com"]),
        ("twitcasting", ["twitcasting.tv"]),
        ("openrec", ["openrec.tv"]),
        ("picarto", ["picarto.tv"]),
        ("vk", ["vk.com", "vkvideo.ru", "vkplay.live"]),
        ("yy", ["yy.com"]),
        ("huajiao", ["huajiao.com"]),
        ("bigo", ["bigo.tv"]),
        ("17live", ["17.live"]),
        ("dlive", ["dlive.tv"]),
        ("nimo", ["nimo.tv"]),
        ("goodgame", ["goodgame.ru"]),
        ("mixcloud", ["mixcloud.com"]),
        ("steam", ["steamcommunity.com"]),
        ("livestream", ["livestream.com"])
    ]

    public static func platformID(forHost host: String) -> String? {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty else { return nil }
        return table.first { entry in entry.domains.contains { LiveURLPolicy.matches(host: host, domain: $0) } }?.id
    }

    public static func isKnownHost(_ host: String) -> Bool { platformID(forHost: host) != nil }

    /// Whether `host` is one of the platform's own domains (the only hosts a short link may redirect to).
    public static func owns(platformID: String, host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return table.first { $0.id == platformID }?.domains.contains { LiveURLPolicy.matches(host: host, domain: $0) } ?? false
    }
}

/// Removes tracking parameters from an address of a known platform, keeping the ones that select content.
public enum LinkTrackingFilter {
    static let removed: Set<String> = [
        "vd_source", "spm_id_from", "from_spmid", "from_source", "share_source", "share_medium", "share_plat",
        "share_session_id", "share_tag", "share_from", "share_times", "unique_k", "bbid", "ts", "timestamp",
        "buvid", "mid", "up_id", "plat_id", "is_story_h5", "launch_id", "session_id", "msource", "si", "feature", "pp"
    ]
    static let kept: [String: Set<String>] = [
        "bilibili": ["p", "t", "start_progress", "bvid", "aid", "cid", "season_id", "ep_id"],
        "youtube": ["v", "list", "index", "t", "start"]
    ]

    /// The parameters that select which video a saved address plays, by platform (a Bilibili part).
    static let persistentQuery: [String: Set<String>] = ["bilibili": ["p", "bvid"]]

    /// `query` is the percent-encoded query; kept parameters keep their exact text and order.
    static func filtered(query: String?, host: String) -> String? {
        guard let query, !query.isEmpty else { return query }
        let keep = LinkPlatforms.platformID(forHost: host).flatMap { kept[$0] } ?? []
        let remaining = query.split(separator: "&", omittingEmptySubsequences: true).filter { pair in
            let name = String(pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)[0]).lowercased()
            if keep.contains(name) { return true }
            return !(removed.contains(name) || name.hasPrefix("utm_"))
        }
        return remaining.isEmpty ? nil : remaining.joined(separator: "&")
    }
}

public enum LinkClassifier {
    static let mediaExtensions: Set<String> = [
        "m3u8", "mpd", "mp4", "m4v", "mov", "mkv", "webm", "flv", "ts", "m2ts", "mp3", "aac", "m4a", "ogg", "wav", "flac",
        "opus", "avi", "mpg", "mpeg"
    ]

    public static func classify(_ url: URL) -> LinkKind {
        if mediaExtensions.contains(url.pathExtension.lowercased()) { return .directMedia }
        let host = (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard let id = LinkPlatforms.platformID(forHost: host) else { return .webPage(nil) }
        let parts = url.pathComponents.filter { $0 != "/" }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func queryValue(_ name: String) -> String? { query.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        func first(_ index: Int = 0) -> String { index < parts.count ? parts[index] : "" }
        func isID(_ text: String, prefix: String) -> Bool {
            text.lowercased().hasPrefix(prefix) && text.count > prefix.count
                && text.dropFirst(prefix.count).unicodeScalars.allSatisfy { LinkExtractor.isASCIILetter($0) || LinkExtractor.isASCIIDigit($0) || $0 == "_" || $0 == "-" }
        }
        func digits(_ text: String) -> Bool { !text.isEmpty && text.unicodeScalars.allSatisfy(LinkExtractor.isASCIIDigit) }
        func live() -> LinkKind {
            LivePlatformMatcher.catalog.first { $0.id == id }.flatMap { LivePlatformMatcher.match(url, platform: $0) } != nil ? .liveRoom(id) : .webPage(id)
        }
        switch id {
        case "bilibili":
            if LiveURLPolicy.matches(host: host, domain: "b23.tv") || LiveURLPolicy.matches(host: host, domain: "bili2233.cn") {
                return parts.isEmpty ? .webPage(id) : .shortLink(id)
            }
            if host == "live.bilibili.com" {
                let room = ["h5", "blanc"].contains(first()) ? first(1) : first()
                return digits(room) ? .liveRoom(id) : .webPage(id)
            }
            guard host == "www.bilibili.com" || host == "m.bilibili.com" || host == "bilibili.com" else { return .webPage(id) }
            let route = first() == "s" ? Array(parts.dropFirst()) : parts
            if route.count >= 2, route[0] == "video", isID(route[1], prefix: "bv") || isID(route[1], prefix: "av") { return .videoPage(id) }
            if route.count >= 3, route[0] == "bangumi", route[1] == "play", isID(route[2], prefix: "ep") || isID(route[2], prefix: "ss") { return .videoPage(id) }
            if route.count >= 3, route[0] == "cheese", route[1] == "play", isID(route[2], prefix: "ep") || isID(route[2], prefix: "ss") { return .videoPage(id) }
            if route.count >= 2, route[0] == "list" { return .videoPage(id) }
            if route.count >= 3, route[0] == "medialist", route[1] == "play" { return .videoPage(id) }
            return .webPage(id)
        case "douyin":
            if host == "v.douyin.com" { return parts.isEmpty ? .webPage(id) : .shortLink(id) }
            if host == "live.douyin.com" { return parts.isEmpty ? .webPage(id) : .liveRoom(id) }
            if parts.count >= 3, parts[0] == "root", parts[1] == "live" { return .liveRoom(id) }
            if parts.count >= 2, parts[0] == "video", digits(parts[1]) { return .videoPage(id) }
            if parts.count >= 3, parts[0] == "share", parts[1] == "video", digits(parts[2]) { return .videoPage(id) }
            if let modal = queryValue("modal_id"), digits(modal) { return .videoPage(id) }
            return .webPage(id)
        case "youtube":
            if host == "youtu.be" { return parts.isEmpty ? .webPage(id) : .videoPage(id) }
            if first() == "watch" { return queryValue("v") != nil ? .videoPage(id) : .webPage(id) }
            if ["shorts", "embed", "v"].contains(first()), parts.count >= 2 { return .videoPage(id) }
            if first() == "live", parts.count >= 2 { return .liveRoom(id) }
            if parts.last == "live", first().hasPrefix("@") || first() == "channel" { return .liveRoom(id) }
            return .webPage(id)
        case "twitch":
            if host == "clips.twitch.tv" { return parts.isEmpty ? .webPage(id) : .videoPage(id) }
            if first() == "videos", digits(first(1)) { return .videoPage(id) }
            if parts.count >= 3, parts[1] == "clip" { return .videoPage(id) }
            return live()
        case "kick":
            if first() == "video", parts.count >= 2 { return .videoPage(id) }
            return live()
        case "niconico":
            if host == "nico.ms" { return parts.isEmpty ? .webPage(id) : .videoPage(id) }
            if host == "live.nicovideo.jp" { return live() }
            if first() == "watch", parts.count >= 2 { return .videoPage(id) }
            return .webPage(id)
        case "vimeo":
            if digits(first()) { return .videoPage(id) }
            return first() == "event" ? live() : .webPage(id)
        case "dailymotion":
            if host == "dai.ly" { return parts.isEmpty ? .webPage(id) : .videoPage(id) }
            return first() == "video" && parts.count >= 2 ? .videoPage(id) : .webPage(id)
        case "tiktok":
            if host == "vm.tiktok.com" || host == "vt.tiktok.com" || first() == "t" { return parts.isEmpty ? .webPage(id) : .shortLink(id) }
            if first().hasPrefix("@"), parts.count >= 3, parts[1] == "video" { return .videoPage(id) }
            return live()
        case "huya":
            if first() == "video", parts.count >= 3, parts[1] == "play" { return .videoPage(id) }
            return live()
        case "douyu":
            if host == "v.douyu.com", first() == "show", parts.count >= 2 { return .videoPage(id) }
            return live()
        case "kuaishou":
            if host == "v.kuaishou.com" { return parts.isEmpty ? .webPage(id) : .shortLink(id) }
            if first() == "short-video", parts.count >= 2 { return .videoPage(id) }
            return live()
        case "acfun":
            if first() == "v", parts.count >= 2 { return .videoPage(id) }
            return live()
        case "weibo":
            if (first() == "tv" && parts.count >= 3) || (host == "video.weibo.com" && first() == "show") { return .videoPage(id) }
            return live()
        case "x":
            if first() == "i", parts.count >= 3, ["broadcasts", "spaces"].contains(parts[1]) { return .liveRoom(id) }
            if parts.count >= 3, parts[1] == "status" { return .videoPage(id) }
            return .webPage(id)
        case "facebook":
            if host == "fb.watch" { return parts.isEmpty ? .webPage(id) : .shortLink(id) }
            if first() == "watch", queryValue("v") != nil { return .videoPage(id) }
            if parts.contains("videos") || first() == "reel" { return .videoPage(id) }
            return live()
        case "soop":
            if host.hasPrefix("vod."), first() == "player", parts.count >= 2 { return .videoPage(id) }
            return live()
        case "chzzk":
            if first() == "video", parts.count >= 2 { return .videoPage(id) }
            return live()
        default:
            return live()
        }
    }

    /// The address the bundled helper's extractors recognise for the same video, when the shared form differs
    /// (a mobile page, a share page, a modal link). nil when the address is already in a form the helper takes
    /// or there is no known equivalent. Only forms whose video id is carried unchanged are rewritten.
    public static func helperAddress(for url: URL, kind: LinkKind) -> URL? {
        guard case .videoPage(let id) = kind, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let host = (url.host ?? "").lowercased()
        let parts = url.pathComponents.filter { $0 != "/" }
        let query = components.queryItems ?? []
        switch id {
        case "bilibili":
            guard host != "www.bilibili.com" || parts.first == "s" else { return nil }
            let route = parts.first == "s" ? Array(parts.dropFirst()) : parts
            components.host = "www.bilibili.com"
            components.scheme = "https"
            components.percentEncodedPath = "/" + route.joined(separator: "/")
            return components.url == url ? nil : components.url
        case "douyin":
            var video: String?
            if parts.count >= 3, parts[0] == "share", parts[1] == "video" { video = parts[2] }
            else if let modal = query.first(where: { $0.name == "modal_id" })?.value { video = modal }
            guard let video, !video.isEmpty, video.unicodeScalars.allSatisfy(LinkExtractor.isASCIIDigit) else { return nil }
            return URL(string: "https://www.douyin.com/video/" + video)
        default: return nil
        }
    }
}
