import Foundation

enum BrowserAccountsNoticeText {
    /// One point of the consent sheet: a glyph, a bold lead-in and the sentence after it.
    struct Point: Equatable {
        let symbol: String
        let lead: String
        let text: String
    }

    static var title: String { FL("使用浏览器中的登录状态") }
    static var caption: String { FL("按一次“读取”，登录下方所有在浏览器里已登录的平台。默认关闭。") }
    static var readTitle: String { FL("读取") }
    static var intro: String { FL("开启后，按一次“读取”就能登录在浏览器里已登录的平台。开启前请看完下面几点。") }
    static var points: [Point] {
        [
            Point(symbol: "arrow.down.doc", lead: FL("读取什么："), text: FL("只在你按“读取”时，读取所选浏览器的 Cookie 一次。")),
            Point(symbol: "tray.full", lead: FL("保存什么："),
                  text: FL("只保留列表中各平台的登录 Cookie，存进 Flayer 自己的登录存储，和在 Flayer 中登录一样。")),
            Point(symbol: "nosign", lead: FL("不保存什么："),
                  text: FL("Google / YouTube 的登录从不保存；播放 YouTube 地址时，由解析器临时读取浏览器。")),
            Point(symbol: "lock.shield", lead: FL("系统提示："),
                  text: FL("Safari 需要“完全磁盘访问权限”；Chrome、Edge、Brave 等会弹出钥匙串提示，由你决定是否允许。")),
            Point(symbol: "arrow.uturn.backward.circle", lead: FL("风险与撤销："),
                  text: FL("平台可能把这种访问视为异常并限制账号，YouTube 建议用备用 Google 账号。随时可以逐个“退出登录”，或关闭这个开关。")),
        ]
    }
    static var supportedPlatforms: [LoginPlatform] { BrowserCookieImport.supportedPlatforms }
    static var supportedPlatformNames: String { supportedPlatforms.map(\.displayName).joined(separator: FL("、")) }
    static var confirmTitle: String { FL("同意并继续") }
    static var cancelTitle: String { FL("取消") }
    static var platformSignOut: String { FL("只清除该平台在 Flayer 中的登录数据。再次按“读取”可重新导入浏览器中的登录状态。") }
}

extension BrowserCookieImportPlatformResult {
    var text: String {
        switch self {
        case .imported(let count, _): FL("已导入 \(count) 项")
        case .notSignedIn: FL("未在浏览器中登录")
        case .skipped(.existingSignIn): FL("该平台在 Flayer 中已有登录信息。")
        case .skipped(.sharedAccountDomain): FL("该平台使用共用账号域，请在 Flayer 中登录。")
        case .skipped(.youtubeAtPlayback): FL("YouTube 登录由解析器单独读取。")
        }
    }
}