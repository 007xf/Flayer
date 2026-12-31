/// Localized hints and labels shared by title and season detail screens.
enum TitleDetailText {
    static var noticeUnanswered: String { FL("尚未确认首次提示，在线匹配还未开始。") }
    static var matchingOff: String { FL("在线匹配已关闭") }
    static var noMatch: String { FL("未找到匹配的 TMDB 资料") }
    static var unavailable: String { FL("暂时无法获取 TMDB 资料") }
    static var loading: String { FL("正在加载 TMDB 资料…") }
    static var refreshing: String { FL("正在更新 TMDB 资料…") }
    static var stale: String { FL("正在显示已缓存的 TMDB 资料") }

    static var resume: String { FL("继续播放") }
    static var playFromStart: String { FL("从头播放") }
    static var nextUp: String { FL("接着看") }
    static var film: String { FL("剧场版", context: "film") }
    static var films: String { FL("剧场版") }
    static var specials: String { FL("特别篇") }
    static var unnumbered: String { FL("未编号") }

    static func season(_ number: Int) -> String {
        number == 0 ? specials : FL("第 \(number) 季")
    }

    static func episode(_ number: Int) -> String {
        FL("第 \(number) 集")
    }
}
