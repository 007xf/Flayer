import Foundation
import Testing
@testable import Flayer

@Suite("Notice of a clearer line", .serialized)
@MainActor struct VodUpgradeNoticeRulesTests {
    private let key = PlayerChromeFixture.titleKey
    private func promotion(episode: Int = 5, key: String = PlayerChromeFixture.titleKey, line: String = "线路 2", height: Int = 1080) -> VodLinePromotion { // l10n-ignore
        VodLinePromotion(titleKey: key, episode: episode, sourceID: UUID(), lineName: line, height: height)
    }

    private func prefix() -> String {
        FL("已改用更清晰的线路：\(verbatim: "")").trimmingCharacters(in: .whitespaces)
    }

    // MARK: The rule

    @Test func nothingIsAnnouncedWithoutASignal() {
        #expect(VodUpgradeNoticeRules.notice(promotion: nil, itemTitleKey: key, itemEpisode: 5, announced: nil, allows: { _ in true }) == nil)
    }

    @Test func aSignalOfAnotherTitleOrEpisodeIsNotThisItems() {
        let signal = promotion()
        #expect(VodUpgradeNoticeRules.notice(promotion: signal, itemTitleKey: key, itemEpisode: 5, announced: nil, allows: { _ in true }) == signal)
        #expect(VodUpgradeNoticeRules.notice(promotion: signal, itemTitleKey: key, itemEpisode: 6, announced: nil, allows: { _ in true }) == nil)
        #expect(VodUpgradeNoticeRules.notice(promotion: signal, itemTitleKey: "other", itemEpisode: 5, announced: nil, allows: { _ in true }) == nil)
        #expect(VodUpgradeNoticeRules.notice(promotion: signal, itemTitleKey: nil, itemEpisode: 5, announced: nil, allows: { _ in true }) == nil)
    }

    @Test func theSameSignalIsAnnouncedOnce() {
        let signal = promotion()
        #expect(VodUpgradeNoticeRules.notice(promotion: signal, itemTitleKey: key, itemEpisode: 5, announced: signal, allows: { _ in true }) == nil)
        #expect(VodUpgradeNoticeRules.notice(promotion: promotion(line: "线路 3"), itemTitleKey: key, itemEpisode: 5, announced: signal, // l10n-ignore
                                             allows: { _ in true }) != nil, "a different signal is a new announcement")
    }

    @Test func theUpgradeSwitchDecidesAndTheExplanationSwitchDoesNot() {
        let signal = promotion()
        var asked: [VodFeature] = []
        let result = VodUpgradeNoticeRules.notice(promotion: signal, itemTitleKey: key, itemEpisode: 5, announced: nil, allows: { asked.append($0); return $0 == .subscriptionUpgrades })
        #expect(result == signal && asked == [.subscriptionUpgrades], "the notice asks for the upgrade switch and nothing else")
        #expect(VodUpgradeNoticeRules.notice(promotion: signal, itemTitleKey: key, itemEpisode: 5, announced: nil, allows: { $0 != .subscriptionUpgrades }) == nil)
        #expect(VodUpgradeNoticeRules.notice(promotion: signal, itemTitleKey: key, itemEpisode: 5, announced: nil, allows: { $0 != .sourceExplanations }) == signal)
    }

    @Test func theTextNamesTheSourceAndTheLineAndNeverTheHeight() {
        let signal = promotion(height: 2160)
        let both = VodUpgradeNoticeRules.text(for: signal, sourceName: "示例源 A") // l10n-ignore
        #expect(both == prefix() + "\n" + "示例源 A · 线路 2") // l10n-ignore
        let only = VodUpgradeNoticeRules.text(for: signal, sourceName: nil)
        #expect(only == prefix() + "\n" + "线路 2") // l10n-ignore
        #expect(!both.contains("2160") && !only.contains("2160"))
    }

    @Test func theUpgradeUsesTheMenuLabelInEveryLanguage() {
        let source = VodSource(name: "A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true)
        let unnamed = VodPlayLine(index: 1, name: "", episodes: [VodEpisode(number: 5, label: "5", streamURL: source.baseURL)])
        let offer = VodOffer(source: source, vodID: "1", title: "T", lines: [unnamed], detailLoaded: true)
        let title = VodTitle(id: "m:t", titleKey: key, title: "T", offers: [offer])
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                let menu = VodLineMenuRules.model(title: title, probes: [:], current: VodDetailRules.selection(offer, unnamed),
                                                  manual: nil, isSwitching: false)
                let line = VodDetailRules.lineName(unnamed)
                #expect(menu.label.contains(line))
                let message = VodUpgradeNoticeRules.text(menuLabel: menu.label)
                #expect(message.components(separatedBy: .newlines) == [prefix(), menu.label])
                let spoken = FlayerActionNoticeData.spokenText(message)
                #expect(spoken == prefix() + " " + menu.label)
                #expect(spoken.rangeOfCharacter(from: .newlines) == nil)
                #expect(message == VodUpgradeNoticeRules.text(for: promotion(line: line), sourceName: source.name))
                #expect(VodUpgradeNoticeRules.text(for: promotion(line: "Custom 2"), sourceName: nil).contains("Custom 2"))
            }
        }
    }

    // MARK: On the session

    private func allowingUpgrades(_ f: PlayerChromeFixture, upgrades: Bool = true, explanations: Bool = false) {
        f.prefs.value.vodEnabled = true
        f.prefs.value.setVodOptIn(.seriesSubscriptions, to: true)
        f.prefs.value.setVodOptIn(.subscriptionUpgrades, to: upgrades)
        f.prefs.value.setVodOptIn(.sourceExplanations, to: explanations)
    }

    @Test func theNoticeComesOnceAndOpensTheLinePanel() throws {
        let f = try PlayerChromeFixture()
        allowingUpgrades(f)
        f.play()
        let signal = promotion()
        f.session.announceLinePromotionIfNeeded(signal)
        let notice = try #require(f.session.ui.actionNotice)
        #expect(notice.symbol == "sparkles" && notice.actionTitle == FL("线路…") && notice.action == .openLinePanel && notice.pausesOnHover)
        #expect(notice.text == VodUpgradeNoticeRules.text(for: signal, sourceName: nil), "the source is unknown: the line alone")
        #expect(abs(notice.deadline.timeIntervalSinceNow - FlayerMotion.actionNoticeUpgradeDuration) < 1)
        #expect(f.session.ui.vodPlayback.announcedPromotion == signal)
        f.session.ui.dismissActionNotice()
        f.session.announceLinePromotionIfNeeded(signal)
        f.session.noteVodPlaybackItem(url: PlayerChromeFixture.url(), identity: 1, isReady: true)
        #expect(f.session.ui.actionNotice == nil, "read again in the same playback: not announced again")
    }

    @Test func anotherPlaybackAnnouncesAgainAndTheOldSignalIsNotTheNewItems() throws {
        let f = try PlayerChromeFixture()
        allowingUpgrades(f)
        f.play()
        let signal = promotion()
        f.session.announceLinePromotionIfNeeded(signal)
        f.session.ui.dismissActionNotice()
        f.play(episode: 6, identity: 2)
        #expect(f.session.ui.vodPlayback.announcedPromotion == nil, "the new item clears what was announced")
        f.session.announceLinePromotionIfNeeded(signal)
        #expect(f.session.ui.actionNotice == nil, "the signal is of episode 5: not this item's")
        f.session.announceLinePromotionIfNeeded(promotion(episode: 6))
        #expect(f.session.ui.actionNotice != nil)
    }

    @Test func theSwitchesDecideOnTheSessionToo() throws {
        let off = try PlayerChromeFixture()
        allowingUpgrades(off, upgrades: false)
        off.play()
        off.session.announceLinePromotionIfNeeded(promotion())
        #expect(off.session.ui.actionNotice == nil && off.session.ui.vodPlayback.announcedPromotion == nil)
        let withoutReasons = try PlayerChromeFixture()
        allowingUpgrades(withoutReasons, explanations: false)
        withoutReasons.play()
        withoutReasons.session.announceLinePromotionIfNeeded(promotion())
        #expect(withoutReasons.session.ui.actionNotice != nil, "the notice does not depend on 显示选线理由")
    }

    @Test func theMasterSwitchEndsIt() throws {
        let f = try PlayerChromeFixture()
        allowingUpgrades(f)
        f.prefs.value.vodEnabled = false
        f.play()
        f.session.announceLinePromotionIfNeeded(promotion())
        #expect(f.session.ui.actionNotice == nil)
    }

    @Test func theObserverKeyChangesWithTheItemTheStageTheAddressAndThePromotion() {
        let base = VodPlaybackObserverKey(identity: 1, ready: false, url: PlayerChromeFixture.url(), promotion: nil)
        #expect(base == VodPlaybackObserverKey(identity: 1, ready: false, url: PlayerChromeFixture.url(), promotion: nil))
        #expect(base != VodPlaybackObserverKey(identity: 2, ready: false, url: PlayerChromeFixture.url(), promotion: nil))
        #expect(base != VodPlaybackObserverKey(identity: 1, ready: true, url: PlayerChromeFixture.url(), promotion: nil))
        #expect(base != VodPlaybackObserverKey(identity: 1, ready: false, url: PlayerChromeFixture.url(episode: 6), promotion: nil))
        #expect(base != VodPlaybackObserverKey(identity: 1, ready: false, url: PlayerChromeFixture.url(), promotion: promotion()))
    }
}
