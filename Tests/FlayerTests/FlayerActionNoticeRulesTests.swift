import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

@Suite("Action notice: place and width")
struct FlayerActionNoticeRulesTests {
    @Test func bothIntrinsicAndWrappingCardsAreLeadingAlignedAtTwentyPoints() {
        #expect(FlayerActionNoticeRules.leadingInset == 20)
        #expect(FlayerActionNoticeRules.cardAlignment == .leading)
        #expect(FlayerActionNoticeRules.maxWidth(windowWidth: 1180, inspectorWidth: nil) == 340)
        #expect(FlayerActionNoticeRules.availableWidth(windowWidth: 528, inspectorWidth: nil) == 528 - 20 - FlayerSpace.chromeInset)
    }

    @Test func theNoticeStartsWhereTheOSDDoesAndUnderItWhenThereIsOne() {
        #expect(FlayerActionNoticeRules.top(osdHeight: nil) == FlayerMetrics.osdTopInset)
        #expect(FlayerActionNoticeRules.top(osdHeight: 36) == FlayerMetrics.osdTopInset + 36 + FlayerSpace.sm)
        #expect(FlayerActionNoticeRules.top(osdHeight: 52) - FlayerActionNoticeRules.top(osdHeight: 36) == 16)
    }

    @Test func theWidthIsTheHUDWidthWhereTheWindowAllowsIt() {
        #expect(FlayerActionNoticeRules.maxWidth(windowWidth: 1180, inspectorWidth: nil) == FlayerMetrics.hudWidth)
        #expect(FlayerActionNoticeRules.maxWidth(windowWidth: 528, inspectorWidth: nil) == FlayerMetrics.hudWidth)
    }

    @Test func aNarrowWindowNarrowsItAndTheInspectorTakesItsColumn() {
        let window: CGFloat = 330
        let free = window - 2 * FlayerSpace.chromeInset - FlayerSpace.xs
        #expect(FlayerActionNoticeRules.maxWidth(windowWidth: window, inspectorWidth: nil) == free)
        let inspector: CGFloat = 40
        #expect(FlayerActionNoticeRules.maxWidth(windowWidth: window, inspectorWidth: inspector) == free - inspector - FlayerSpace.chromeInset)
    }

    @Test func theWidthNeverGoesUnderTheLeastAndBelowItThereIsNoRoom() {
        #expect(FlayerActionNoticeRules.maxWidth(windowWidth: 300, inspectorWidth: 200) == FlayerMetrics.actionNoticeMinWidth)
        #expect(FlayerMetrics.actionNoticeMinWidth == 220)
        #expect(FlayerActionNoticeRules.hasRoom(windowWidth: 400, inspectorWidth: nil) && FlayerActionNoticeRules.maxWidth(windowWidth: 400, inspectorWidth: nil) == FlayerMetrics.hudWidth)
        #expect(FlayerActionNoticeRules.hasRoom(windowWidth: 220 + 2 * FlayerSpace.chromeInset + FlayerSpace.xs, inspectorWidth: nil), "exactly the least width")
        #expect(!FlayerActionNoticeRules.hasRoom(windowWidth: 220 + 2 * FlayerSpace.chromeInset + FlayerSpace.xs - 1, inspectorWidth: nil))
        #expect(!FlayerActionNoticeRules.hasRoom(windowWidth: 600, inspectorWidth: 348 + 100))
    }

    @Test func withTheChromeUpTheNoticeMustEndAboveTheTransportBar() {
        let top = FlayerActionNoticeRules.top(osdHeight: nil)
        let height: CGFloat = 36
        let limit = top + height + FlayerSpace.sm
        #expect(FlayerActionNoticeRules.fits(top: top, height: height, transportMinY: limit, showChrome: true), "touching the gap is still fine")
        #expect(!FlayerActionNoticeRules.fits(top: top, height: height, transportMinY: limit - 1, showChrome: true))
        #expect(FlayerActionNoticeRules.fits(top: top, height: height, transportMinY: limit - 100, showChrome: false), "no chrome: nothing to run into")
        #expect(FlayerActionNoticeRules.fits(top: top, height: height, transportMinY: nil, showChrome: true), "the bar is not measured: no reason to hide")
    }

    @Test(arguments: [FlayerL10n.Language.de, .ru])
    @MainActor func theFullLocalizedLineFitsTheHostedNoticeAndTheShortNoticeKeepsItsHeight(_ language: FlayerL10n.Language) {
        FlayerL10n.$override.withValue(language) {
            let line = VodPlayLine(index: 1, name: "", episodes: [])
            let label = VodLineMenuRules.nameText(VodLineName(source: "示例源 A", line: VodDetailRules.lineName(line))) // l10n-ignore
            #expect(label == (language == .de ? "示例源 A · Server 2" : "示例源 A · Линия 2")) // l10n-ignore
            let action = FL("线路…")

            func fitted(_ text: String, width: CGFloat?) -> CGSize {
                let notice = FlayerActionNoticeBody(
                    data: FlayerActionNoticeData(symbol: "sparkles", text: text, actionTitle: action),
                    maxWidth: width ?? 1_000)
                let host = NSHostingView(rootView: notice.frame(width: width, alignment: .leading)
                    .environment(\.flayerTextScale, 1))
                host.layoutSubtreeIfNeeded()
                return host.fittingSize
            }

            // Isolate the actual name row while retaining all the card's real non-text chrome.
            // A tiny sentence lets AppKit measure the name at its intrinsic (untruncated) width.
            let intrinsicNameAndChrome = fitted(".\n" + label, width: nil)
            let wideShort = fitted(FL("已跳过片头"), width: nil)
            let short = fitted(FL("已跳过片头"), width: 340)
            let upgrade = fitted(VodUpgradeNoticeRules.text(menuLabel: label), width: 340)

            #expect(intrinsicNameAndChrome.width > fitted(".\n.", width: nil).width)
            #expect(intrinsicNameAndChrome.width <= upgrade.width - 1, "the full one-row name and both buttons fit inside the hosted notice")
            #expect(upgrade.width == 340 && upgrade.height > short.height)
            #expect(short.height == wideShort.height && short.height >= FlayerMetrics.osdMinHeight)

            let top = FlayerActionNoticeRules.top(osdHeight: nil)
            let transport = top + short.height + FlayerSpace.sm
            #expect(FlayerActionNoticeRules.fits(top: top, height: short.height, transportMinY: transport, showChrome: true))
            #expect(!FlayerActionNoticeRules.fits(top: top, height: upgrade.height, transportMinY: transport, showChrome: true),
                    "the taller notice fits only if its measured height clears the transport")
        }
    }

    @Test func theSkipBandTokensAreThoseOfTheSpec() {
        #expect(FlayerMetrics.scrubSkipBandHeight == 2 && FlayerMetrics.scrubSkipBandGap == FlayerSpace.xxs)
        #expect(FlayerPalette.skipRange(increasedContrast: true) != FlayerPalette.skipRange(increasedContrast: false))
    }

    /// Every combination of the layer's four conditions (spec-player 1.8): the notice stands only with all of them.
    private static let overlays: [FlayerOverlay] = [.none, .palette, .vodDetail]
    private static let layerCases: [(notice: Bool, media: Bool, mini: Bool, overlay: FlayerOverlay)] =
        [true, false].flatMap { n in [true, false].flatMap { m in [true, false].flatMap { i in overlays.map { (n, m, i, $0) } } } }

    @Test(arguments: layerCases) func theLayerStandsOnlyWithANoticeMediaNoMiniPlayerAndNoOverlay(_ c: (notice: Bool, media: Bool, mini: Bool, overlay: FlayerOverlay)) {
        let expected = c.notice && c.media && !c.mini && c.overlay == .none
        #expect(FlayerActionNoticeRules.isPresent(hasNotice: c.notice, hasMedia: c.media, isMiniMode: c.mini, overlay: c.overlay) == expected,
                "notice \(c.notice), media \(c.media), mini \(c.mini), overlay \(c.overlay)")
    }

    @Test func aNoticeThatGoesAwayUnderThePointerTakesBackOnlyWhatItSet() {
        let hold = FlayerNoticePointerHold()
        var flag = false
        let a = UUID(), b = UUID()
        hold.hover(true, notice: a, flag: &flag)
        #expect(flag)
        hold.gone(notice: a, flag: &flag)
        #expect(!flag, "no hover exit comes when the notice is removed under the pointer")

        flag = true   // another part of the chrome holds the pointer
        hold.hover(true, notice: a, flag: &flag)
        hold.hover(false, notice: a, flag: &flag)
        hold.gone(notice: a, flag: &flag)
        #expect(flag, "a hover the notice did not set is not the notice's to clear")

        flag = false
        hold.hover(true, notice: a, flag: &flag)
        hold.hover(true, notice: b, flag: &flag)   // a replaces a, the new card is entered before the old one is gone
        hold.gone(notice: a, flag: &flag)
        #expect(flag, "the old notice leaves the flag of the new one")
        hold.hover(false, notice: b, flag: &flag)
        #expect(!flag, "the ordinary exit still clears it")

        // When chrome already holds pointerInsideChrome, hiding a hovered notice must still signal to release ui.holdActionNotice(false).
        flag = true
        hold.hover(true, notice: a, flag: &flag)
        let shouldReleaseHold = hold.gone(notice: a, flag: &flag)
        #expect(shouldReleaseHold, "gone must report the active hover hold even when chrome already held pointerInsideChrome")
        #expect(flag, "chrome's own pointerInsideChrome flag stays true")
        #expect(!hold.gone(notice: a, flag: &flag), "releasing once clears the hold")
    }
}
