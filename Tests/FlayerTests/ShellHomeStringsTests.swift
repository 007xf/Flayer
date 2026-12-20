import Foundation
import Testing
@testable import Flayer

/// T1's distinct new or shared keys from app-shell §11. The Simplified Chinese text is the lookup key itself.
@Suite("Home follow and cloud share translations")
struct ShellHomeStringsTests {
    private static let keys = [
        "剧集更新",  // l10n-ignore
        "全部 %@ 部",  // l10n-ignore
        "在“影视”的追更里查看全部",  // l10n-ignore
        "更新了第 %@ 集",  // l10n-ignore
        "更新了第 %@–%@ 集",  // l10n-ignore
        "更新了 %@ 集",  // l10n-ignore
        "补上了 %@ 集",  // l10n-ignore
        "无法读取剧集更新。%@",  // l10n-ignore
        "无法忽略这条更新。%@",  // l10n-ignore
        "交给夸克保存",  // l10n-ignore
        "夸克网盘分享 · 有提取码",  // l10n-ignore
        "夸克网盘分享 · 没有提取码",  // l10n-ignore
        "要保存的资源：%@",  // l10n-ignore
        "Flayer 正在留意的文件夹",  // l10n-ignore
        "Flayer 只会留意这个文件夹，不会把文件存到这里。在夸克里把视频保存到这个文件夹（或其中的子文件夹）后，Flayer 发现新视频时会在首页请你确认。",  // l10n-ignore
        "Flayer 还没有留意夸克里的文件夹，保存后不会自动发现。要自动发现，请在“NAS 与媒体库”里打开夸克的保存文件夹，在“更多选项”里选择“设为云下载的存放文件夹”。",  // l10n-ignore
        "“下载完成时在首页提醒”已关闭，保存后 Flayer 不会自动发现。",  // l10n-ignore
        "Flayer 不能替你保存，也无法知道保存是否成功。",  // l10n-ignore
        "网盘里出现了新视频“%@”。它是你交给夸克保存的“%@”吗？",  // l10n-ignore
        "不是",  // l10n-ignore
        "网盘里出现了 %@ 个新视频，其中可能有你交给夸克保存的“%@”。",  // l10n-ignore
        "选择要播放的视频",  // l10n-ignore
        "这些视频是在你交给夸克保存“%@”之后出现在网盘里的。只有你选中的视频会被播放。",  // l10n-ignore
        "候选视频",  // l10n-ignore
        "这个视频已不在候选里，请重新选择。",  // l10n-ignore
        "已开播",  // l10n-ignore
        "补上了第 %@ 集",  // l10n-ignore
        "第 %@ 集有更清晰的线路（%@）",  // l10n-ignore
        "播放第 %@ 集",  // l10n-ignore
        "忽略这条更新",  // l10n-ignore
        "就是这个，播放",  // l10n-ignore
    ]

    @Test(arguments: FlayerL10n.Language.allCases.filter { $0 != .zhHans })
    func everyHomeKeyHasMatchingPlaceholdersAndALocalizedValue(language: FlayerL10n.Language) throws {
        let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(language.rawValue).json")
        let dictionary = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let table = try #require(dictionary["strings"] as? [String: String])
        #expect(Set(Self.keys).count == 31)
        for key in Self.keys {
            let text = try #require(table[key], "\(language.rawValue) missing \(key)")
            #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language.rawValue) empty \(key)")
            #expect(FlayerL10n.placeholderCount(text) == FlayerL10n.placeholderCount(key), "\(language.rawValue) placeholders of \(key)")
            if language != .zhHant {
                #expect(text != key, "\(language.rawValue) still uses the source text of \(key)")
            }
        }
    }
}
