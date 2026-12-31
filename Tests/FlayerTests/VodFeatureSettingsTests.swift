import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

@MainActor
@Suite("Film and TV settings: saved choices, rows and isolated fixtures")
struct VodFeatureSettingsTests {
    typealias Rules = VodFeatureSettingsRules
    typealias Kind = VodSettingsRowSpec.Kind

    private func everything() -> FlayerPreferences { VodSettingsSample.all.settingsFixture().preferences }

    @Test func everyVodFeatureButTheBossKeyHasExactlyOneRow() {
        let rows = Rules.rows
        #expect(Set(rows.map(\.id)).count == rows.count)
        let expected = Set(VodFeature.allCases.filter { $0 != .bossKey })
        let vod = rows.compactMap { row -> VodFeature? in
            if case .vod(let f) = row.id { return f }; return nil
        }
        let local = rows.compactMap { row -> FlayerLocalFeature? in
            if case .local(let f) = row.id { return f }; return nil
        }
        #expect(vod.count == 23)
        #expect(Set(vod) == expected)
        #expect(local.count == 7)
        #expect(Set(local) == Set(FlayerLocalFeature.allCases))
        #expect(FlayerPreferences.localFeaturesArePersistent)
        #expect(FlayerMetrics.vodSettingsChildIndent == FlayerSpace.xl)
    }

    @Test func parentsMatchThePolicy() {
        let expected: [Kind: Kind] = [
            .vod(.sourceFeeds): .vod(.sourceImport),
            .vod(.subscriptionPreferences): .vod(.seriesSubscriptions),
            .vod(.subscriptionUpgrades): .vod(.seriesSubscriptions),
            .vod(.upcomingSubscriptions): .vod(.seriesSubscriptions),
            .vod(.midrollSkips): .vod(.skipPoints),
            .vod(.skipPointTransfer): .vod(.skipPoints),
            .animeOnlyCharts: .vod(.homeRankings),
            .interval: .vod(.seriesSubscriptions),
            .notifications: .vod(.seriesSubscriptions),
            .authorization: .notifications,
            .hlsRules: .vod(.hlsEdits),
            .transfer: .vod(.skipPointTransfer),
            .local(.fileOrganizer): .local(.cinema),
            .displayMode: .local(.cinema),
            .showOfflineVolumeTitles: .local(.cinema),
            .autoRefreshOnOpen: .local(.cinema),
            .preferLocalSourceOverRemote: .local(.cinema),
            .showSourceShelves: .local(.cinema),
            .onlineEnrichment: .local(.cinema),
            .offline: .local(.offlinePrefetch),
        ]
        let actual: [Kind: Kind] = Dictionary(uniqueKeysWithValues: Rules.rows.compactMap { row in
            row.parent.map { (row.id, $0) }
        })
        #expect(actual == expected)
        let standalone: Set<Kind> = [.height, .bitrate, .pages]
        let off = Set(Rules.visibleRows(VodSettingsSample.featuresOff.settingsFixture().preferences).map(\.id))
        #expect(standalone.isSubset(of: off))
    }

    @Test func masterOffShowsOnlySectionsOneThreeAndTen() {
        var p = everything()
        #expect(Rules.visibleSections(p) == [.master, .sourceFeatures, .sources, .search, .follow, .playback,
                                            .panSou, .creators, .libraryTools, .privacy])
        #expect(Rules.visibleRows(p, notifications: true).count == Rules.rows.count)
        p.vodEnabled = false
        #expect(Rules.visibleSections(p) == [.master, .sources, .privacy])
        #expect(Rules.visibleRows(p, notifications: true).isEmpty)
        #expect(VodSettingsAnchor.scrollTarget(for: .panSou, vodEnabled: false) == .master)
        #expect(VodSettingsAnchor.scrollTarget(for: .panSou, vodEnabled: true) == .panSou)
    }

    @Test(arguments: VodFeature.allCases.filter { $0 != .bossKey })
    func aChildIsAbsentWhileItsParentIsOff(_ parent: VodFeature) {
        var p = everything()
        let before = Set(Rules.visibleRows(p, notifications: true).map(\.id))
        #expect(p.allowsVod(parent))
        p.setVodOptIn(parent, to: false)
        #expect(!p.allowsVod(parent))
        let after = Set(Rules.visibleRows(p, notifications: true).map(\.id))
        #expect(after.contains(.vod(parent)))
        for row in Rules.rows where row.parent == .vod(parent) {
            #expect(before.contains(row.id))
            #expect(!after.contains(row.id))
        }
        if parent == .skipPoints { #expect(!after.contains(.transfer)) }
        if parent == .seriesSubscriptions { #expect(!after.contains(.authorization)) }
        p.vodEnabled = false
        #expect(Rules.visibleRows(p, notifications: true).isEmpty)
    }

    @Test(arguments: FlayerLocalFeature.allCases)
    func localParentsHideTheirControls(_ feature: FlayerLocalFeature) {
        var p = everything()
        let visible = Set(Rules.visibleRows(p).map(\.id))
        #expect(p.allowsLocal(feature))
        p.setLocalFeature(feature, to: false)
        #expect(!p.allowsLocal(feature))
        let hidden = Set(Rules.visibleRows(p).map(\.id))
        for row in Rules.rows where row.parent == .local(feature) {
            #expect(visible.contains(row.id))
            #expect(!hidden.contains(row.id))
        }
        if feature == .cinema {
            #expect(p.isLocalFeatureOn(.fileOrganizer))
            #expect(!hidden.contains(.local(.fileOrganizer)))
        }
    }

    @Test func aChildKeepsItsValueWhileTheParentIsOff() {
        var p = everything()
        for f in VodFeature.allCases {
            guard let parent = f.parent else { continue }
            p.setVodOptIn(parent, to: false)
            #expect(p.featureOptedIn(f))
            #expect(!p.allowsVod(f))
            p.setVodOptIn(parent, to: true)
            #expect(p.featureOptedIn(f))
            #expect(p.allowsVod(f))
        }
        #expect(Rules.visibleRows(p, notifications: true).contains { $0.id == .authorization })
        #expect(!Rules.visibleRows(p, notifications: false).contains { $0.id == .authorization })
    }

    @Test func theSwitchShowsTheSavedChoiceNotTheEffectiveOne() {
        var p = everything()
        p.vodEnabled = false
        #expect(!p.allowsVod(.skipPoints))
        #expect(Kind.vod(.skipPoints).choice(p, notifications: false))
        #expect(Kind.local(.seriesTracks).choice(p, notifications: false))
        p.vodEnabled = true
        #expect(Kind.vod(.skipPoints).choice(p, notifications: false))
        #expect(p.allowsVod(.skipPoints))
    }

    @Test func thresholdItemsIncludeAStoredValueOutsideTheList() {
        FlayerL10n.$override.withValue(.zhHans) {
            #expect(Rules.heightItems(1440).last?.1 == "1440p")
            #expect(Rules.bitrateItems(3_500_000).last?.1 == "3.5 Mbps")
            #expect(Rules.heightItems(720).map(\.0) == [0, 480, 720, 1080, 2160])
            #expect(Rules.bitrateItems(0).map(\.0) == [0, 1_000_000, 2_000_000, 4_000_000, 8_000_000])
        }
        for language in [FlayerL10n.Language.en, .de, .ru] {
            FlayerL10n.$override.withValue(language) {
                #expect(Rules.heightItems(1440).last?.1 == "1440p")
                #expect(Rules.bitrateItems(2_000_000).first { $0.0 == 2_000_000 }?.1 == "2 Mbps")
                let outOfList = language == .en ? "3.5 Mbps" : "3,5 Mbps"
                #expect(Rules.bitrateItems(3_500_000).last?.1 == outOfList)
            }
        }
    }

    @Test func offlineSizeFollowsTheInterfaceLanguage() {
        let sample = (usedBytes: 3_200_000_000, episodeCount: 6)
        FlayerL10n.$override.withValue(.en) {
            #expect(Rules.offlineText(sample)?.contains("3.2") == true)
        }
        for language in [FlayerL10n.Language.de, .ru] {
            FlayerL10n.$override.withValue(language) {
                #expect(Rules.offlineText(sample)?.contains("3,2") == true)
            }
        }
    }

    @Test(arguments: FlayerL10n.Language.allCases)
    func creatorHelpNamesTheActualTab(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            let help = try #require(Rules.rows.first { $0.id == .vod(.creatorSubscriptions) }?.help)
            #expect(help.contains(VodModeWords.title(.creators, charts: true)))
        }
    }

    @Test func intervalItemsMapHoursToText() {
        FlayerL10n.$override.withValue(.zhHans) {
            let items = Rules.intervalItems(5)
            #expect(items.map(\.0) == [1, 3, 6, 12, 24, 72, 168, 5])
            let expected = ["每小时", "每 3 小时", "每 6 小时", "每 12 小时", "每天", "每 3 天", "每周", "每 5 小时"] // l10n-ignore
            #expect(items.map(\.1) == expected)
            #expect(Rules.intervalItems(6).count == 7)
        }
    }

    @Test func skipTransferErrorsMapToText() {
        let invalid = FL("这个文件不是可用的 Flayer 跳过点文件。")
        let cases: [(VodPlayerError, String)] = [
            (.invalidDocument, invalid), (.invalidTitle, invalid), (.invalidMarkers, invalid),
            (.unsupportedVersion, FL("这个跳过点文件来自更新版本的 Flayer，当前版本无法读取。")),
            (.limitExceeded, FL("文件太大：一次最多导入 1024 部剧。")),
            (.disabled, FL("文件里有片中段，请先开启“跳过片中段”再导入。")),
            (.storageUnavailable, FL("无法写入，请重试。")),
        ]
        for (error, text) in cases { #expect(VodSkipTransferRules.errorText(error) == text) }
    }

    @Test func skipEntryCountReadsTheDocument() {
        #expect(VodSkipTransferRules.entryCount(in: Data(#"{"entries":[]}"#.utf8)) == 0)
        #expect(VodSkipTransferRules.entryCount(in: Data(#"{"entries":[{},{},{}]}"#.utf8)) == 3)
        #expect(VodSkipTransferRules.entryCount(in: Data(#"{"entries":{}}"#.utf8)) == nil)
        #expect(VodSkipTransferRules.entryCount(in: Data("not JSON".utf8)) == nil)
    }

    @Test func recommendedSetIsTheFourFeaturesOfD3() {
        let features: [VodFeature] = [.streamSearch, .sourceExplanations, .skipPoints, .seriesRate]
        #expect(VodRecommendedSet.features == features)
        for mask in 0..<16 {
            var p = FlayerPreferences()
            for (i, f) in features.enumerated() { p.setVodOptIn(f, to: (mask & (1 << i)) != 0) }
            #expect(VodRecommendedSet.isFullyOn(p) == (mask == 15))
            #expect(VodRecommendedSet.isUntouched(p) == (mask == 0))
        }
    }

    @Test func historyOffNotesFollowPersistence() {
        let noteRows: Set<Kind> = [.hlsRules, .transfer, .local(.seriesTracks)]
        for row in Rules.rows {
            #expect(Rules.historyNote(for: row.id, persistent: true) == nil)
            #expect((Rules.historyNote(for: row.id, persistent: false) != nil) == noteRows.contains(row.id))
        }
    }

    @Test func enrichmentWarningFollowsTheTwoGeneralSwitches() {
        let unanswered = everything()
        #expect(unanswered.onlinePosterMatching && !unanswered.allowsOnlinePosterMatching)
        var p = OnlinePosterConsentFixture.accepting(unanswered)
        for history in [false, true] {
            for online in [false, true] {
                var pending = unanswered
                pending.persistHistory = history
                pending.onlinePosterMatching = online
                let warning = Rules.enrichmentWarning(pending)
                #expect(warning != nil)
                #expect(VodSettingsHelpTexts.cinemaOnlineArtworkNote(pending) == FL("影院在线补全时，也会把来源里影片清理后的片名发送给“在线匹配海报”所列的服务，不发送路径或未处理的文件名。"))
                if history && online {
                    #expect(warning == FL("确认在线匹配海报提示后，才会发送片名。"))
                }
                p.persistHistory = history
                p.onlinePosterMatching = online
                #expect((Rules.enrichmentWarning(p) == nil) == (history && online))
                #expect(VodSettingsHelpTexts.cinemaOnlineArtworkNote(p) != nil)
            }
        }
        p.cinema.onlineEnrichment = false
        #expect(VodSettingsHelpTexts.cinemaOnlineArtworkNote(p) == nil)
        p.cinema.onlineEnrichment = true
        p.setLocalFeature(.cinema, to: false)
        #expect(VodSettingsHelpTexts.cinemaOnlineArtworkNote(p) == nil)
        p.setLocalFeature(.cinema, to: true)
        p.vodEnabled = false
        #expect(VodSettingsHelpTexts.cinemaOnlineArtworkNote(p) == nil)
    }

    @Test func searchFindsTheNewSwitchesButNotTheBareSignInWord() {
        FlayerL10n.$override.withValue(.zhHans) {
            for query in ["TVBox", "追更", "PanSou", "去广告", "影院", "Anime4K"] { // l10n-ignore
                #expect(FlayerSettingsPage.matching(query).contains(.vod))
            }
            #expect(!FlayerSettingsPage.matching("登录").contains(.vod)) // l10n-ignore
            #expect(!VodSettingsHelpTexts.all.contains { $0.contains("登录") }) // l10n-ignore
        }
    }

    @Test func preferenceAwareSettingsSearchHidesDisabledFeatureHits() {
        FlayerL10n.$override.withValue(.zhHans) {
            var p = FlayerPreferences()
            p.vodEnabled = false
            // Master switch off: no 0.7.0 feature keywords or cross-pane rows match.
            #expect(!FlayerSettingsPane.matching("老板键", preferences: p).contains(.input)) // l10n-ignore
            #expect(!FlayerSettingsPane.matching("boss", preferences: p).contains(.input))
            #expect(!FlayerSettingsPage.matching("老板键", preferences: p).contains(.pane(.input))) // l10n-ignore
            #expect(!FlayerSettingsPage.matching("离线预取", preferences: p).contains(.pane(.network))) // l10n-ignore
            #expect(!FlayerSettingsPage.matching("语音对齐", preferences: p).contains(.pane(.subtitles))) // l10n-ignore
            for query in ["追更", "PanSou", "去广告", "影院", "智能列表"] { // l10n-ignore
                #expect(!FlayerSettingsPage.matching(query, preferences: p).contains(.vod), "master off must hide \(query) in settings search")
            }
            // The 影视 page itself stays discoverable by 影视, VOD and TVBox so the user can turn on the master switch.
            for query in ["影视", "VOD", "TVBox"] { // l10n-ignore
                #expect(FlayerSettingsPage.matching(query, preferences: p).contains(.vod), "master off must keep \(query) finding .vod")
            }

            // Master switch on, individual local features still off: cross-pane entries stay hidden, while switches on .vod remain findable.
            p.vodEnabled = true
            #expect(FlayerSettingsPane.matching("老板键", preferences: p).contains(.input)) // l10n-ignore
            #expect(!FlayerSettingsPage.matching("离线预取", preferences: p).contains(.pane(.network))) // l10n-ignore
            #expect(!FlayerSettingsPage.matching("语音对齐", preferences: p).contains(.pane(.subtitles))) // l10n-ignore
            #expect(FlayerSettingsPage.matching("离线预取", preferences: p).contains(.vod)) // l10n-ignore
            #expect(FlayerSettingsPage.matching("语音对齐字幕", preferences: p).contains(.vod)) // l10n-ignore
            // Turning each local switch on makes its cross-pane keyword discoverable.
            p.setLocalFeature(.offlinePrefetch, to: true)
            p.setLocalFeature(.subtitleSync, to: true)
            #expect(FlayerSettingsPage.matching("离线预取", preferences: p).contains(.pane(.network))) // l10n-ignore
            #expect(FlayerSettingsPage.matching("语音对齐", preferences: p).contains(.pane(.subtitles))) // l10n-ignore
        }
    }

    @Test(arguments: [FlayerL10n.Language.zhHans, .zhHant, .en, .de, .ja])
    func everyVisible070SwitchFindsItsPageAcrossLanguages(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            // 1. Master switch off: .vod stays findable by 影视, VOD, TVBox and its own master toggle,
            // while gated 0.7.0 switches are hidden everywhere.
            var masterOff = FlayerPreferences()
            masterOff.vodEnabled = false
            for query in ["影视", "VOD", "TVBox", FL("在侧栏显示“影视”")] { // l10n-ignore
                #expect(FlayerSettingsPage.matching(query, preferences: masterOff).contains(.vod),
                        "\(language.rawValue): master off must find .vod for \(query)")
            }
            let bossTitle = FL("全局老板键")
            #expect(!FlayerSettingsPage.matching(bossTitle, preferences: masterOff).contains(.pane(.input)),
                    "\(language.rawValue): master off must hide \(bossTitle)")
            for row in Rules.rows {
                switch row.id {
                case .vod, .local:
                    #expect(!FlayerSettingsPage.matching(row.title, preferences: masterOff).contains(.vod),
                            "\(language.rawValue): master off must hide \(row.title)")
                default:
                    break
                }
            }

            // 2. Master switch on: every visible 0.7.0 switch finds its own page whether ON or OFF.
            // First check the master switch itself and the boss key switch on .pane(.input).
            var masterOn = FlayerPreferences()
            masterOn.vodEnabled = true
            #expect(FlayerSettingsPage.matching(FL("在侧栏显示“影视”"), preferences: masterOn).contains(.vod),
                    "\(language.rawValue): master on must find .vod by master toggle")
            for bossOn in [false, true] {
                var p = masterOn
                p.setVodOptIn(.bossKey, to: bossOn)
                #expect(FlayerSettingsPage.matching(bossTitle, preferences: p).contains(.pane(.input)),
                        "\(language.rawValue): bossKey=\(bossOn) must find .input for \(bossTitle)")
            }

            // Every VodFeature (except bossKey) and every FlayerLocalFeature switch on .vod:
            // enable its parent (if any), then test with the switch both OFF and ON.
            for row in Rules.rows {
                switch row.id {
                case .vod(let feature):
                    for enabled in [false, true] {
                        var p = masterOn
                        if let parent = feature.parent { p.setVodOptIn(parent, to: true) }
                        p.setVodOptIn(feature, to: enabled)
                        #expect(FlayerSettingsPage.matching(row.title, preferences: p).contains(.vod),
                                "\(language.rawValue): vod.\(feature)=\(enabled) must find .vod for \"\(row.title)\"")
                    }
                case .local(let feature):
                    for enabled in [false, true] {
                        var p = masterOn
                        if let parent = feature.parent { p.setLocalFeature(parent, to: true) }
                        p.setLocalFeature(feature, to: enabled)
                        let pages = FlayerSettingsPage.matching(row.title, preferences: p)
                        #expect(pages.contains(.vod),
                                "\(language.rawValue): local.\(feature)=\(enabled) must find .vod for \"\(row.title)\"")
                        if feature == .offlinePrefetch {
                            #expect(pages.contains(.pane(.network)) == enabled,
                                    "\(language.rawValue): local.offlinePrefetch=\(enabled) network hit for \"\(row.title)\"")
                        }
                        if feature == .subtitleSync {
                            #expect(!pages.contains(.pane(.subtitles)) || enabled,
                                    "\(language.rawValue): local.subtitleSync=false must not hit .subtitles for \"\(row.title)\"")
                        }
                    }
                case .notifications, .showOfflineVolumeTitles, .autoRefreshOnOpen,
                     .preferLocalSourceOverRemote, .showSourceShelves, .onlineEnrichment:
                    var p = everything()
                    #expect(FlayerSettingsPage.matching(row.title, preferences: p).contains(.vod),
                            "\(language.rawValue): child switch \(row.id) must find .vod for \"\(row.title)\"")
                    p.cinema.showOfflineVolumeTitles = false
                    p.cinema.autoRefreshOnOpen = false
                    p.cinema.preferLocalSourceOverRemote = false
                    p.cinema.showSourceShelves = false
                    p.cinema.onlineEnrichment = false
                    #expect(FlayerSettingsPage.matching(row.title, preferences: p).contains(.vod),
                            "\(language.rawValue): child switch \(row.id) when off must still find .vod for \"\(row.title)\"")
                default:
                    break
                }
            }

            // 3. Hidden child sections whose parent switch is off are not found.
            var parentsOff = masterOn
            parentsOff.setLocalFeature(.cinema, to: false)
            parentsOff.setVodOptIn(.skipPoints, to: false)
            #expect(!FlayerSettingsPage.matching(FL("整理文件"), preferences: parentsOff).contains(.vod),
                    "\(language.rawValue): hidden child 整理文件 must not match while cinema is off")
            #expect(!FlayerSettingsPage.matching(FL("跳过片中段"), preferences: parentsOff).contains(.vod),
                    "\(language.rawValue): hidden child 跳过片中段 must not match while skipPoints is off")
        }
    }

    @Test func quickSearchHidesVodURLsWhenMasterSwitchIsOff() throws {
        let vodURL = try #require(VodURLCodec.encode(VodStableIdentity(titleKey: "test-title", episodeNumber: 1, displayName: "时轨之门.m3u8"))) // l10n-ignore
        let webURL = try #require(URL(string: "https://example.invalid/video.mp4"))
        #expect(!QuickSearchView.showsURL(vodURL, vodEnabled: false))
        #expect(QuickSearchView.showsURL(vodURL, vodEnabled: true))
        #expect(QuickSearchView.showsURL(webURL, vodEnabled: false))
    }

    @Test(arguments: FlayerL10n.Language.allCases.filter { $0 != .zhHans })
    func everyNewTextIsInEveryTableWithTheSamePlaceholders(_ language: FlayerL10n.Language) throws {
        let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(language.rawValue).json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        let table = try #require((json as? [String: Any])?["strings"] as? [String: String])
        for key in Self.keys {
            let text = try #require(table[key], "\(language.rawValue) lacks \(key)")
            #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(FlayerLocalizationTests.specifiers(text) == FlayerLocalizationTests.specifiers(key))
            if language != .zhHant { #expect(text != key) }
        }
    }

    @Test(arguments: VodSettingsSample.allCases)
    func aFixtureNeverBuildsTheStore(_ sample: VodSettingsSample) throws {
        let folder = try ArtworkTestSupport.scratchFolder("vod-settings-views")
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                             library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: controller)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.attach(to: session)
        let root: AnyView
        if sample.isPanel {
            root = AnyView(VodHLSRulesSheet(session: session, fixture: sample.panelFixture(), close: {}))
        } else {
            root = AnyView(FlayerSettingsRoot(state: sample.settingsState(session)).flayerTextScaleRoot().flayerHostedRoot())
        }
        let host = NSHostingView(rootView: root.frame(width: sample.size.width, height: sample.size.height))
        host.frame = NSRect(origin: .zero, size: sample.size)
        host.layoutSubtreeIfNeeded()
        #expect(host.bounds.size == sample.size)
        #expect(!session.hasVodLoaded)
        #expect(!session.hasCinemaLoaded)
        #expect(session.offlineIfLoaded == nil)
        #expect(prefs.vodPanSouOwner == nil)
    }

    private static let keys: [String] = [
        "源功能", // l10n-ignore
        "找片", // l10n-ignore
        "片库与本地工具", // l10n-ignore
        "推荐功能", // l10n-ignore
        "已全部开启", // l10n-ignore
        "导入影视源", // l10n-ignore
        "源健康度", // l10n-ignore
        "显示选线理由", // l10n-ignore
        "按源设置网络", // l10n-ignore
        "最低码率", // l10n-ignore
        "先到先显示搜索结果", // l10n-ignore
        "每次搜索最多翻页", // l10n-ignore
        "简繁互通搜索", // l10n-ignore
        "显示成人内容", // l10n-ignore
        "分类浏览", // l10n-ignore
        "检查间隔", // l10n-ignore
        "每 %@ 小时", // l10n-ignore
        "每天", // l10n-ignore
        "每周", // l10n-ignore
        "同时发送系统通知", // l10n-ignore
        "系统通知", // l10n-ignore
        "已允许", // l10n-ignore
        "尚未允许", // l10n-ignore
        "已在系统设置中关闭", // l10n-ignore
        "静默送达", // l10n-ignore
        "当前不可用", // l10n-ignore
        "请求通知权限", // l10n-ignore
        "按剧设置偏好", // l10n-ignore
        "更清晰的线路出现时改用", // l10n-ignore
        "跳过插播广告", // l10n-ignore
        "广告规则", // l10n-ignore
        "编辑广告规则…", // l10n-ignore
        "按剧跳过片头片尾", // l10n-ignore
        "跳过片中段", // l10n-ignore
        "导入与导出跳过点", // l10n-ignore
        "导入跳过点…", // l10n-ignore
        "导出跳过点…", // l10n-ignore
        "Flayer 跳过点.json", // l10n-ignore
        "导入跳过点？", // l10n-ignore
        "导入", // l10n-ignore
        "自动播放下一集", // l10n-ignore
        "按剧记住倍速", // l10n-ignore
        "为单部影视选择 Anime4K", // l10n-ignore
        "按剧记住音轨与字幕", // l10n-ignore
        "网盘资源（PanSou）", // l10n-ignore
        "PanSou 服务地址", // l10n-ignore
        "清除地址", // l10n-ignore
        "PanSou 登录", // l10n-ignore
        "无需登录", // l10n-ignore
        "有效期至 %@", // l10n-ignore
        "关注的创作者与订阅链接", // l10n-ignore
        "默认显示方式", // l10n-ignore
        "货架", // l10n-ignore
        "海报墙", // l10n-ignore
        "显示离线磁盘上的影片", // l10n-ignore
        "打开影院时刷新来源", // l10n-ignore
        "同一部有多份时优先本地", // l10n-ignore
        "显示按来源分组的货架", // l10n-ignore
        "在线补全海报与资料", // l10n-ignore
        "自动识别", // l10n-ignore
        "单段广告最长", // l10n-ignore
        "每集最多去掉", // l10n-ignore
        "来源规则", // l10n-ignore
        "删除这条规则", // l10n-ignore
        "添加规则…", // l10n-ignore
        "添加来源规则", // l10n-ignore
        "来源地址", // l10n-ignore
        "识别成对的 CUE-OUT / CUE-IN 标记", // l10n-ignore
        "精确广告路径", // l10n-ignore
        "识别成对的 CUE 标记", // l10n-ignore
        "%@ 条精确路径", // l10n-ignore
        "删除|hlsRule", // l10n-ignore
        "一次开启“先到先显示搜索结果”“显示选线理由”“按剧跳过片头片尾”“按剧记住倍速”四项。不会添加任何源，也不会关闭你已开启的功能。", // l10n-ignore
        "可以从 TVBox 配置或影视源列表文件导入源。只接入能直接访问的苹果CMS 接口；需要运行脚本的站点会被跳过，并在导入结果里列出。", // l10n-ignore
        "按你设定的间隔重新下载订阅地址里的源列表，并更新由它导入的源。", // l10n-ignore
        "记录每个源的成功与失败次数，并用于自动选线排序。连续失败 3 次的源会被自动停用，依次在 30 分钟、24 小时和 7 天后自动重试，也可以在源列表里立即恢复。", // l10n-ignore
        "在影视详情和播放器的线路面板里显示每条线路的得分，以及没有被选中的原因。", // l10n-ignore
        "可以在源的“源设置…”里为单个源设置 User-Agent、DoH 和代理。", // l10n-ignore
        "自动选线时跳过清晰度低于此值的线路。还没测出清晰度的线路也不会被自动选中。", // l10n-ignore
        "自动选线时跳过码率低于此值的线路。还没测出码率的线路也不会被自动选中。", // l10n-ignore
        "哪个源先返回就先显示它的结果，不等所有源都返回。", // l10n-ignore
        "每个源最多读取这么多页结果。单个源可以在“源设置…”里另设。", // l10n-ignore
        "同时用简体和繁体关键词搜索，例如搜“雾港的回声”也能找到“霧港的回聲”。", // l10n-ignore
        "关闭时，标为成人的源和结果都不显示。打开后不再过滤。", // l10n-ignore
        "影视页出现“分类”，可以按源的分类、年份和类型浏览。", // l10n-ignore
        "影视页搜索前显示 Bangumi 的放送表和热门榜。开启后会连接 Bangumi，不发送你的搜索或观看记录。", // l10n-ignore
        "在影视详情点“追更”后，Flayer 会按检查间隔在后台向你启用的影视源查询新的一集，有更新时显示在首页“剧集更新”。只保存片名、年份和看到第几集。", // l10n-ignore
        "有剧集更新时同时发送系统通知。同一次更新只通知一次。", // l10n-ignore
        "系统设置中已关闭 Flayer 的通知，剧集更新仍会显示在首页。", // l10n-ignore
        "当前无法使用系统通知，剧集更新仍会显示在首页。", // l10n-ignore
        "在“追更偏好…”里为每部剧指定偏好的源、线路和最低清晰度；漏掉的集补上时也会提醒。", // l10n-ignore
        "打开后，可在“追更偏好…”里让某部剧从下一集起自动改用更清晰的线路：因清晰度更高而排到第一时，播放时提示一次；测速后本来就排第一时直接使用，不提示。只换线路，不下载。", // l10n-ignore
        "可以追更还没有开播的剧，源里一出现就提醒。", // l10n-ignore
        "播放影视时识别并跳过插在正片里的广告片段。只在能确定是广告时跳过，拿不准时不跳。", // l10n-ignore
        "播放影视时，在“跳过”菜单里标记片头结束和片尾开始的位置，同一部剧的其他集会自动跳过；跳过时左上角会提示，可以撤销。", // l10n-ignore
        "还可以标记片中的一段，例如每集中间固定出现的插段。", // l10n-ignore
        "把跳过点存成 JSON 文件，或从文件导入。导入时，文件里的剧会替换本机已有的同剧跳过点。", // l10n-ignore
        "一集播完后显示 5 秒倒计时，然后播放下一集。", // l10n-ignore
        "记住你为每部剧选择的倍速，播放同一部剧的其他集时自动套用。", // l10n-ignore
        "在播放器检查器的“画面”页为正在播放的影视单独选择 Anime4K 档位。全局设置在“画面”设置里。", // l10n-ignore
        "按剧记住你手动选择的音轨与主字幕语言，播放同一部剧的其他集时自动选择。只记语言，不记文件路径。", // l10n-ignore
        "播放历史已关闭，广告规则只保存到退出 Flayer 为止。", // l10n-ignore
        "播放历史已关闭，这项设置暂时不起作用。", // l10n-ignore
        "“跳过片中段”关闭时，导出的文件不含片中段。", // l10n-ignore
        "文件里的剧会替换本机已有的同剧跳过点，其他剧不变。", // l10n-ignore
        "在影视详情按片名搜索你自己部署的 PanSou 服务，只列出夸克分享。装有 QuarkFS 并允许播放器转存时，经你确认后可以存到你的夸克网盘并直接播放；也可以交给夸克 App 自己保存。", // l10n-ignore
        "填写你自己部署的 PanSou 服务地址。只支持 HTTPS；本机上的服务可以用 http://127.0.0.1。", // l10n-ignore
        "用户名和密码只发送给这个 PanSou 服务。Flayer 不保存密码，只把服务返回的凭据存在钥匙串里。", // l10n-ignore
        "影视页出现“创作者”，可以记录创作者的主页，并订阅任意 RSS 或 Atom 链接。刷新时只连接你添加的地址；Flayer 不预置任何订阅。", // l10n-ignore
        "侧栏出现“影院”，把本地文件夹、外接磁盘和已连接的网盘文件夹里的影片放在一起浏览。扫描只读取文件，不会改动它们。", // l10n-ignore
        "外接磁盘断开后，它上面的影片仍留在影院里并标为离线。", // l10n-ignore
        "每次打开影院都重新扫描来源，会列出已连接网盘里的文件夹。", // l10n-ignore
        "同一部影片同时在本地和网盘上时，优先播放本地的一份。", // l10n-ignore
        "在货架视图底部按来源各列一排。", // l10n-ignore
        "本地没有 NFO 或海报时，把清理后的片名发送给“在线匹配海报”所列的服务，查找海报与简介。", // l10n-ignore
        "需要同时开启“通用”设置里的“记录播放历史与媒体库”和“在线匹配海报”，这一项才会生效。", // l10n-ignore
        "在影院本地来源的“…”菜单里改名和移动文件。执行前先预览，执行后可以撤回；不会删除任何文件。", // l10n-ignore
        "分析本地视频的语音，算出外挂字幕的整体偏移，另存为新字幕。只在本机计算。", // l10n-ignore
        "按条件从媒体库和播放历史生成播放列表，在“文件”菜单和检查器的“播放列表”页打开。", // l10n-ignore
        "把 WebDAV 上接下来的几集整份存到本机，断网时也能播放。只对你在服务器设置里允许整份存到本机的服务器生效。", // l10n-ignore
        "在本地剧集的标题详情页分析几集的声音，找出共同的片头和片尾。结果只供查看，暂时不能保存为跳过点。", // l10n-ignore
        "榜单、PanSou 与订阅链接只连接你开启或添加的地址。", // l10n-ignore
        "影院在线补全时，也会把来源里影片清理后的片名发送给“在线匹配海报”所列的服务，不发送路径或未处理的文件名。", // l10n-ignore
        "没有来源规则时，Flayer 只在广告段与正片明显分开、且总时长不超过下面两个上限时才跳过。拿不准时不跳。", // l10n-ignore
        "为某个来源明确指定要跳过的内容。有来源规则时，这个来源只按规则跳过。", // l10n-ignore
        "播放历史已关闭，这里的规则只保存到退出 Flayer 为止。", // l10n-ignore
        "每行一条，以 / 开头。路径只保存校验值，保存后无法再查看原文。", // l10n-ignore
        "还没有来源规则", // l10n-ignore
        "自动识别不够准时，可以为某个来源单独添加规则。", // l10n-ignore
        "无法读取广告规则", // l10n-ignore
        "请稍后重试。", // l10n-ignore
        "删除“%@”的来源规则？", // l10n-ignore
        "这条规则里的路径无法再查看，删除后需要重新填写。", // l10n-ignore
        "自动识别，另有 %@ 条来源规则", // l10n-ignore
        "已导出 %@ 部剧的跳过点。", // l10n-ignore
        "没有可导出的跳过点。", // l10n-ignore
        "新增 %@ 部，替换 %@ 部，未变 %@ 部。", // l10n-ignore
        "无法读取这个文件。", // l10n-ignore
        "无法保存文件。", // l10n-ignore
        "这个文件不是可用的 Flayer 跳过点文件。", // l10n-ignore
        "这个跳过点文件来自更新版本的 Flayer，当前版本无法读取。", // l10n-ignore
        "文件太大：一次最多导入 1024 部剧。", // l10n-ignore
        "文件里有片中段，请先开启“跳过片中段”再导入。", // l10n-ignore
        "无法写入，请重试。", // l10n-ignore
        "无法保存设置，请重试。", // l10n-ignore
        "已开启推荐功能", // l10n-ignore
        "无法读取追更设置。", // l10n-ignore
        "无法保存检查间隔，请重试。", // l10n-ignore
        "无法更改系统通知设置，请重试。", // l10n-ignore
        "连接正常。", // l10n-ignore
        "连接正常。这个服务不需要登录。", // l10n-ignore
        "连接正常。这个服务需要登录，请在下面填写用户名和密码。", // l10n-ignore
        "PanSou 没有接受这组用户名和密码。", // l10n-ignore
        "请填写用户名和密码。", // l10n-ignore
        "已登录 PanSou", // l10n-ignore
        "已用 %@，共 %@ 集", // l10n-ignore
        "无法保存广告规则，请重试。", // l10n-ignore
        "请打开“识别成对的 CUE-OUT / CUE-IN 标记”，或至少填写一条路径。", // l10n-ignore
        "最多只能有 64 条来源规则。", // l10n-ignore
        "一条规则最多 256 条路径。", // l10n-ignore
        "已经有这个来源的规则。", // l10n-ignore
        "来源地址只能是 http 或 https 的主机地址，不能带路径；每条路径以 / 开头，不能含 ? 或 #。", // l10n-ignore
    ]
}
