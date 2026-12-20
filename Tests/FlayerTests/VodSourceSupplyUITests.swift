import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

#if DEBUG
/// The source manager's operations against a real `VodStore` on a temporary library and preferences (no network, no session window).
@MainActor
@Suite("VOD source manager on a real store")
struct VodSourceSupplyUITests {
    private func make(_ folder: URL, healthOn: Bool = true) -> (VodStore, FlayerPreferencesStore) {
        let p = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("media.sqlite"))
        p.value.vodEnabled = true
        p.value.vodSupply.options.healthEnabled = healthOn
        let store = VodStore(preferences: { p }, library: library, client: VodCMSClient(), automaticSourceMaintenance: false)
        return (store, p)
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-vodsupplyui-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func inChinese<T>(_ body: () throws -> T) rethrows -> T { try FlayerL10n.$override.withValue(.zhHans) { try body() } }

    // MARK: 立即恢复

    @Test func restoringAnAutoPausedSourceClearsThePauseAndTheMarkBecomesTheSuccessRate() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, prefs) = make(dir)
        let source = try store.addSource(address: "https://a.example.invalid", name: "示例源 A", testImmediately: false)  // l10n-ignore
        var health = VodSourceHealth()
        let now = Date()
        for _ in 0..<3 { health.record(.timeout, at: now) }
        prefs.value.vodSupply.health[source.id] = health
        let paused = try #require(VodSourceHealthModel.make(sourceID: source.id, in: store))
        guard case .autoPaused = paused.state else { Issue.record("expected the paused state"); return }
        let features = VodSourceManagerFeatures.make(prefs.value)
        let before = VodSourceManagerRules.rows(sources: store.sources, states: [:], features: features, health: [source.id: paused], network: [:],
                                                hidden: false, errors: [:])[0]
        #expect(before.offersRestore && VodSourceManagerRules.menu(for: before).map(\.action).contains(.restore))

        #expect(VodSourceManagerOperations.restore(id: source.id, store: store) == nil)

        #expect(store.sourceHealth[source.id]?.retryAt == nil)
        let after = try #require(VodSourceHealthModel.make(sourceID: source.id, in: store))
        guard case .record(_, let failures, _, _) = after.state else { Issue.record("the pause is still there"); return }
        #expect(failures == 0, "the failures in a row are cleared, the totals stay")
        let row = VodSourceManagerRules.rows(sources: store.sources, states: [:], features: features, health: [source.id: after], network: [:],
                                             hidden: false, errors: [:])[0]
        #expect(!row.offersRestore && !VodSourceManagerRules.menu(for: row).map(\.action).contains(.restore))
    }

    @Test func aRestoreThatFailsGivesTheRowItsText() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, _) = make(dir)
        inChinese {
            #expect(VodSourceManagerOperations.restore(id: UUID(), store: store) == "这个源已不存在。")
        }
        // The health switch was switched off in another window: nothing is shown, the item is about to go.
        let (off, _) = make(dir, healthOn: false)
        #expect(VodSourceManagerOperations.restore(id: UUID(), store: off) == nil)
    }

    // MARK: 重置所有网络设置

    @Test func theResetAsksFirstAndClearsTheDamagedTableOnlyOnYes() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (_, prefs) = make(dir)
        prefs.value.vodSourcePolicies = .unreadable
        #expect(VodSourceManagerFeatures.make(prefs.value).policiesUnreadable)
        var asked = 0
        let no = VodSourceDialogAnswers(confirmDelete: { _ in false }, rename: { _ in nil }, confirmResetPolicies: { asked += 1; return false })
        #expect(VodSourceManagerOperations.resetPolicies(preferences: prefs, dialogs: no) == nil)
        #expect(asked == 1 && prefs.value.vodSourcePolicies.unreadable, "answering 取消 changes nothing")

        let yes = VodSourceDialogAnswers(confirmDelete: { _ in false }, rename: { _ in nil }, confirmResetPolicies: { asked += 1; return true })
        #expect(VodSourceManagerOperations.resetPolicies(preferences: prefs, dialogs: yes) == nil)
        #expect(asked == 2 && !prefs.value.vodSourcePolicies.unreadable && prefs.value.vodSourcePolicies.rows.isEmpty)
        #expect(!VodSourceManagerFeatures.make(prefs.value).policiesUnreadable, "the banner's condition is gone")
    }

    @Test func theBannerStaysWhileTheNetworkSwitchIsOffAndGoesWithTheMasterSwitch() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (_, prefs) = make(dir)
        prefs.value.vodSourcePolicies = .unreadable
        #expect(!prefs.value.allowsVod(.networkPolicy))
        #expect(VodSourceManagerRules.showsPoliciesBanner(VodSourceManagerFeatures.make(prefs.value)))
        prefs.value.vodEnabled = false
        #expect(!VodSourceManagerRules.showsPoliciesBanner(VodSourceManagerFeatures.make(prefs.value)))
    }

    // MARK: The lists of the live view

    @Test func theLiveListSplitsTheHiddenSourcesAndKeepsTheStoreOrderForTheMoves() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, prefs) = make(dir)
        let a = try store.addSource(address: "https://a.example.invalid", name: "示例源 A", testImmediately: false)  // l10n-ignore
        let b = try store.addSource(address: "https://b.example.invalid", name: "示例源 B", testImmediately: false)  // l10n-ignore
        let c = try store.addSource(address: "https://c.example.invalid", name: "示例源 C", testImmediately: false)  // l10n-ignore
        try store.configureSource(id: b.id, timeout: nil, maximumPages: nil, adult: true)
        #expect(store.hiddenSourceRows.map(\.id) == [b.id])
        #expect(store.hiddenReason(for: b.id) == .flag)
        #expect(store.sourceRowsForDisplay.map(\.id) == [a.id, c.id])

        let visible = [a.id, c.id]
        let all = store.sources.map(\.id)
        // 下移 of A steps over the hidden B: A ends up after C.
        let step = try #require(VodSourceManagerRules.storeStep(of: a.id, up: false, visible: visible, all: all))
        store.reorderSources(fromOffsets: step.offsets, toOffset: step.destination)
        #expect(store.sources.map(\.id) == [b.id, c.id, a.id])
        #expect(prefs.value.vodSources.map(\.id) == [b.id, c.id, a.id])

        try prefs.setVodFeature(.includeAdultResults, enabled: true)
        #expect(store.hiddenSourceRows.isEmpty && store.sourceRowsForDisplay.count == 3, "显示成人内容 shows them all and hides nothing")
    }

    // MARK: 导入 TVBox 配置 (items 12, 13)

    private func importable(_ folder: URL, feeds: Bool = false) -> (VodStore, FlayerPreferencesStore) {
        let (store, prefs) = make(folder)
        prefs.value.vodSupply.options.importEnabled = true
        prefs.value.vodSupply.options.subscriptionsEnabled = feeds
        return (store, prefs)
    }

    private func configuration() throws -> Data {
        let rows: [[String: Any]] = [
            ["key": "a", "name": "示例源 A", "type": 1, "api": "https://alpha.example.invalid/api.php/provide/vod/"],  // l10n-ignore
            ["key": "x", "type": 3, "api": "csp_Fixture", "jar": "./fixture.jar"],
            ["type": 1, "api": "https://ALPHA.example.invalid:443/api.php/provide/vod/at/json"],
            ["key": "b", "name": "示例源 B", "type": 1, "api": "https://beta.example.invalid/api.php/provide/vod/"]  // l10n-ignore
        ]
        return try JSONSerialization.data(withJSONObject: ["sites": rows])
    }

    @Test func importingAConfigurationAddsTheDirectSitesAndTheSummaryCountsTheRest() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, _) = importable(dir)
        let report = try store.importSourceJSON(configuration())
        let summary = VodImportSummary.make(report, isVisible: store.sourceVisible)
        #expect(store.sources.count == 2, "two rows more in the list")
        #expect(summary.added == 2 && summary.existing == 0 && summary.hiddenAdult == 0)
        #expect(summary.skipped.map(\.ordinal) == [2, 3] && summary.skipped.map(\.reason) == [.scriptOrPlugin, .duplicate])
        inChinese {
            #expect(VodSourceManagerRules.importSummaryText(summary) == "新增 2 个源 · 跳过 2 个站点")
        }
        // The same file again: nothing is new, both are in the list already.
        let again = VodImportSummary.make(try store.importSourceJSON(configuration()), isVisible: store.sourceVisible)
        #expect(store.sources.count == 2 && again.added == 0 && again.existing == 2)
        inChinese {
            #expect(VodSourceManagerRules.importSummaryText(again) == "2 个已在源列表里 · 跳过 2 个站点")
        }
    }

    @Test func importedSourcesTheAdultFilterHidesAreCountedInTheSummary() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, _) = importable(dir)
        // A name that reads as an adult category is hidden at once (the filter is on by default).
        let rows: [[String: Any]] = [["type": 1, "name": "成人", "api": "https://adult.example.invalid/api.php/provide/vod/"],  // l10n-ignore
                                     ["type": 1, "name": "晴空物语", "api": "https://clear.example.invalid/api.php/provide/vod/"]]  // l10n-ignore
        let report = try store.importSourceJSON(JSONSerialization.data(withJSONObject: ["sites": rows]))
        let summary = VodImportSummary.make(report, isVisible: store.sourceVisible)
        #expect(summary.added == 2 && summary.hiddenAdult == 1)
        #expect(store.hiddenSourceRows.count == 1)
    }

    @Test func aFileThatIsTooLargeOrNotAConfigurationGivesTheFormsWords() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, _) = importable(dir)
        inChinese {
            #expect(throws: VodSupplyError.tooLarge) { _ = try store.importSourceJSON(Data(repeating: 32, count: 1024 * 1024 + 1)) }
            do { _ = try store.importSourceJSON(Data("{}".utf8)) } catch {
                #expect(VodSourceManagerRules.supplyErrorText(error, context: .importConfig) == "这不是可以识别的 TVBox 配置。")
            }
        }
        let small = dir.appendingPathComponent("small.json"), large = dir.appendingPathComponent("large.json")
        try Data("{}".utf8).write(to: small)
        try Data(repeating: 32, count: 1024 * 1024 + 1).write(to: large)
        #expect(try VodSourceImportFiles.read(small).get() == Data("{}".utf8))
        if case .failure(let error) = VodSourceImportFiles.read(large) { #expect(error == .tooLarge) } else { Issue.record("a file over 1 MiB must be refused") }
        if case .failure(let error) = VodSourceImportFiles.read(dir.appendingPathComponent("missing.json")) { #expect(error == .invalidConfig) } else { Issue.record("a missing file") }
        #expect(VodSourceImportFiles.accepts(URL(fileURLWithPath: "/tmp/Config.JSON")) && !VodSourceImportFiles.accepts(URL(fileURLWithPath: "/tmp/config.txt")))
    }

    @Test func theImportPageGoesWhenTheImportSwitchIsTurnedOffInAnotherWindow() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (_, prefs) = importable(dir, feeds: true)
        let result = VodSourceSubpage.importResult(VodImportSummary(added: 1, existing: 0, hiddenAdult: 0, skipped: []))
        for page in [VodSourceSubpage.importConfig, result, .addFeed] {
            #expect(VodSourceManagerRules.gatedPage(page, features: .make(prefs.value)) == page)
        }
        try prefs.setVodFeature(.sourceFeeds, enabled: false)
        #expect(VodSourceManagerRules.gatedPage(.addFeed, features: .make(prefs.value)) == nil)
        #expect(VodSourceManagerRules.gatedPage(.importConfig, features: .make(prefs.value)) == .importConfig)
        try prefs.setVodFeature(.sourceImport, enabled: false)
        #expect(VodSourceManagerRules.gatedPage(.importConfig, features: .make(prefs.value)) == nil)
        #expect(VodSourceManagerRules.gatedPage(result, features: .make(prefs.value)) == nil)
        #expect(!VodSourceManagerRules.sections(.make(prefs.value)).contains(.importExport))
    }

    // MARK: 导出 (4)

    @Test func theExportWritesTheListWithoutTheSubscriptionsAndSaysSo() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, prefs) = importable(dir, feeds: true)
        _ = try store.importSourceJSON(configuration())
        prefs.value.vodSupply.feeds = [VodSourceFeed(id: UUID(), url: URL(string: "https://feed.example.invalid/a.json")!, intervalDays: 3, nextCheck: Date())]
        let target = dir.appendingPathComponent("Flayer 影视源.json")  // l10n-ignore
        let note = VodSourceManagerOperations.export(to: target, store: store)
        #expect(!note.isFailure)
        inChinese { #expect(note.text == "已导出到“Flayer 影视源.json”。") }
        let text = try String(contentsOf: target, encoding: .utf8)
        #expect(text.contains("sites") && !text.contains("feed.example.invalid"))

        try prefs.setVodFeature(.sourceImport, enabled: false)
        let off = VodSourceManagerOperations.export(to: dir.appendingPathComponent("again.json"), store: store)
        #expect(off.isFailure)
        inChinese { #expect(off.text == "“导入影视源”已关闭。") }
        let unwritable = importable(try folder()).0
        let bad = VodSourceManagerOperations.export(to: FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-missing-" + UUID().uuidString).appendingPathComponent("x.json"), store: unwritable)
        inChinese { #expect(bad.isFailure && bad.text == "无法写入这个文件。") }
    }

    // MARK: 源列表订阅 (items 13 to 15)

    private func subscribed(_ folder: URL) throws -> (VodStore, FlayerPreferencesStore, VodSource, VodSourceFeed) {
        let (store, prefs) = importable(folder, feeds: true)
        let source = try store.addSource(address: "https://a.example.invalid", name: "示例源 A", testImmediately: false)  // l10n-ignore
        var feed = VodSourceFeed(id: UUID(), url: URL(string: "https://feed.example.invalid/tvbox.json")!, intervalDays: 3, nextCheck: Date())
        feed.setMembers([source.id])
        prefs.value.vodSupply.feeds = [feed]
        return (store, prefs, source, feed)
    }

    @Test func unsubscribingAsksFirstKeepsTheSourcesAndOnlyDropsTheSubscriptionOnYes() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, _, source, feed) = try subscribed(dir)
        let rows = VodSourceManagerRules.feedRows(store.sourceFeeds, refreshing: [], notes: [:])
        #expect(rows.map(\.host) == ["feed.example.invalid"] && rows.map(\.memberCount) == [1])
        var asked: [String] = []
        let no = VodSourceDialogAnswers(confirmDelete: { _ in false }, rename: { _ in nil }, confirmUnsubscribe: { asked.append($0); return false })
        #expect(VodSourceManagerOperations.unsubscribe(id: feed.id, host: "feed.example.invalid", store: store, dialogs: no) == nil)
        #expect(asked == ["feed.example.invalid"] && store.sourceFeeds.count == 1, "answering 取消 does not call the store")

        let yes = VodSourceDialogAnswers(confirmDelete: { _ in false }, rename: { _ in nil }, confirmUnsubscribe: { asked.append($0); return true })
        #expect(VodSourceManagerOperations.unsubscribe(id: feed.id, host: "feed.example.invalid", store: store, dialogs: yes) == nil)
        #expect(asked.count == 2 && store.sourceFeeds.isEmpty, "the subscription is gone")
        #expect(store.sources.map(\.id) == [source.id], "the source stays in the list")
        inChinese {
            #expect(VodSourceManagerOperations.unsubscribe(id: feed.id, host: "feed.example.invalid", store: store, dialogs: yes) == "这个订阅已不存在。")
        }
    }

    @Test func theIntervalIsSetInTheStoreAndARefusalComesBackAsText() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, prefs, _, feed) = try subscribed(dir)
        let before = Date()
        #expect(VodSourceManagerOperations.setInterval(7, id: feed.id, store: store) == nil)
        #expect(store.sourceFeeds.first?.intervalDays == 7)
        let next = try #require(store.sourceFeeds.first?.nextCheck)
        #expect(next > before.addingTimeInterval(6 * 86400), "the next update is set from now")
        inChinese {
            #expect(VodSourceManagerOperations.setInterval(0, id: feed.id, store: store) == "更新间隔要在 1 到 90 天之间。")
            #expect(VodSourceManagerOperations.setInterval(91, id: feed.id, store: store) == "更新间隔要在 1 到 90 天之间。")
            #expect(VodSourceManagerOperations.setInterval(3, id: UUID(), store: store) == "这个订阅已不存在。")
        }
        #expect(store.sourceFeeds.first?.intervalDays == 7, "a refused value changes nothing")
        try prefs.setVodFeature(.sourceFeeds, enabled: false)
        inChinese { #expect(VodSourceManagerOperations.setInterval(3, id: feed.id, store: store) == "“源列表订阅”已关闭。") }
    }

    @Test func aRefreshOfAMissingOrSwitchedOffSubscriptionLeavesAFailedRowAndNeverAThrow() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, prefs, _, _) = try subscribed(dir)
        let missing = await VodSourceManagerOperations.refresh(id: UUID(), store: store)
        #expect(missing?.isFailure == true)
        inChinese { #expect(missing?.text == "这个订阅已不存在。") }
        try prefs.setVodFeature(.sourceFeeds, enabled: false)
        let off = await VodSourceManagerOperations.refresh(id: UUID(), store: store)
        inChinese { #expect(off?.text == "“源列表订阅”已关闭。") }
    }
}

// MARK: - S8: saving the settings of one source (spec 7.5, items 17 and 18)

extension VodSourceSupplyUITests {
    private static let agent = "Flayer-Sample/1.0"

    /// A store with one source, the network switch on and (unless `search` is false) the streamed-search switch, which shows the search section.
    private func settingsSetup(_ dir: URL, search: Bool) throws -> (VodStore, FlayerPreferencesStore, VodSource) {
        let (store, prefs) = make(dir)
        try prefs.setVodFeature(.networkPolicy, enabled: true)
        try prefs.setVodFeature(.streamSearch, enabled: search)
        let source = try store.addSource(address: "https://a.example.invalid", name: "示例源 A", testImmediately: false)  // l10n-ignore
        try store.configureSource(id: source.id, timeout: 12, maximumPages: 7, adult: false)
        return (store, prefs, source)
    }

    @Test func theContextOfThePageComesFromTheStoreAndTheSwitches() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, prefs, source) = try settingsSetup(dir, search: false)
        let context = try #require(VodSourceSettingsRules.context(store: store, sourceID: source.id))
        #expect(context.sections == .init(search: false, content: true, network: true))
        #expect(context.saved == VodSourceSettingsDraft(timeout: 12, pages: 7, adult: false))
        #expect(context.globalPages == store.supplyOptions.maxPages && context.adultFilterActive && !context.nameLooksAdult)
        #expect(context.origin == .manual && !context.restrictsRoutes && context.networkState == .normal)
        try prefs.setVodFeature(.streamSearch, enabled: true)
        #expect(try #require(VodSourceSettingsRules.context(store: store, sourceID: source.id)).sections.search)
        #expect(VodSourceSettingsRules.context(store: store, sourceID: UUID()) == nil, "a deleted source has no page")
    }

    @Test func savingOnlyWritesWhatTheShownSectionsHoldAndLeavesTheOthersAsTheyWere() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, _, source) = try settingsSetup(dir, search: false)
        let context = try #require(VodSourceSettingsRules.context(store: store, sourceID: source.id))
        var draft = context.saved
        draft.adult = true
        draft.timeout = 3     // the search section is not there: its fields are not the user's to change
        draft.pages = 2
        #expect(VodSourceSettingsOperations.save(sourceID: source.id, draft: draft, context: context, store: store) == nil)
        let after = try #require(store.sources.first { $0.id == source.id })
        #expect(after.adult && after.searchTimeout == 12 && after.maximumSearchPages == 7, "only the shown adult flag changed")
        #expect(try store.preferencesProvider().value.networkPolicy(for: after) == nil, "no network write for an untouched network section")
    }

    @Test func theNetworkSettingsAreWrittenReadBackAndClearedWithTheDraft() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, prefs, source) = try settingsSetup(dir, search: true)
        var context = try #require(VodSourceSettingsRules.context(store: store, sourceID: source.id))
        var draft = context.saved
        draft.userAgent = Self.agent
        draft.route = .proxy
        draft.proxy = "http://192.0.2.1:8080"
        draft.timeout = 5
        draft.pages = 4
        #expect(VodSourceSettingsOperations.save(sourceID: source.id, draft: draft, context: context, store: store) == nil)
        let storedSource = try #require(store.sources.first { $0.id == source.id })
        let stored = try #require(try prefs.value.networkPolicy(for: storedSource))
        #expect(stored.userAgent == Self.agent && stored.proxy?.host == "192.0.2.1" && stored.resolver == nil)
        #expect(store.sources.first?.searchTimeout == 5 && store.sources.first?.maximumSearchPages == 4)

        context = try #require(VodSourceSettingsRules.context(store: store, sourceID: source.id))
        #expect(context.saved.route == .proxy && context.saved.userAgent == Self.agent, "reopened, the page shows what was saved")
        #expect(!VodSourceSettingsRules.canSave(draft: context.saved, context: context))
        let cleared = VodSourceSettingsRules.cleared(context.saved)
        #expect(VodSourceSettingsOperations.save(sourceID: source.id, draft: cleared, context: context, store: store) == nil)
        #expect(prefs.value.vodSourcePolicies.rows.isEmpty, "a cleared draft removes the record")
    }

    @Test func aDraftTheNetworkRefusesWritesNothingAndNamesTheField() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, prefs, source) = try settingsSetup(dir, search: true)
        let context = try #require(VodSourceSettingsRules.context(store: store, sourceID: source.id))
        var draft = context.saved
        draft.adult = true
        draft.route = .proxy
        draft.proxy = "proxy.example.invalid"
        let failure = try #require(VodSourceSettingsOperations.save(sourceID: source.id, draft: draft, context: context, store: store))
        #expect(failure.fieldError == .invalidProxy)
        inChinese { #expect(failure.message == "代理地址要写成 http://IP:端口 或 https://IP:端口，不能用域名，不能带用户名或路径。") }
        #expect(store.sources.first?.adult == false, "the policy is built first: a refusal writes nothing, not even the flag")
        #expect(prefs.value.vodSourcePolicies.rows.isEmpty)
    }

    @Test func whenOnlyTheNetworkWriteFailsThePageSaysThatTheOtherSettingsAreSaved() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, prefs, source) = try settingsSetup(dir, search: true)
        let context = try #require(VodSourceSettingsRules.context(store: store, sourceID: source.id))
        var draft = context.saved
        draft.adult = true
        draft.userAgent = Self.agent
        // The network switch is turned off in another window between the draw and the save.
        try prefs.setVodFeature(.networkPolicy, enabled: false)
        let failure = try #require(VodSourceSettingsOperations.save(sourceID: source.id, draft: draft, context: context, store: store))
        #expect(store.sources.first?.adult == true, "the search and content settings were written first")
        #expect(failure.fieldError == .disabled)
        inChinese { #expect(failure.message == "搜索与内容设置已保存，网络设置没有保存：“按源设置网络”已关闭。") }
    }

    @Test func aSourceThatIsGoneOrASwitchThatIsOffGivesTheStoresWordsAndNoWrite() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, prefs, source) = try settingsSetup(dir, search: true)
        let context = try #require(VodSourceSettingsRules.context(store: store, sourceID: source.id))
        var draft = context.saved
        draft.adult = true
        let missing = VodSourceSettingsOperations.save(sourceID: UUID(), draft: draft, context: context, store: store)
        inChinese { #expect(missing?.message == "这个源已不存在。") }
        prefs.value.vodEnabled = false
        let off = VodSourceSettingsOperations.save(sourceID: source.id, draft: draft, context: context, store: store)
        inChinese { #expect(off?.message == "打开“影视”后才能修改。") }
    }

    @Test func aDraftTestUsesTheStoreAndSavesNothing() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, prefs, source) = try settingsSetup(dir, search: true)
        let policy = try #require(try VodSourceSettingsRules.policy(from: VodSourceSettingsDraft(userAgent: Self.agent), restrictsRoutes: false))
        try prefs.setVodFeature(.networkPolicy, enabled: false)
        let refused = await store.testSource(id: source.id, draftPolicy: policy)
        guard case .failure(let error) = refused else { Issue.record("a draft test needs the network switch"); return }
        #expect(VodSourceOutcome(nil, policyError: error) == .policy(.disabled))
        #expect(prefs.value.vodSourcePolicies.rows.isEmpty && store.sourceTestStates[source.id] == nil, "nothing was saved or recorded")
    }

    // MARK: Pictures

    @Test func theNamesOfTheSourceManagersPicturesAreRegisteredOnce() {
        let names = FlayerRenderSurfaces.all.map(\.name)
        for name in FlayerRenderExpected.vodSources { #expect(names.filter { $0 == name }.count == 1, "\(name) is registered once") }
        #expect(Set(FlayerRenderExpected.vodSources).count == FlayerRenderExpected.vodSources.count && FlayerRenderExpected.vodSources.count == 19)
    }

    @Test func theFixturesOfThePanelPicturesNeverBuildTheStore() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-vodpanels-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                             library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: controller)
        let fixtures: [VodSourceManagerFixture] = [
            FlayerRenderSurfaces.vodManagerFixture(), FlayerRenderSurfaces.vodHealthFixture(), FlayerRenderSurfaces.vodHiddenFixture(expanded: false),
            FlayerRenderSurfaces.vodHiddenFixture(expanded: true), FlayerRenderSurfaces.vodNetworkFixture(), FlayerRenderSurfaces.vodAllFixture(),
            FlayerRenderSurfaces.vodNarrowFixture(), FlayerRenderSurfaces.vodMasterOffFixture(),
        ]
        for fixture in fixtures {
            for view in [AnyView(VodSourceManagerSheet(session: session, focusAddress: false, fixture: fixture, heightOverride: 700, close: {})),
                         AnyView(VodSettingsPane(session: session, fixture: fixture))] {
                let host = NSHostingView(rootView: view.frame(width: 520, height: 700))
                host.frame = NSRect(x: 0, y: 0, width: 520, height: 700)
                host.layoutSubtreeIfNeeded()
            }
        }
        #expect(!session.hasVodLoaded, "a picture of the panel never creates the store, and so never starts a test or a request")
    }

    /// Every surface of the group, built and laid out the way the renderer does it, on the render fixture's own session: none of them may
    /// create the 影视 store (which would start tests and requests) or the cinema service (task-split 1.7).
    @Test func everySurfaceOfTheGroupBuildsNoBackendObject() throws {
        _ = NSApplication.shared
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-vodsurfaces-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let preferences = FlayerPreferencesStore(fileURL: work.appendingPathComponent("preferences.json"))
        try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
            let fixture = try FlayerRenderFixture(work: work)
            defer { fixture.library.close() }
            let surfaces = FlayerRenderSurfaces.vodSources
            #expect(FlayerRenderExpected.vodSources.allSatisfy { name in surfaces.contains { $0.name == name } }, "all 19 names are in the group")
            #expect(surfaces.count >= FlayerRenderExpected.vodSources.count)
            for surface in surfaces {
                let env = FlayerRenderEnv(fixture: fixture, options: FlayerRenderOptions(), appearance: .light, frame: nil, size: surface.size)
                let built = try surface.build(env)
                built.view.frame = NSRect(origin: .zero, size: built.size ?? surface.size)
                built.view.layoutSubtreeIfNeeded()
                #expect(!fixture.session.hasVodLoaded, "\(surface.name): no 影视 store")
                #expect(!fixture.session.hasCinemaLoaded, "\(surface.name): no cinema service")
            }
        }
    }

    @Test(arguments: [FlayerL10n.Language.zhHans, .de, .ru], [1, 2])
    func sourceBadgesKeepNaturalWidthAndMoveTogether(_ language: FlayerL10n.Language, _ count: Int) {
        FlayerL10n.$override.withValue(language) {
            let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
            @MainActor func natural<V: View>(_ view: V) -> CGSize {
                NSHostingController(rootView: view.fixedSize()).sizeThatFits(in: CGSize(width: 1200, height: 200))
            }
            let host = natural(Text(verbatim: "b.example.invalid · " + FL("来自导入")).flayerFont(.cardCaption))
            let paused = VodSourceHealthModel(state: .autoPaused(retryAt: now.addingTimeInterval(23 * 3600 + 1200), probing: false,
                                                                consecutiveFailures: 3, lastFailure: .timeout, lastFailureAt: nil))
            let healthy = VodSourceHealthModel(state: .record(percent: 96, consecutiveFailures: 0, lastFailure: nil, lastFailureAt: nil))
            for model in [paused, healthy] {
                let network = model == paused ? FL("网络设置未生效") : FL("网络设置", context: "badge")
                var sizes = [host, natural(VodSourceHealthBadge(model: model, now: now))]
                if count == 2 { sizes.append(natural(FlayerBadge(text: network, symbol: "network"))) }
                let full = sizes.map(\.width).reduce(0, +) + CGFloat(count) * FlayerSpace.sm
                let narrow = sizes.dropFirst().map(\.width).max() ?? 0
                #expect(narrow > 0 && host.width > 0)
                for width in [narrow, max(narrow, host.width), full - 1, full, full + FlayerSpace.md] {
                    let frames = VodSourceDetailLayout.frames(sizes, available: width)
                    #expect(frames.count == sizes.count)
                    #expect(frames[0].width == min(width, host.width))
                    for index in 1...count {
                        let badge = frames[index]
                        #expect(badge.minX >= 0 && badge.maxX <= width)
                        #expect(badge.size == sizes[index])
                        if width < full {
                            #expect(badge.minY > frames[0].maxY)
                        } else {
                            #expect(badge.midY == frames[0].midY)
                        }
                        #expect(!badge.intersects(frames[index - 1]))
                    }
                    if count == 2 && width < full {
                        let pairFits = sizes[1].width + FlayerSpace.sm + sizes[2].width <= width
                        #expect((frames[1].midY == frames[2].midY) == pairFits)
                        #expect(frames[1].minX == 0)
                        if !pairFits { #expect(frames[2].minX == 0 && frames[2].minY > frames[1].maxY) }
                    }
                    // A different host in the same wrapping case must not change the badge arrangement.
                    var other = sizes
                    other[0].width += width < full ? FlayerSpace.sm : -FlayerSpace.sm
                    let peer = VodSourceDetailLayout.frames(other, available: width)
                    #expect(peer.dropFirst().map(\.midY) == frames.dropFirst().map(\.midY))
                    if width < full { #expect(peer.dropFirst() == frames.dropFirst()) }
                }
            }
        }
    }

    /// A native background records actual field/text origins without a window, a run-loop delay or a screenshot.
    private struct OriginProbe: NSViewRepresentable {
        let marker: NSView
        func makeNSView(context: Context) -> NSView { marker }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    @Test(arguments: [FlayerL10n.Language.zhHans, .de, .ru])
    func commonLeadingEdgesForHiddenSourcesAndNetworkFields(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            @MainActor func leading<V: View>(_ width: CGFloat, @ViewBuilder content: (OriginProbe) -> V) -> CGFloat {
                let marker = NSView(frame: .zero)
                let host = NSHostingView(rootView: content(OriginProbe(marker: marker)).frame(width: width, alignment: .leading))
                host.frame = NSRect(x: 0, y: 0, width: width, height: 120)
                host.layoutSubtreeIfNeeded()
                #expect(marker.isDescendant(of: host))
                return marker.convert(marker.bounds, to: host).minX
            }
            let origins = [false, true].map { hidden in
                leading(410) { probe in
                    HStack(spacing: FlayerSpace.md) {
                        VodSourceMarker(hidden: hidden) {
                            Toggle("", isOn: .constant(true)).toggleStyle(.checkbox).labelsHidden()
                        }
                        Text(verbatim: "a.example.invalid").background(probe)
                    }
                }
            }
            #expect(origins[0] > FlayerSpace.md && origins[0] == origins[1])
            for route in [VodSourceSettingsDraft.Route.doh, .proxy] {
                let layout = VodSourceNetworkFieldLayout(route: route, locked: false)
                let labels = [FL("User-Agent")] + (route == .doh ? [FL("DoH 地址"), FL("DoH 服务器 IP")] : [FL("代理地址")])
                let widest = labels.map { FlayerFit.textWidth($0, font: .systemFont(ofSize: NSFont.systemFontSize)) }.max() ?? 0
                let offset = ceil(widest) + FlayerSpace.md
                let boundary = offset + SettingsFieldRow.minimumFieldWidth
                for width in [boundary - 1, boundary, 410] {
                    for (index, label) in labels.enumerated() {
                        for value in ["", "sample"] {
                            let x = leading(width) { probe in
                                layout {
                                    Text(label).flayerDisabledLabel().fixedSize(horizontal: false, vertical: true)
                                    TextField(label, text: .constant(value), prompt: Text(verbatim: index == 0 ? String(repeating: "x", count: 90) : "x"))
                                        .labelsHidden().textFieldStyle(.roundedBorder)
                                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                                        .background(probe)
                                }
                            }
                            #expect(abs(x - (width < boundary ? 0 : offset)) < 0.5)
                        }
                    }
                }
            }
        }
    }

    /// The health mark adds nothing of its own to a family: over video (the line panel of the player) it is the same mark in the same size
    /// as on a surface, and the family only changes the colours the badge component takes from the tokens.
    @Test(arguments: [FlayerFamily.surface, FlayerFamily.onVideo]) func theHealthBadgeIsNeutralInEveryFamily(_ family: FlayerFamily) {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let models: [VodSourceHealthModel] = [
            .init(state: .record(percent: 96, consecutiveFailures: 0, lastFailure: nil, lastFailureAt: nil)),
            .init(state: .record(percent: 71, consecutiveFailures: 1, lastFailure: .unreachable, lastFailureAt: nil)),
            .init(state: .autoPaused(retryAt: now.addingTimeInterval(3600), probing: false, consecutiveFailures: 3, lastFailure: .timeout, lastFailureAt: nil)),
        ]
        for model in models {
            func width<V: View>(_ view: V) -> CGFloat { NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 600, height: 100)).width }
            let plain = width(VodSourceHealthBadge(model: model, now: now))
            let inFamily = width(VodSourceHealthBadge(model: model, now: now).flayerFamilyRoot(family))
            #expect(plain > 0 && abs(plain - inFamily) < 0.5, "the badge takes the same room in either family")
        }
    }

    @Test func theSettingsPagesOfAFixtureNeverBuildTheStore() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-vodsettings-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                             library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: controller)
        let source = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!)  // l10n-ignore
        var fixture = VodSourceManagerFixture(sources: [source], features: VodSourceManagerFeatures(vodEnabled: true, importing: true, feeds: true, perSourceSearch: true, network: true))
        let summary = VodImportSummary(added: 1, existing: 0, hiddenAdult: 0, skipped: [])
        for page in [VodSourceSubpage.sourceSettings(source.id), .importConfig, .importResult(summary), .addFeed] {
            fixture.subpage = page
            let host = NSHostingView(rootView: VodSourceSubpageView(session: session, page: page, fixture: fixture).frame(width: 520, height: 760))
            host.frame = NSRect(x: 0, y: 0, width: 520, height: 760)
            host.layoutSubtreeIfNeeded()
        }
        #expect(!session.hasVodLoaded, "a picture of a page never creates the store")
    }

    @Test func returnFromSubpageFocusesMoreButtonAndSecondAppearDoesNotClobberIt() {
        let id = UUID()
        let first = VodSourceManagerSections.appearFocusTarget(returnTarget: .more(id), initialFocus: .firstSource, initialAlreadyApplied: false, rowsEmpty: false)
        #expect(first.target == .more(id) && first.consumesReturn, "returning from a subpage restores focus to the source's … button")
        // A second appear pass (e.g. from another sibling section) must not overwrite focus back to .firstSource.
        let second = VodSourceManagerSections.appearFocusTarget(returnTarget: nil, initialFocus: .firstSource, initialAlreadyApplied: true, rowsEmpty: false)
        #expect(second.target == nil && !second.consumesReturn)
        // Fresh open without returnTarget uses initialFocus once.
        let fresh = VodSourceManagerSections.appearFocusTarget(returnTarget: nil, initialFocus: .firstSource, initialAlreadyApplied: false, rowsEmpty: false)
        #expect(fresh.target == .firstSource && !fresh.consumesReturn)
        // Feed … button is a distinct focus target.
        let feedID = UUID()
        let feedReturn = VodSourceManagerSections.appearFocusTarget(returnTarget: .feedMore(feedID), initialFocus: .firstSource, initialAlreadyApplied: true, rowsEmpty: false)
        #expect(feedReturn.target == .feedMore(feedID) && feedReturn.consumesReturn)
    }

    @Test func importDropGenerationRejectsAnswersAfterDisappear() {
        #expect(VodSourceManagerRules.importAnswerIsShown(generation: 3, current: 3))
        #expect(!VodSourceManagerRules.importAnswerIsShown(generation: 3, current: 4), "incrementing generation on disappear discards late file drop / panel callbacks")
    }

    @Test func sourceHealthClockRunsOnlyForTimeDependentStates() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let healthy = VodSourceHealthModel(state: .record(percent: 100, consecutiveFailures: 0, lastFailure: nil, lastFailureAt: nil))
        let recordNoDate = VodSourceHealthModel(state: .record(percent: 80, consecutiveFailures: 1, lastFailure: .timeout, lastFailureAt: nil))
        let recordWithDate = VodSourceHealthModel(state: .record(percent: 80, consecutiveFailures: 1, lastFailure: .timeout, lastFailureAt: now.addingTimeInterval(-120)))
        let pausedWaiting = VodSourceHealthModel(state: .autoPaused(retryAt: now.addingTimeInterval(600), probing: false, consecutiveFailures: 3, lastFailure: .timeout, lastFailureAt: nil))
        let pausedProbing = VodSourceHealthModel(state: .autoPaused(retryAt: now.addingTimeInterval(600), probing: true, consecutiveFailures: 3, lastFailure: .timeout, lastFailureAt: nil))

        #expect(!VodSourceHealthRules.badgeNeedsClock(healthy))
        #expect(!VodSourceHealthRules.rowNeedsClock(healthy))
        #expect(!VodSourceHealthRules.rowNeedsClock(nil))
        #expect(!VodSourceHealthRules.rowNeedsClock(recordNoDate))
        #expect(!VodSourceHealthRules.badgeNeedsClock(recordWithDate))
        #expect(VodSourceHealthRules.rowNeedsClock(recordWithDate))
        #expect(VodSourceHealthRules.badgeNeedsClock(pausedWaiting) && VodSourceHealthRules.rowNeedsClock(pausedWaiting))
        #expect(!VodSourceHealthRules.badgeNeedsClock(pausedProbing) && !VodSourceHealthRules.rowNeedsClock(pausedProbing))
    }

    @Test func editingSourceSettingsClearsPreviousTestResultAndErrors() {
        var status = VodSourceSettingsStatus()
        status.fieldError = .invalidProxy
        status.message = "err"
        status.test = .available(milliseconds: 120)
        VodSourceSettingsRules.invalidateAfterEdit(&status)
        #expect(status.fieldError == nil && status.message == nil && status.test == .none)
    }
}
#endif
