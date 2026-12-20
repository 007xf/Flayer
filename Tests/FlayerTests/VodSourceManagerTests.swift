import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

@Suite("VOD source manager: rows, menu, address, alerts, sheet")
@MainActor struct VodSourceManagerTests {
    private static func source(_ name: String, host: String, enabled: Bool = true) -> VodSource {
        VodSource(name: name, baseURL: URL(string: "https://\(host).example.invalid")!, enabled: enabled)
    }

    private static let a = source("示例源 A", host: "a"), b = source("示例源 B", host: "b", enabled: false), c = source("示例源 C", host: "c")

    private static func inChinese<T>(_ body: () throws -> T) rethrows -> T { try FlayerL10n.$override.withValue(.zhHans) { try body() } }

    private static func row(_ outcome: VodSourceOutcome = .none, up: Bool = true, down: Bool = true) -> VodSourceRow {
        VodSourceRow(id: UUID(), name: "示例源 A", host: "a.example.invalid", enabled: true, outcome: outcome, canMoveUp: up, canMoveDown: down)
    }

    @Test(arguments: FlayerL10n.Language.allCases.filter { $0 != .zhHans })
    func hiddenSourceButtonUsesTheShowActionInEveryTable(_ language: FlayerL10n.Language) throws {
        let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(language.rawValue).json")
        let data = try Data(contentsOf: url)
        let table = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(table["strings"] as? [String: String])
        let show = try #require(strings["显示|show"])
        #expect(!show.isEmpty)
        FlayerL10n.$override.withValue(language) {
            let title = VodSourceManagerRules.hiddenToggleTitle(expanded: false)
            #expect(title == show)
            if strings["显示"] != show { #expect(title != strings["显示"]) }
            #expect(VodSourceManagerRules.hiddenToggleTitle(expanded: true) == FL("收起"))
        }
    }

    // MARK: The list

    @Test func rowsKeepTheConfiguredOrderAndShowOnlyTheHost() {
        let rows = VodSourceManagerRules.rows(sources: [Self.a, Self.b, Self.c], states: [:])
        #expect(rows.map(\.name) == ["示例源 A", "示例源 B", "示例源 C"])
        #expect(rows.map(\.host) == ["a.example.invalid", "b.example.invalid", "c.example.invalid"])
        #expect(rows.map(\.enabled) == [true, false, true])
        #expect(rows.map(\.canMoveUp) == [false, true, true])
        #expect(rows.map(\.canMoveDown) == [true, true, false])
        #expect(rows.allSatisfy { $0.outcome == .none })
    }

    @Test func aHostWithAPortIsShownWithItsPortAndNeverWithAPath() throws {
        let withPath = try VodSource(name: "", address: "http://localhost:8080/some/path/api.php/provide/vod/")
        let rows = VodSourceManagerRules.rows(sources: [withPath], states: [:])
        #expect(rows[0].host == "localhost:8080")
        #expect(rows[0].name == "localhost:8080", "an empty name falls back to the host")
    }

    @Test func aSingleSourceCannotMoveAnywhere() {
        let rows = VodSourceManagerRules.rows(sources: [Self.a], states: [:])
        #expect(rows[0].canMoveUp == false && rows[0].canMoveDown == false)
    }

    @Test func everyTestResultMapsToOneOutcome() {
        #expect(VodSourceOutcome(nil) == .none)
        #expect(VodSourceOutcome(.idle) == .none)
        #expect(VodSourceOutcome(.testing) == .testing)
        #expect(VodSourceOutcome(.finished(.reachable(latencyMs: 120))) == .available(milliseconds: 120))
        #expect(VodSourceOutcome(.finished(.reachable(latencyMs: -5))) == .available(milliseconds: 0))
        #expect(VodSourceOutcome(.finished(.unreachable)) == .failed(.unreachable))
        #expect(VodSourceOutcome(.finished(.timeout)) == .failed(.timeout))
        #expect(VodSourceOutcome(.finished(.unsupportedEndpoint)) == .failed(.unsupported))
        #expect(VodSourceOutcome(.finished(.invalidResponse)) == .failed(.unreadable))
    }

    @Test func theResultSaysItInWordsAndNeverByColourAlone() {
        Self.inChinese {
            #expect(VodSourceOutcome.none.text == nil && VodSourceOutcome.none.symbol == nil)
            #expect(VodSourceOutcome.testing.text == "正在测试…" && VodSourceOutcome.testing.symbol == nil && VodSourceOutcome.testing.isTesting)
            #expect(VodSourceOutcome.available(milliseconds: 120).text == "可用 · 120 毫秒")
            #expect(VodSourceOutcome.available(milliseconds: 120).symbol == "checkmark.circle.fill")
            #expect(VodSourceOutcome.failed(.unreachable).text == "连不上")
            #expect(VodSourceOutcome.failed(.timeout).text == "超时")
            #expect(VodSourceOutcome.failed(.unsupported).text == "不是支持的接口")
            #expect(VodSourceOutcome.failed(.unreadable).text == "返回内容看不懂")
            for reason in VodSourceFailureReason.allCases {
                #expect(VodSourceOutcome.failed(reason).symbol == "xmark.octagon.fill" && VodSourceOutcome.failed(reason).isFailure)
            }
            #expect(!VodSourceOutcome.available(milliseconds: 1).isFailure)
        }
    }

    @Test func theVoiceOverLabelsNameTheSource() {
        Self.inChinese {
            let row = Self.row()
            #expect(row.enableLabel == "启用 示例源 A")
            #expect(row.moreLabel == "示例源 A 的更多操作")
        }
    }

    @Test func aNameThatLooksLikeATableKeyIsNotTranslated() {
        FlayerL10n.$override.withValue(.en) {
            var row = Self.row()
            row.name = "重试"
            #expect(row.enableLabel == "Enable 重试")
        }
    }

    // MARK: The menu

    @Test func theMenuHasTheSixItemsInOrderAndTheDividerStandsAboveDelete() {
        let items = VodSourceManagerRules.menu(for: Self.row())
        #expect(items.map(\.action) == [.test, .rename, .moveUp, .moveDown, .moveToTop, .delete])
        #expect(items.filter(\.dividerAbove).map(\.action) == [.delete])
        #expect(items.filter(\.isDestructive).map(\.action) == [.delete])
        Self.inChinese {
            #expect(items.map { $0.action.title } == ["测试连通", "重命名…", "上移", "下移", "移到最前", "删除…"])
        }
    }

    @Test func theMovesStopAtTheEndsOfTheList() {
        func enabled(_ row: VodSourceRow) -> Set<VodSourceAction> { Set(VodSourceManagerRules.menu(for: row).filter(\.isEnabled).map(\.action)) }
        let first = enabled(Self.row(up: false, down: true))
        #expect(!first.contains(.moveUp) && !first.contains(.moveToTop) && first.contains(.moveDown))
        let last = enabled(Self.row(up: true, down: false))
        #expect(last.contains(.moveUp) && last.contains(.moveToTop) && !last.contains(.moveDown))
        let only = enabled(Self.row(up: false, down: false))
        #expect(only == [.test, .rename, .delete])
    }

    @Test func aRunningTestOfTheSourceDimsItsTestItem() {
        let testing = Set(VodSourceManagerRules.menu(for: Self.row(.testing)).filter(\.isEnabled).map(\.action))
        #expect(!testing.contains(.test) && testing.contains(.rename) && testing.contains(.delete))
        #expect(VodSourceManagerRules.menu(for: Self.row(.failed(.timeout))).first { $0.action == .test }?.isEnabled == true)
    }

    @Test func testAllNeedsASourceAndWaitsForRunningTests() {
        #expect(!VodSourceManagerRules.canTestAll([]))
        #expect(VodSourceManagerRules.canTestAll([Self.row(), Self.row(.available(milliseconds: 5))]))
        #expect(!VodSourceManagerRules.canTestAll([Self.row(), Self.row(.testing)]))
    }

    @Test func theEmptyListHasOneLineAndTheFocusStartsInTheAddressField() {
        Self.inChinese { #expect(VodSourceManagerRules.emptyListNote == "还没有源。在下面添加一个接口地址。") }
        #expect(VodSourceManagerRules.initialFocus(rowCount: 0, focusAddress: false) == .address)
        #expect(VodSourceManagerRules.initialFocus(rowCount: 3, focusAddress: false) == .firstSource)
        #expect(VodSourceManagerRules.initialFocus(rowCount: 3, focusAddress: true) == .address)
    }

    // MARK: The address

    private struct FieldOriginProbe: NSViewRepresentable {
        let marker: NSView
        func makeNSView(context: Context) -> NSView { marker }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func addSourceFieldsFitOneColumnThroughTheWrapBoundary(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let fields = VodSourceManagerSections.addFields
            let layout = VodSourceNetworkFieldLayout(column: fields)
            let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
            let widest = fields.map { FlayerFit.textWidth($0.label, font: font) }.max() ?? 0
            let offset = ceil(widest) + FlayerSpace.md
            let boundary = offset + (fields.map { SettingsFieldRow.fieldMinimum(prompt: $0.prompt) }.max() ?? 0)
            #expect(fields.count == 2 && widest > 0)
            // Measure both real inputs, including a refusal and content wider than the field.
            for width in [boundary - 1, boundary, 410] {
                for (index, field) in fields.enumerated() {
                    for value in ["", String(repeating: "x", count: 90)] {
                        let marker = NSView(frame: .zero)
                        let row = layout.row(field.label, invalid: index == 0 && !value.isEmpty) {
                            TextField(field.label, text: .constant(value), prompt: Text(verbatim: field.prompt))
                                .background(FieldOriginProbe(marker: marker))
                        }
                        let view = row.frame(width: width, alignment: .leading).flayerTextScaleRoot().flayerHostedRoot()
                        let host = NSHostingView(rootView: view)
                        host.frame = NSRect(x: 0, y: 0, width: width, height: 120)
                        host.layoutSubtreeIfNeeded()
                        #expect(marker.isDescendant(of: host))
                        let frame = marker.convert(marker.bounds, to: host)
                        #expect(abs(frame.minX - (width < boundary ? 0 : offset)) < 0.5)
                        #expect(abs(frame.maxX - width) < 0.5)
                    }
                }
            }
        }
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    func theHostKeepsItsBeginningWhenItDoesNotFit(_ language: FlayerL10n.Language) throws {
        try FlayerL10n.$override.withValue(language) {
            let host = "archive.example.invalid · " + FL("来自导入")
            let full = FlayerFit.textWidth(host, font: FlayerFit.nsFont(.cardCaption, scale: 1))
            let available = floor(full) - 1
            let frame = try #require(VodSourceDetailLayout.frames([CGSize(width: full, height: 18)], available: available).first)
            #expect(available > 0 && frame.minX == 0 && frame.width == available)
            #expect(VodSourceDetailLayout.hostTruncation == .tail)
        }
    }

    @Test func theAddressFieldAcceptsAHostAFullAddressAndAPastedApiPath() {
        guard case .valid(let host) = VodSourceManagerRules.check("a.example.invalid") else { Issue.record("host only"); return }
        #expect(host.absoluteString == "https://a.example.invalid")
        guard case .valid(let pasted) = VodSourceManagerRules.check("  http://a.example.invalid:8080/api.php/provide/vod/?ac=list  ") else { Issue.record("pasted"); return }
        #expect(pasted.absoluteString == "http://a.example.invalid:8080")
        #expect(VodSourceManagerRules.check("") == .empty && VodSourceManagerRules.check("   ") == .empty)
    }

    @Test func textThatIsNotAnHttpAddressIsInvalid() {
        for text in ["示例", "abc", "ftp://a.example.invalid", "javascript:alert(1)", "https://", "a b.example.invalid", "https://user:pw@a.example.invalid", "file:///tmp/x"] {
            #expect(VodSourceManagerRules.check(text) == .invalid, "\(text)")
        }
    }

    @Test func addIsDimmedUntilTheAddressIsUsable() {
        var draft = VodSourceDraft()
        #expect(!VodSourceManagerRules.canAdd(draft))
        draft.address = "示例"
        #expect(!VodSourceManagerRules.canAdd(draft))
        draft.address = "a.example.invalid"
        #expect(VodSourceManagerRules.canAdd(draft))
        draft.name = ""
        #expect(VodSourceManagerRules.canAdd(draft), "the name is optional")
    }

    @Test func aWrongAddressIsCalledWrongOnlyAfterTheFieldWasLeft() {
        Self.inChinese {
            var draft = VodSourceDraft(address: "示例")
            #expect(!VodSourceManagerRules.addressIsInvalid(draft) && VodSourceManagerRules.addressNote(draft) == nil, "never while the user types")
            draft.addressVisited = true
            #expect(VodSourceManagerRules.addressIsInvalid(draft))
            #expect(VodSourceManagerRules.addressNote(draft) == "这不是一个网址。示例：https://example.invalid")
            draft.address = "a.example.invalid"
            #expect(!VodSourceManagerRules.addressIsInvalid(draft), "a good address is never marked")
            draft.address = ""
            #expect(!VodSourceManagerRules.addressIsInvalid(draft), "an empty address is dimmed Add, not an error")
        }
    }

    @Test func aRefusalOfTheStoreIsShownUnderTheFields() {
        var draft = VodSourceDraft(address: "a.example.invalid")
        draft.storeError = FL("这个影视源已经添加过了")
        #expect(VodSourceManagerRules.addressNote(draft) == FL("这个影视源已经添加过了"))
        #expect(VodSourceDraft.empty.storeError == nil && VodSourceDraft.empty.address.isEmpty)
    }

    // MARK: Alerts and sheet

    @Test func theDeleteAlertNamesTheSourceAndTheSafeButtonIsCancel() {
        Self.inChinese {
            let text = VodSourceManagerRules.deleteAlert(name: "示例源 A")
            #expect(text.title == "删除“示例源 A”？")
            #expect(text.message == "看过的内容会留在最近播放里，但用这个源的条目将打不开，需要换源。")
            #expect(text.confirm == "删除" && text.cancel == "取消")
        }
        FlayerL10n.$override.withValue(.en) {
            #expect(VodSourceManagerRules.deleteAlert(name: "重试").title == "Delete “重试”?")
            #expect(VodSourceManagerRules.deleteAlert(name: "x").confirm == "Delete")
        }
    }

    @Test func theRenameAlertHasOkAndCancel() {
        Self.inChinese {
            let text = VodSourceManagerRules.renameAlert()
            #expect(text.title == "重命名源" && text.confirm == "好" && text.cancel == "取消")
        }
    }

    @Test func theSheetIsAsTallAsItsListUpToTheLimit() {
        #expect(VodSourceManagerRules.sheetHeight(rowCount: 0) == FlayerMetrics.vodSourceSheetMinHeight)
        #expect(VodSourceManagerRules.sheetHeight(rowCount: 1) > VodSourceManagerRules.sheetHeight(rowCount: 0) - 1)
        #expect(VodSourceManagerRules.sheetHeight(rowCount: 3) > VodSourceManagerRules.sheetHeight(rowCount: 1))
        #expect(VodSourceManagerRules.sheetHeight(rowCount: 40) == FlayerMetrics.vodSourceSheetMaxHeight)
        #expect(FlayerMetrics.vodSourceSheetWidth == 520 && FlayerMetrics.vodSourceSheetMaxHeight == 560)
    }

    // MARK: 0.7.0 - switches, marks, menu, texts

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func features(_ configure: (inout VodSourceManagerFeatures) -> Void = { _ in }) -> VodSourceManagerFeatures {
        var f = VodSourceManagerFeatures(vodEnabled: true)
        configure(&f)
        return f
    }

    private static func health(successes: Int = 0, failures: [VodHealthCause] = []) -> VodSourceHealth {
        var h = VodSourceHealth()
        for _ in 0..<successes { h.record(nil, at: now.addingTimeInterval(-7200)) }
        for cause in failures { h.record(cause, at: now.addingTimeInterval(-300)) }
        return h
    }

    private static func rows(_ sources: [VodSource], features: VodSourceManagerFeatures, health: [UUID: VodSourceHealthModel] = [:],
                             network: [UUID: VodSourceNetworkMark] = [:], hidden: Bool = false, errors: [UUID: String] = [:],
                             reasons: [UUID: VodSourceHiddenReason] = [:]) -> [VodSourceRow] {
        VodSourceManagerRules.rows(sources: sources, states: [:], features: features, health: health, network: network, hidden: hidden,
                                   errors: errors, hiddenReasons: reasons)
    }

    @Test func withEveryFeatureSwitchOffTheRowsAndTheMenuAreTheOldOnes() {
        let old = VodSourceManagerRules.rows(sources: [Self.a, Self.b], states: [:])
        let new = Self.rows([Self.a, Self.b], features: Self.features())
        #expect(old.map(\.name) == new.map(\.name) && old.map(\.host) == new.map(\.host) && old.map(\.canMoveUp) == new.map(\.canMoveUp))
        // The only difference with the master switch on is the way to the source's settings (spec 14.3).
        var expected = old
        for index in expected.indices { expected[index].offersSettings = true }
        #expect(new == expected)
        #expect(old.allSatisfy { $0.health == nil && $0.network == .none && $0.adult == .none && $0.origin == .manual && !$0.offersRestore })
        #expect(VodSourceManagerRules.menu(for: old[0]).map(\.action) == [.test, .rename, .moveUp, .moveDown, .moveToTop, .delete])
        #expect(VodSourceManagerRules.sections(VodSourceManagerFeatures(vodEnabled: true)) == [.sources, .addSource])
        #expect(VodSourceManagerRules.sections(VodSourceManagerFeatures()) == [.sources, .addSource])
    }

    @Test func eachSwitchWithholdsItsOwnEntrances() {
        let paused = VodSourceHealthModel.make(Self.health(failures: [.timeout, .timeout, .timeout]), probing: false)!
        let withMarks = { (f: VodSourceManagerFeatures) in
            Self.rows([Self.a], features: f, health: [Self.a.id: paused], network: [Self.a.id: .active])[0]
        }
        // 源健康度: the mark, the restore item and the third line exist only with it.
        let off = withMarks(Self.features())
        #expect(off.health == nil && !off.offersRestore && off.noteLine(now: Self.now) == nil)
        let healthOn = withMarks(Self.features { $0.health = true })
        #expect(healthOn.health == paused && healthOn.offersRestore && healthOn.noteLine(now: Self.now) != nil)
        // 按源设置网络: the active mark.
        #expect(off.network == .none && withMarks(Self.features { $0.network = true }).network == .active)
        // 导入影视源 and 源列表订阅: their sections, apart from each other.
        #expect(VodSourceManagerRules.sections(Self.features { $0.importing = true }) == [.sources, .addSource, .importExport])
        #expect(VodSourceManagerRules.sections(Self.features { $0.importing = true; $0.feeds = true }) == [.sources, .addSource, .importExport, .feeds])
        #expect(VodSourceManagerRules.sections(Self.features { $0.feeds = true }) == [.sources, .addSource], "the subscriptions need the import")
        // The banner stays when 按源设置网络 is off; the hidden row is absent when 显示成人内容 is on.
        #expect(VodSourceManagerRules.showsPoliciesBanner(Self.features { $0.policiesUnreadable = true; $0.network = false }))
        #expect(!VodSourceManagerRules.showsPoliciesBanner(Self.features()))
        #expect(VodSourceManagerRules.showsHiddenSummary(Self.features { $0.adultFilterActive = true }, hiddenCount: 2))
        #expect(!VodSourceManagerRules.showsHiddenSummary(Self.features { $0.adultFilterActive = true }, hiddenCount: 0))
        #expect(!VodSourceManagerRules.showsHiddenSummary(Self.features(), hiddenCount: 2))
        #expect(!VodSourceManagerRules.showsHiddenSummary(VodSourceManagerFeatures(adultFilterActive: true), hiddenCount: 2), "no master switch, no hidden row")
    }

    /// The switches the manager's entrances depend on; the master switch is one of them.
    enum Switch: String, CaseIterable, CustomTestStringConvertible {
        case master, health, importing, feeds, network, adultFilter
        var testDescription: String { rawValue }
    }

    /// Every switch on and every entrance present; turning one off must take away exactly the entrances that depend on it.
    @Test(arguments: Switch.allCases) func turningOffASwitchFromAllOnTakesAwayItsEntrancesAndOnlyThose(_ off: Switch) {
        let paused = VodSourceHealthModel.make(Self.health(failures: [.timeout, .timeout, .timeout]), probing: false)!
        var feedSource = Self.a
        feedSource.origin = .feed(UUID())
        let features = Self.features {
            $0.health = true; $0.importing = true; $0.feeds = true; $0.network = true; $0.adultFilterActive = true; $0.policiesUnreadable = true
            switch off {
            case .master: $0.vodEnabled = false
            case .health: $0.health = false
            case .importing: $0.importing = false
            case .feeds: $0.feeds = false
            case .network: $0.network = false
            case .adultFilter: $0.adultFilterActive = false
            }
        }
        let masterOn = off != .master
        let row = Self.rows([feedSource], features: features, health: [feedSource.id: paused], network: [feedSource.id: .active])[0]
        let sections = VodSourceManagerRules.sections(features)
        let id = UUID()
        let pages: [VodSourceSubpage] = [.importConfig, .addFeed, .sourceSettings(id)]
        let gated = pages.map { VodSourceManagerRules.gatedPage($0, features: features) != nil }

        #expect((row.health != nil) == (masterOn && off != .health), "the mark of the health record")
        #expect(row.offersRestore == (masterOn && off != .health), "the restore item")
        #expect((row.network == .active) == (masterOn && off != .network), "the mark of the source's own network settings")
        #expect((row.origin != .manual) == (masterOn && off != .importing && off != .feeds), "the origin line of a subscribed source")
        #expect(sections.contains(.importExport) == (masterOn && off != .importing), "the import and export section")
        #expect(sections.contains(.feeds) == (masterOn && off != .importing && off != .feeds), "the subscriptions")
        #expect(VodSourceManagerRules.showsPoliciesBanner(features) == masterOn, "the banner stays while the master switch is on, whatever 网络 says")
        #expect(VodSourceManagerRules.showsHiddenSummary(features, hiddenCount: 2) == (masterOn && off != .adultFilter), "the hidden row")
        #expect(gated == [masterOn && off != .importing, masterOn && off != .importing && off != .feeds, masterOn], "the sub-pages")
        #expect(row.offersSettings == masterOn && row.canTest == masterOn, "the settings item and the test")
    }

    @Test func theFeaturesAreReadFromThePreferences() {
        var p = FlayerPreferences()
        #expect(VodSourceManagerFeatures.make(p) == VodSourceManagerFeatures())
        p.vodEnabled = true
        #expect(VodSourceManagerFeatures.make(p) == VodSourceManagerFeatures(vodEnabled: true, adultFilterActive: true))
        p.setVodOptIn(.sourceHealth, to: true)
        p.setVodOptIn(.sourceFeeds, to: true)
        var f = VodSourceManagerFeatures.make(p)
        #expect(f.health && !f.importing && !f.feeds, "the subscriptions count only with the import switch")
        p.setVodOptIn(.sourceImport, to: true)
        p.setVodOptIn(.includeAdultResults, to: true)
        p.vodSourcePolicies = .unreadable
        f = VodSourceManagerFeatures.make(p)
        #expect(f.importing && f.feeds && !f.adultFilterActive && f.policiesUnreadable && !f.network && !f.perSourceSearch)
        p.vodEnabled = false
        #expect(VodSourceManagerFeatures.make(p) == VodSourceManagerFeatures(), "the master switch gates every other")
    }

    @Test func withTheMasterSwitchOffThereIsNoMarkAndNothingToTest() {
        let paused = VodSourceHealthModel.make(Self.health(failures: [.timeout, .timeout, .timeout]), probing: false)!
        var adult = Self.a
        adult.origin = .importedConfig
        let f = VodSourceManagerFeatures(health: true, importing: true, feeds: true, network: true)
        let rows = Self.rows([adult], features: f, health: [adult.id: paused], network: [adult.id: .active])
        let row = rows[0]
        #expect(row.health == nil && row.network == .none && row.adult == .none && row.origin == .manual && !row.offersRestore && !row.offersSettings)
        #expect(!row.canTest && !VodSourceManagerRules.canTestAll(rows))
        #expect(VodSourceManagerRules.menu(for: row).first { $0.action == .test }?.isEnabled == false)
        Self.inChinese {
            #expect(VodSourceManagerRules.testAllNote(f) == "打开“影视”后才能测试。")
            #expect(VodSourceManagerRules.testAllNote(Self.features()) == nil)
        }
    }

    @Test func theMenuOffersRestoreAndSettingsWhereTheyApplyAndNoMovesForAHiddenRow() {
        var row = Self.row()
        row.offersRestore = true
        row.offersSettings = true
        #expect(VodSourceManagerRules.menu(for: row).map(\.action) == [.test, .restore, .settings, .rename, .moveUp, .moveDown, .moveToTop, .delete])
        Self.inChinese {
            #expect(VodSourceManagerRules.menu(for: row).map { $0.action.title } == ["测试连通", "立即恢复", "源设置…", "重命名…", "上移", "下移", "移到最前", "删除…"])
        }
        row.isHidden = true
        #expect(VodSourceManagerRules.menu(for: row).map(\.action) == [.test, .restore, .settings, .rename, .delete])
        #expect(VodSourceManagerRules.menu(for: row).filter(\.dividerAbove).map(\.action) == [.delete])
        #expect(VodSourceAction.allCases == [.test, .restore, .settings, .rename, .moveUp, .moveDown, .moveToTop, .delete])
    }

    // MARK: Health

    @Test func theSuccessRateIsRoundedAndTheToneFollowsTheFailuresInARow() throws {
        let rate = try #require(VodSourceHealthModel.make(Self.health(successes: 24, failures: [.timeout]), probing: false)) // 24 of 25 = 96%
        #expect(rate.state == .record(percent: 96, consecutiveFailures: 1, lastFailure: .timeout, lastFailureAt: Self.now.addingTimeInterval(-300)))
        #expect(VodSourceHealthRules.tone(rate) == .warning)
        let clean = try #require(VodSourceHealthModel.make(Self.health(successes: 2), probing: false))
        #expect(clean.state == .record(percent: 100, consecutiveFailures: 0, lastFailure: nil, lastFailureAt: nil))
        #expect(VodSourceHealthRules.tone(clean) == .neutral && VodSourceHealthRules.symbol(clean) == "waveform.path.ecg")
        let third = try #require(VodSourceHealthModel.make(Self.health(successes: 1, failures: [.timeout, .timeout]), probing: false)) // 1 of 3
        if case .record(let percent, _, _, _) = third.state { #expect(percent == 33) } else { Issue.record("not a record") }
        #expect(VodSourceHealthModel.make(nil, probing: false) == nil, "no record, no mark")
        #expect(VodSourceHealthModel.make(VodSourceHealth(), probing: false) == nil, "an empty record is no mark either")
        Self.inChinese {
            #expect(VodSourceHealthRules.badgeText(rate, now: Self.now) == "成功率 96%")
            #expect(VodSourceHealthRules.spoken(rate, now: Self.now) == "成功率 96%")
            #expect(VodSourceHealthRules.help(rate) == nil)
        }
    }

    @Test func thePauseHintIsGivenOnTheRowWhoseElementIgnoresItsChildren() throws {
        let paused = try #require(VodSourceHealthModel.make(Self.health(failures: [.timeout, .timeout, .timeout]), probing: false))
        let rate = try #require(VodSourceHealthModel.make(Self.health(successes: 20), probing: false))
        let features = Self.features { $0.health = true }
        let pausedRow = Self.rows([Self.a], features: features, health: [Self.a.id: paused])[0]
        let rateRow = Self.rows([Self.b], features: features, health: [Self.b.id: rate])[0]
        Self.inChinese {
            #expect(VodSourceManagerSections.pauseHint(pausedRow) == VodSourceHealthRules.help(paused))
            #expect(VodSourceManagerSections.pauseHint(pausedRow).contains("30 分钟"))
            #expect(VodSourceManagerSections.pauseHint(rateRow).isEmpty, "a source that is not paused has no hint")
        }
    }

    @Test func anAutoPausedSourceSaysWhenItIsTriedAgainInThreeWays() throws {
        let h = Self.health(failures: [.timeout, .timeout, .timeout])
        let retryAt = try #require(h.retryAt)
        // The record was made 300 s before `now`; 1800 s after that the source is tried again.
        let waiting = try #require(VodSourceHealthModel.make(h, probing: false))
        #expect(waiting.state == .autoPaused(retryAt: retryAt, probing: false, consecutiveFailures: 3, lastFailure: .timeout, lastFailureAt: Self.now.addingTimeInterval(-300)))
        #expect(VodSourceHealthRules.tone(waiting) == .warning && VodSourceHealthRules.symbol(waiting) == "pause.circle")
        try Self.inChinese {
            #expect(VodSourceHealthRules.badgeText(waiting, now: retryAt.addingTimeInterval(-23 * 3600 - 1800)) == "已自动停用 · 23小时后重试")
            #expect(VodSourceHealthRules.badgeText(waiting, now: retryAt.addingTimeInterval(-5 * 60 - 10)) == "已自动停用 · 5分钟后重试")
            #expect(VodSourceHealthRules.badgeText(waiting, now: retryAt.addingTimeInterval(-3 * 86400 - 3600)) == "已自动停用 · 3天后重试")
            #expect(VodSourceHealthRules.badgeText(waiting, now: retryAt.addingTimeInterval(-30)) == "已自动停用 · 即将重试")
            #expect(VodSourceHealthRules.badgeText(waiting, now: retryAt.addingTimeInterval(60)) == "已自动停用 · 即将重试", "the time has come, the retry has not started")
            #expect(VodSourceHealthRules.spoken(waiting, now: retryAt.addingTimeInterval(-5 * 60 - 10)) == "已自动停用，5分钟后重试")
            #expect(VodSourceHealthRules.spoken(waiting, now: retryAt.addingTimeInterval(-30)) == "已自动停用，即将重试")
            let probing = try #require(VodSourceHealthModel.make(h, probing: true))
            #expect(VodSourceHealthRules.badgeText(probing, now: retryAt.addingTimeInterval(-3600)) == "已自动停用 · 正在重试…")
            #expect(VodSourceHealthRules.spoken(probing, now: retryAt.addingTimeInterval(-3600)) == "已自动停用，正在重试")
            #expect(VodSourceHealthRules.help(waiting) == "连续失败 3 次后自动停用 30 分钟；之后再失败，依次停用 24 小时、7 天。到时会自动重试一次，成功就恢复。")
        }
    }

    @Test func theDurationAndTheTimeSinceAFailureAreWordedInTheLargestUnit() {
        Self.inChinese {
            #expect(VodSourceHealthRules.duration(23 * 3600 + 1800) == "23小时")
            #expect(VodSourceHealthRules.duration(5 * 60 + 10) == "5分钟")
            #expect(VodSourceHealthRules.duration(3 * 86400 + 7200) == "3天")
            #expect(VodSourceHealthRules.ago(20) == "刚刚")
            #expect(VodSourceHealthRules.ago(300) == "5分钟前")
        }
    }

    @Test func theThirdLineCountsTheFailuresNamesTheCauseAndSaysHowLongAgo() throws {
        let one = try #require(VodSourceHealthModel.make(Self.health(successes: 3, failures: [.unreachable]), probing: false))
        let three = try #require(VodSourceHealthModel.make(Self.health(failures: [.timeout, .timeout, .timeout]), probing: false))
        let none = try #require(VodSourceHealthModel.make(Self.health(successes: 3), probing: false))
        Self.inChinese {
            #expect(VodSourceHealthRules.detailLine(one, now: Self.now) == "连续失败 1 次 · 最近失败：连不上 · 5分钟前")
            #expect(VodSourceHealthRules.detailLine(three, now: Self.now) == "连续失败 3 次 · 最近失败：超时 · 5分钟前")
            #expect(VodSourceHealthRules.detailLine(three, now: Self.now.addingTimeInterval(-290)) == "连续失败 3 次 · 最近失败：超时 · 刚刚")
            #expect(VodSourceHealthRules.detailLine(none, now: Self.now) == nil)
        }
    }

    @Test func everyHealthCauseHasItsOwnWords() {
        let causes: [VodHealthCause] = [.timeout, .unreachable, .refused, .tooLarge, .httpError, .unsupported, .malformed]
        Self.inChinese {
            let texts = causes.map(VodSourceHealthRules.causeText)
            #expect(texts == ["超时", "连不上", "要求跳转，未跟随", "返回内容过大", "服务器返回错误", "不是支持的接口", "返回内容看不懂"])
            #expect(Set(texts).count == causes.count)
        }
    }

    // MARK: Marks, notes and the origin

    @Test func atMostTwoMarksAreDrawnAndAllAreSpoken() throws {
        let paused = try #require(VodSourceHealthModel.make(Self.health(failures: [.timeout, .timeout, .timeout]), probing: false))
        var imported = Self.a
        imported.origin = .importedConfig
        imported.adult = true
        let f = Self.features { $0.health = true; $0.network = true; $0.importing = true }
        let row = Self.rows([imported], features: f, health: [imported.id: paused], network: [imported.id: .active])[0]
        #expect(row.badges == [.health(paused), .network(active: true)], "the adult mark is the third and does not fit")
        #expect(row.adult == .shown && row.allBadgeCount == 3)
        Self.inChinese {
            let spoken = row.spokenBadges(now: Self.now.addingTimeInterval(1500 - 5 * 60 - 10))  // the retry is 1500 s after `now`
            #expect(spoken == ["来自导入", "已自动停用，5分钟后重试", "有单独的网络设置", "成人源"])
        }
        var plain = row
        plain.network = .paused(.sourceChanged)
        plain.health = nil
        plain.adult = .none
        #expect(plain.badges == [.network(active: false)])
        Self.inChinese { #expect(plain.spokenBadges(now: Self.now).contains("网络设置未生效")) }
    }

    @Test func aSubscribedRowSpeaksTheSubscriptionWording() {
        var subscribed = Self.b
        subscribed.origin = .feed(UUID())
        let row = Self.rows([subscribed], features: Self.features { $0.importing = true; $0.feeds = true })[0]
        Self.inChinese { #expect(row.spokenBadges(now: Self.now) == ["来自订阅"]) }
    }

    @Test func theSubscribeAnswerOfACancelledRequestIsDroppedWhenANewOneIsRunning() {
        // The counter of VodSourceFeedLive: press 订阅 (1), 取消 (2), press again (3); the answer of request 1 arrives while 3 runs.
        var counter = 0
        counter += 1
        let first = counter
        counter += 1  // cancel
        counter += 1
        let second = counter
        #expect(!VodSourceManagerRules.importAnswerIsShown(generation: first, current: counter), "the old answer must not finish the new request")
        #expect(VodSourceManagerRules.importAnswerIsShown(generation: second, current: counter))
    }

    @Test func withTheMasterSwitchOffTheListTakesEverySource() {
        let all = [Self.a, Self.b, Self.c]
        let displayed = [Self.a]
        #expect(VodSourceManagerRules.listedSources(vodEnabled: false, all: all, displayed: displayed).map(\.id) == all.map(\.id))
        #expect(VodSourceManagerRules.listedSources(vodEnabled: true, all: all, displayed: displayed).map(\.id) == displayed.map(\.id))
    }

    @Test func theThirdLineIsTheFirstOfItsConditions() throws {
        let failing = try #require(VodSourceHealthModel.make(Self.health(successes: 5, failures: [.unreachable]), probing: false))
        var row = Self.rows([Self.a], features: Self.features { $0.health = true }, health: [Self.a.id: failing])[0]
        Self.inChinese {
            #expect(row.noteLine(now: Self.now) == VodSourceNoteLine(text: "连续失败 1 次 · 最近失败：连不上 · 5分钟前", isWarning: false))
            row.network = .paused(.sourceChanged)
            #expect(row.noteLine(now: Self.now) == VodSourceNoteLine(text: "源地址变了，原来的网络设置已暂停使用。打开“源设置…”重新保存。", isWarning: true))
            row.network = .paused(.importedRouteNotAllowed)
            #expect(row.noteLine(now: Self.now)?.text == "从配置导入的源不能使用 DoH 或代理，这个源暂时无法联网。打开“源设置…”清除。")
            row.network = .paused(.disabled)
            #expect(row.noteLine(now: Self.now)?.text == "这个源有单独的网络设置；“按源设置网络”关闭时它不会联网。")
            row.actionError = "这个源已不存在。"
            #expect(row.noteLine(now: Self.now) == VodSourceNoteLine(text: "这个源已不存在。", isWarning: true), "a failed action comes first")
        }
    }

    @Test func aHiddenRowSaysWhyItIsHidden() {
        let sources = [Self.a, Self.b, Self.c, Self.source("示例源 D", host: "d")]
        let reasons: [UUID: VodSourceHiddenReason] = [Self.a.id: .flag, Self.b.id: .nameMatch, Self.c.id: .flagAndNameMatch]
        let rows = Self.rows(sources, features: Self.features { $0.adultFilterActive = true }, hidden: true, reasons: reasons)
        #expect(rows.allSatisfy { $0.isHidden && !$0.canMoveUp && !$0.canMoveDown })
        #expect(rows.map(\.adult) == [.hidden(.flag), .hidden(.nameMatch), .hidden(.flagAndNameMatch), .hidden(nil)])
        Self.inChinese {
            #expect(rows.map { $0.noteLine(now: Self.now)?.text } == ["已标为成人源。可在“源设置…”里取消标记。", "名称看起来像成人分类。改名后会重新判断。",
                                                                       "已标为成人源，名称也像成人分类。", "不参与搜索和播放。"])
            #expect(rows.allSatisfy { $0.noteLine(now: Self.now)?.isWarning == false })
            #expect(VodSourceManagerRules.hiddenSummaryTitle(count: 1) == "已隐藏 1 个源")
            #expect(VodSourceManagerRules.hiddenSummaryTitle(count: 2) == "已隐藏 2 个源")
            #expect(VodSourceManagerRules.hiddenToggleTitle(expanded: false) == "显示" && VodSourceManagerRules.hiddenToggleTitle(expanded: true) == "收起")
            #expect(VodSourceManagerRules.hiddenToggleLabel(expanded: false) == "显示已隐藏的源")
            #expect(VodSourceManagerRules.hiddenToggleLabel(expanded: true) == "收起已隐藏的源")
        }
    }

    @Test func aVisibleRowSaysAdultOnlyWhenTheFilterIsOff() {
        var adult = Self.a
        adult.adult = true
        #expect(Self.rows([adult], features: Self.features { $0.adultFilterActive = false })[0].adult == .shown)
        #expect(Self.rows([adult], features: Self.features { $0.adultFilterActive = true })[0].adult == .none)
        #expect(Self.rows([Self.b], features: Self.features())[0].adult == .none)
    }

    @Test func theOriginIsSaidOnlyWhileItsSwitchIsOn() {
        var imported = Self.a, subscribed = Self.b, manual = Self.c
        imported.origin = .importedConfig
        subscribed.origin = .feed(UUID())
        manual.origin = .manual
        let sources = [imported, subscribed, manual]
        func origins(_ f: VodSourceManagerFeatures) -> [String?] { Self.rows(sources, features: f).map(\.originNote) }
        Self.inChinese {
            #expect(origins(Self.features { $0.importing = true; $0.feeds = true }) == ["来自导入", "来自订阅", nil])
            #expect(origins(Self.features { $0.importing = true }) == ["来自导入", nil, nil])
            #expect(origins(Self.features { $0.feeds = true }) == [nil, nil, nil], "the subscriptions need the import")
            #expect(origins(Self.features()) == [nil, nil, nil])
            #expect(origins(VodSourceManagerFeatures(importing: true, feeds: true)) == [nil, nil, nil], "master off")
        }
        // The note of a subscription is the words only: the feed of this id is not in any list, and no address stands in the note.
        Self.inChinese {
            let note = Self.rows([subscribed], features: Self.features { $0.importing = true; $0.feeds = true })[0].originNote
            #expect(note == "来自订阅" && !(note ?? "").contains("://") && !(note ?? "").contains(subscribed.baseURL.host() ?? "-"))
        }
    }

    @Test func theImportedFlagAloneIsNotAnOrigin() {
        var routed = Self.a
        routed.publicNetworkOnly = true
        #expect(routed.publicNetworkOnly)
        let row = Self.rows([routed], features: Self.features { $0.importing = true; $0.feeds = true })[0]
        #expect(row.origin == .manual && row.originNote == nil)
    }

    // MARK: Network mark

    @Test func theNetworkMarkFollowsTheStoredRecordAndTheSwitches() throws {
        var p = FlayerPreferences()
        p.vodEnabled = true
        var source = Self.a
        p.vodSources = [source]
        #expect(VodSourceManagerRules.networkMark(for: source, preferences: p) == .none, "no record, no mark")
        let policy = try VodSourceNetworkPolicy(userAgent: "Fixture/1.0", proxy: nil, resolver: nil, resolverBootstrapIP: nil)
        p.vodSourcePolicies.rows[source.id.uuidString] = .init(binding: VodNetworkPolicyTable.binding(source), policy: policy)
        #expect(VodSourceManagerRules.networkMark(for: source, preferences: p) == .paused(.disabled), "the switch is off")
        p.setVodOptIn(.networkPolicy, to: true)
        #expect(VodSourceManagerRules.networkMark(for: source, preferences: p) == .active)
        source.baseURL = URL(string: "https://elsewhere.example.invalid")!
        #expect(VodSourceManagerRules.networkMark(for: source, preferences: p) == .paused(.sourceChanged))
        p.vodSourcePolicies.unreadable = true
        #expect(VodSourceManagerRules.networkMark(for: source, preferences: p) == .none, "the banner speaks for a damaged table")
        p.vodSourcePolicies.unreadable = false
        p.vodEnabled = false
        #expect(VodSourceManagerRules.networkMark(for: source, preferences: p) == .none)
    }

    // MARK: Sizes and order

    @Test func theLayoutHeightGrowsWithTheSectionsAndStaysBetweenTheLimits() {
        let base = VodSourceManagerRules.sheetHeight(layout: VodSourceSheetLayout())
        #expect(base == FlayerMetrics.vodSourceSheetMinHeight)
        #expect(VodSourceManagerRules.sheetHeight(layout: VodSourceSheetLayout(rows: 3)) == VodSourceManagerRules.sheetHeight(rowCount: 3), "the 0.6 height")
        // Two rows stand between the limits (330 + 2 x 52 = 434), where every addition shows.
        let one = VodSourceManagerRules.sheetHeight(layout: VodSourceSheetLayout(rows: 2))
        let tall = VodSourceManagerRules.sheetHeight(layout: VodSourceSheetLayout(rows: 2, tallRows: 1))
        #expect(tall > one, "a row with a third line is taller")
        let withImport = VodSourceManagerRules.sheetHeight(layout: VodSourceSheetLayout(rows: 2, hasImportSection: true))
        #expect(withImport > one, "the import section adds its height")
        let withHidden = VodSourceManagerRules.sheetHeight(layout: VodSourceSheetLayout(rows: 2, hiddenRows: 1))
        #expect(withHidden > one, "an open hidden list adds its rows")
        #expect(VodSourceManagerRules.sheetHeight(layout: VodSourceSheetLayout(rows: 40, tallRows: 40, hasHiddenSummary: true, hiddenRows: 4,
                                                                               hasImportSection: true, feedRows: 9)) == FlayerMetrics.vodSourceSheetMaxHeight)
        #expect(VodSourceManagerRules.sheetHeight(rowCount: 0) == FlayerMetrics.vodSourceSheetMinHeight, "the 0.6 rule is unchanged")
    }

    @Test func theSubpageHeights() {
        #expect(VodSourceManagerRules.subpageHeight(.importConfig) == 460)
        #expect(VodSourceManagerRules.subpageHeight(.addFeed) == 380)
        #expect(VodSourceManagerRules.subpageHeight(.sourceSettings(UUID())) == 560)
        func result(_ skipped: Int) -> VodSourceSubpage {
            .importResult(VodImportSummary(added: 1, existing: 0, hiddenAdult: 0,
                                           skipped: (0..<skipped).map { .init(ordinal: $0 + 1, name: nil, reason: .duplicate) }))
        }
        #expect(VodSourceManagerRules.subpageHeight(result(0)) == 360)
        #expect(VodSourceManagerRules.subpageHeight(result(4)) == 412)
        #expect(VodSourceManagerRules.subpageHeight(result(40)) == 560)
    }

    @Test func aDragInTheVisibleListLandsWhereTheHiddenSourcesAreLeftAlone() {
        let ids = (0..<5).map { _ in UUID() }   // store order: 0 1 2 3 4; 1 and 3 are hidden
        let visible = [ids[0], ids[2], ids[4]]
        var move = VodSourceManagerRules.storeMove(visible: visible, all: ids, fromOffsets: IndexSet(integer: 2), toOffset: 0)
        #expect(move.offsets == IndexSet(integer: 4) && move.destination == 0)
        move = VodSourceManagerRules.storeMove(visible: visible, all: ids, fromOffsets: IndexSet(integer: 0), toOffset: 3)
        #expect(move.offsets == IndexSet(integer: 0) && move.destination == 5, "to the end of the visible list is after its last row")
        move = VodSourceManagerRules.storeMove(visible: visible, all: ids, fromOffsets: IndexSet(integer: 0), toOffset: 2)
        #expect(move.offsets == IndexSet(integer: 0) && move.destination == 4, "in front of the third visible row")
        #expect(VodSourceManagerRules.storeStep(of: ids[2], up: true, visible: visible, all: ids)?.destination == 0)
        #expect(VodSourceManagerRules.storeStep(of: ids[2], up: false, visible: visible, all: ids)?.destination == 5)
        #expect(VodSourceManagerRules.storeStep(of: ids[0], up: true, visible: visible, all: ids) == nil)
        #expect(VodSourceManagerRules.storeStep(of: ids[4], up: false, visible: visible, all: ids) == nil)
    }

    // MARK: Error texts

    @Test func everySupplyErrorHasWordsInEveryContextItIsShownIn() {
        let errors: [VodSupplyError] = [.disabled, .invalidConfig, .invalidAddress, .tooLarge, .invalidOptions, .unknownSource, .unknownFeed,
                                        .duplicateFeed, .busy, .stale, .tooManySources, .cooldown, .storage]
        let contexts: [VodSupplyContext] = [.importConfig, .subscribe, .refresh, .interval, .unsubscribe, .configure, .restore, .export]
        Self.inChinese {
            for context in contexts {
                let texts = errors.compactMap { VodSourceManagerRules.supplyErrorText($0, context: context) }
                #expect(texts.allSatisfy { !$0.isEmpty && !$0.contains("://") && !$0.contains("@") }, "no address in a text (\(context))")
                #expect(Set(texts).count == texts.count, "no two errors share a text (\(context))")
                #expect(texts.count == errors.count - (context == .restore ? 1 : 0), "only the switch of a restore is silent (\(context))")
            }
            #expect(VodSourceManagerRules.supplyErrorText(VodSupplyError.disabled, context: .importConfig) == "“导入影视源”已关闭。")
            #expect(VodSourceManagerRules.supplyErrorText(VodSupplyError.disabled, context: .refresh) == "“源列表订阅”已关闭。")
            #expect(VodSourceManagerRules.supplyErrorText(VodSupplyError.disabled, context: .configure) == "打开“影视”后才能修改。")
            #expect(VodSourceManagerRules.supplyErrorText(VodSupplyError.invalidConfig, context: .importConfig) == "这不是可以识别的 TVBox 配置。")
            #expect(VodSourceManagerRules.supplyErrorText(VodSupplyError.invalidConfig, context: .subscribe) == "这个列表里没有可以导入的源。")
            #expect(VodSourceManagerRules.supplyErrorText(VodSupplyError.tooManySources, context: .refresh) == "源列表已满 1024 个源，这次更新没有完成。")
            #expect(VodSourceManagerRules.supplyErrorText(VodSupplyError.invalidOptions, context: .interval) == "更新间隔要在 1 到 90 天之间。")
            #expect(VodSourceManagerRules.supplyErrorText(VodSupplyError.storage, context: .restore) == "无法保存设置。")
            #expect(VodSourceManagerRules.supplyErrorText(VodSupplyError.unknownSource, context: .restore) == "这个源已不存在。")
        }
    }

    @Test func theAnswerOfACancelledAddressImportIsDroppedButAFileOrPastedTextAfterwardsIsShown() {
        // Address request 1 is cancelled (the counter moves to 2); a JSON or file import afterwards carries no generation.
        #expect(!VodSourceManagerRules.importAnswerIsShown(generation: 1, current: 2))
        #expect(VodSourceManagerRules.importAnswerIsShown(generation: nil, current: 2))
        #expect(VodSourceManagerRules.importAnswerIsShown(generation: 3, current: 3))
    }

    @Test func aCancelledImportShowsNothingAndTheClientsOwnWordsAreUsed() {
        Self.inChinese {
            #expect(VodSourceManagerRules.supplyErrorText(CancellationError(), context: .importConfig) == nil)
            #expect(VodSourceManagerRules.supplyErrorText(VodSupplyError.stale, context: .importConfig, userCancelled: true) == nil)
            #expect(VodSourceManagerRules.supplyErrorText(VodSupplyError.stale, context: .importConfig) == "设置在读取期间改变了，这次没有完成。")
            #expect(VodSourceManagerRules.supplyErrorText(VodClientError.timeout, context: .importConfig) == "网络请求超时")
            #expect(VodSourceManagerRules.supplyErrorText(VodClientError.invalidJSON, context: .subscribe) == "返回内容看不懂")
            #expect(VodSourceManagerRules.supplyErrorText(NSError(domain: "x", code: 1), context: .importConfig) == "无法完成，请重试。")
        }
    }

    @Test func theResetAlertSaysWhatItDoesAndTheBannerIsWorded() {
        Self.inChinese {
            let alert = VodSourceManagerRules.resetPoliciesAlert()
            #expect(alert.title == "重置所有网络设置？" && alert.confirm == "重置" && alert.cancel == "取消")
            #expect(alert.message == "网络设置数据已损坏。重置后，所有源的 User-Agent、DoH 与代理设置都会清除，源会改用默认方式联网。")
            #expect(VodSourceManagerRules.policiesBannerText == "网络设置数据已损坏，所有源暂时无法联网。")
            #expect(VodSourceManagerRules.policiesBannerButton == "重置所有网络设置…")
            #expect(VodSourceManagerRules.restoredAnnouncement(name: "示例源 A") == "已恢复“示例源 A”")
        }
        let built = VodSourceDialogs.resetPoliciesAlert()
        #expect(built.alert.buttons.map(\.title).count == 2 && built.reset.hasDestructiveAction && !built.cancel.hasDestructiveAction)
        #expect(built.alert.buttons.first === built.cancel, "Return is the safe button")
    }
}

// MARK: - Import, export and subscriptions (spec 4, 5, 6, 8)

extension VodSourceManagerTests {
    private static let at = Date(timeIntervalSince1970: 1_800_000_000)

    private func summary(added: Int = 0, existing: Int = 0, hiddenAdult: Int = 0, skipped: [VodImportSummary.VodSkippedLine] = []) -> VodImportSummary {
        VodImportSummary(added: added, existing: existing, hiddenAdult: hiddenAdult, skipped: skipped)
    }

    private func skip(_ ordinal: Int, _ name: String? = nil, _ reason: VodImportSkip = .scriptOrPlugin) -> VodImportSummary.VodSkippedLine {
        .init(ordinal: ordinal, name: name, reason: reason)
    }

    private func feedRow(days: Int = 3, lastSuccess: Date? = nil, failure: VodHealthCause? = nil, next: Date = Date(timeIntervalSince1970: 1_800_000_000),
                         members: Int = 18, refreshing: Bool = false) -> VodSourceFeedRow {
        VodSourceFeedRow(id: UUID(), address: "https://feed.example.invalid/星环/tvbox.json", host: "feed.example.invalid", intervalDays: days,  // l10n-ignore
                         lastSuccess: lastSuccess, lastFailure: failure, nextCheck: next, memberCount: members, isRefreshing: refreshing)
    }

    // MARK: The summary line (5.7)

    @Test func theSummaryJoinsTheSegmentsAboveZeroAndUsesTheSingularSentences() {
        Self.inChinese {
            #expect(VodSourceManagerRules.importSummaryText(summary(added: 3, existing: 1, skipped: [skip(2), skip(5), skip(9), skip(11)]))
                    == "新增 3 个源 · 1 个已在源列表里 · 跳过 4 个站点")
            #expect(VodSourceManagerRules.importSummaryText(summary(added: 1)) == "新增 1 个源")
            #expect(VodSourceManagerRules.importSummaryText(summary(existing: 1, skipped: [skip(1)])) == "1 个已在源列表里 · 跳过 1 个站点")
            #expect(VodSourceManagerRules.importSummaryText(summary(added: 2, existing: 2)) == "新增 2 个源 · 2 个已在源列表里")
        }
    }

    @Test func theTwoSpecialSummariesAndTheirTones() {
        Self.inChinese {
            let empty = summary()
            #expect(VodSourceManagerRules.importSummaryText(empty) == "配置里没有站点。")
            #expect(VodSourceManagerRules.importSummaryTone(empty) == .info)
            #expect(VodSourceManagerRules.importSummarySymbol(empty) == "info.circle")
            let none = summary(skipped: [skip(1), skip(2), skip(3)])
            #expect(VodSourceManagerRules.importSummaryText(none) == "没有可以导入的站点")
            #expect(VodSourceManagerRules.importSummaryTone(none) == .warning)
            #expect(VodSourceManagerRules.importSummarySymbol(none) == "exclamationmark.triangle.fill")
            let some = summary(added: 1)
            #expect(VodSourceManagerRules.importSummaryTone(some) == .success)
            #expect(VodSourceManagerRules.importSummarySymbol(some) == "checkmark.circle.fill")
            #expect(VodSourceManagerRules.importSummarySpoken(some) == "导入完成：新增 1 个源")
        }
    }

    @Test func theNotesUnderTheSummaryFollowTheCounts() {
        Self.inChinese {
            #expect(VodSourceManagerRules.importSummaryNotes(summary(added: 3, hiddenAdult: 1))
                    == ["新增的源已加入源列表，和手动添加的源一起参与搜索与自动选线。", "其中 1 个标为成人源，已按“显示成人内容”的设置隐藏。"])
            #expect(VodSourceManagerRules.importSummaryNotes(summary(added: 3, hiddenAdult: 2)).last == "其中 2 个标为成人源，已按“显示成人内容”的设置隐藏。")
            #expect(VodSourceManagerRules.importSummaryNotes(summary(existing: 1)).isEmpty, "nothing was added: nothing to say about new sources")
        }
    }

    @Test func theSummaryIsMadeFromTheReportWithTheVisibilityOfTheMoment() {
        let hiddenOne = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!)  // l10n-ignore
        let shown = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!)  // l10n-ignore
        let known = VodSource(name: "示例源 C", baseURL: URL(string: "https://c.example.invalid")!)  // l10n-ignore
        let report = VodImportReport(accepted: [hiddenOne, shown, known], skipped: [VodSkippedSite(index: 4, reason: .searchDisabled), VodSkippedSite(index: 1, reason: .duplicate)],
                                     added: 2)
        let made = VodImportSummary.make(report, isVisible: { $0.id != hiddenOne.id })
        #expect(made.added == 2 && made.existing == 1 && made.hiddenAdult == 1)
        #expect(made.skipped.map(\.ordinal) == [5, 2], "the ordinal is the index + 1, in the report's order")
        #expect(VodSourceManagerRules.orderedSkips(made).map(\.ordinal) == [2, 5], "the page lists them by ordinal")
        #expect(made.skipped.allSatisfy { $0.name == nil })
    }

    @Test func eachSkipReasonHasItsOwnWordsAndTheLabelNamesTheSiteWhenItCanBeNamed() {
        Self.inChinese {
            let reasons: [VodImportSkip] = [.malformed, .scriptOrPlugin, .xmlNotSupported, .unsupportedProtocol, .notDirectCMS, .unsafeEndpoint,
                                            .searchDisabled, .duplicate, .limit]
            let texts = reasons.map(VodSourceManagerRules.skipText)
            #expect(texts.allSatisfy { !$0.isEmpty } && Set(texts).count == 9)
            #expect(VodSourceManagerRules.skipText(.scriptOrPlugin) == "需要脚本或插件，暂不支持")
            #expect(VodSourceManagerRules.skipText(.duplicate) == "与配置里前面的站点重复")
            #expect(VodSourceManagerRules.skippedLabel(skip(2, "星环夜话")) == "第 2 个 · 星环夜话")  // l10n-ignore
            #expect(VodSourceManagerRules.skippedLabel(skip(5)) == "第 5 个")
            #expect(VodSourceManagerRules.skippedLabel(skip(7, "")) == "第 7 个", "an empty name is no name")
        }
    }

    // MARK: The import form (5)

    @Test func theImportAddressNeedsASchemeAndAHost() throws {
        #expect(VodSourceManagerRules.importAddressCheck("") == .empty)
        #expect(VodSourceManagerRules.importAddressCheck("   ") == .empty)
        for wrong in ["example.invalid", "ftp://example.invalid/a.json", "https://", "file:///tmp/a.json", "没有网址"] {  // l10n-ignore
            #expect(VodSourceManagerRules.importAddressCheck(wrong) == .invalid, "\(wrong) is not an http(s) address")
        }
        let url = try #require(URL(string: "https://example.invalid/tvbox.json"))
        #expect(VodSourceManagerRules.importAddressCheck("  https://example.invalid/tvbox.json \n") == .valid(url))
        #expect(VodSourceManagerRules.importAddressCheck("HTTP://example.invalid/tvbox.json") != .invalid, "the scheme is not case sensitive")
    }

    @Test func importWorksForAnAddressOrTextAndNotWhileARequestRuns() {
        var draft = VodImportDraft.empty
        #expect(!VodSourceManagerRules.canImport(draft))
        draft.address = "https://example.invalid/tvbox.json"
        #expect(VodSourceManagerRules.canImport(draft))
        draft.isBusy = true
        #expect(!VodSourceManagerRules.canImport(draft))
        draft.isBusy = false
        draft.address = "nope"
        #expect(!VodSourceManagerRules.canImport(draft))
        draft.mode = .json
        #expect(!VodSourceManagerRules.canImport(draft), "an empty JSON cannot be sent")
        draft.json = " \n "
        #expect(!VodSourceManagerRules.canImport(draft), "blanks are no JSON")
        draft.json = "{ \"sites\": [] }"
        #expect(VodSourceManagerRules.canImport(draft), "the address of the other mode does not matter")
    }

    @Test func aWrongAddressIsCalledWrongOnlyAfterItWasLeft() {
        var draft = VodImportDraft.empty
        draft.address = "nope"
        #expect(!VodSourceManagerRules.importAddressIsInvalid(draft))
        draft.addressVisited = true
        #expect(VodSourceManagerRules.importAddressIsInvalid(draft))
        Self.inChinese {
            #expect(VodSourceManagerRules.importAddressNote(draft, feedsOffered: true) == "这不是一个网址。示例：https://example.invalid")
        }
        draft.mode = .json
        #expect(!VodSourceManagerRules.importAddressIsInvalid(draft), "no address check in the paste mode")
    }

    @Test func theAddressHintMentionsSubscribingOnlyWhereSubscribingExists() {
        Self.inChinese {
            let with = VodSourceManagerRules.importAddressHint(feedsOffered: true)
            let without = VodSourceManagerRules.importAddressHint(feedsOffered: false)
            #expect(without == "Flayer 会读取这个地址一次。")
            #expect(with == "Flayer 会读取这个地址一次。要按间隔自动更新，请改用“添加订阅…”。")
        }
    }

    // MARK: Export (4.3)

    @Test func theExportNoteSaysWhatHappenedAndNothingMore() {
        Self.inChinese {
            let done = VodSourceManagerRules.exportDone(fileName: "Flayer 影视源.json")
            #expect(done.text == "已导出到“Flayer 影视源.json”。" && !done.isFailure)
            let off = VodSourceManagerRules.exportFailed(VodSupplyError.disabled)
            #expect(off.text == "“导入影视源”已关闭。" && off.isFailure)
            let tooLarge = VodSourceManagerRules.exportFailed(VodSupplyError.tooLarge)
            #expect(tooLarge.text == "配置超过 1 MiB，无法导出。" && tooLarge.isFailure)
            let count = VodSourceManagerRules.exportFailed(VodSupplyError.tooManySources)
            #expect(count.text == "一份配置最多可导出 256 个站点。" && count.isFailure)
            let write = VodSourceManagerRules.exportFailed(CocoaError(.fileWriteNoPermission))
            #expect(write.text == "无法写入这个文件。" && write.isFailure)
            #expect(VodSourceManagerRules.exportFileName == "Flayer 影视源.json")
        }
    }

    // MARK: Subscriptions (6)

    @Test(arguments: [FlayerL10n.Language.zhHans, .de, .ru])
    func subscriptionCaptionBreaksOnlyBetweenWholeParts(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
            for row in [feedRow(days: 1), feedRow(days: 3, lastSuccess: now.addingTimeInterval(-3600), members: 11)] {
                let choices = VodSourceFeedRules.captionVariants(row, now: now)
                let spoken = VodSourceFeedRules.secondLine(row, now: now)
                let parts = spoken.components(separatedBy: " · ")
                #expect(choices.first == [spoken])
                #expect(choices.last == parts)
                #expect(choices.map(\.count) == (row.lastSuccess == nil ? [1, 2] : [1, 2, 2, 3]))
                for lines in choices {
                    #expect(lines.joined(separator: " · ") == spoken)
                    for line in lines {
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        #expect(!trimmed.isEmpty && !trimmed.hasPrefix("·") && !trimmed.hasSuffix("·"))
                    }
                }
                if row.lastSuccess != nil { #expect(choices.last?.last == VodSourceFeedRules.membersText(11)) }
            }
        }
    }

    @Test func theSecondLineOfASubscriptionSaysTheIntervalTheLastUpdateAndTheSources() {
        Self.inChinese {
            let now = Self.at
            #expect(VodSourceFeedRules.secondLine(feedRow(days: 3, lastSuccess: now.addingTimeInterval(-2 * 3600)), now: now)
                    == "每 3 天 · 上次更新：2小时前 · 共 18 个源")
            #expect(VodSourceFeedRules.secondLine(feedRow(days: 7, lastSuccess: now.addingTimeInterval(-3 * 86400), members: 1), now: now)
                    == "每 7 天 · 上次更新：3天前 · 共 1 个源")
            #expect(VodSourceFeedRules.secondLine(feedRow(days: 1), now: now) == "每 1 天 · 还没有更新过")
            #expect(VodSourceFeedRules.secondLine(feedRow(days: 2, lastSuccess: now.addingTimeInterval(-20)), now: now) == "每 2 天 · 上次更新：刚刚 · 共 18 个源")
        }
    }

    @Test func aFailedUpdateNamesTheCauseAndWhenItIsTriedAgainWhileThatIsAhead() {
        Self.inChinese {
            let now = Self.at
            #expect(VodSourceFeedRules.failureLine(feedRow(), now: now) == nil, "no failure, no line")
            let soon = feedRow(failure: .unreachable, next: now.addingTimeInterval(28 * 60))
            #expect(VodSourceFeedRules.failureLine(soon, now: now) == "上次更新失败：连不上。28分钟后会再试。")
            let past = feedRow(failure: .timeout, next: now.addingTimeInterval(-5))
            #expect(VodSourceFeedRules.failureLine(past, now: now) == "上次更新失败：超时。")
            #expect(VodSourceFeedRules.spokenValue(soon, now: now).contains("上次更新失败：连不上"))
        }
    }

    @Test func theNextUpdateAndTheIntervalAreWorded() {
        Self.inChinese {
            #expect(VodSourceFeedRules.intervalText(1) == "每 1 天" && VodSourceFeedRules.intervalText(90) == "每 90 天")
            #expect(VodSourceFeedRules.nextUpdateText(days: 7) == "下次更新：7天后")
            #expect(VodSourceFeedRules.membersText(1) == "共 1 个源")
        }
        #expect(VodSourceFeedRules.dayRange == 1...90 && VodSourceFeedRules.defaultDays == 3)
    }

    @Test func thirtyTwoSubscriptionsFillTheList() {
        #expect(VodSourceFeedRules.canAdd(count: 0) && VodSourceFeedRules.canAdd(count: 31))
        #expect(!VodSourceFeedRules.canAdd(count: 32) && !VodSourceFeedRules.canAdd(count: 40))
    }

    @Test func theMenuOfASubscriptionWaitsForARunningRefreshAndSeparatesTheUnsubscribe() {
        let idle = VodSourceFeedRules.menu(for: feedRow())
        #expect(idle.map(\.action) == [.refresh, .interval, .unsubscribe])
        #expect(idle.map(\.isEnabled) == [true, true, true])
        #expect(idle.map(\.dividerAbove) == [false, false, true])
        let busy = VodSourceFeedRules.menu(for: feedRow(refreshing: true))
        #expect(busy.map(\.isEnabled) == [false, true, true])
        Self.inChinese { #expect(VodFeedAction.allCases.map(\.title) == ["立即更新", "修改间隔…", "取消订阅…"]) }
    }

    @Test func theUnsubscribeAlertNamesTheHostAndItsDefaultButtonKeepsTheData() {
        Self.inChinese {
            let text = VodSourceFeedRules.unsubscribeAlert(host: "feed.example.invalid")
            #expect(text.title == "取消订阅“feed.example.invalid”？")
            #expect(text.message == "已经导入的源会留在源列表里，以后不再自动更新。")
            #expect(text.confirm == "取消订阅" && text.cancel == "取消")
            let built = VodSourceDialogs.unsubscribeAlert(host: "feed.example.invalid")
            #expect(built.alert.buttons.map(\.title) == ["取消订阅", "取消"], "取消订阅 is first: the default button")
            #expect(!built.confirm.hasDestructiveAction, "nothing is lost by it")
            #expect(built.cancel.keyEquivalent == "\u{1b}")
        }
    }

    @Test func theResultRowOfASubscriptionSaysTheNewestManualAction() {
        Self.inChinese {
            #expect(VodFeedNote(kind: .subscribed(added: 2)).text == "已订阅，新增 2 个源。")
            #expect(VodFeedNote(kind: .updated(summary(added: 2, skipped: [skip(1)]))).text == "已更新：新增 2 个源，跳过 1 个站点。")
            #expect(VodFeedNote(kind: .updated(summary(existing: 4))).text == "已更新，没有变化。")
            #expect(VodFeedNote(kind: .updated(summary(existing: 4, skipped: [skip(1)]))).text == "已更新：新增 0 个源，跳过 1 个站点。")
            let failed = VodFeedNote(kind: .failed("网络连接失败"))  // l10n-ignore
            #expect(failed.isFailure && failed.text == "网络连接失败" && failed.summary == nil)
            #expect(VodFeedNote(kind: .subscribed(added: 0)).summary == nil, "a new subscription has no report to show")
            let updated = VodFeedNote(kind: .updated(summary(added: 1)))
            #expect(!updated.isFailure && updated.summary == summary(added: 1))
        }
    }

    @Test func theRowsOfTheSubscriptionsCarryTheStoresRecordsAndTheLiveState() throws {
        var feed = VodSourceFeed(id: UUID(), url: try #require(URL(string: "https://feed.example.invalid/a.json")), intervalDays: 7, nextCheck: Self.at)
        feed.setMembers([UUID(), UUID(), UUID()])
        let other = VodSourceFeed(id: UUID(), url: try #require(URL(string: "https://other.example.invalid/b.json")), intervalDays: 1, nextCheck: Self.at)
        let note = VodFeedNote(kind: .subscribed(added: 3))
        let rows = VodSourceManagerRules.feedRows([feed, other], refreshing: [other.id], notes: [feed.id: note])
        #expect(rows.map(\.address) == ["https://feed.example.invalid/a.json", "https://other.example.invalid/b.json"])
        #expect(rows.map(\.host) == ["feed.example.invalid", "other.example.invalid"])
        #expect(rows.map(\.memberCount) == [3, 0] && rows.map(\.intervalDays) == [7, 1])
        #expect(rows.map(\.isRefreshing) == [false, true])
        #expect(rows[0].note == note && rows[1].note == nil)
    }

    @Test func theAddFormNeedsAnAddressAndSaysWhenItIsWrongOnlyAfterItWasLeft() {
        var draft = VodFeedDraft.empty
        #expect(draft.days == 3 && !VodSourceFeedRules.canSubscribe(draft))
        draft.address = "https://feed.example.invalid/a.json"
        #expect(VodSourceFeedRules.canSubscribe(draft))
        draft.isBusy = true
        #expect(!VodSourceFeedRules.canSubscribe(draft))
        draft.isBusy = false
        draft.address = "nope"
        #expect(!VodSourceFeedRules.canSubscribe(draft) && !VodSourceFeedRules.addressIsInvalid(draft))
        draft.addressVisited = true
        #expect(VodSourceFeedRules.addressIsInvalid(draft))
    }

    // MARK: The gates (8)

    @Test func aSubpageGoesWhenItsSwitchIsOffAndStaysWhileItIsOn() {
        var f = VodSourceManagerFeatures(vodEnabled: true)
        let id = UUID()
        let pages: [VodSourceSubpage] = [.importConfig, .importResult(summary(added: 1)), .addFeed, .sourceSettings(id)]
        #expect(pages.map { VodSourceManagerRules.gatedPage($0, features: f) } == [nil, nil, nil, .sourceSettings(id)])
        f.importing = true
        #expect(pages.map { VodSourceManagerRules.gatedPage($0, features: f) } == [.importConfig, .importResult(summary(added: 1)), nil, .sourceSettings(id)])
        f.feeds = true
        #expect(VodSourceManagerRules.gatedPage(.addFeed, features: f) == .addFeed)
        f.feeds = false
        #expect(VodSourceManagerRules.gatedPage(.addFeed, features: f) == nil, "the subscription switch alone ends the add form")
        f.vodEnabled = false
        #expect(VodSourceManagerRules.gatedPage(.sourceSettings(id), features: f) == nil)
        #expect(VodSourceManagerRules.gatedPage(nil, features: f) == nil)
    }

    @Test(arguments: [(importing: false, feeds: false), (importing: true, feeds: false), (importing: false, feeds: true), (importing: true, feeds: true)])
    func theSectionsOfImportAndSubscriptionsExistOnlyWhereTheirSwitchesAre(importing: Bool, feeds: Bool) {
        let f = VodSourceManagerFeatures(vodEnabled: true, importing: importing, feeds: feeds)
        let sections = VodSourceManagerRules.sections(f)
        #expect(sections.contains(.importExport) == importing)
        #expect(sections.contains(.feeds) == (importing && feeds), "a subscription needs the import switch above it")
        #expect(sections.starts(with: [.sources, .addSource]))
    }

    @Test func theSheetHeightCountsTheSubscriptions() {
        let none = VodSourceManagerRules.sheetHeight(layout: .init(rows: 0, hasImportSection: true, feedRows: 0))
        let one = VodSourceManagerRules.sheetHeight(layout: .init(rows: 0, hasImportSection: true, feedRows: 1))
        let three = VodSourceManagerRules.sheetHeight(layout: .init(rows: 0, hasImportSection: true, feedRows: 3))
        #expect(one > none, "a subscription adds its row (below the upper limit)")
        #expect(three >= one)
        // Without the import section the heights stay between the limits (330 + 120 + 52 per row), so the increment shows.
        let zero = VodSourceManagerRules.sheetHeight(layout: .init(rows: 0, feedRows: 0))
        let oneRow = VodSourceManagerRules.sheetHeight(layout: .init(rows: 0, feedRows: 1))
        let twoRows = VodSourceManagerRules.sheetHeight(layout: .init(rows: 0, feedRows: 2))
        #expect(oneRow - zero == FlayerMetrics.vodSourceSheetFeedRow, "each subscription adds exactly one feed row")
        #expect(twoRows - oneRow == FlayerMetrics.vodSourceSheetFeedRow)
        #expect(zero > FlayerMetrics.vodSourceSheetMinHeight && twoRows < FlayerMetrics.vodSourceSheetMaxHeight, "none of them is clamped")
        #expect(three <= FlayerMetrics.vodSourceSheetMaxHeight && none >= FlayerMetrics.vodSourceSheetMinHeight)
    }
}

@Suite("VOD settings page")
@MainActor struct VodSettingsPageTests {
    @Test func thePageSitsRightAfterTheAccountsPage() {
        let pages = FlayerSettingsPage.all
        let accounts = pages.firstIndex(of: .accounts)!
        #expect(pages[accounts + 1] == .vod)
        #expect(pages.filter { $0 == .vod }.count == 1)
        #expect(FlayerSettingsPage.vod.rawValue == "vod" && !FlayerSettingsPane.allCases.map(\.rawValue).contains("vod"))
        #expect(FlayerSettingsPage.vod.symbol == "film.stack")
    }

    @Test func theTitleIsFoundByTheKeywordsOfTheSpecification() {
        FlayerL10n.$override.withValue(.zhHans) { #expect(FlayerSettingsPage.vod.title == "影视") }
        for word in ["影视", "片源", "接口", "苹果CMS", "maccms", "资源站", "线路", "换源", "vod"] {
            #expect(FlayerSettingsPage.matching(word).contains(.vod), "\(word)")
        }
        #expect(!FlayerSettingsPage.matching("登录").contains(.vod))
    }

    @Test func theKeywordsAreFoundInEveryLanguage() {
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                #expect(FlayerSettingsPage.matching("maccms").contains(.vod), "\(language.rawValue)")
                #expect(FlayerSettingsPage.matching(FlayerSettingsPage.vod.title).contains(.vod), "\(language.rawValue)")
            }
        }
    }

    @Test func thePageIsTheSameWhateverTheSwitchSays() {
        // The page is where the section is switched on: it is in the sidebar of the settings window with the section off as well.
        #expect(FlayerSettingsPage.all.contains(.vod))
        #expect(FlayerPreferences().vodEnabled == false && FlayerPreferences().vodSources.isEmpty)
    }
}

@Suite("VOD copy table (UI spec 1.7)")
struct VodCopyTableTests {
    /// Every text of the table of section 1, with `%@` for each interpolation.
    static let keys: [String] = [
        "影视",
        "搜索片名",
        "源",
        "管理影视源",
        "正在 %@ 个源里搜索…",
        "有的源响应较慢，先显示已经返回的结果",
        "“%@”· %@ 部 · 来自 %@ 个源",
        "找到 %@ 部",
        "%@ 个源",
        "显示更多",
        "搜索想看的片子",
        "在上面输入片名，按回车。会同时在已启用的 %@ 个源里找。",
        "还没有可用的源",
        "Flayer 不提供任何片源。先添加一个你自己的接口地址。",
        "添加源…",
        "%@ 个源没有回应：%@",
        "%@、%@ 等 %@ 个",
        "重试这些源",
        "管理源",
        "没有找到“%@”",
        "换个说法试试，比如只搜片名的前几个字，或去掉季数。",
        "所有源都连不上",
        "检查网络，或在“源”里测试一下每个源。",
        "重试",
        "返回影视",
        "剧集 · %@ · 全 %@ 集",
        "电影 · %@",
        "播放第 %@ 集",
        "继续第 %@ 集",
        "播放",
        "继续播放",
        "从第 1 集播放",
        "从头播放",
        "正在用：%@ · %@ · %@",
        "正在挑选最快的线路…",
        "这部片现在没有能播放的线路",
        "线路",
        "自动",
        "当前：%@ · %@",
        "线路 %@",
        "正在测速…",
        "流畅",
        "可能偶尔缓冲",
        "会卡",
        "%@ 集",
        "只有 %@ 集",
        "打不开",
        "超时",
        "地址不是视频",
        "显示全部 %@ 条线路",
        "选集",
        "共 %@ 集 · 已看 %@ 集",
        "第 %@ 集",
        "已看完",
        "看到 %@",
        "未看",
        "上次看到这里",
        "这条线路没有这一集",
        "原来的源“%@”现在用不了。可以换一个源，或重新搜索这部片。",
        "重新搜索",
        "没有其他源有这部片",
        "这个影视源现在用不了。在“影视”里重新搜索这部片，换一个源试试。",
        "换线路",
        "正在换线路…",
        "在详情页里选…",
        "卡住了，已换到 %@ · %@",
        "已换到 %@ · %@",
        "没有别的线路可以换了",
        "换线路没成功，继续用 %@ · %@",
        "影视源",
        "启用 %@",
        "%@ 的更多操作",
        "正在测试…",
        "可用 · %@ 毫秒",
        "连不上",
        "不是支持的接口",
        "返回内容看不懂",
        "测试连通",
        "重命名…",
        "上移",
        "下移",
        "移到最前",
        "删除…",
        "全部测试",
        "还没有源。在下面添加一个接口地址。",
        "添加源",
        "接口地址",
        "名字（可选）",
        "不填就用网站地址",
        "添加",
        "这不是一个网址。示例：https://example.invalid",
        "删除“%@”？",
        "看过的内容会留在最近播放里，但用这个源的条目将打不开，需要换源。",
        "删除",
        "取消",
        "好",
        "完成",
        "重命名源",
        "在侧栏显示“影视”",
        "Flayer 不提供任何片源。影视里的内容全部来自你自己填写的接口，请只添加你有权使用的来源。",
        "开关关闭时，侧栏里不显示影视，也不会联网搜索。",
        "隐私",
        "搜索时只把片名发给你启用的源；播放时直接连接源返回的视频地址。海报和测速结果只留在内存里，不写到磁盘。",
    ]

    private static func strings(_ code: String) throws -> [String: String] {
        let url = FlayerLocalizationTests.root.appendingPathComponent("Sources/Flayer/Resources/Localization/\(code).json")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try #require(root["strings"] as? [String: String])
    }

    /// A text is stored under its own key or, when its meaning depends on where it stands, under `key|context`.
    private static func value(_ key: String, in table: [String: String]) -> String? {
        if let plain = table[key] { return plain }
        return table.first { $0.key.hasPrefix(key + "|") }?.value
    }

    @Test(arguments: FlayerL10n.Language.allCases.filter { $0 != .zhHans })
    func everyTextOfTheTableIsInTheStringsSectionWithTheSamePlaceholders(language: FlayerL10n.Language) throws {
        let table = try Self.strings(language.rawValue)
        for key in Self.keys {
            let text = try #require(Self.value(key, in: table), "\(language.rawValue): missing \(key)")
            #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language.rawValue): empty \(key)")
            #expect(FlayerL10n.placeholderCount(text) == FlayerL10n.placeholderCount(key), "\(language.rawValue): placeholders of \(key) -> \(text)")
        }
    }

    @Test func theTableHasEveryTextOfTheSectionOnce() {
        #expect(Set(Self.keys).count == Self.keys.count)
        #expect(Self.keys.count >= 100)
    }

    @Test(arguments: [FlayerL10n.Language.en, .de, .es, .fr, .ja, .ko, .ptBR, .ru])
    func theLongTextsOfTheSourceManagerAreTranslated(language: FlayerL10n.Language) throws {
        let table = try Self.strings(language.rawValue)
        for key in ["Flayer 不提供任何片源。影视里的内容全部来自你自己填写的接口，请只添加你有权使用的来源。", "开关关闭时，侧栏里不显示影视，也不会联网搜索。",
                    "搜索时只把片名发给你启用的源；播放时直接连接源返回的视频地址。海报和测速结果只留在内存里，不写到磁盘。",
                    "看过的内容会留在最近播放里，但用这个源的条目将打不开，需要换源。", "还没有源。在下面添加一个接口地址。"] {
            let text = try #require(table[key])
            #expect(text != key, "\(language.rawValue): \(key) is still Chinese: \(text)")
        }
    }
}

// MARK: - S8, the settings of one source (spec 7, 11.5 item 10)

extension VodSourceManagerTests {
    private static let agent = "Flayer-Sample/1.0"
    private static let dohAddress = "https://dns.example.invalid/dns-query"

    private static func networkPreferences(network: Bool = true) -> FlayerPreferences {
        var p = FlayerPreferences()
        p.vodEnabled = true
        p.setVodOptIn(.networkPolicy, to: network)
        return p
    }

    private static func stored(_ policy: VodSourceNetworkPolicy, for source: VodSource, in p: inout FlayerPreferences) {
        p.vodSourcePolicies.rows[source.id.uuidString] = .init(binding: VodNetworkPolicyTable.binding(source), policy: policy)
    }

    private static func importedSource() -> VodSource {
        var imported = source("示例源 I", host: "i")  // l10n-ignore
        imported.origin = .importedConfig
        imported.publicNetworkOnly = true
        return imported
    }

    private static let allNetworkErrors: [VodNetworkPolicyError] = [
        .disabled, .unknownSource, .storage, .unreadableSettings, .sourceChanged, .invalidUserAgent, .invalidProxy, .invalidResolver,
        .conflictingRoutes, .importedRouteNotAllowed, .unsupportedRoute, .invalidTarget, .resolveFailed, .invalidDNSResponse,
        .blockedAddress, .refusedRedirect, .httpFailure, .timeout, .tooLarge, .transportUnavailable, .cancelled,
    ]

    @Test func theDraftIsMadeFromTheStoredValuesAndThePolicyOfTheSource() throws {
        var stored = Self.source("示例源 S", host: "s")  // l10n-ignore
        stored.searchTimeout = 10
        stored.maximumSearchPages = 3
        stored.adult = true
        var p = Self.networkPreferences()
        #expect(VodSourceSettingsRules.saved(source: stored, preferences: p).draft
                == VodSourceSettingsDraft(timeout: 10, pages: 3, adult: true), "no policy: the network fields are empty and the way is 默认")
        Self.stored(try VodSourceNetworkPolicy(userAgent: Self.agent, resolver: Self.dohAddress, resolverBootstrapIP: "192.0.2.1"), for: stored, in: &p)
        var saved = VodSourceSettingsRules.saved(source: stored, preferences: p)
        #expect(saved.state == .normal)
        #expect(saved.draft.userAgent == Self.agent && saved.draft.route == .doh)
        #expect(saved.draft.resolver == Self.dohAddress && saved.draft.resolverBootstrapIP == "192.0.2.1" && saved.draft.proxy.isEmpty)
        #expect(saved.draft.timeout == 10 && saved.draft.pages == 3 && saved.draft.adult)
        Self.stored(try VodSourceNetworkPolicy(proxy: "http://192.0.2.1:8080"), for: stored, in: &p)
        saved = VodSourceSettingsRules.saved(source: stored, preferences: p)
        #expect(saved.draft.route == .proxy && saved.draft.proxy == "http://192.0.2.1:8080" && saved.draft.userAgent.isEmpty)
        p.setVodOptIn(.networkPolicy, to: false)
        #expect(VodSourceSettingsRules.saved(source: stored, preferences: p).draft.route == .standard, "with the switch off the table is not read")
    }

    @Test func aChangedAddressMarksTheStateAndFillsTheDraftFromTheTable() throws {
        let original = Self.source("示例源 S", host: "s")  // l10n-ignore
        var p = Self.networkPreferences()
        Self.stored(try VodSourceNetworkPolicy(userAgent: Self.agent, proxy: "http://192.0.2.1:8080"), for: original, in: &p)
        var moved = original
        moved.baseURL = URL(string: "https://moved.example.invalid")!
        let saved = VodSourceSettingsRules.saved(source: moved, preferences: p)
        #expect(saved.state == .sourceChanged)
        #expect(saved.draft.userAgent == Self.agent && saved.draft.route == .proxy && saved.draft.proxy == "http://192.0.2.1:8080",
                "the old values are read from the table itself, because networkPolicy(for:) throws then")
    }

    @Test func anImportedSourceWithAStoredRouteIsMarkedAndKeepsOnlyItsUserAgent() throws {
        let imported = Self.importedSource()
        var p = Self.networkPreferences()
        Self.stored(try VodSourceNetworkPolicy(userAgent: Self.agent, proxy: "http://192.0.2.1:8080"), for: imported, in: &p)
        let saved = VodSourceSettingsRules.saved(source: imported, preferences: p)
        #expect(saved.state == .importedRoute)
        #expect(saved.draft.userAgent == Self.agent && saved.draft.route == .standard && saved.draft.proxy.isEmpty)
        var context = VodSourceSettingsContext(name: imported.name, host: imported.hostDisplay, restrictsRoutes: true,
                                               sections: .init(search: true, content: true, network: true), networkState: .importedRoute, saved: saved.draft)
        #expect(VodSourceSettingsRules.needsNetworkWrite(draft: saved.draft, context: context), "saving drops the route without any edit")
        #expect(VodSourceSettingsRules.canSave(draft: saved.draft, context: context))
        context.networkState = .normal
        #expect(!VodSourceSettingsRules.canSave(draft: saved.draft, context: context))
    }

    @Test func aDamagedTableHasNoFieldsToSaveOrTest() {
        let s = Self.source("示例源 S", host: "s")  // l10n-ignore
        var p = Self.networkPreferences()
        p.vodSourcePolicies = .unreadable
        let saved = VodSourceSettingsRules.saved(source: s, preferences: p)
        #expect(saved.state == .unreadable)
        let context = VodSourceSettingsContext(name: s.name, host: s.hostDisplay, sections: .init(search: true, content: true, network: true),
                                               networkState: .unreadable, saved: saved.draft)
        var edited = saved.draft
        edited.userAgent = Self.agent
        #expect(!VodSourceSettingsRules.needsNetworkWrite(draft: edited, context: context) && !VodSourceSettingsRules.canSave(draft: edited, context: context))
        #expect(!VodSourceSettingsRules.canTest(context: context, status: .init()))
        Self.inChinese {
            #expect(VodSourceSettingsRules.unreadableNote == "网络设置数据已损坏。请先在源列表顶部重置所有网络设置。")
        }
    }

    @Test(arguments: [(vod: true, search: true, network: true), (vod: true, search: false, network: true), (vod: true, search: true, network: false),
                      (vod: true, search: false, network: false), (vod: false, search: true, network: true)])
    func eachSectionOfTheSettingsPageExistsOnlyWhereItsSwitchIs(vod: Bool, search: Bool, network: Bool) {
        let f = VodSourceManagerFeatures(vodEnabled: vod, perSourceSearch: search, network: network)
        let sections = VodSourceSettingsSections.make(f)
        #expect(sections.search == (vod && search))
        #expect(sections.content == vod, "the adult flag hangs on the master switch only")
        #expect(sections.network == (vod && network))
    }

    @Test func aSectionThatIsNotShownHandsBackTheStoredValuesSoItIsNeverOverwritten() {
        let saved = VodSourceSettingsDraft(timeout: 10, pages: 3, adult: false)
        var edited = saved
        edited.timeout = 5; edited.pages = 9; edited.adult = true
        let noSearch = VodSourceSettingsRules.configureArguments(draft: edited, saved: saved, sections: .init(search: false, content: true, network: true))
        #expect(noSearch == .init(timeout: 10, pages: 3, adult: true))
        let noContent = VodSourceSettingsRules.configureArguments(draft: edited, saved: saved, sections: .init(search: true, content: false, network: true))
        #expect(noContent == .init(timeout: 5, pages: 9, adult: false), "above all the adult flag stays as stored")
        let neither = VodSourceSettingsRules.configureArguments(draft: edited, saved: saved, sections: .init())
        #expect(neither == .init(timeout: 10, pages: 3, adult: false))
        #expect(!VodSourceSettingsRules.needsConfigure(draft: edited, saved: saved, sections: .init()))
        #expect(VodSourceSettingsRules.needsConfigure(draft: edited, saved: saved, sections: .init(search: true, content: true, network: true)))
    }

    @Test func theFieldsOfTheWayThatIsNotChosenStayInTheDraftButNeverEnterThePolicy() throws {
        var draft = VodSourceSettingsDraft(userAgent: Self.agent, route: .doh, resolver: Self.dohAddress, resolverBootstrapIP: "192.0.2.1", proxy: "not an address")
        let doh = try #require(try VodSourceSettingsRules.policy(from: draft, restrictsRoutes: false))
        #expect(doh.resolver?.absoluteString == Self.dohAddress && doh.resolverBootstrapIP == "192.0.2.1" && doh.proxy == nil && doh.userAgent == Self.agent)
        draft.route = .proxy
        draft.proxy = " http://192.0.2.1:8080 "
        let proxy = try #require(try VodSourceSettingsRules.policy(from: draft, restrictsRoutes: false))
        #expect(proxy.proxy?.host == "192.0.2.1" && proxy.resolver == nil, "the hidden DoH fields cannot make a conflict, and spaces round the address are dropped")
        draft.route = .standard
        let plain = try #require(try VodSourceSettingsRules.policy(from: draft, restrictsRoutes: false))
        #expect(plain.userAgent == Self.agent && !plain.customRoute)
        draft.userAgent = ""
        #expect(try VodSourceSettingsRules.policy(from: draft, restrictsRoutes: false) == nil, "nothing set is no policy")
    }

    @Test func aSourceThatIsRestrictedToPublicAddressesProducesTheUserAgentOnly() throws {
        let draft = VodSourceSettingsDraft(userAgent: Self.agent, route: .doh, resolver: Self.dohAddress, resolverBootstrapIP: "192.0.2.1")
        let policy = try #require(try VodSourceSettingsRules.policy(from: draft, restrictsRoutes: true))
        #expect(policy.userAgent == Self.agent && !policy.customRoute)
    }

    @Test func aRefusedDraftNamesTheErrorAndItsRow() {
        func refusal(_ draft: VodSourceSettingsDraft) -> VodNetworkPolicyError? {
            do { _ = try VodSourceSettingsRules.policy(from: draft, restrictsRoutes: false); return nil } catch { return error as? VodNetworkPolicyError }
        }
        #expect(refusal(.init(userAgent: "Flayer ")) == .invalidUserAgent)
        #expect(refusal(.init(route: .proxy, proxy: "proxy.example.invalid")) == .invalidProxy, "a name is not an address")
        #expect(refusal(.init(route: .proxy, proxy: "")) == .invalidProxy)
        #expect(refusal(.init(route: .doh, resolver: "https://dns.example.invalid/dns-query")) == .invalidResolver, "a name needs the server's IP")
        #expect(refusal(.init(route: .doh, resolver: "http://192.0.2.1/dns-query", resolverBootstrapIP: "192.0.2.1")) == .invalidResolver)
        #expect(VodSourceSettingsRules.field(for: .invalidUserAgent) == .userAgent)
        #expect(VodSourceSettingsRules.field(for: .invalidProxy) == .proxy)
        #expect(VodSourceSettingsRules.field(for: .invalidResolver) == .resolver)
        for error in [VodNetworkPolicyError.conflictingRoutes, .importedRouteNotAllowed, .unsupportedRoute] {
            #expect(VodSourceSettingsRules.field(for: error) == .route)
        }
        for error in [VodNetworkPolicyError.timeout, .resolveFailed, .storage, .disabled] { #expect(VodSourceSettingsRules.field(for: error) == nil) }
    }

    @Test func clearingTheNetworkSettingsChangesTheDraftOnlyAndSavingItGivesNoPolicy() throws {
        let draft = VodSourceSettingsDraft(timeout: 10, pages: 3, adult: true, userAgent: Self.agent, route: .proxy, proxy: "http://192.0.2.1:8080")
        let cleared = VodSourceSettingsRules.cleared(draft)
        #expect(cleared.userAgent.isEmpty && cleared.route == .standard && cleared.proxy.isEmpty && cleared.resolver.isEmpty && cleared.resolverBootstrapIP.isEmpty)
        #expect(cleared.timeout == 10 && cleared.pages == 3 && cleared.adult, "the search and content fields are not touched")
        #expect(try VodSourceSettingsRules.policy(from: cleared, restrictsRoutes: false) == nil)
        let context = VodSourceSettingsContext(name: "示例源 S", host: "s.example.invalid", sections: .init(search: true, content: true, network: true), saved: draft)  // l10n-ignore
        #expect(VodSourceSettingsRules.needsNetworkWrite(draft: cleared, context: context), "the clearing counts as a change")
        #expect(!VodSourceSettingsRules.canSave(draft: draft, context: context), "an unchanged draft cannot be saved")
        var edited = draft
        edited.userAgent = "Other/1.0"
        #expect(VodSourceSettingsRules.canSave(draft: edited, context: context))
        edited = draft
        edited.resolver = "garbage"
        #expect(!VodSourceSettingsRules.canSave(draft: edited, context: context), "a field of the way that is not chosen is not a change")
    }

    @Test func aSourceWhoseAddressChangedCanBeSavedWithoutAnEditToBindItAgain() {
        let draft = VodSourceSettingsDraft(userAgent: Self.agent)
        let context = VodSourceSettingsContext(name: "示例源 S", host: "s.example.invalid", sections: .init(search: true, content: true, network: true),  // l10n-ignore
                                               networkState: .sourceChanged, saved: draft)
        #expect(VodSourceSettingsRules.canSave(draft: draft, context: context))
        var without = context
        without.sections.network = false
        #expect(!VodSourceSettingsRules.canSave(draft: draft, context: without), "with the section gone nothing of the network is written")
    }

    @Test func everyNetworkErrorHasItsOwnWordsAndTheCancelledOneNone() {
        Self.inChinese {
            var seen: [String] = []
            for error in Self.allNetworkErrors where error != .cancelled {
                let text = VodSourceSettingsRules.networkErrorText(error)
                #expect(text?.isEmpty == false, "\(error) has words")
                if let text {
                    #expect(!seen.contains(text), "\(error) has words of its own")
                    #expect(!text.contains("example") && !text.contains("@"), "no address is echoed")
                    seen.append(text)
                }
            }
            #expect(seen.count == 20)
            #expect(VodSourceSettingsRules.networkErrorText(.cancelled) == nil)
            #expect(VodSourceSettingsRules.networkErrorText(.invalidProxy) == "代理地址要写成 http://IP:端口 或 https://IP:端口，不能用域名，不能带用户名或路径。")
            #expect(VodSourceSettingsRules.networkErrorText(.refusedRedirect) == "服务器把请求转到了不被允许的地址")
        }
    }

    @Test func aTestThatTheNetworkSettingsRefusedSaysSoInTheRowAndTheDraftTest() {
        Self.inChinese {
            let refused = VodSourceOutcome(.finished(.unreachable), policyError: .blockedAddress)
            #expect(refused == .policy(.blockedAddress) && refused.isFailure)
            #expect(refused.text == "解析出的是本机或内网地址，已拦截。" && refused.symbol == "xmark.octagon.fill")
            #expect(VodSourceOutcome(nil, policyError: .cancelled) == .none, "a test the user stopped says nothing")
            #expect(VodSourceOutcome(.finished(.reachable(latencyMs: 210))) == .available(milliseconds: 210))
        }
        let source = Self.source("示例源 S", host: "s")  // l10n-ignore
        let row = VodSourceManagerRules.rows(sources: [source], states: [source.id: .finished(.unreachable)],
                                             features: .init(vodEnabled: true), health: [:], network: [:], hidden: false, errors: [:],
                                             policyErrors: [source.id: .resolveFailed])[0]
        #expect(row.outcome == .policy(.resolveFailed))
        let running = VodSourceManagerRules.rows(sources: [source], states: [source.id: .testing], features: .init(vodEnabled: true), health: [:], network: [:],
                                                 hidden: false, errors: [:], policyErrors: [source.id: .resolveFailed])[0]
        #expect(running.outcome == .testing, "an old refusal is not shown while a new test runs")
    }

    @Test func theChoicesOfTheTimeoutAndThePagesAreTheSpecifiedOnesAndAKeptOddValueIsAdded() {
        Self.inChinese {
            let items = VodSourceSettingsRules.timeoutItems(saved: nil, current: nil)
            #expect(items.map(\.1).first == "跟随默认（8 秒）" && items.first?.0 == nil)
            #expect(items.compactMap(\.0) == [2, 3, 5, 8, 10, 15, 20, 30, 45, 60])
            let odd = VodSourceSettingsRules.timeoutItems(saved: 2.5, current: nil)
            #expect(odd.compactMap(\.0) == [2, 2.5, 3, 5, 8, 10, 15, 20, 30, 45, 60] && odd[2].1 == "2.5 秒")
            let pages = VodSourceSettingsRules.pageItems(globalPages: 8)
            #expect(pages.first?.1 == "跟随全局（8 页）" && pages.first?.0 == nil && pages.compactMap(\.0) == Array(1...20) && pages[3].1 == "3 页")
            #expect(VodSourceSettingsRules.routeItems.map(\.1) == ["默认", "DoH", "代理"])
        }
        FlayerL10n.$override.withValue(.de) {
            #expect(VodSourceSettingsRules.secondsText(2.5) == "2,5")
        }
    }

    @Test func theAdultNoteFollowsTheFilterAndAddsTheNameSentenceOnlyWhenTheNameAloneWouldHideTheSource() {
        var context = VodSourceSettingsContext(name: "示例源 S", host: "s.example.invalid")  // l10n-ignore
        Self.inChinese {
            #expect(VodSourceSettingsRules.adultNote(context) == "“显示成人内容”关闭时，成人源不参与搜索和播放，只出现在源列表底部的“已隐藏”里。")
            context.adultFilterActive = false
            #expect(VodSourceSettingsRules.adultNote(context) == "“显示成人内容”打开时，成人源照常参与搜索。")
            context.nameLooksAdult = true
            #expect(VodSourceSettingsRules.adultNote(context).hasSuffix("这个源的名称像成人分类，即使不标记也会被隐藏；改名后会重新判断。"))
            #expect(!VodSourceSettingsRules.adultNote(context).contains("。 "), "Chinese joins the two sentences without a space")
        }
        FlayerL10n.$override.withValue(.en) {
            let withName = VodSourceSettingsRules.adultNote(context)
            context.nameLooksAdult = false
            let first = VodSourceSettingsRules.adultNote(context)
            #expect(withName.hasPrefix(first) && withName.count > first.count + 1, "the name sentence follows the first, separated by a space")
            #expect(withName.dropFirst(first.count).first == " ")
        }
    }

    @Test func theCaptionSaysTheHostAndWhereTheSourceCameFromOnlyWhileItsSwitchIsOn() {
        Self.inChinese {
            var context = VodSourceSettingsContext(name: "示例源 S", host: "s.example.invalid")  // l10n-ignore
            #expect(VodSourceSettingsRules.caption(context) == "s.example.invalid")
            context.origin = .importedConfig
            #expect(VodSourceSettingsRules.caption(context) == "s.example.invalid · 从配置导入")
            context.origin = .feed(UUID())
            #expect(VodSourceSettingsRules.caption(context) == "s.example.invalid · 来自订阅")
            let on = VodSourceManagerFeatures(vodEnabled: true, importing: true, feeds: true)
            let importOff = VodSourceManagerFeatures(vodEnabled: true, importing: false, feeds: true)
            let feedsOff = VodSourceManagerFeatures(vodEnabled: true, importing: true, feeds: false)
            #expect(VodSourceSettingsRules.shownOrigin(.importedConfig, features: on) == .importedConfig)
            #expect(VodSourceSettingsRules.shownOrigin(.importedConfig, features: importOff) == .manual)
            let feed = UUID()
            #expect(VodSourceSettingsRules.shownOrigin(.feed(feed), features: on) == .feed(feed))
            #expect(VodSourceSettingsRules.shownOrigin(.feed(feed), features: feedsOff) == .manual)
            #expect(VodSourceSettingsRules.shownOrigin(.feed(feed), features: importOff) == .manual)
        }
    }

    @Test func clockViewsKeepSingleStructuralIdentityAcrossHealthTransitions() {
        final class TokenRecorder: @unchecked Sendable { var tokens: [UUID] = [] }
        let recorder = TokenRecorder()
        let clockMode = FlayerLocal<Date?>(Date(timeIntervalSinceReferenceDate: 1_000))

        struct IdentityProbe: View {
            let recorder: TokenRecorder
            @StateObject private var token = FlayerLocal(UUID())
            var body: some View {
                Color.clear.frame(width: 10, height: 10)
                    .onAppear { recorder.tokens.append(token.value) }
            }
        }
        struct ClockHost: View {
            @ObservedObject var clockMode: FlayerLocal<Date?>
            let recorder: TokenRecorder
            var body: some View {
                VodMinuteClock(now: clockMode.value) { _ in IdentityProbe(recorder: recorder) }
            }
        }

        let host = NSHostingView(rootView: ClockHost(clockMode: clockMode, recorder: recorder).flayerHostedRoot())
        host.frame = NSRect(origin: .zero, size: CGSize(width: 40, height: 40))
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
        }
        let initialTokens = recorder.tokens
        #expect(initialTokens.count == 1)

        // Transition from fixed/idle to live ticking (as when a healthy row becomes auto-paused) and back.
        clockMode.value = nil
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
        }
        clockMode.value = Date(timeIntervalSinceReferenceDate: 2_000)
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: .distantPast)
        }
        #expect(recorder.tokens == initialTokens,
                "VodMinuteClock must keep one structural identity when switching between fixed and periodic schedules")

        let badge = VodSourceHealthBadge(model: VodSourceHealthModel(state: .record(percent: 100, consecutiveFailures: 0, lastFailure: nil, lastFailureAt: nil)))
        let badgeBodyType = String(describing: type(of: badge.body))
        #expect(!badgeBodyType.contains("_ConditionalContent"),
                "VodSourceHealthBadge must keep a single TimelineView structure instead of conditional branching: \(badgeBodyType)")
        // Idle / healthy badge uses a single-entry fixed schedule (no periodic ticking); auto-paused uses every-minute ticks.
        let fixedDates = Array(badge.schedule.entries(from: Date(), mode: .normal).prefix(5))
        #expect(fixedDates.count == 1, "healthy badge schedule must emit a single date without periodic ticking")
        let paused = VodSourceHealthBadge(model: VodSourceHealthModel(state: .autoPaused(retryAt: Date().addingTimeInterval(1800), probing: false, consecutiveFailures: 3, lastFailure: .timeout, lastFailureAt: Date())))
        let pausedDates = Array(paused.schedule.entries(from: Date(timeIntervalSinceReferenceDate: 100), mode: .normal).prefix(3))
        #expect(pausedDates.count == 3 && pausedDates[1].timeIntervalSince(pausedDates[0]) == 60,
                "auto-paused badge schedule must tick once a minute")
    }
}
