import Foundation
import Testing
@testable import Flayer

@Suite("Action notice: replace, expire, hold")
@MainActor struct FlayerUIStateActionNoticeTests {
    private nonisolated static let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)

    private func item(_ text: String, lasting seconds: TimeInterval = FlayerMotion.actionNoticeDuration, pausesOnHover: Bool = true,
                      now: Date = t0) -> FlayerActionNoticeItem {
        FlayerActionNoticeItem(symbol: "arrow.uturn.backward", text: text, actionTitle: "撤销", // l10n-ignore
                               action: .openLinePanel, deadline: now.addingTimeInterval(seconds), pausesOnHover: pausesOnHover)
    }

    @Test func aNewNoticeReplacesTheOneOnScreen() {
        let ui = FlayerUIState()
        let first = item("时轨之门"), second = item("星环战记") // l10n-ignore
        ui.showActionNotice(first, now: Self.t0)
        ui.showActionNotice(second, now: Self.t0)
        #expect(ui.actionNotice?.id == second.id)
        ui.dismissActionNotice()
        #expect(ui.actionNotice == nil)
    }

    @Test func aNoticeEndsAtItsDeadlineAndNotBefore() {
        let ui = FlayerUIState()
        let shown = item("晴空物语") // l10n-ignore
        ui.showActionNotice(shown, now: Self.t0)
        #expect(!ui.expireActionNotice(at: Self.t0.addingTimeInterval(FlayerMotion.actionNoticeDuration - 0.1), id: shown.id))
        #expect(ui.actionNotice != nil)
        #expect(ui.expireActionNotice(at: Self.t0.addingTimeInterval(FlayerMotion.actionNoticeDuration), id: shown.id))
        #expect(ui.actionNotice == nil)
    }

    @Test func theTimerOfAReplacedNoticeDoesNotEndTheNewOne() {
        let ui = FlayerUIState()
        let old = item("雾港的回声"), new = item("时轨之门") // l10n-ignore
        ui.showActionNotice(old, now: Self.t0)
        ui.showActionNotice(new, now: Self.t0)
        #expect(!ui.expireActionNotice(at: Self.t0.addingTimeInterval(60), id: old.id))
        #expect(ui.actionNotice?.id == new.id)
    }

    @Test func holdingStopsTheTimerAndReleasingGivesAtLeastTheResumeTime() throws {
        let ui = FlayerUIState()
        let shown = item("星环战记") // l10n-ignore
        ui.showActionNotice(shown, now: Self.t0)
        let heldAt = Self.t0.addingTimeInterval(FlayerMotion.actionNoticeDuration - 0.5)
        ui.holdActionNotice(true, now: heldAt)
        #expect(!ui.expireActionNotice(at: Self.t0.addingTimeInterval(600), id: shown.id), "a held notice does not expire")
        let releasedAt = Self.t0.addingTimeInterval(100)
        ui.holdActionNotice(false, now: releasedAt)
        let deadline = try #require(ui.actionNotice).deadline
        #expect(deadline.timeIntervalSince(releasedAt) == FlayerMotion.actionNoticeResume, "0.5 s were left: the notice gets the least time")
        #expect(!ui.expireActionNotice(at: releasedAt.addingTimeInterval(FlayerMotion.actionNoticeResume - 0.1), id: shown.id))
        #expect(ui.expireActionNotice(at: releasedAt.addingTimeInterval(FlayerMotion.actionNoticeResume), id: shown.id))
    }

    @Test func holdingKeepsWhatWasLeftWhenItIsMoreThanTheLeastTime() throws {
        let ui = FlayerUIState()
        let shown = item("晴空物语", lasting: FlayerMotion.actionNoticeUpgradeDuration) // l10n-ignore
        ui.showActionNotice(shown, now: Self.t0)
        ui.holdActionNotice(true, now: Self.t0.addingTimeInterval(1))
        let releasedAt = Self.t0.addingTimeInterval(30)
        ui.holdActionNotice(false, now: releasedAt)
        #expect(try #require(ui.actionNotice).deadline.timeIntervalSince(releasedAt) == FlayerMotion.actionNoticeUpgradeDuration - 1)
    }

    @Test func aNoticeThatDoesNotPauseIgnoresTheHover() {
        let ui = FlayerUIState()
        let shown = item("雾港的回声", pausesOnHover: false) // l10n-ignore
        ui.showActionNotice(shown, now: Self.t0)
        ui.holdActionNotice(true, now: Self.t0.addingTimeInterval(1))
        #expect(ui.expireActionNotice(at: Self.t0.addingTimeInterval(FlayerMotion.actionNoticeDuration), id: shown.id))
        #expect(ui.actionNotice == nil)
    }

    @Test func aNoticeShowsWhateverTheMessageSwitchSays() {
        let ui = FlayerUIState()
        // The options are saved on change; put the switch back so no later test in the run starts with the toasts off.
        defer { ui.options.osdMessages = true }
        ui.options.osdMessages = false
        ui.showActionNotice(item("时轨之门"), now: Self.t0) // l10n-ignore
        #expect(ui.actionNotice != nil)
    }

    @Test func theDurationsAreTheSpecifiedOnes() {
        #expect(FlayerMotion.actionNoticeDuration == 5)
        #expect(FlayerMotion.actionNoticeUpgradeDuration == 6)
        #expect(FlayerMotion.actionNoticeResume == 2)
    }
}
