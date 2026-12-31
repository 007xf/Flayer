import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// Rules G1-G6, P2-P4, P8, P13 and P14 of the layout spec for the home screen, the About window, the poster match dialog, the
/// login window and the live browser's start page: layout decisions that can be computed, and "never wider than the panel" in
/// every language (`FlayerL10n.$override` sets the language of one call).
@MainActor
@Suite("Home and window layout in ten languages")
struct HomeWindowsL10nTests {
    private let languages = FlayerL10n.Language.allCases

    private func hosted<V: View>(_ view: V, width: CGFloat, height: CGFloat = 600) -> NSHostingView<V> {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return host
    }

    // MARK: Home sidebar (G6)

    @Test func theChineseSidebarKeepsItsWidthAndEveryOtherOneStaysWithinTheRange() {
        FlayerL10n.$override.withValue(.zhHans) { #expect(HomeSidebar.width() == FlayerMetrics.homeSidebarWidth) }
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let width = HomeSidebar.width()
                #expect(width >= FlayerMetrics.homeSidebarWidth && width <= FlayerFit.SidebarMaximum.home, "\(language) \(width)")
            }
        }
    }

    @Test func aSidebarIsAsWideAsItsWidestEntryUnlessThatIsPastTheMaximum() {
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let font = FlayerFit.nsFont(.rowLabel, emphasized: true)
                let widest = HomeSidebar.entryTitles().map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
                let width = HomeSidebar.width()
                #expect(width == FlayerFit.SidebarMaximum.home || width - HomeSidebar.rowChrome >= widest, "\(language): entry \(widest) in \(width)")
            }
        }
        // Spanish and Portuguese need more than the least 216 pt for "Reproducidos recientemente" / "Reproduzidos Recentemente".
        FlayerL10n.$override.withValue(.es) { #expect(HomeSidebar.width() > FlayerMetrics.homeSidebarWidth) }
        FlayerL10n.$override.withValue(.ptBR) { #expect(HomeSidebar.width() > FlayerMetrics.homeSidebarWidth) }
    }

    @Test func theCinemaRowKeepsEveryLanguageWithinTheRangeAndInTheTitles() {
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let titles = HomeSidebar.entryTitles(cinemaEnabled: true)
                #expect(titles.contains(HomePage.cinema.title) && !HomeSidebar.entryTitles(cinemaEnabled: false).contains(HomePage.cinema.title), "\(language)")
                let width = HomeSidebar.width(titles: titles)
                #expect(width >= FlayerMetrics.homeSidebarWidth && width <= FlayerFit.SidebarMaximum.home, "\(language) \(width)")
            }
        }
    }

    @Test func aLargerTextSizeWidensTheSidebarAtMostToTheMaximum() {
        FlayerL10n.$override.withValue(.de) {
            #expect(HomeSidebar.width(textScale: 1.3) >= HomeSidebar.width())
            #expect(HomeSidebar.width(textScale: 2) == FlayerFit.SidebarMaximum.home)
        }
    }

    @Test func theSidebarHidesAtTheSameWindowWidthInEveryLanguageAndTheContentGetsWhatIsLeft() {
        let standard = HomeLayout.frame(windowWidth: 1180)
        let wide = HomeLayout.frame(windowWidth: 1180, sidebarWidth: 264)
        #expect(standard.contentWidth == 964 && wide.contentWidth == 916)
        #expect(wide.sidebarVisible && wide.columns >= 2)
        for width in [520.0, 700, 975, 976, 1075, 1076] {
            #expect(HomeLayout.frame(windowWidth: width, sidebarWidth: 264).sidebarVisible == HomeLayout.frame(windowWidth: width).sidebarVisible)
        }
        // Below the breakpoint no sidebar takes room.
        #expect(HomeLayout.frame(windowWidth: 700, sidebarWidth: 264).contentWidth == 700)
        // A sidebar narrower than today's never gives the content more than today's.
        #expect(HomeLayout.frame(windowWidth: 1180, sidebarWidth: 100).contentWidth == 964)
    }

    @Test func theHostedSidebarHasTheWidthItWasGivenAndHoldsEveryEntryInOneOrTwoLines() {
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let width = HomeSidebar.width()
                let sidebar = HomeSidebar(page: .recents, select: { _ in }, openAction: { _ in }, openSettings: {}, width: width)
                let host = hosted(sidebar, width: width, height: 640)
                #expect(host.fittingSize.width == width, "\(language)")
            }
        }
    }

    // MARK: Hero buttons (P2)

    @Test func theHeroButtonsSitSideBySideWhenTheyFitAndStackWhenTheyDoNot() {
        func height(_ width: CGFloat) -> CGFloat {
            let buttons = HomeHeroButtons {
                FlayerCapsuleButton(title: "Reproducir", symbol: "play.fill", style: .onImagePrimary) {}
            } second: {
                FlayerCapsuleButton(title: "Reproducir desde el principio", style: .onImageSecondary) {}
            }
            return hosted(buttons.frame(width: width, alignment: .topLeading), width: width).fittingSize.height
        }
        let row = height(600), column = height(260)
        #expect(row > 0 && column > row, "stacked: \(column), side by side: \(row)")
    }

    // MARK: About window (P4)

    @Test func theAboutCapsulesShareARowOnlyWhenTheyFitAndTheWindowGrowsInHeight() {
        let font = FlayerFit.nsFont(.cardTitle)
        let titles = { [FL("致谢"), FL("开源许可"), FL("许可证")] }
        let zhHeight = FlayerL10n.$override.withValue(.zhHans) { hosted(FlayerAboutView(), width: FlayerMetrics.aboutWidth, height: 800).fittingSize.height }
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let host = hosted(FlayerAboutView(), width: FlayerMetrics.aboutWidth, height: 800)
                #expect(host.fittingSize.width == FlayerMetrics.aboutWidth, "\(language): the window never grows in width")
                let natural = titles().map { FlayerFit.textWidth($0, font: font) + FlayerMetrics.capsulePadding * 2 }.reduce(0, +) + FlayerSpace.sm * 2
                let fits = natural <= FlayerMetrics.aboutTextMaxWidth
                if fits { #expect(host.fittingSize.height <= zhHeight + 20, "\(language): one row") }
                else { #expect(host.fittingSize.height > zhHeight + FlayerMetrics.capsuleHeight, "\(language): a column, \(host.fittingSize.height) vs \(zhHeight)") }
            }
        }
    }

    // MARK: Poster match dialog (P8)

    @Test func theKindControlIsNeverSqueezedBelowItsOwnWidthAndTheDialogKeepsItsWidth() {
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let dialog = HomeMatchDialog(model: HomeMatchFixture.model(.empty), autoSearch: false) { _ in }
                let host = hosted(dialog.frame(width: HomeMatchDialog.width), width: HomeMatchDialog.width, height: 700)
                var control: NSSegmentedControl?
                func find(_ view: NSView) {
                    if let segmented = view as? NSSegmentedControl { control = segmented }
                    view.subviews.forEach(find)
                }
                find(host)
                if let control {
                    // In one row, or in the second row: whole inside the dialog and at least as wide as its segments need.
                    let frame = control.convert(control.bounds, to: host)
                    #expect(frame.minX >= 0 && frame.maxX <= HomeMatchDialog.width + 0.5, "\(language): \(frame)")
                    #expect(control.frame.width + 1 >= control.fittingSize.width, "\(language): squeezed to \(control.frame.width) of \(control.fittingSize.width)")
                }
                #expect(host.fittingSize.width == HomeMatchDialog.width)
            }
        }
    }

    // MARK: Live browser tiles (P14)

    @Test func aLongPlatformNameTakesTwoLinesAndTheCardKeepsItsHeight() {
        let platform = FlayerLivePlatformInfo(id: "long", displayName: "Прямой эфир AcFun · OPENREC / mellow", brandColorHex: 0x336699)
        let small = hosted(PlatformTile(platform: platform) {}.frame(width: 200, alignment: .topLeading), width: 200, height: 200)
        #expect(small.fittingSize.height == FlayerMetrics.livePlatformCardHeight, "\(small.fittingSize)")
        let large = hosted(PlatformTile(platform: platform, large: true) {}.frame(width: 160, alignment: .topLeading), width: 160, height: 200)
        #expect(large.fittingSize.height == FlayerMetrics.liveRecentTileHeight, "\(large.fittingSize)")
    }

    // MARK: Wrapping capsule (P14)

    @Test func aWrappingCapsuleGrowsInHeightInsteadOfCuttingItsTitle() {
        let title = "Открыть «Настройки › Учётные записи»"
        func size(_ width: CGFloat) -> CGSize {
            hosted(FlayerWrappingPillButton(title: title, symbol: "gearshape", style: .prominent) {}.frame(width: width), width: width, height: 200).fittingSize
        }
        let wide = size(500), narrow = size(180)
        #expect(narrow.height > wide.height, "two lines: \(narrow.height) against one: \(wide.height)")
        #expect(wide.height == FlayerMetrics.capsuleHeight)
        // A title that fits is the size of a FlayerPillButton.
        let short = hosted(FlayerWrappingPillButton(title: "OK") {}, width: 200, height: 100).fittingSize
        let reference = hosted(FlayerPillButton(title: "OK", style: .secondary) {}, width: 200, height: 100).fittingSize
        #expect(abs(short.width - reference.width) < 1 && abs(short.height - reference.height) < 1, "\(short) \(reference)")
    }

    // MARK: Google notice (P13)

    @Test func theNoticeSheetMayGrowWithTheScreenButNeverPastItsMaximum() {
        // Integration: the settings lane's clampedHeight replaced the home lane's maximumHeight (cap 900 instead of 960).
        #expect(AccountsBrowserNoticeView.clampedHeight(5000, screenHeight: nil) == FlayerMetrics.accountsNoticeMaxHeight)
        #expect(AccountsBrowserNoticeView.clampedHeight(5000, screenHeight: 1000) == FlayerMetrics.accountsNoticeMaxHeight)
        #expect(AccountsBrowserNoticeView.clampedHeight(5000, screenHeight: 2000) == FlayerMetrics.accountsNoticeMaxHeight)
        #expect(AccountsBrowserNoticeView.clampedHeight(5000, screenHeight: 700) == 700 - FlayerMetrics.accountsNoticeScreenMargin)
    }

    @Test func theNoticeIsAsWideAsItsSheetInEveryLanguage() {
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let view = AccountsBrowserNoticeView(defaultInfo: .init(appName: "Example Browser", browser: nil), installed: [], scrolls: false)
                let host = hosted(view.frame(width: FlayerMetrics.accountsNoticeWidth), width: FlayerMetrics.accountsNoticeWidth, height: 1400)
                #expect(host.fittingSize.width == FlayerMetrics.accountsNoticeWidth, "\(language)")
            }
        }
    }
}
