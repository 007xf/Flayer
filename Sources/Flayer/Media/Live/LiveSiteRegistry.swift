import Foundation

public struct LiveSiteRegistry: FlayerLiveDetecting, Sendable {
    public let adapters: [any LiveSiteAdapter]
    public init(adapters: [any LiveSiteAdapter]) { self.adapters = adapters }
    public static var standard: LiveSiteRegistry {
        .init(adapters: [BilibiliLiveAdapter(), DouyuLiveAdapter(), HuyaLiveAdapter(), DouyinLiveAdapter()]
            + LivePlatformMatcher.catalog.filter { !["bilibili", "douyu", "huya", "douyin"].contains($0.id) }.map { HelperLiveAdapter(platform: $0) })
    }
    public var supportedPlatforms: [FlayerLivePlatformInfo] { adapters.map(\.platform) }
    public func detect(_ url: URL) -> FlayerLivePlatformMatch? {
        guard let validated = try? LiveURLPolicy.validatedURL(url.absoluteString) else { return nil }
        return adapters.lazy.compactMap { $0.match(validated) }.first
    }
    public func adapter(for url: URL) -> (any LiveSiteAdapter)? { adapters.first { $0.match(url) != nil } }
}

public enum LivePlatformMatcher {
    public static func isLiveOnlyPage(_ url: URL, platformID: String) -> Bool {
        guard let platform = catalog.first(where: { $0.id == platformID }), match(url, platform: platform) != nil else { return false }
        let parts = url.pathComponents.filter { $0 != "/" }
        switch platformID {
        case "bilibili", "douyu", "huya", "douyin", "kuaishou", "cc", "acfun", "yy", "soop", "chzzk", "niconico", "abema", "dlive", "goodgame", "nimo", "picarto", "mixcloud", "steam", "vk": return true
        case "twitch", "kick", "twitcasting": return parts.count == 1
        case "showroom": return parts.count == 1 || parts.first == "r"
        case "youtube": return parts.last == "live" && (parts.first?.hasPrefix("@") == true || parts.first == "channel")
        default: return false
        }
    }
    /// Cookie domains each platform's own Flayer browser store may contribute.
    public static let cookieDomains: [String: [String]] = [
        "bilibili": ["bilibili.com", "b23.tv"], "douyu": ["douyu.com"], "huya": ["huya.com"],
        "douyin": ["douyin.com", "amemv.com"], "kuaishou": ["kuaishou.com", "gifshow.com"],
        "twitch": ["twitch.tv"], "youtube": ["youtube.com", "google.com"], "cc": ["cc.163.com", "163.com"],
        "acfun": ["acfun.cn", "acfun.com"], "yy": ["yy.com"], "kick": ["kick.com"],
        "soop": ["sooplive.co.kr", "sooplive.com", "afreecatv.com"], "chzzk": ["naver.com"],
        "twitcasting": ["twitcasting.tv"], "tiktok": ["tiktok.com"], "huajiao": ["huajiao.com"],
        "weibo": ["weibo.com", "weibo.cn"], "niconico": ["nicovideo.jp", "niconico.com"]
    ]
    /// The platform whose browser login applies to a page on any of its cookie
    /// domains (a www.bilibili.com video, a youtu.be link); nil for other sites.
    public static func cookiePlatformID(for url: URL) -> String? {
        guard let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")), !host.isEmpty else { return nil }
        if host == "youtu.be" { return "youtube" }
        return cookieDomains.keys.sorted().first { id in
            cookieDomains[id, default: []].contains { LiveURLPolicy.matches(host: host, domain: $0) }
        }
    }
    public static let catalog: [FlayerLivePlatformInfo] = [
        .init(id: "bilibili", displayName: FL("哔哩哔哩直播"), brandColorHex: 0x00A1D6),
        .init(id: "douyu", displayName: FL("斗鱼"), brandColorHex: 0xFF5D00),
        .init(id: "huya", displayName: FL("虎牙"), brandColorHex: 0xFFAE00),
        .init(id: "douyin", displayName: FL("抖音直播"), brandColorHex: 0xFE2C55),
        .init(id: "kuaishou", displayName: FL("快手直播"), brandColorHex: 0xFF4906),
        .init(id: "twitch", displayName: "Twitch", brandColorHex: 0x9146FF),
        .init(id: "youtube", displayName: "YouTube Live", brandColorHex: 0xFF0000),
        .init(id: "acfun", displayName: FL("AcFun 直播"), brandColorHex: 0xFD4C5D),
        .init(id: "yy", displayName: FL("YY 直播"), brandColorHex: 0xFFCE00),
        .init(id: "kick", displayName: "Kick", brandColorHex: 0x53FC18),
        .init(id: "soop", displayName: "SOOP", brandColorHex: 0x0064FF),
        .init(id: "chzzk", displayName: "CHZZK", brandColorHex: 0x00FFA3),
        .init(id: "twitcasting", displayName: "TwitCasting", brandColorHex: 0x00A4DE),
        .init(id: "tiktok", displayName: "TikTok Live", brandColorHex: 0xEE1D52),
        .init(id: "huajiao", displayName: FL("花椒直播"), brandColorHex: 0xFF244F),
        .init(id: "weibo", displayName: FL("微博直播"), brandColorHex: 0xE6162D),
        .init(id: "niconico", displayName: "Niconico Live", brandColorHex: 0x252525),
        .init(id: "x", displayName: "X / Twitter", brandColorHex: 0x151515),
        .init(id: "showroom", displayName: "SHOWROOM", brandColorHex: 0xF34B86),
        .init(id: "openrec", displayName: FL("OPENREC / mellow-fan（兼容）"), brandColorHex: 0xF33335),
        .init(id: "abema", displayName: "ABEMA", brandColorHex: 0x00A95F),
        .init(id: "bigo", displayName: "BIGO LIVE", brandColorHex: 0x10C1C4),
        .init(id: "17live", displayName: "17LIVE", brandColorHex: 0xFF344A),
        .init(id: "facebook", displayName: "Facebook Live", brandColorHex: 0x1877F2),
        .init(id: "vimeo", displayName: "Vimeo Live", brandColorHex: 0x1AB7EA),
        .init(id: "dailymotion", displayName: "Dailymotion", brandColorHex: 0x0066DC),
        .init(id: "dlive", displayName: "DLive", brandColorHex: 0xFFD300),
        .init(id: "vk", displayName: "VK Live", brandColorHex: 0x0077FF),
        .init(id: "goodgame", displayName: "GoodGame", brandColorHex: 0x385280),
        .init(id: "nimo", displayName: "Nimo TV", brandColorHex: 0x6537FF),
        .init(id: "picarto", displayName: "Picarto", brandColorHex: 0x2EBD59),
        .init(id: "mixcloud", displayName: "Mixcloud Live", brandColorHex: 0x5000FF),
        .init(id: "steam", displayName: "Steam Broadcast", brandColorHex: 0x1B2838),
        .init(id: "livestream", displayName: "Livestream", brandColorHex: 0xCF202E)
    ]
    public static func info(_ id: String) -> FlayerLivePlatformInfo { catalog.first { $0.id == id }! }
    public static func match(_ url: URL, platform: FlayerLivePlatformInfo) -> FlayerLivePlatformMatch? {
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""), let host = url.host?.lowercased() else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        let first = parts.first ?? ""
        func domain(_ name: String) -> Bool { LiveURLPolicy.matches(host: host, domain: name) }
        func result(_ id: String?) -> FlayerLivePlatformMatch { .init(platform: platform, roomID: id, normalizedURL: url) }
        switch platform.id {
        case "bilibili":
            if host == "b23.tv" { return first.isEmpty ? nil : result(nil) }
            guard host == "live.bilibili.com" else { return nil }
            let id = ["h5", "blanc"].contains(first) ? parts.dropFirst().first : parts.first
            return id?.allSatisfy(\.isNumber) == true ? result(id) : nil
        case "douyu":
            guard domain("douyu.com") else { return nil }
            if let queryID = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "rid" })?.value,
               !queryID.isEmpty, queryID.allSatisfy(\.isNumber) { return result(queryID) }
            let id = first == "topic" ? parts.dropFirst().first : parts.first
            guard let id, !id.isEmpty, !["directory", "g", "topic", "beta", "download"].contains(id),
                  id.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-")).contains($0) }) else { return nil }
            return result(id)
        case "huya":
            guard domain("huya.com"), !first.isEmpty, !["video", "g", "l", "download", "cache"].contains(first) else { return nil }
            return result(first)
        case "douyin":
            if host == "v.douyin.com" { return first.isEmpty ? nil : result(nil) }
            if domain("douyin.com"), parts.count >= 3, parts[0] == "root", parts[1] == "live" { return result(parts[2]) }
            guard host == "live.douyin.com", !first.isEmpty else { return nil }; return result(first)
        case "kuaishou":
            guard host == "live.kuaishou.com", !first.isEmpty else { return nil }; return result(parts.last)
        case "twitch":
            guard domain("twitch.tv"), !first.isEmpty, !["videos", "directory", "downloads", "settings", "search", "p"].contains(first), !parts.contains("clip") else { return nil }; return result(first)
        case "youtube":
            if host == "youtu.be", !first.isEmpty { return result(first) }
            guard domain("youtube.com") else { return nil }
            if first == "watch" { return result(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value) }
            guard parts.last == "live" || first == "live" else { return nil }; return result(first == "live" ? parts.dropFirst().first : first)
        case "cc": guard domain("cc.163.com"), !first.isEmpty else { return nil }; return result(first)
        case "acfun": guard host == "live.acfun.cn", first == "live", parts.count > 1 else { return nil }; return result(parts[1])
        case "yy": guard domain("yy.com"), !first.isEmpty else { return nil }; return result(first)
        case "kick": guard domain("kick.com"), !first.isEmpty, !["categories", "search", "video"].contains(first) else { return nil }; return result(first)
        case "soop": guard domain("sooplive.co.kr") || domain("afreecatv.com") || domain("sooplive.com"), !first.isEmpty else { return nil }; return result(parts.last)
        case "chzzk": guard host == "chzzk.naver.com", first == "live", parts.count > 1 else { return nil }; return result(parts[1])
        case "twitcasting": guard domain("twitcasting.tv"), !first.isEmpty else { return nil }; return result(first)
        case "tiktok": guard domain("tiktok.com"), first.hasPrefix("@"), parts.last == "live" else { return nil }; return result(String(first.dropFirst()))
        case "huajiao": guard domain("huajiao.com"), !first.isEmpty else { return nil }; return result(parts.last)
        case "weibo": guard domain("weibo.com") && (first == "l" || host == "live.weibo.com") else { return nil }; return result(parts.last)
        case "niconico": guard host == "live.nicovideo.jp", first == "watch", parts.count > 1 else { return nil }; return result(parts[1])
        case "x":
            guard domain("x.com") || domain("twitter.com"), parts.count >= 3 else { return nil }
            if first == "i", ["broadcasts", "spaces"].contains(parts[1]) { return result(parts[2]) }
            if parts[1] == "status" { return result(parts[2]) }
            return nil
        case "showroom": guard domain("showroom-live.com"), !first.isEmpty, !["event", "onlive", "ranking", "premium_live"].contains(first) else { return nil }; return result(parts.last)
        case "openrec": guard domain("openrec.tv"), !first.isEmpty else { return nil }; return result(parts.last)
        case "abema": guard domain("abema.tv"), ["now-on-air", "channels"].contains(first), parts.count > 1 else { return nil }; return result(parts[1])
        case "bigo": guard domain("bigo.tv"), !first.isEmpty else { return nil }; return result(parts.last)
        case "17live": guard domain("17.live"), parts.contains("live"), let at = parts.firstIndex(of: "live"), parts.count > at + 1 else { return nil }; return result(parts[at + 1])
        case "facebook": guard (domain("facebook.com") || host == "fb.watch"), !first.isEmpty else { return nil }; return result(parts.last)
        case "vimeo": guard domain("vimeo.com"), first == "event", parts.count > 1 else { return nil }; return result(parts[1])
        case "dailymotion": guard domain("dailymotion.com"), first == "video", parts.count > 1 else { return nil }; return result(parts[1])
        case "dlive": guard domain("dlive.tv"), !first.isEmpty else { return nil }; return result(first)
        case "vk": guard domain("vk.com") || domain("vkvideo.ru") || domain("vkplay.live") || domain("live.vkvideo.ru"), !first.isEmpty else { return nil }; return result(parts.last)
        case "goodgame": guard domain("goodgame.ru"), first == "channel", parts.count > 1 else { return nil }; return result(parts[1])
        case "nimo": guard domain("nimo.tv"), !first.isEmpty else { return nil }; return result(first)
        case "picarto": guard domain("picarto.tv"), !first.isEmpty else { return nil }; return result(first)
        case "mixcloud": guard domain("mixcloud.com"), first == "live", parts.count > 1 else { return nil }; return result(parts[1])
        case "steam": guard domain("steamcommunity.com"), first == "broadcast", parts.count > 1 else { return nil }; return result(parts.last)
        case "livestream": guard domain("livestream.com"), !first.isEmpty else { return nil }; return result(parts.last)
        default: return nil
        }
    }
}

/// Closed services are recognized for an actionable error, not advertised as
/// supported platforms merely because an old extractor name still exists.
public enum LiveRetiredPlatform {
    public static func message(for url: URL) -> String? {
        let host = url.host?.lowercased() ?? ""
        if host == "cc.163.com" || LiveURLPolicy.matches(host: host, domain: "cc.easebar.com") {
            return FL("网易 CC 已于 2026 年 8 月 31 日停止运营，旧房间链接已不再提供直播服务。")
        }
        if LiveURLPolicy.matches(host: host, domain: "mildom.com") {
            return FL("Mildom 不在当前可用直播平台列表中；未发现可用的本机直播解析插件，请使用仍在运营的平台或有效媒体直链。")
        }
        return nil
    }
}

public struct HelperLiveAdapter: LiveSiteAdapter {
    public let platform: FlayerLivePlatformInfo
    public init(platform: FlayerLivePlatformInfo) { self.platform = platform }
    public func match(_ url: URL) -> FlayerLivePlatformMatch? { LivePlatformMatcher.match(url, platform: platform) }
    public func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
        .init(platform: platform, roomID: match.roomID ?? "", pageURL: match.normalizedURL, title: platform.displayName, titleIsFallback: true)
    }
    public func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
        try await NativeLiveResolver.helperCandidates(room: room, session: session)
    }
}
