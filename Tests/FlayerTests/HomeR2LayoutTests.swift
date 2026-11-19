import AppKit
import Testing
@testable import Flayer

/// Layout round 2, lane home-windows: D1 (the few-titles layout never depends on the language), D8 (the About window's fitting size)
/// and D10 (live browser tiles).
@MainActor
@Suite("Home and windows, layout round 2")
struct HomeR2LayoutTests {
    private let languages = FlayerL10n.Language.allCases

    // MARK: D1

    @Test func theFewTitlesDecisionDoesNotDependOnTheSidebarWidth() {
        for window in [1000.0, 1100, 1180, 1280, 1440] {
            let standard = HomeLayout.frame(windowWidth: CGFloat(window))
            for sidebar in stride(from: 208.0, through: 300.0, by: 4) {
                let frame = HomeLayout.frame(windowWidth: CGFloat(window), sidebarWidth: CGFloat(sidebar))
                #expect(HomeLayout.isFewTitles(wallCount: 3, frame: frame) == HomeLayout.isFewTitles(wallCount: 3, frame: standard),
                        "window \(window), sidebar \(sidebar)")
                #expect(frame.fewColumns == standard.fewColumns)
            }
        }
    }

    @Test func homeFewShowsTheThreeActionCardsInEveryLanguageAt1180() {
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let frame = HomeLayout.frame(windowWidth: 1180, sidebarWidth: HomeSidebar.width())
                #expect(HomeLayout.isFewTitles(wallCount: 3, frame: frame), "\(language): the wall is the few-titles layout")
                // The cards are beside the wall or, when they do not fit there, in a row below it; never left out.
                let beside = HomeLayout.cardsBesideWall(innerWidth: frame.innerWidth, wallCount: 3, tileWidth: frame.tileWidth)
                #expect(beside || HomeLayout.cardsRowBelowWall(innerWidth: frame.innerWidth), "\(language): cards shown")
            }
        }
        // Chinese keeps the cards beside the wall.
        let zh = HomeLayout.frame(windowWidth: 1180)
        #expect(HomeLayout.cardsBesideWall(innerWidth: zh.innerWidth, wallCount: 3, tileWidth: zh.tileWidth))
    }

    @Test func theCardsStandInARowBelowTheWallOnlyWhenThreeFit() {
        #expect(HomeLayout.cardsRowBelowWall(innerWidth: 600))
        #expect(!HomeLayout.cardsRowBelowWall(innerWidth: 599))
    }

    // MARK: D8

    @Test func theAboutWindowKeepsItsTopAndBottomMarginsInEveryLanguage() {
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let height = FlayerUtilityWindows.fittingHeight(of: FlayerAboutView(), width: FlayerMetrics.aboutWidth) ?? 0
                #expect(height >= FlayerMetrics.aboutTop + FlayerMetrics.aboutBottom + 200, "\(language) \(height)")
            }
        }
    }

    // MARK: D10

    @Test func aMonogramComesFromTheBrandNameNotFromTheTranslatedLabel() {
        #expect(LiveBrowserTileText.monogram(id: "bilibili", name: "Прямой эфир Bilibili") == "B")
        #expect(LiveBrowserTileText.monogram(id: "acfun", name: "Прямой эфир AcFun") == "A")
        #expect(LiveBrowserTileText.monogram(id: "yy", name: "Прямой эфир YY") == "Y")
        #expect(LiveBrowserTileText.monogram(id: "douyu", name: "더우위") == "D")
        #expect(LiveBrowserTileText.monogram(id: "twitch", name: "Twitch") == "T")
        // Chinese keeps its characters.
        #expect(LiveBrowserTileText.monogram(id: "bilibili", name: "哔哩哔哩直播") == "哔")
        #expect(LiveBrowserTileText.monogram(id: "acfun", name: "AcFun 直播") == "A")
        #expect(LiveBrowserTileText.monogram(id: "yy", name: "YY 直播") == "Y")
    }

    @Test func aTileNameIsNeverBrokenInsideAWordAndLosesItsQualifierBeforeItIsCut() {
        let font = FlayerFit.nsFont(.cardTitle)
        #expect(LiveBrowserTileText.withoutQualifier("OPENREC / mellow-fan (kompatibel)") == "OPENREC / mellow-fan")
        #expect(LiveBrowserTileText.withoutQualifier("OPENREC / mellow-fan（兼容）") == "OPENREC / mellow-fan")
        #expect(LiveBrowserTileText.withoutQualifier("Twitch") == "Twitch")
        for language in languages {
            FlayerL10n.$override.withValue(language) {
                let name = FL("OPENREC / mellow-fan（兼容）")
                for width in stride(from: 90.0, through: 260.0, by: 10) {
                    let shown = LiveBrowserTileText.shown(name: name, width: CGFloat(width), font: font)
                    #expect(!shown.contains("-\n"))
                    let widest = FlayerFit.widestUnbreakable(in: shown, font: font)
                    #expect(widest <= CGFloat(width) || widest <= FlayerFit.widestUnbreakable(in: "OPENREC / mellow\u{2011}fan", font: font),
                            "\(language) \(width): \(shown)")
                    if FlayerFit.textWidth(name, font: font) <= CGFloat(width) { #expect(shown == name) }
                }
            }
        }
    }
}
