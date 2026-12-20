import Foundation
import Testing
@testable import Flayer

/// The line menu's additions: the cooling sources, 为什么选这条线路…, and 跳过 ▸ (what the menu says; what it draws is in the gating suite).
@Suite("VOD player line menu: cooling sources and the extras")
@MainActor struct VodLineMenuExtrasTests {
    private static let a = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true) // l10n-ignore
    private static let b = VodSource(name: "示例源 B", baseURL: URL(string: "https://b.example.invalid")!, enabled: true) // l10n-ignore

    private static func fixture() -> (title: VodTitle, probes: [VodLineSelection: VodLineProbeResult], current: VodLineSelection) {
        func line(_ i: Int, _ n: String) -> VodPlayLine {
            VodPlayLine(index: i, name: n, episodes: [VodEpisode(number: 1, label: "1", streamURL: URL(string: "https://v.example.invalid/\(i).m3u8")!)])
        }
        let oa = VodOffer(source: a, vodID: "1", title: "T", lines: [line(0, "线路 1"), line(1, "线路 2")], detailLoaded: true) // l10n-ignore
        let ob = VodOffer(source: b, vodID: "2", title: "T", lines: [line(0, "线路 1")], detailLoaded: true) // l10n-ignore
        let title = VodTitle(id: "m:t", titleKey: "k", title: "T", offers: [oa, ob])
        return (title, [:], VodDetailRules.selection(oa, oa.lines[0]))
    }

    private func menu(cooling: Set<UUID> = [], extras: VodLineMenuExtras = VodLineMenuExtras()) -> VodLineMenuModel {
        let f = Self.fixture()
        return VodLineMenuRules.model(title: f.title, probes: f.probes, current: f.current, manual: nil, isSwitching: false, cooling: cooling, extras: extras)
    }

    @Test func aCoolingSourceKeepsItsSectionNamedAndItsLinesUnchoosable() {
        let model = menu(cooling: [Self.b.id])
        #expect(model.sections.map(\.name) == ["示例源 A", FL("\(verbatim: "示例源 B") · 已自动停用")]) // l10n-ignore
        #expect(model.sections[0].items.allSatisfy { $0.isEnabled }, "a source that is not resting is untouched")
        #expect(model.sections[1].items.count == 1 && model.sections[1].items.allSatisfy { !$0.isEnabled })
        let sections = VodLineMenuRules.sections(of: Self.fixture().title, probes: [:], cooling: [Self.b.id])
        #expect(sections.map(\.isCoolingDown) == [false, true])
    }

    @Test func withNothingCoolingAndNoExtrasTheMenuIsTheOldOne() {
        let old = menu()
        #expect(old.extras == VodLineMenuExtras() && !old.extras.showsReasons && old.extras.skip == nil)
        #expect(old.sections.map(\.name) == ["示例源 A", "示例源 B"]) // l10n-ignore
        #expect(old.sections.flatMap(\.items).allSatisfy { $0.isEnabled })
        let record = VodItemRecord(path: "p", titleKey: "k", title: "T", sourceID: UUID(), vodID: "1", line: "线路 1", episode: 1) // l10n-ignore
        #expect(VodLineMenuRules.recordOnlyModel(record: record, sourceName: "S", isSwitching: false).extras == VodLineMenuExtras())
    }

    @Test func theExtrasAreOnTheModelAndPartOfItsEquality() {
        let skip = VodSkipRules.menuState(isPresent: true, showsMidroll: true, stageReady: true, canSeek: true, hasDuration: true, titleKey: "k",
                                          episodeNumber: 5, markers: nil, markersUnreadable: false, draft: nil)
        let extras = VodLineMenuExtras(showsReasons: true, reasonsEnabled: true, skip: skip)
        #expect(menu(extras: extras).extras == extras && menu(extras: extras) != menu())
    }

    @Test func reasonsNeedTheExplanationSwitchAndAreEnabledWhileTheStoreHoldsTheTitle() {
        let skip = VodSkipMenuState()
        #expect(VodLineMenuRules.extras(showsExplanations: false, hasTitle: true, skip: skip).showsReasons == false)
        #expect(VodLineMenuRules.extras(showsExplanations: false, hasTitle: true, skip: skip).reasonsEnabled == false)
        let held = VodLineMenuRules.extras(showsExplanations: true, hasTitle: true, skip: skip)
        #expect(held.showsReasons && held.reasonsEnabled)
        let recordOnly = VodLineMenuRules.extras(showsExplanations: true, hasTitle: false, skip: skip)
        #expect(recordOnly.showsReasons && !recordOnly.reasonsEnabled, "a title the store forgot: the row is there and greyed")
    }

    @Test func theSkipSubmenuExistsOnlyWhenTheSkipStateIsPresent() {
        var present = VodSkipMenuState()
        present.isPresent = true
        #expect(VodLineMenuRules.extras(showsExplanations: false, hasTitle: false, skip: present).skip == present)
        #expect(VodLineMenuRules.extras(showsExplanations: true, hasTitle: true, skip: VodSkipMenuState()).skip == nil)
    }

    @Test func aSourceCoolsWhenItsRetryTimeHasNotComeYetAndTheHealthSwitchIsOn() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        var resting = VodSourceHealth()
        for _ in 0..<3 { resting.record(.timeout, at: now) }
        var recovered = resting
        recovered.record(nil, at: now.addingTimeInterval(86_400 * 30))
        var failing = VodSourceHealth()
        failing.record(.timeout, at: now)
        let health: [UUID: VodSourceHealth] = [Self.a.id: resting, Self.b.id: failing]
        #expect(VodLineMenuRules.cooling(health: health, now: now, allowed: true) == [Self.a.id], "failures that have not reached the cooldown do not count")
        #expect(VodLineMenuRules.cooling(health: health, now: now.addingTimeInterval(1801), allowed: true).isEmpty, "the retry time passed")
        #expect(VodLineMenuRules.cooling(health: [Self.a.id: recovered], now: now, allowed: true).isEmpty)
        #expect(VodLineMenuRules.cooling(health: health, now: now, allowed: false).isEmpty, "the source health switch is off: no mark")
    }
}
