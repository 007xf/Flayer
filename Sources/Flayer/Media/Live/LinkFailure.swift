import Foundation

/// What the user asked to open, for wording an error: a failed video page is not "a live room that may be offline".
public struct LinkContext: Equatable, Sendable {
    public enum Subject: Equatable, Sendable { case liveRoom, video, page, unknown }
    public let subject: Subject
    /// The platform's name, or the site's host for an unknown site; nil when unknown.
    public let site: String?
    /// Whether the platform is one of the catalogue platforms (as opposed to an arbitrary site).
    public let isKnownPlatform: Bool

    public static let unknown = LinkContext(subject: .unknown, site: nil, isKnownPlatform: false)
    public init(subject: Subject, site: String?, isKnownPlatform: Bool) {
        self.subject = subject; self.site = site; self.isKnownPlatform = isKnownPlatform
    }
    public init(url: URL) {
        let kind = LinkClassifier.classify(url)
        let platform = kind.platformID ?? LinkPlatforms.platformID(forHost: url.host ?? "")
        let name = platform.map { LinkPlatforms.displayName(forID: $0) } ?? url.host
        switch kind {
        case .liveRoom: self.init(subject: .liveRoom, site: name, isKnownPlatform: true)
        case .videoPage: self.init(subject: .video, site: name, isKnownPlatform: true)
        case .shortLink: self.init(subject: .video, site: name, isKnownPlatform: true)
        case .directMedia, .webPage: self.init(subject: .page, site: name, isKnownPlatform: platform != nil)
        }
    }
}

extension LinkPlatforms {
    /// The name users know the platform by (not the catalogue's live-product name).
    public static func displayName(forID id: String) -> String {
        switch id {
        case "bilibili": return FL("哔哩哔哩")
        case "douyin": return FL("抖音")
        case "kuaishou": return FL("快手")
        case "douyu": return FL("斗鱼")
        case "huya": return FL("虎牙")
        case "weibo": return FL("微博")
        case "youtube": return "YouTube"
        case "twitch": return "Twitch"
        case "kick": return "Kick"
        case "tiktok": return "TikTok"
        case "niconico": return "Niconico"
        case "vimeo": return "Vimeo"
        case "dailymotion": return "Dailymotion"
        case "acfun": return "AcFun"
        case "x": return "X"
        case "facebook": return "Facebook"
        default: return LivePlatformMatcher.catalog.first { $0.id == id }?.displayName ?? id
        }
    }
}

/// Errors worded for what the address is. The category stays what callers match on (login, region, offline ...).
public enum LinkFailure {
    public static func error(_ kind: LiveToolFailureKind?, context: LinkContext) -> NativeLiveError {
        let site = context.site ?? ""
        switch (context.subject, kind) {
        // A resolver request could not read the selected browser's cookie store.
        case (_, .browserCookiesUnreadable?):
            return browserCookieError(.unknown)
        // A video page.
        case (.video, .loginRequired?):
            return .init(.liveLoginRequired, FL("\(site)的这个视频需要登录后才能播放。请先在“设置 › 账号”中登录\(site)，再重试。"))
        case (.video, .needsSiteCookies?):
            return .init(.liveLoginRequired, FL("\(site)拒绝了这次访问（需要网站 Cookie），没有取得这个视频。请先在“设置 › 账号”中登录\(site)，再重试。"))
        case (.video, .regionBlocked?):
            return .init(.liveRegionBlocked, FL("这个\(site)视频在当前地区不可用。"))
        case (.video, .membershipRequired?):
            return .init(.permissionDenied, FL("这个\(site)视频仅限会员或付费用户观看，无法播放。"))
        case (.video, .videoUnavailable?), (.video, .offline?):
            return .init(.fileNotFound, FL("这个\(site)视频已不可用，可能已被删除或设为私密。"))
        case (.video, .drmProtected?):
            return .init(.drmProtected, FL("这个视频受 DRM 保护，无法作为普通媒体流播放。"))
        case (.video, .unsupportedSite?):
            return .init(.liveUnsupportedSite, context.isKnownPlatform
                ? FL("已安装的解析器还不能解析\(site)的这种视频页面。请更新解析器，或换用视频页面的其他链接。")
                : FL("暂不支持这个网站（\(site)）的视频页面。"))
        case (.video, nil):
            return .init(.liveNoPlayableStream, FL("无法播放这个\(site)视频：解析器没有返回可播放的视频流，视频可能已删除、设为私密，或需要登录。"))
        // A live room.
        case (.liveRoom, .loginRequired?), (.liveRoom, .needsSiteCookies?):
            return .init(.liveLoginRequired, FL("\(site)的这个直播间需要登录或访问权限。请先在“设置 › 账号”中登录\(site)，再重试。"))
        case (.liveRoom, .regionBlocked?):
            return .init(.liveRegionBlocked, FL("这个\(site)直播间在当前地区不可用。"))
        case (.liveRoom, .membershipRequired?):
            return .init(.permissionDenied, FL("这个\(site)直播间仅限会员或付费用户观看，无法播放。"))
        case (.liveRoom, .offline?), (.liveRoom, .videoUnavailable?):
            return .init(.liveOffline, FL("\(site)的这个直播间目前未开播，或没有公开的直播流。"))
        case (.liveRoom, .drmProtected?):
            return .init(.drmProtected, FL("该内容受 DRM 保护，无法作为普通媒体流播放"))
        case (.liveRoom, .unsupportedSite?):
            return .init(.liveUnsupportedSite, FL("已安装的解析器尚不能处理此网页，请更新解析器或提供可播放的媒体直链"))
        case (.liveRoom, nil):
            return .init(.liveNoPlayableStream, FL("未取得可播放的公开直播流，直播间可能离线、需要登录或平台规则已变化"))
        // Any other page, and an unknown address.
        case (.page, .loginRequired?), (.page, .needsSiteCookies?):
            return .init(.liveLoginRequired, context.isKnownPlatform
                ? FL("这个\(site)页面需要登录或访问权限。请先在“设置 › 账号”中登录\(site)，再重试。")
                : FL("这个网页需要登录或访问权限，Flayer 无法在不登录的情况下取得其中的视频。"))
        case (.page, .regionBlocked?):
            return .init(.liveRegionBlocked, FL("这个网页的内容在当前地区不可用。"))
        case (.page, .membershipRequired?):
            return .init(.permissionDenied, FL("这个网页的内容仅限会员或付费用户观看，无法播放。"))
        case (.page, .videoUnavailable?), (.page, .offline?):
            return .init(.fileNotFound, FL("这个网页上的内容已不可用，可能已被删除或设为私密。"))
        case (.page, .drmProtected?):
            return .init(.drmProtected, FL("该内容受 DRM 保护，无法作为普通媒体流播放"))
        case (.page, .unsupportedSite?):
            return .init(.liveUnsupportedSite, context.isKnownPlatform
                ? FL("已安装的解析器还不能解析\(site)的这种页面。请更新解析器，或提供可播放的媒体直链。")
                : FL("暂不支持这个网站（\(site)）。请更新解析器，或提供可播放的媒体直链。"))
        case (.page, nil):
            return .init(.liveNoPlayableStream, FL("没有从这个网页取得可播放的视频。网页上可能没有视频，或需要登录。"))
        // No context: the wording the resolver always had.
        case (.unknown, .loginRequired?), (.unknown, .needsSiteCookies?):
            return .init(.liveLoginRequired, FL("平台需要登录或访问权限，请先在“设置 › 账号”中登录后重试"))
        case (.unknown, .regionBlocked?): return .init(.liveRegionBlocked, FL("此内容在当前地区不可用，请使用平台允许的访问方式"))
        case (.unknown, .membershipRequired?): return .init(.permissionDenied, FL("此内容仅限会员或付费用户观看，无法播放"))
        case (.unknown, .offline?): return .init(.liveOffline, FL("该房间目前未开播或没有公开直播流"))
        case (.unknown, .videoUnavailable?): return .init(.fileNotFound, FL("此内容已不可用，可能已被删除或设为私密"))
        case (.unknown, .unsupportedSite?): return .init(.liveUnsupportedSite, FL("已安装的解析器尚不能处理此网页，请更新解析器或提供可播放的媒体直链"))
        case (.unknown, .drmProtected?): return .init(.drmProtected, FL("该内容受 DRM 保护，无法作为普通媒体流播放"))
        case (.unknown, nil): return .init(.liveNoPlayableStream, FL("未取得可播放的公开直播流，直播间可能离线、需要登录或平台规则已变化"))
        }
    }

    static func browserCookieError(_ failure: BrowserCookieReadFailure) -> NativeLiveError {
        // Accounts is a settings page outside the frozen FlayerSettingsPane contract.
        var error = NativeLiveError(.permissionDenied, failure.message, recoveries: [.retry])
        error.browserCookieReadFailure = failure
        return error
    }

    /// The message when the resolving time budget runs out before the helper could be asked (or asked again).
    public static func timeout(context: LinkContext) -> NativeLiveError {
        let site = context.site ?? ""
        switch context.subject {
        case .video: return .init(.timeout, FL("解析这个\(site)视频超时，请稍后重试。"))
        case .page: return .init(.timeout, FL("解析这个网页超时，请稍后重试。"))
        case .liveRoom, .unknown: return .init(.timeout, FL("后备直播解析超时"))
        }
    }

    /// The message for a failure that has no helper output (no stream survived ranking, say).
    public static func noStream(context: LinkContext) -> NativeLiveError { error(nil, context: context) }

    /// The single place that decides which recovery action a login failure offers (part 2 provides the window
    /// behind `.openLiveBrowserLogin`): sign in at the page, then retry.
    public static func loginRecoveries(page: URL) -> [FlayerRecovery] { [.openLiveBrowserLogin(page), .retry] }
}
