import AppKit
import SwiftUI

// The source manager and its sub-pages (UI spec 1.5, 1.6; vod-sources 11.4). The state comes from a fixture; no store, address or network is touched.
extension FlayerRenderSurfaces {
    private static let vodSourcesPanelSize = CGSize(width: 520, height: 560)
    /// The settings window's default size; the full page shares the features-off capture.
    private static let vodSettingsDefaultSize = CGSize(width: 860, height: 620)
    /// The window at its smallest width, where the badges and notes of a row wrap.
    private static let vodSettingsNarrowSize = CGSize(width: 720, height: 1900)
    /// The clock of the pictures: the words that count time ("23小时后重试") read from it.
    private static let vodSourcesNow = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private static func vodManagedSource(_ name: String, _ host: String, enabled: Bool = true) -> VodSource {
        VodSource(name: name, baseURL: URL(string: "https://\(host).example.invalid")!, enabled: enabled)
    }

    /// 示例源 A (available, 120 ms), B (a test running), C (switched off, its last test timed out).
    static func vodManagerFixture(vodEnabled: Bool = true) -> VodSourceManagerFixture {
        let a = vodManagedSource("示例源 A", "a"), b = vodManagedSource("示例源 B", "b"), c = vodManagedSource("示例源 C", "c", enabled: false)  // l10n-ignore
        return VodSourceManagerFixture(sources: [a, b, c], states: [a.id: .finished(.reachable(latencyMs: 120)), b.id: .testing, c.id: .finished(.timeout)],
                                       vodEnabled: vodEnabled)
    }

    // MARK: Fixtures of the 0.7.0 pictures

    /// The master switch off: the sources, and none of the entrances.
    static func vodMasterOffFixture() -> VodSourceManagerFixture {
        VodSourceManagerFixture(sources: vodManagerFixture().sources, vodEnabled: false)
    }

    /// The switches of a picture: the master switch and the ones the picture is about.
    private static func vodFeatures(health: Bool = false, importing: Bool = false, feeds: Bool = false, search: Bool = false, network: Bool = false,
                                    adultFilter: Bool = false, unreadable: Bool = false) -> VodSourceManagerFeatures {
        VodSourceManagerFeatures(vodEnabled: true, health: health, importing: importing, feeds: feeds, perSourceSearch: search, network: network,
                                 adultFilterActive: adultFilter, policiesUnreadable: unreadable)
    }

    private static let vodAllFeatures = vodFeatures(health: true, importing: true, feeds: true, search: true, network: true, adultFilter: true)

    private static func vodFourSources() -> [VodSource] {
        [vodManagedSource("示例源 A", "a"), vodManagedSource("示例源 B", "b"), vodManagedSource("示例源 C", "c"), vodManagedSource("示例源 D", "d")]  // l10n-ignore
    }

    static func vodHealthFixture() -> VodSourceManagerFixture {
        let sources = vodFourSources()
        let (a, b, c) = (sources[0].id, sources[1].id, sources[2].id)
        var fixture = VodSourceManagerFixture(sources: sources, features: vodFeatures(health: true), now: vodSourcesNow)
        fixture.healthModels = [
            a: .init(state: .record(percent: 96, consecutiveFailures: 0, lastFailure: nil, lastFailureAt: nil)),
            b: .init(state: .autoPaused(retryAt: vodSourcesNow.addingTimeInterval(23 * 3600 + 1200), probing: false, consecutiveFailures: 3,
                                        lastFailure: .timeout, lastFailureAt: nil)),
            c: .init(state: .record(percent: 71, consecutiveFailures: 1, lastFailure: .unreachable, lastFailureAt: nil)),
        ]
        return fixture
    }

    /// Two sources the adult filter hides: one by its flag, one by its name.
    static func vodHiddenFixture(expanded: Bool) -> VodSourceManagerFixture {
        let visible = Array(vodFourSources().prefix(3))
        var flagged = vodManagedSource("示例源 H", "h"), named = vodManagedSource("成人示例源 N", "n")  // l10n-ignore
        flagged.adult = true
        named.adult = false
        var fixture = VodSourceManagerFixture(sources: visible, features: vodFeatures(search: true, adultFilter: true), now: vodSourcesNow)
        fixture.hidden = [flagged, named]
        fixture.hiddenReasons = [flagged.id: .flag, named.id: .nameMatch]
        fixture.hiddenExpanded = expanded
        return fixture
    }

    static func vodNetworkFixture() -> VodSourceManagerFixture {
        let sources = Array(vodFourSources().prefix(3))
        var fixture = VodSourceManagerFixture(sources: sources, features: vodFeatures(network: true, unreadable: true), now: vodSourcesNow)
        fixture.network = [sources[0].id: .active, sources[1].id: .paused(.sourceChanged)]
        return fixture
    }

    static func vodAllFixture() -> VodSourceManagerFixture {
        var sources = vodFourSources()
        sources[1].origin = .importedConfig
        sources[1].publicNetworkOnly = true
        let feedID = UUID(uuidString: "00000000-0000-0000-0000-0000000000F1")!
        sources[2].origin = .feed(feedID)
        sources[2].publicNetworkOnly = true
        var fixture = VodSourceManagerFixture(sources: sources, features: vodAllFeatures, now: vodSourcesNow)
        fixture.states = [sources[0].id: .finished(.reachable(latencyMs: 120))]
        fixture.healthModels = [sources[0].id: .init(state: .record(percent: 96, consecutiveFailures: 0, lastFailure: nil, lastFailureAt: nil))]
        fixture.exportNote = VodSourceManagerRules.exportDone(fileName: VodSourceManagerRules.exportFileName)
        let day: TimeInterval = 86400
        func feed(_ n: Int, host: String, refreshing: Bool = false, failure: VodHealthCause? = nil, success: Date?, note: VodFeedNote? = nil) -> VodSourceFeedRow {
            VodSourceFeedRow(id: n == 1 ? feedID : UUID(uuidString: "00000000-0000-0000-0000-0000000000F\(n)")!,
                             address: "https://\(host).example.invalid/list.json", host: host + ".example.invalid", intervalDays: 3, lastSuccess: success,
                             lastFailure: failure, nextCheck: vodSourcesNow.addingTimeInterval(day), memberCount: 12 - n, isRefreshing: refreshing, note: note)
        }
        fixture.feeds = [
            feed(1, host: "lists-a", success: vodSourcesNow.addingTimeInterval(-3600), note: VodFeedNote(kind: .subscribed(added: 5))),
            feed(2, host: "lists-b", refreshing: true, success: vodSourcesNow.addingTimeInterval(-day)),
            feed(3, host: "lists-c", failure: .timeout, success: nil),
        ]
        return fixture
    }

    private static func vodSampleConfig() -> String {
        // l10n-ignore: the pasted configuration of the picture is a fictional file, not interface text.
        "{\"sites\": [{\"key\": \"demo1\", \"name\": \"示例站点一\", \"type\": 1, \"api\": \"https://a.example.invalid/api.php/provide/vod\"},\n {\"key\": \"demo2\", \"name\": \"示例站点二\", \"type\": 3, \"api\": \"csp_Demo\"}]}"  // l10n-ignore
    }

    private static func vodImportFixture(_ draft: VodImportDraft) -> VodSourceManagerFixture {
        var fixture = VodSourceManagerFixture(sources: Array(vodFourSources().prefix(3)), features: vodFeatures(importing: true, feeds: true), now: vodSourcesNow)
        fixture.subpage = .importConfig
        fixture.importDraft = draft
        return fixture
    }

    private static func vodResultFixture(_ summary: VodImportSummary) -> VodSourceManagerFixture {
        var fixture = VodSourceManagerFixture(sources: Array(vodFourSources().prefix(3)), features: vodFeatures(importing: true), now: vodSourcesNow)
        fixture.subpage = .importResult(summary)
        return fixture
    }

    private static let vodResultSummary = VodImportSummary(
        added: 3, existing: 1, hiddenAdult: 1,
        skipped: [.init(ordinal: 2, name: "示例站点二", reason: .scriptOrPlugin), .init(ordinal: 5, name: "示例站点五", reason: .notDirectCMS),  // l10n-ignore
                  .init(ordinal: 7, name: nil, reason: .duplicate), .init(ordinal: 9, name: nil, reason: .malformed)])
    private static let vodResultNoneSummary = VodImportSummary(
        added: 0, existing: 0, hiddenAdult: 0,
        skipped: [.init(ordinal: 1, name: "示例站点一", reason: .scriptOrPlugin), .init(ordinal: 2, name: nil, reason: .unsupportedProtocol),  // l10n-ignore
                  .init(ordinal: 3, name: nil, reason: .xmlNotSupported)])

    /// The page of the settings of one source: the source, how its network settings stand, the draft, and what the page says.
    private static func vodSettingsFixture(source: VodSource, others: [VodSource] = [], state: VodSourceNetworkState = .normal,
                                           draft: VodSourceSettingsDraft?, status: VodSourceSettingsStatus = .init()) -> VodSourceManagerFixture {
        var fixture = VodSourceManagerFixture(sources: [source] + others, features: vodAllFeatures, now: vodSourcesNow)
        fixture.subpage = .sourceSettings(source.id)
        fixture.settingsNetworkState = state
        fixture.settingsDraft = draft
        fixture.settingsStatus = status
        return fixture
    }

    /// The narrow column's picture: keep complete sets of badges beside an unabridged host or wrap them together underneath.
    static func vodNarrowFixture() -> VodSourceManagerFixture {
        var fixture = vodAllFixture()
        let ids = fixture.sources.map(\.id)
        fixture.healthModels = [
            ids[0]: .init(state: .record(percent: 96, consecutiveFailures: 0, lastFailure: nil, lastFailureAt: nil)),
            ids[1]: .init(state: .autoPaused(retryAt: vodSourcesNow.addingTimeInterval(23 * 3600 + 1200), probing: false, consecutiveFailures: 3,
                                             lastFailure: .timeout, lastFailureAt: nil)),
            ids[2]: .init(state: .record(percent: 71, consecutiveFailures: 1, lastFailure: .unreachable, lastFailureAt: nil)),
        ]
        fixture.network = [ids[0]: .active, ids[1]: .paused(.sourceChanged)]
        var flagged = vodManagedSource("示例源 H", "h"), named = vodManagedSource("成人示例源 N", "n")  // l10n-ignore
        flagged.adult = true
        named.adult = false
        fixture.hidden = [flagged, named]
        fixture.hiddenReasons = [flagged.id: .flag, named.id: .nameMatch]
        fixture.hiddenExpanded = true
        return fixture
    }

    private static let vodSampleAgent = "Flayer-Sample/1.0"

    // MARK: Surfaces

    private static func vodSourcesPanel(_ name: String, fixture: VodSourceManagerFixture, note: String,
                                        size panelSize: CGSize? = nil) -> FlayerRenderSurface {
        let size = panelSize ?? vodSourcesPanelSize
        return .init(name: name, group: "panel", size: size) { env in
            var built = titledWindow(env, title: FL("影视源"), size: size, hidesTitle: true) {
                VodSourceManagerSheet(session: env.session, focusAddress: false, fixture: fixture, heightOverride: size.height, close: {})
                    .tint(FlayerPalette.accent).flayerTextScaleRoot()
            }
            built.notes.append(note)
            built.notes.append("Fixture sources and test results; no store, address or network was used.")
            return built
        }
    }

    /// Two real source-manager panels at shipping width so a long badge is not given the space of a double-width row.
    private static let vodPlaybackHealthSize = CGSize(width: 1041, height: 850)
    private static let vodPlaybackHealthComparison = FlayerRenderSurface(
        name: "vod-sources-panel-playback-health", group: "panel", size: vodPlaybackHealthSize) { env in
            let sources = vodFourSources() + [vodManagedSource("示例源 E", "e"), vodManagedSource("示例源 F", "f")] // l10n-ignore
            let paused = VodSourceHealthModel.State.autoPaused(retryAt: vodSourcesNow.addingTimeInterval(23 * 3600),
                probing: false, consecutiveFailures: 3, lastFailure: .timeout, lastFailureAt: nil)
            var left = VodSourceManagerFixture(sources: Array(sources.prefix(3)), features: vodFeatures(health: true), now: vodSourcesNow)
            left.states = [sources[0].id: .finished(.reachable(latencyMs: 120))]
            left.healthModels = [
                sources[1].id: .init(state: .record(percent: 75, consecutiveFailures: 0, lastFailure: nil, lastFailureAt: nil)),
                sources[2].id: .init(state: .playbackOnly, playback: .openFailure)]
            var right = VodSourceManagerFixture(sources: Array(sources.suffix(3)), features: vodFeatures(health: true), now: vodSourcesNow)
            right.healthModels = [sources[3].id: .init(state: .playbackOnly, playback: .stall),
                                  sources[4].id: .init(state: paused), sources[5].id: .init(state: paused, playback: .openFailure)]
            var built = titledWindow(env, title: FL("影视源"), size: vodPlaybackHealthSize, hidesTitle: true) {
                HStack(spacing: 0) {
                    VodSourceManagerSheet(session: env.session, focusAddress: false, fixture: left, heightOverride: vodPlaybackHealthSize.height, close: {})
                    Divider().frame(width: 1)
                    VodSourceManagerSheet(session: env.session, focusAddress: false, fixture: right, heightOverride: vodPlaybackHealthSize.height, close: {})
                }.tint(FlayerPalette.accent).flayerTextScaleRoot()
            }
            built.notes.append("Left A/B/C: healthy (120 ms), catalogue record (75%), playback open failed. Right D/E/F: playback stalled, paused, paused plus playback open failed. Synthetic fixtures; no network.")
            return built
        }

    static let vodSources: [FlayerRenderSurface] = [
        vodPlaybackHealthComparison,
        vodSourcesPanel("vod-sources-panel", fixture: vodManagerFixture(),
                        note: "Three sources: A available (120 ms), B testing, C switched off after a time-out; the add section is empty."),
        vodSourcesPanel("vod-sources-panel-empty", fixture: VodSourceManagerFixture(sources: [], draft: VodSourceDraft(address: "示例", name: "", addressVisited: true)),  // l10n-ignore
                        note: "No source: the one-line note, and the address field outlined with the format error under it."),
        vodSettingsSurface("settings-vod", size: vodSettingsDefaultSize, fixture: vodManagerFixture(),
                           note: "The VOD page at the settings window's default size, with the switch on and the three fixture sources; the page scrolls, so the add section and the privacy note are below this picture."),
        vodSettingsCapture(.featuresOff, named: "settings-vod-full"),
        vodSourcesPanel("vod-sources-panel-health", fixture: vodHealthFixture(),
                        note: "Health switch on at a fixed clock. A: 96 % (neutral). B: paused, retry in 23 hours, a note with the three failures and the cause. C: 71 % with one failure (warning). D: no record, no badge. The menu of a paused row (立即恢复) is a menu and is covered by unit tests."), // l10n-ignore
        vodSourcesPanel("vod-sources-panel-hidden", fixture: vodHiddenFixture(expanded: false),
                        note: "The adult filter is in force; two sources are hidden and the 已隐藏 row is collapsed."), // l10n-ignore
        vodSourcesPanel("vod-sources-panel-hidden-open", fixture: vodHiddenFixture(expanded: true),
                        note: "The same, expanded: one source hidden by its flag, one by its name (the reason is under each).", size: CGSize(width: 520, height: 720)),
        vodSourcesPanel("vod-sources-panel-network", fixture: vodNetworkFixture(),
                        note: "The damaged-settings banner with 重置所有网络设置…; A has the 网络设置 badge, B says its settings are not in force and why (the address changed). The alert of the reset is an NSAlert and is covered by unit tests."), // l10n-ignore
        vodSourcesPanel("vod-sources-panel-all", fixture: vodAllFixture(),
                        note: "Every switch on: sources with their origin, the add section, 导入与导出 with the line of the last export, and 源列表订阅 with three subscriptions (normal and with its result row, refreshing, failed).", // l10n-ignore
                        size: CGSize(width: 520, height: 1500)),
        vodSourcesPanel("vod-sources-panel-master-off", fixture: vodMasterOffFixture(),
                        note: "The master switch is off: no badge or new entrance, 全部测试 is disabled and says why."), // l10n-ignore
        vodSourcesPanel("vod-sources-import-address", fixture: vodImportFixture(VodImportDraft(mode: .address, address: "https://lists.example.invalid/tvbox.json")),
                        note: "S3, the address way, the address filled in.", size: CGSize(width: 520, height: 460)),
        vodSourcesPanel("vod-sources-import-json", fixture: vodImportFixture(VodImportDraft(mode: .json, json: vodSampleConfig())),
                        note: "S3, the pasted-JSON way with a fictional configuration.", size: CGSize(width: 520, height: 460)),
        vodSourcesPanel("vod-sources-import-busy", fixture: vodImportFixture(VodImportDraft(mode: .address, address: "https://lists.example.invalid/tvbox.json", isBusy: true)),
                        note: "S3 while the configuration is read: the address that was sent is shown as a plain row, the way choice and the file button are disabled, 取消 stays.", size: CGSize(width: 520, height: 460)), // l10n-ignore
        vodSourcesPanel("vod-sources-import-error", fixture: vodImportFixture(VodImportDraft(
            mode: .address, address: "https://lists.example.invalid/tvbox.json",
            error: VodSourceManagerRules.supplyErrorText(VodSupplyError.invalidConfig, context: .importConfig))),
                        note: "S3 after a refusal (.invalidConfig): the status line says it.", size: CGSize(width: 520, height: 460)),
        vodSourcesPanel("vod-sources-import-result", fixture: vodResultFixture(vodResultSummary),
                        note: "S4: three added, one already there, four skipped (two with the name of the site, two with the position only), one adult source hidden.",
                        size: CGSize(width: 520, height: 560)),
        vodSourcesPanel("vod-sources-import-result-none", fixture: vodResultFixture(vodResultNoneSummary),
                        note: "S4 when nothing could be imported: the three skipped sites with their reasons.", size: CGSize(width: 520, height: 400)),
        vodSourcesPanel("vod-sources-feed-add", fixture: {
            var fixture = VodSourceManagerFixture(sources: Array(vodFourSources().prefix(3)), features: vodFeatures(importing: true, feeds: true), now: vodSourcesNow)
            fixture.subpage = .addFeed
            fixture.feedDraft = VodFeedDraft(address: "https://lists.example.invalid/tvbox.json", days: 7)
            return fixture
        }(), note: "S6: the list address filled in, the interval 7 days.", size: CGSize(width: 520, height: 380)),
        vodIntervalSurface,
        vodSourcesPanel("vod-sources-settings", fixture: {
            let source = vodManagedSource("示例源 A", "a")  // l10n-ignore
            var draft = VodSourceSettingsDraft(timeout: 10, pages: 5, adult: false, userAgent: vodSampleAgent, route: .doh,
                                               resolver: "https://dns.example.invalid/dns-query", resolverBootstrapIP: "192.0.2.1")
            draft.proxy = ""
            return vodSettingsFixture(source: source, draft: draft, status: .init(test: .available(milliseconds: 210)))
        }(), note: "S8 with the three sections: a hand-typed source, DoH chosen with its two addresses, the last test 210 ms. The draft differs from the stored values, so 保存 is on.", // l10n-ignore
                        size: CGSize(width: 520, height: 1180)),
        vodSourcesPanel("vod-sources-settings-imported", fixture: {
            var source = vodManagedSource("示例源 A", "a")  // l10n-ignore
            source.origin = .importedConfig
            source.publicNetworkOnly = true
            return vodSettingsFixture(source: source, draft: VodSourceSettingsDraft(userAgent: vodSampleAgent))
        }(), note: "S8 of an imported source: the way of connecting is disabled and the note says only the User-Agent can be changed.",
                        size: CGSize(width: 520, height: 1180)),
        vodSourcesPanel("vod-sources-settings-changed", fixture: {
            let source = vodManagedSource("示例源 A", "a")  // l10n-ignore
            return vodSettingsFixture(source: source, state: .sourceChanged,
                                      draft: VodSourceSettingsDraft(userAgent: vodSampleAgent, route: .proxy, proxy: "http://192.0.2.1:8080"))
        }(), note: "S8 when the address of the source changed: the warning at the head of the network section and the old values filled in; 保存 binds them to the new address.", // l10n-ignore
                        size: CGSize(width: 520, height: 1180)),
        vodSourcesPanel("vod-sources-settings-error", fixture: {
            let source = vodManagedSource("示例源 A", "a")  // l10n-ignore
            let error = VodNetworkPolicyError.invalidProxy
            return vodSettingsFixture(source: source, draft: VodSourceSettingsDraft(route: .proxy, proxy: "proxy.example.invalid"),
                                      status: .init(fieldError: error, message: VodSourceSettingsRules.networkErrorText(error)))
        }(), note: "S8 after a refusal: the proxy address written as a name; the field is outlined in the warning colour and the sentence stands under it (not repeated in the status line).",
                        size: CGSize(width: 520, height: 1180)),
        vodSettingsSurface("settings-vod-sources-narrow", size: vodSettingsNarrowSize, fixture: vodNarrowFixture(),
                           note: "The settings window at its smallest width with every switch on: source A has two badges (health, network), B is paused with its network settings not in force (the badges flow under the host and the note wraps), C shows a failure note, and the two hidden sources show their wrapped captions; the subscriptions follow."),
    ]

    /// S7 is a pop-over, a window of its own that the offscreen renderer cannot capture: its content view is drawn on its own.
    private static let vodIntervalSurface = FlayerRenderSurface(
        name: "vod-sources-feed-interval", group: "panel") { env in
            let hosting = env.host(
                VodSourceIntervalPopover(days: 7, apply: { _ in nil })
                    .background(FlayerPalette.Surface.background)
                    .tint(FlayerPalette.accent).flayerTextScaleRoot())
            hosting.sizingOptions = [.intrinsicContentSize]
            let size = hosting.fittingSize
            var built = FlayerRenderBuilt(view: hosting)
            built.size = CGSize(width: ceil(size.width), height: ceil(size.height))
            built.notes.append("The content view of the interval pop-over drawn on its own (a real pop-over is a separate window the offscreen renderer cannot capture); the arrow is not drawn.")
            return built
        }

    private static func vodSettingsSurface(_ name: String, size: CGSize, fixture: VodSourceManagerFixture, note: String) -> FlayerRenderSurface {
        .init(name: name, group: "settings", size: size) { env in
            var built = titledWindow(env, title: FL("Flayer 设置"), size: size) {
                let state = FlayerSettingsState(session: env.session)
                let _ = {
                    state.selection = .vod
                    state.vodFixture = fixture
                }()
                FlayerSettingsRoot(state: state)
            }
            built.notes.append(note)
            built.notes.append("No store or preference was read for the list.")
            return built
        }
    }

    static func resetVodSources(_ session: FlayerSession) {}
}
