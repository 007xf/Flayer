import Foundation
import Testing
@testable import Flayer

/// The block of texts T0 added to the nine tables (task-split 1.6): every one is there in every language, with the placeholders of its key,
/// and `FL(...)` finds the translation. The Chinese keys are listed here; the translations are in the tables.
@Suite("Shell strings")
struct AppShellStringsTests {
    typealias Language = FlayerL10n.Language

    static let blockKeys: [String] = [
        "返回影院", "可以一键开启常用的影视功能。", "包括先到先显示搜索结果、显示选线理由、按剧跳过片头片尾和按剧记住倍速。", "无法开启推荐功能，请重试。", "智能列表…", "跳过", "片头到这里", "片尾从这里", "片中段从这里开始", "片中段到这里结束", "清除本剧跳过点",
        "语音对齐字幕…", "隐藏侧栏", "显示侧栏", "以货架显示", "以海报墙显示", "全屏浏览影院", "停止播放后可用", "窗口太窄，放不下侧栏", "只在播放影视时可用", "只在播放本机文件时可用", "只在直播可回看时可用", "只在影院页可用", "追更", "追更中",
        "等待开播", "追更偏好…", "立即检查", "正在检查…", "取消追更…", "取消追更“%@”？", "取消追更", "追更已关闭。", "没有可用的影视源。", "最低清晰度", "不限", "网盘资源", "第 %@ 名", "就是这个，播放", "关注", "开启推荐功能",
        "源列表订阅", "%@ 页", "今日放送与热门", "每 %@ 天", "提前追更未开播的剧", "正在登录…", "整理文件", "语音对齐字幕", "智能列表", "离线预取", "离线剧集", "管理离线剧集…", "检测片头片尾", 
        "播放历史已关闭，跳过点只保存到退出 Flayer 为止。", "不用了", "还没有离线剧集", "已恢复“%@”", "导入 TVBox 配置…", "正在保存…", "检测片头片尾…", "已开播", "补上了第 %@ 集", "第 %@ 集有更清晰的线路（%@）", "忽略这条更新",
        "撤销跳过片头", "撤销跳过片尾", "撤销跳过片中段", "当前无法连接网络。", "片头", "片尾", "分类", "影视页内容", "成功率 %@%%", "已自动停用", "与视频同名、放在同一文件夹里的字幕文件总会自动载入。", "登录令牌 简体 繁体 语音对齐",
        "老板键 全局快捷键 隐藏窗口 boss",
        "TVBox 导入 源列表 订阅 健康度 自动停用 选线 清晰度 码率 网络 代理 DoH User-Agent 流式 翻页 简繁 繁体 成人 分类 榜单 放送 Bangumi 热门 追更 追剧 追番 剧集更新 系统通知 检查间隔 广告 去广告 片头 片尾 片中段 跳过点 连播 下一集 倍速 Anime4K 音轨 网盘 PanSou PanSou鉴权 夸克 创作者 RSS 订阅链接 影院 货架 海报墙 整理 语音对齐 智能列表 离线 预取 推荐",
        "这项功能已在设置中关闭。", "无法识别这部影视，跳过点没有保存。", "跳过点的时间不合理，没有保存。", "倍速超出可以记住的范围。", "文件不是有效的跳过点文件。", "跳过点文件来自更新的版本，无法读取。", "超出数量上限。", "片中段最多 64 段。",
        "无法读写本机的影视播放记录。", "广告规则无效。", "当前播放的不是影视。", "片名、年份或季数不符合要求。", "找不到这条追更记录，可能已经取消。", "影视源里有多部同名的剧，暂时无法确定是哪一部。", "影视源暂时没有回应，请稍后重试。", "追更记录已经变化，请重试。",
        "无法读写追更记录。", "追更记录刚被别处修改，请重试。", "追更数量已达上限（%@ 部）。先取消一些不再看的剧。",
    ]

    private static func strings(_ code: String) throws -> [String: String] {
        let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(code).json")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try #require(root["strings"] as? [String: String])
    }

    @Test func theBlockHasNoRepeatedKey() {
        #expect(Set(Self.blockKeys).count == Self.blockKeys.count)
    }

    @Test(arguments: Language.allCases.filter { $0 != .zhHans })
    func everyKeyIsInTheTableWithItsPlaceholders(language: Language) throws {
        let table = try Self.strings(language.rawValue)
        for key in Self.blockKeys {
            let value = try #require(table[key], "\(language.rawValue): \(key) is missing")
            #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language.rawValue): empty text for \(key)")
            #expect(FlayerLocalizationTests.specifiers(key) == FlayerLocalizationTests.specifiers(value), "\(language.rawValue): placeholders of \(key) -> \(value)")
            if language != .en && language != .zhHant { #expect(value != key, "\(language.rawValue): \(key) is not translated") }
        }
    }

    @Test(arguments: Language.allCases.filter { $0 != .zhHans && $0 != .zhHant })
    func theLookupFindsTheTranslationAndNotTheSource(language: Language) throws {
        let table = try Self.strings(language.rawValue)
        FlayerL10n.$override.withValue(language) {
            for key in Self.blockKeys where !key.contains("%") {
                #expect(FlayerL10n.translation(of: key) == table[key], "\(language.rawValue): \(key)")
            }
        }
    }

    @Test func theTableKeysAreTheSameInEveryLanguage() throws {
        let english = Set(try Self.strings("en").keys)
        for language in Language.allCases where language != .zhHans && language != .en {
            #expect(Set(try Self.strings(language.rawValue).keys) == english, "\(language.rawValue)")
        }
    }
}
