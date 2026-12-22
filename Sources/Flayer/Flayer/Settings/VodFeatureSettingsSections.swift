import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension FlayerMetrics {
    static let vodSettingsChildIndent = FlayerSpace.xl
}

/// The switch is the saved choice. Its parent controls the row, never the saved value.
struct VodSettingsRowSpec: Identifiable {
    enum Kind: Hashable {
        case vod(VodFeature), local(FlayerLocalFeature)
        case height, bitrate, pages, interval, notifications, authorization, animeOnlyCharts
        case hlsRules, transfer, displayMode, showOfflineVolumeTitles, autoRefreshOnOpen
        case preferLocalSourceOverRemote, showSourceShelves, onlineEnrichment, offline

        var parent: Kind? {
            switch self {
            case .vod(let feature): return feature.parent.map(Kind.vod)
            case .local(let feature): return feature.parent.map(Kind.local)
            case .animeOnlyCharts: return .vod(.homeRankings)
            case .interval, .notifications: return .vod(.seriesSubscriptions)
            case .authorization: return .notifications
            case .hlsRules: return .vod(.hlsEdits)
            case .transfer: return .vod(.skipPointTransfer)
            case .displayMode, .showOfflineVolumeTitles, .autoRefreshOnOpen, .preferLocalSourceOverRemote,
                 .showSourceShelves, .onlineEnrichment: return .local(.cinema)
            case .offline: return .local(.offlinePrefetch)
            case .pages, .height, .bitrate: return nil
            }
        }

        func isVisible(_ p: FlayerPreferences, notifications: Bool = false) -> Bool {
            guard p.vodEnabled else { return false }
            switch parent {
            case .vod(let feature): return p.allowsVod(feature)
            case .local(let feature): return p.allowsLocal(feature)
            case .notifications: return notifications && p.allowsVod(.seriesSubscriptions)
            case nil: return true
            default: return false
            }
        }

        func choice(_ p: FlayerPreferences, notifications: Bool) -> Bool {
            switch self {
            case .vod(let feature): return p.featureOptedIn(feature)
            case .local(let feature): return p.isLocalFeatureOn(feature)
            case .notifications: return notifications
            case .animeOnlyCharts: return p.vodSupply.options.animeOnlyCharts
            case .showOfflineVolumeTitles: return p.cinema.showOfflineVolumeTitles
            case .autoRefreshOnOpen: return p.cinema.autoRefreshOnOpen
            case .preferLocalSourceOverRemote: return p.cinema.preferLocalSourceOverRemote
            case .showSourceShelves: return p.cinema.showSourceShelves
            case .onlineEnrichment: return p.cinema.onlineEnrichment
            default: return false
            }
        }
    }

    let section: VodSettingsAnchor
    let id: Kind
    let title: String
    let help: String?
    let captionIsVisible: Bool
    var parent: Kind? { id.parent }

    init(_ section: VodSettingsAnchor, _ id: Kind, _ title: String, _ help: String? = nil, visible: Bool = false) {
        self.section = section
        self.id = id
        self.title = title
        self.help = help
        self.captionIsVisible = visible
    }
}

enum VodFeatureSettingsRules {
    typealias Kind = VodSettingsRowSpec.Kind

    static var rows: [VodSettingsRowSpec] {
        [
            .init(.sourceFeatures, .vod(.sourceImport), FL("导入影视源"),
                  FL("可以从 TVBox 配置或影视源列表文件导入源。只接入能直接访问的苹果CMS 接口；需要运行脚本的站点会被跳过，并在导入结果里列出。")),
            .init(.sourceFeatures, .vod(.sourceFeeds), FL("源列表订阅"),
                  FL("按你设定的间隔重新下载订阅地址里的源列表，并更新由它导入的源。"), visible: true),
            .init(.sourceFeatures, .vod(.sourceHealth), FL("源健康度"),
                  FL("记录每个源的成功与失败次数，并用于自动选线排序。连续失败 3 次的源会被自动停用，依次在 30 分钟、24 小时和 7 天后自动重试，也可以在源列表里立即恢复。")),
            .init(.sourceFeatures, .vod(.sourceExplanations), FL("显示选线理由"),
                  FL("在影视详情和播放器的线路面板里显示每条线路的得分，以及没有被选中的原因。")),
            .init(.sourceFeatures, .vod(.networkPolicy), FL("按源设置网络"),
                  FL("可以在源的“源设置…”里为单个源设置 User-Agent、DoH 和代理。")),
            .init(.sourceFeatures, .height, FL("最低清晰度"),
                  FL("自动选线时跳过清晰度低于此值的线路。还没测出清晰度的线路也不会被自动选中。")),
            .init(.sourceFeatures, .bitrate, FL("最低码率"),
                  FL("自动选线时跳过码率低于此值的线路。还没测出码率的线路也不会被自动选中。")),
            .init(.search, .vod(.streamSearch), FL("先到先显示搜索结果"),
                  FL("哪个源先返回就先显示它的结果，不等所有源都返回。")),
            .init(.search, .pages, FL("每次搜索最多翻页"),
                  FL("每个源最多读取这么多页结果。单个源可以在“源设置…”里另设。")),
            .init(.search, .vod(.variantSearch), FL("简繁互通搜索"),
                  FL("同时用简体和繁体关键词搜索，例如搜“雾港的回声”也能找到“霧港的回聲”。")),
            .init(.search, .vod(.includeAdultResults), FL("显示成人内容"),
                  FL("关闭时，标为成人的源和结果都不显示。打开后不再过滤。")),
            .init(.search, .vod(.categoryBrowse), FL("分类浏览"),
                  FL("影视页出现“分类”，可以按源的分类、年份和类型浏览。")),
            .init(.search, .vod(.homeRankings), FL("今日放送与热门"),
                  FL("影视页搜索前显示热门电影、电视剧、综艺以及 Bangumi 动画放送表与热门榜。开启后会连接 TMDB 与 Bangumi，不发送你的搜索或观看记录。"), visible: true),
            .init(.search, .animeOnlyCharts, FL("追番模式（只显示动漫）"),
                  FL("开启后只在影视页展示 Bangumi 动画今日放送与热门榜；关闭时同时展示热门电影、电视剧、综艺与动漫。"), visible: true),
            .init(.follow, .vod(.seriesSubscriptions), FL("追更"),
                  FL("在影视详情点“追更”后，Flayer 会按检查间隔在后台向你启用的影视源查询新的一集，有更新时显示在首页“剧集更新”。只保存片名、年份和看到第几集。"), visible: true),
            .init(.follow, .interval, FL("检查间隔")),
            .init(.follow, .notifications, FL("同时发送系统通知"),
                  FL("有剧集更新时同时发送系统通知。同一次更新只通知一次。"), visible: true),
            .init(.follow, .authorization, FL("系统通知")),
            .init(.follow, .vod(.subscriptionPreferences), FL("按剧设置偏好"),
                  FL("在“追更偏好…”里为每部剧指定偏好的源、线路和最低清晰度；漏掉的集补上时也会提醒。")),
            .init(.follow, .vod(.subscriptionUpgrades), FL("更清晰的线路出现时改用"),
                  FL("追更的剧出现更清晰的线路时，下一集起自动改用，并在播放时提示一次。只换线路，不下载。")),
            .init(.follow, .vod(.upcomingSubscriptions), FL("提前追更未开播的剧"),
                  FL("可以追更还没有开播的剧，源里一出现就提醒。")),
            .init(.playback, .vod(.hlsEdits), FL("跳过插播广告"),
                  FL("播放影视时识别并跳过插在正片里的广告片段。只在能确定是广告时跳过，拿不准时不跳。"), visible: true),
            .init(.playback, .hlsRules, FL("广告规则")),
            .init(.playback, .vod(.skipPoints), FL("按剧跳过片头片尾"),
                  FL("播放影视时，在“跳过”菜单里标记片头结束和片尾开始的位置，同一部剧的其他集会自动跳过；跳过时左上角会提示，可以撤销。")),
            .init(.playback, .vod(.midrollSkips), FL("跳过片中段"),
                  FL("还可以标记片中的一段，例如每集中间固定出现的插段。")),
            .init(.playback, .vod(.skipPointTransfer), FL("导入与导出跳过点"),
                  FL("把跳过点存成 JSON 文件，或从文件导入。导入时，文件里的剧会替换本机已有的同剧跳过点。")),
            .init(.playback, .transfer, ""),
            .init(.playback, .vod(.autoNextEpisode), FL("自动播放下一集"),
                  FL("一集播完后显示 5 秒倒计时，然后播放下一集。")),
            .init(.playback, .vod(.seriesRate), FL("按剧记住倍速"),
                  FL("记住你为每部剧选择的倍速，播放同一部剧的其他集时自动套用。")),
            .init(.playback, .vod(.anime4K), FL("为单部影视选择 Anime4K"),
                  FL("在播放器检查器的“画面”页为正在播放的影视单独选择 Anime4K 档位。全局设置在“解码与内核”设置里。")),
            .init(.playback, .local(.seriesTracks), FL("按剧记住音轨与字幕"),
                  FL("按剧记住你手动选择的音轨与主字幕语言，播放同一部剧的其他集时自动选择。只记语言，不记文件路径。")),
            .init(.panSou, .vod(.panSou), FL("网盘资源（PanSou）"),
                  FL("在影视详情按片名搜索你自己部署的 PanSou 服务，只列出夸克分享。Flayer 不会写入你的网盘：选中的分享交给夸克 App 保存，文件出现在 Flayer 正在留意的网盘文件夹里后，由你确认再播放。"), visible: true),
            .init(.creators, .vod(.creatorSubscriptions), FL("关注的创作者与订阅链接"),
                  FL("影视页出现“关注”，可以记录创作者的主页，并订阅任意 RSS 或 Atom 链接。刷新时只连接你添加的地址；Flayer 不预置任何订阅。"), visible: true),
            .init(.libraryTools, .local(.cinema), FL("私人影院"),
                  FL("侧栏出现“影院”，把本地文件夹、外接磁盘和已连接的网盘文件夹里的影片放在一起浏览。扫描只读取文件，不会改动它们。")),
            .init(.libraryTools, .displayMode, FL("默认显示方式")),
            .init(.libraryTools, .showOfflineVolumeTitles, FL("显示离线磁盘上的影片"),
                  FL("外接磁盘断开后，它上面的影片仍留在影院里并标为离线。")),
            .init(.libraryTools, .autoRefreshOnOpen, FL("打开影院时刷新来源"),
                  FL("每次打开影院都重新扫描来源，会列出已连接网盘里的文件夹。"), visible: true),
            .init(.libraryTools, .preferLocalSourceOverRemote, FL("同一部有多份时优先本地"),
                  FL("同一部影片同时在本地和网盘上时，优先播放本地的一份。")),
            .init(.libraryTools, .showSourceShelves, FL("显示按来源分组的货架"),
                  FL("在货架视图底部按来源各列一排。")),
            .init(.libraryTools, .onlineEnrichment, FL("在线补全海报与资料"),
                  FL("本地没有 NFO 或海报时，把清理后的片名发送给“在线匹配海报”所列的服务，查找海报与简介。"), visible: true),
            .init(.libraryTools, .local(.fileOrganizer), FL("整理文件"),
                  FL("在影院本地来源的“…”菜单里改名和移动文件。执行前先预览，执行后可以撤回；不会删除任何文件。"), visible: true),
            .init(.libraryTools, .local(.subtitleSync), FL("语音对齐字幕"),
                  FL("分析本地视频的语音，算出外挂字幕的整体偏移，另存为新字幕。只在本机计算。")),
            .init(.libraryTools, .local(.smartPlaylists), FL("智能列表"),
                  FL("按条件从媒体库和播放历史生成播放列表，在“文件”菜单和检查器的“播放列表”页打开。")),
            .init(.libraryTools, .local(.offlinePrefetch), FL("离线预取"),
                  FL("把 WebDAV 上接下来的几集整份存到本机，断网时也能播放。只对你在服务器设置里允许整份存到本机的服务器生效。"), visible: true),
            .init(.libraryTools, .offline, FL("离线剧集")),
            .init(.libraryTools, .local(.episodePatterns), FL("检测片头片尾"),
                  FL("在本地剧集的标题详情页分析几集的声音，找出共同的片头和片尾。结果只供查看，暂时不能保存为跳过点。")),
        ]
    }

    static func visibleSections(_ p: FlayerPreferences) -> [VodSettingsAnchor] {
        p.vodEnabled
            ? [.master, .sourceFeatures, .sources, .search, .follow, .playback, .panSou, .creators, .libraryTools, .privacy]
            : [.master, .sources, .privacy]
    }

    static func visibleRows(_ p: FlayerPreferences, notifications: Bool = false) -> [VodSettingsRowSpec] {
        guard p.vodEnabled else { return [] }
        return rows.filter { $0.id.isVisible(p, notifications: notifications) }
    }

    // Resolution and bitrate values use technical unit symbols; only the "no limit" label is prose.
    static func heightItems(_ current: Int) -> [(Int, String)] {
        including(current, in: [0, 480, 720, 1080, 2160]).map { ($0, $0 == 0 ? FL("不限") : "\($0)p") }
    }

    static func bitrateItems(_ current: Int) -> [(Int, String)] {
        including(current, in: [0, 1_000_000, 2_000_000, 4_000_000, 8_000_000]).map { value in
            guard value != 0 else { return (value, FL("不限")) }
            let mbps = value % 1_000_000 == 0 ? String(value / 1_000_000) : FlayerL10n.decimal("%.1f", Double(value) / 1_000_000)
            return (value, "\(mbps) Mbps")
        }
    }

    static func intervalItems(_ current: Int) -> [(Int, String)] {
        including(current, in: [1, 3, 6, 12, 24, 72, 168]).map { hours in
            switch hours {
            case 1: return (hours, FL("每小时"))
            case 24: return (hours, FL("每天"))
            case 72: return (hours, FL("每 \(3) 天"))
            case 168: return (hours, FL("每周"))
            default: return (hours, FL("每 \(hours) 小时"))
            }
        }
    }

    private static func including(_ value: Int, in list: [Int]) -> [Int] {
        list.contains(value) ? list : list + [value]
    }

    static func authorizationText(_ state: VodFollowNotificationAuthorization?) -> String {
        switch state {
        case .notDetermined: return FL("尚未允许")
        case .denied: return FL("已在系统设置中关闭")
        case .authorized: return FL("已允许")
        case .provisional: return FL("静默送达")
        case .unavailable: return FL("当前不可用")
        case nil: return ""
        }
    }

    static func historyNote(for row: Kind, persistent: Bool) -> String? {
        guard !persistent else { return nil }
        switch row {
        case .hlsRules: return FL("播放历史已关闭，广告规则只保存到退出 Flayer 为止。")
        case .transfer: return FL("播放历史已关闭，跳过点只保存到退出 Flayer 为止。")
        case .local(.seriesTracks): return FL("播放历史已关闭，这项设置暂时不起作用。")
        default: return nil
        }
    }

    static func enrichmentWarning(_ p: FlayerPreferences) -> String? {
        if p.persistHistory && p.onlinePosterMatching && !p.allowsOnlinePosterMatching {
            return FL("确认在线匹配海报提示后，才会发送片名。")
        }
        return p.persistHistory && p.allowsOnlinePosterMatching ? nil : FL("需要同时开启“通用”设置里的“记录播放历史与媒体库”和“在线匹配海报”，这一项才会生效。")
    }

    static func offlineText(_ summary: (usedBytes: Int, episodeCount: Int)?) -> String? {
        guard let summary else { return nil }
        guard summary.episodeCount > 0 else { return FL("还没有离线剧集") }
        let bytes = FlayerFileFacts.size(Int64(summary.usedBytes))
        return FL("已用 \(bytes)，共 \(summary.episodeCount) 集")
    }

    static func message(for row: Kind) -> String {
        switch row {
        case .interval: return FL("无法保存检查间隔，请重试。")
        case .notifications: return FL("无法更改系统通知设置，请重试。")
        default: return FL("无法保存设置，请重试。")
        }
    }
}

enum VodSettingsHelpTexts {
    static var all: [String] {
        VodFeatureSettingsRules.rows.compactMap { $0.captionIsVisible ? nil : $0.help }
    }

    static func visible(for preferences: FlayerPreferences) -> [String] {
        guard preferences.vodEnabled else { return [] }
        return VodFeatureSettingsRules.visibleRows(preferences).compactMap { $0.captionIsVisible ? nil : $0.help }
    }

    static func cinemaOnlineArtworkNote(_ p: FlayerPreferences) -> String? {
        guard p.allowsLocal(.cinema), p.cinema.onlineEnrichment else { return nil }
        return FL("影院在线补全时，也会把来源里影片清理后的片名发送给“在线匹配海报”所列的服务，不发送路径或未处理的文件名。")
    }
}

enum VodSkipTransferRules {
    static func entryCount(in data: Data) -> Int? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (object["entries"] as? [Any])?.count
    }

    static func errorText(_ error: VodPlayerError) -> String {
        switch error {
        case .invalidDocument, .invalidTitle, .invalidMarkers:
            return FL("这个文件不是可用的 Flayer 跳过点文件。")
        case .unsupportedVersion:
            return FL("这个跳过点文件来自更新版本的 Flayer，当前版本无法读取。")
        case .limitExceeded:
            return FL("文件太大：一次最多导入 1024 部剧。")
        case .disabled:
            return FL("文件里有片中段，请先开启“跳过片中段”再导入。")
        default:
            return FL("无法写入，请重试。")
        }
    }
}

struct VodSettingsFixture {
    var preferences: FlayerPreferences
    var saveError: String?
    var failedRow: VodSettingsRowSpec.Kind?
    var initialAnchor: VodSettingsAnchor?
    var interval: Int?
    var notifications = false
    var authorization: VodFollowNotificationAuthorization?
    var persistent = true
    var ruleCount: Int?
    var offline: (usedBytes: Int, episodeCount: Int)?
    var transferMessage: String?
    var transferFailed = false
    var transferring = false
    var panSou = VodPanSouSettingsFixture()
}

typealias VodFeatureSettingsData = VodSettingsFixture

@MainActor
struct VodFeatureSettingsActions {
    var toggle: (VodSettingsRowSpec.Kind, Bool) -> Void = { _, _ in }
    var setValue: (VodSettingsRowSpec.Kind, Int) -> Void = { _, _ in }
    var displayMode: (String) -> Void = { _ in }
    var requestPermission: () -> Void = {}
    var openNotifications: () -> Void = {}
    var showRules: () -> Void = {}
    var showOffline: () -> Void = {}
    var transfer: (Bool) -> Void = { _ in }
}

struct VodSettingsIndent<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 0) {
            Spacer().frame(width: FlayerMetrics.vodSettingsChildIndent)
            content
        }
    }
}

struct VodFeatureSettingsSections: View {
    typealias Rules = VodFeatureSettingsRules
    let data: VodFeatureSettingsData
    let section: VodSettingsAnchor
    var actions = VodFeatureSettingsActions()
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var sectionTitle: String {
        switch section {
        case .sourceFeatures: return FL("源功能")
        case .search: return FL("找片")
        case .follow: return FL("追更")
        case .playback: return FL("播放", context: "playback")
        case .creators: return FL("关注")
        case .libraryTools: return FL("片库与本地工具")
        default: return ""
        }
    }

    var body: some View {
        let rows = Rules.visibleRows(data.preferences, notifications: data.notifications).filter { $0.section == section }
        if !rows.isEmpty {
            Section(sectionTitle) {
                ForEach(rows.filter { $0.id != .height && $0.id != .bitrate }) { row in
                    if row.parent != nil {
                        VodSettingsIndent { line(row) }
                    } else {
                        line(row)
                    }
                }
                if section == .sourceFeatures {
                    FlayerArrangementGroup {
                        ForEach(rows.filter { $0.id == .height || $0.id == .bitrate }) { row in line(row) }
                    }
                }
            }
            .id(section)
        }
    }

    private func line(_ row: VodSettingsRowSpec) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            control(row)
            if row.id == .onlineEnrichment, let text = Rules.enrichmentWarning(data.preferences) {
                warning(text)
            }
            if let text = Rules.historyNote(for: row.id, persistent: data.persistent) {
                SettingsNote(text: text)
            }
            if data.failedRow == row.id { warning(Rules.message(for: row.id)) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: data.failedRow)
    }

    private func warning(_ text: String) -> some View {
        FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: text)
    }

    @ViewBuilder private func label(_ row: VodSettingsRowSpec) -> some View {
        if let help = row.help, !row.captionIsVisible {
            SettingsHelpLabel(row.title, help: help)
        } else {
            Text(row.title)
            if let help = row.help { Text(help).settingsCaption() }
        }
    }

    private func selection(_ id: Rules.Kind, _ current: Int) -> Binding<Int> {
        Binding(get: { current }, set: { actions.setValue(id, $0) })
    }

    @ViewBuilder private func control(_ row: VodSettingsRowSpec) -> some View {
        let p = data.preferences
        let options = p.vodSupply.options
        switch row.id {
        case .height:
            SettingsPickerRow(label: row.title, selection: selection(.height, options.minimumHeight),
                              items: Rules.heightItems(options.minimumHeight)) { label(row) }
        case .bitrate:
            SettingsPickerRow(label: row.title, selection: selection(.bitrate, options.minimumBitrate),
                              items: Rules.bitrateItems(options.minimumBitrate)) { label(row) }
        case .pages:
            SettingsStepperRow(title: row.title, help: row.help, value: selection(.pages, options.maxPages),
                               range: 1...20, step: 1, displayValue: FL("\(options.maxPages) 页"))
        case .interval:
            if let hours = data.interval {
                SettingsPickerRow(title: row.title, selection: selection(.interval, hours), items: Rules.intervalItems(hours))
            } else {
                warning(FL("无法读取追更设置。"))
            }
        case .authorization:
            authorization(row.title)
        case .displayMode:
            SettingsChoiceRow(label: row.title, selection: Binding(get: { p.cinema.defaultDisplayMode }, set: actions.displayMode),
                              items: [("shelves", FL("货架")), ("posterWall", FL("海报墙"))]) { Text(row.title) }
        case .hlsRules:
            sheetRow(row.title, summary: VodHLSRulesRules.summary(count: data.ruleCount),
                     button: FL("编辑广告规则…"), alignsButtonWithTitle: true, action: actions.showRules)
        case .offline:
            sheetRow(row.title, summary: Rules.offlineText(data.offline),
                     button: FL("管理离线剧集…"), action: actions.showOffline)
        case .transfer:
            transfer
        default:
            Toggle(isOn: Binding(get: { row.id.choice(p, notifications: data.notifications) },
                                 set: { actions.toggle(row.id, $0) })) { label(row) }
                .accessibilityLabel(row.title)
        }
    }

    @ViewBuilder private func authorization(_ title: String) -> some View {
        LabeledContent(title, value: Rules.authorizationText(data.authorization))
            .accessibilityElement(children: .combine)
        switch data.authorization {
        case .notDetermined:
            SettingsButton(FL("请求通知权限"), action: actions.requestPermission)
        case .denied:
            warning(FL("系统设置中已关闭 Flayer 的通知，剧集更新仍会显示在首页。"))
            SettingsButton(FL("打开系统设置…"), action: actions.openNotifications)
        case .unavailable:
            warning(FL("当前无法使用系统通知，剧集更新仍会显示在首页。"))
        default:
            EmptyView()
        }
    }

    private func sheetRow(_ title: String, summary: String?, button: String, alignsButtonWithTitle: Bool = false,
                          action: @escaping () -> Void) -> some View {
        let caption = VStack(alignment: .leading) {
            Text(title)
            if let summary { Text(summary).settingsCaption() }
        }
        let buttonView = SettingsButton(button, action: action).accessibilityHint(summary ?? "")
        return ViewThatFits(in: .horizontal) {
            if alignsButtonWithTitle {
                HStack(alignment: .top, spacing: FlayerSpace.md) {
                    caption.fixedSize(horizontal: true, vertical: true)
                    Spacer(minLength: 0)
                    buttonView.fixedSize(horizontal: true, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                LabeledContent { buttonView } label: { caption.fixedSize(horizontal: true, vertical: false) }
            }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                caption.fixedSize(horizontal: false, vertical: true)
                buttonView
            }
        }
    }

    private var transfer: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            FlayerFlowLayout(spacing: FlayerSpace.sm) {
                SettingsButton(FL("导入跳过点…")) { actions.transfer(true) }
                SettingsButton(FL("导出跳过点…")) { actions.transfer(false) }
            }
            .disabled(data.transferring)
            if !data.preferences.featureOptedIn(.midrollSkips) {
                SettingsNote(text: FL("“跳过片中段”关闭时，导出的文件不含片中段。"))
            }
            if let message = data.transferMessage {
                if data.transferFailed { warning(message) }
                else { FlayerStatusNotice(symbol: "checkmark.circle.fill", tint: FlayerPalette.success, text: message) }
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: data.transferMessage)
    }
}

/// A section only acquires the part of the session it needs. In the snapshot branch there are
/// neither live actions nor window observers/tasks. No read implicitly requests permission.
struct VodFeatureSettingsLive: View {
    typealias Kind = VodSettingsRowSpec.Kind
    let session: FlayerSession
    var fixture: VodSettingsFixture?
    var section: VodSettingsAnchor = .sourceFeatures

    var body: some View {
        if let fixture {
            VodFeatureSettingsSections(data: fixture, section: section)
        } else {
            LiveSection(session: session, section: section)
        }
    }

    private struct NotificationRead: Equatable {
        var enabled: Bool
        var stamp: Int
    }

    private struct LiveSection: View {
        let session: FlayerSession
        let section: VodSettingsAnchor
        @Environment(\.flayerReduceMotion) private var reduceMotion
        @StateObject private var failedRow = FlayerLocal<Kind?>(nil)
        @StateObject private var permission = FlayerLocal<VodFollowNotificationAuthorization?>(nil)
        @StateObject private var refresh = FlayerLocal(0)
        @StateObject private var ask = FlayerLocal(false)
        @StateObject private var rules = FlayerLocal(false)
        @StateObject private var ruleCount = FlayerLocal<Int?>(nil)
        @StateObject private var offline = FlayerLocal(false)
        @StateObject private var summary = FlayerLocal<(usedBytes: Int, episodeCount: Int)?>(nil)
        @StateObject private var transfer = FlayerLocal<VodSkipTransfer?>(nil)
        @StateObject private var transferResult = FlayerLocal<VodSkipTransfer.Result?>(nil)
        @StateObject private var host = FlayerDialogWindowHolder()

        private var store: FlayerPreferencesStore { .shared }
        private var p: FlayerPreferences { store.value }
        private var canFollow: Bool { section == .follow && p.allowsVod(.seriesSubscriptions) }
        private var notificationsOn: Bool { canFollow && session.vod.discovery.systemNotificationsEnabled }
        private var canShowRules: Bool { section == .playback && p.allowsVod(.hlsEdits) }
        private var canTransfer: Bool { section == .playback && p.allowsVod(.skipPointTransfer) }
        private var canShowOffline: Bool { section == .libraryTools && p.allowsLocal(.offlinePrefetch) }

        private var data: VodFeatureSettingsData {
            var data = VodFeatureSettingsData(preferences: p, failedRow: failedRow.value)
            if canFollow {
                let discovery = session.vod.discovery
                _ = discovery.revision
                data.interval = try? discovery.checkIntervalHours()
                data.notifications = discovery.systemNotificationsEnabled
                data.authorization = permission.value
            }
            if section == .playback {
                if canShowRules || canTransfer || p.allowsLocal(.seriesTracks) {
                    data.persistent = session.vodPlayback.profiles.isPersistent
                } else {
                    data.persistent = p.persistHistory
                }
                data.ruleCount = ruleCount.value
                data.transferMessage = transferResult.value?.message
                data.transferFailed = transferResult.value?.failure ?? false
                data.transferring = transfer.value != nil
            }
            data.offline = summary.value
            return data
        }

        private var actions: VodFeatureSettingsActions {
            VodFeatureSettingsActions(toggle: change, setValue: setValue, displayMode: { value in
                guard p.allowsLocal(.cinema) else { return }
                store.value.cinema.defaultDisplayMode = value
            }, requestPermission: {
                guard notificationsOn else { return }
                refreshPermission(request: true)
            }, openNotifications: {
                guard notificationsOn, let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else { return }
                NSWorkspace.shared.open(url)
            }, showRules: {
                if canShowRules { rules.value = true }
            }, showOffline: {
                if canShowOffline { offline.value = true }
            }, transfer: { importing in
                guard canTransfer, transfer.value == nil else { return }
                transferResult.value = nil
                transfer.value = VodSkipTransfer(importing: importing)
            })
        }

        @ViewBuilder var body: some View {
            let rows = VodFeatureSettingsSections(data: data, section: section, actions: actions)
            switch section {
            case .follow:
                let read = NotificationRead(enabled: notificationsOn, stamp: refresh.value)
                rows
                    .task(id: read) { await readPermission(read) }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        if notificationsOn && !ask.value { refreshPermission(request: false) }
                    }
                    .onChange(of: canFollow) {
                        if !canFollow { refreshPermission(request: false); failedRow.value = nil }
                    }
            case .playback:
                rows
                    .background(FlayerDialogWindowReader(holder: host))
                    .onChange(of: canShowRules, initial: true) { reloadRules() }
                    .onChange(of: canTransfer) {
                        if !canTransfer { transfer.value = nil; transferResult.value = nil }
                    }
                    .task(id: transfer.value) { await runTransfer() }
                    .sheet(isPresented: $rules.value, onDismiss: reloadRules) {
                        VodHLSRulesSheet(session: session, close: { rules.value = false })
                    }
            case .libraryTools:
                rows
                    .onChange(of: canShowOffline) { if !canShowOffline { offline.value = false; summary.value = nil } }
                    .task(id: canShowOffline && !offline.value) {
                        guard canShowOffline else { offline.value = false; summary.value = nil; return }
                        guard !offline.value else { return }
                        let result = await OfflineEpisodesSheet.summary(session: session)
                        guard !Task.isCancelled, canShowOffline, !offline.value else { return }
                        summary.value = result
                    }
                    .sheet(isPresented: $offline.value) {
                        OfflineEpisodesSheet(session: session, close: { offline.value = false })
                            .flayerTextScaleRoot().flayerHostedRoot()
                    }
            default:
                rows
            }
        }

        private func change(_ row: Kind, _ on: Bool) {
            guard row.isVisible(p, notifications: notificationsOn) else { return }
            do {
                try withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) {
                    switch row {
                    case .vod(let feature): try store.setVodFeature(feature, enabled: on)
                    case .local(let feature): store.setLocalFeature(feature, enabled: on)
                    case .notifications:
                        guard canFollow else { return }
                        try session.vod.discovery.setSystemNotificationsEnabled(on)
                        refreshPermission(request: on)
                    case .animeOnlyCharts:
                        var next = store.value
                        next.vodSupply.options.animeOnlyCharts = on
                        try store.commitVodSupply(next)
                    case .showOfflineVolumeTitles: store.value.cinema.showOfflineVolumeTitles = on
                    case .autoRefreshOnOpen: store.value.cinema.autoRefreshOnOpen = on
                    case .preferLocalSourceOverRemote: store.value.cinema.preferLocalSourceOverRemote = on
                    case .showSourceShelves: store.value.cinema.showSourceShelves = on
                    case .onlineEnrichment: store.value.cinema.onlineEnrichment = on
                    default: return
                    }
                    failedRow.value = nil
                }
            } catch { failedRow.value = row }
        }

        private func setValue(_ row: Kind, _ value: Int) {
            guard row.isVisible(p) else { return }
            do {
                if row == .interval {
                    guard canFollow else { return }
                    try session.vod.discovery.setCheckInterval(hours: value)
                } else {
                    var options = session.vod.supplyOptions
                    switch row {
                    case .height: options.minimumHeight = value
                    case .bitrate: options.minimumBitrate = value
                    case .pages: options.maxPages = value
                    default: return
                    }
                    try session.vod.setSupplyOptions(options)
                }
                failedRow.value = nil
            } catch { failedRow.value = row }
        }

        private func refreshPermission(request: Bool) {
            permission.value = nil
            ask.value = request
            refresh.value += 1
        }

        private func readPermission(_ request: NotificationRead) async {
            guard request.enabled, notificationsOn else { permission.value = nil; ask.value = false; return }
            let discovery = session.vod.discovery
            var status = await discovery.notificationAuthorization()
            guard !Task.isCancelled, request.stamp == refresh.value, notificationsOn else { return }
            if ask.value && status == .notDetermined {
                status = (try? await discovery.requestNotificationAuthorization()) ?? .unavailable
            }
            guard !Task.isCancelled, request.stamp == refresh.value, notificationsOn else { return }
            permission.value = status
            ask.value = false
        }

        private func reloadRules() {
            guard canShowRules else { rules.value = false; ruleCount.value = nil; return }
            ruleCount.value = try? session.vodPlayback.hlsRules().count
        }

        private func runTransfer() async {
            guard let operation = transfer.value, canTransfer else { return }
            let result = await operation.perform(session: session, window: host.window) {
                !Task.isCancelled && operation == transfer.value && canTransfer
            }
            guard !Task.isCancelled, operation == transfer.value, canTransfer else { return }
            transferResult.value = result
            if let result { AccessibilityNotification.Announcement(result.message).post() }
            transfer.value = nil
        }
    }
}

/// A fresh ID fences each panel response. A dismissed section or a closed parent can't accept
/// the answer of an earlier open panel, confirmation alert or save panel.
private struct VodSkipTransfer: Equatable {
    let id = UUID()
    let importing: Bool

    struct Result {
        let message: String
        let failure: Bool

        init(_ message: String, failure: Bool = false) {
            self.message = message
            self.failure = failure
        }
    }

    @MainActor func perform(session: FlayerSession, window: NSWindow?, active: () -> Bool) async -> Result? {
        guard active(), let window else { return nil }
        do {
            if importing {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.json]
                panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                guard await panel.beginSheetModal(for: window) == .OK, active(), let url = panel.url else { return nil }
                let confirmation = NSAlert()
                confirmation.messageText = FL("导入跳过点？")
                confirmation.informativeText = FL("文件里的剧会替换本机已有的同剧跳过点，其他剧不变。")
                confirmation.addButton(withTitle: FL("导入"))
                confirmation.addButton(withTitle: FL("取消"))
                guard await confirmation.beginSheetModal(for: window) == .alertFirstButtonReturn, active() else { return nil }
                let data: Data
                do {
                    guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                        return Result(FL("无法读取这个文件。"), failure: true)
                    }
                    let file = try FileHandle(forReadingFrom: url)
                    defer { try? file.close() }
                    // Never allocate the entire file before the backend's one-MiB size check.
                    data = try file.read(upToCount: 1_048_577) ?? Data()
                } catch { return Result(FL("无法读取这个文件。"), failure: true) }
                let report = try session.vodPlayback.profiles.importSkipPointsReporting(data)
                session.refreshVodSkipMarkers()
                return Result(FL("新增 \(report.imported) 部，替换 \(report.replaced) 部，未变 \(report.skipped.count) 部。"))
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = FL("Flayer 跳过点.json")
            panel.allowedContentTypes = [.json]
            guard await panel.beginSheetModal(for: window) == .OK, active(), let url = panel.url else { return nil }
            let data = try session.vodPlayback.profiles.exportSkipPoints()
            guard let count = VodSkipTransferRules.entryCount(in: data) else {
                return Result(FL("无法保存文件。"), failure: true)
            }
            do { try data.write(to: url, options: .atomic) }
            catch { return Result(FL("无法保存文件。"), failure: true) }
            return Result(count > 0 ? FL("已导出 \(count) 部剧的跳过点。") : FL("没有可导出的跳过点。"))
        } catch let error as VodPlayerError {
            guard active() else { return nil }
            return Result(VodSkipTransferRules.errorText(error), failure: true)
        } catch { return Result(FL("无法写入，请重试。"), failure: true) }
    }
}
