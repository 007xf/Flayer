import Foundation
import Testing
@testable import Flayer

@Suite("VOD 0.7: translated page text")
struct VodPageStringsTests {
    private static let keys: [String] = [
        "已开启推荐的影视功能", // l10n-ignore
        "部分结果来自简繁转换后的关键词", // l10n-ignore
        "还没有影视源", // l10n-ignore
        "影视源由你自己添加。Flayer 不带任何内置源。", // l10n-ignore
        "添加影视源…", // l10n-ignore
        "没有可用的影视源", // l10n-ignore
        "已添加的源都已停用、被隐藏或已自动停用。打开“源”查看。", // l10n-ignore
        "提前追更…", // l10n-ignore
        "繁简", // l10n-ignore
        "经简繁转换找到", // l10n-ignore
        "1 部在追更", // l10n-ignore
        "%@ 部在追更", // l10n-ignore
        "1 部有更新", // l10n-ignore
        "%@ 部有更新", // l10n-ignore
        "1 位创作者", // l10n-ignore
        "%@ 位创作者", // l10n-ignore
        "1 个订阅链接", // l10n-ignore
        "%@ 个订阅链接", // l10n-ignore
        "已收到 %@ / 1 个源的结果", // l10n-ignore
        "已收到 %@ / %@ 个源的结果", // l10n-ignore
        "已收到 1 个源的结果", // l10n-ignore
        "已收到 %@ 个源的结果", // l10n-ignore
        "今天", // l10n-ignore
        "评分 %@", // l10n-ignore
        "无法载入今日放送与热门。Bangumi 暂时无法访问。", // l10n-ignore
        "榜单已更新，请重新选择。", // l10n-ignore
        "无法刷新，显示的是 %@的结果。", // l10n-ignore
        "今日放送", // l10n-ignore
        "热门", // l10n-ignore
        "数据来自 Bangumi，只包含动画。", // l10n-ignore
        "这一天没有放送", // l10n-ignore
        "暂时没有热门条目", // l10n-ignore
        "搜索这部影视", // l10n-ignore
        "搜索“%@”", // l10n-ignore
        "星期", // l10n-ignore
        "刷新今日放送与热门", // l10n-ignore
        "全部分类", // l10n-ignore
        "全部“%@”", // l10n-ignore
        "全部年份", // l10n-ignore
        "其他年份…", // l10n-ignore
        "这个源没有提供类型", // l10n-ignore
        "全部类型", // l10n-ignore
        "共 1 部", // l10n-ignore
        "共 %@ 部", // l10n-ignore
        "正在载入分类…", // l10n-ignore
        "之前选的源已不可用，已换成“%@”。", // l10n-ignore
        "无法载入分类列表：%@", // l10n-ignore
        "源：%@", // l10n-ignore
        "分类：%@", // l10n-ignore
        "年份：%@", // l10n-ignore
        "类型：%@", // l10n-ignore
        "类型|genre", // l10n-ignore
        "没有符合条件的影片", // l10n-ignore
        "换一个分类、年份或类型试试。", // l10n-ignore
        "这个源已自动停用", // l10n-ignore
        "它会在%@自动重试。可以换一个源，或打开“源”立即恢复。", // l10n-ignore
        "无法载入分类", // l10n-ignore
        "无法载入更多：%@", // l10n-ignore
        "打开菜单以选择", // l10n-ignore
        "其他年份", // l10n-ignore
        "输入 1900 到 2100 之间的年份。", // l10n-ignore
        "例如：1998", // l10n-ignore
        "年份要在 1900 到 2100 之间。", // l10n-ignore
    ]

    @Test func eachPageKeyHasNineTranslationsAndAllItsPlaceholders() throws {
        #expect(Self.keys.count == Set(Self.keys).count)
        let languages = FlayerL10n.Language.allCases.filter { $0 != .zhHans }
        #expect(languages.count == 9)
        for language in languages {
            let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(language.rawValue).json")
            let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let strings = try #require(json["strings"] as? [String: String])
            for key in Self.keys {
                let value = try #require(strings[key], "Missing \(language.rawValue) translation of \(key)")
                #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #expect(FlayerL10n.placeholderCount(value) == FlayerL10n.placeholderCount(key), "\(language.rawValue): \(key)")
                if language.rawValue != "zh-Hant" { #expect(value != key, "\(language.rawValue): \(key)") }
            }
            #expect(strings["类型|genre"] != nil && strings["类型"] != nil) // l10n-ignore
        }
    }
}
