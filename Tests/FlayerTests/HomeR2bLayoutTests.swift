import AppKit
import SwiftUI
import Testing
@testable import Flayer

/// Layout round 2b, lane home-windows: E1 (the poster caption's compact form) and E4 (balanced action-card titles). Round 2c, item D: the
/// caption fits the tile's room (tile width minus `FlayerSpace.sm` of trailing clearance), decided once per grid.
@MainActor
@Suite("Home and windows, layout round 2b")
struct HomeR2bLayoutTests {
    private let latin: [FlayerL10n.Language] = [.es, .ptBR, .fr, .de, .ru, .en]

    private func fits(_ text: String, in width: CGFloat) -> Bool {
        FlayerFit.textWidth(text, font: FlayerFit.nsFont(.cardCaption)) <= width
    }

    // MARK: E1

    @Test func theCaptionChoiceIsTheLongFormWhenItFitsAndTheCompactFormOtherwise() {
        FlayerL10n.$override.withValue(.es) {
            let long = "Temporada 1 · Episodio 12", compact = "T1 · E12"
            #expect(HomeCaptionFit.text(long: long, compact: compact, width: 400) == long)
            #expect(HomeCaptionFit.text(long: long, compact: compact, width: 100) == compact)
            // The long form must fit inside the tile with the trailing clearance: a tile exactly as wide as the text is too narrow.
            let w = FlayerFit.textWidth(long, font: FlayerFit.nsFont(.cardCaption))
            #expect(HomeCaptionFit.text(long: long, compact: compact, width: w) == compact, "touching the edge is not a fit")
            #expect(HomeCaptionFit.text(long: long, compact: compact, width: w + FlayerSpace.sm - 0.5) == compact)
            #expect(HomeCaptionFit.text(long: long, compact: compact, width: w + FlayerSpace.sm + 0.5) == long)
            // A caption with no short form, and a tile of unknown width, keep the long form.
            #expect(HomeCaptionFit.text(long: "1985", compact: "1985", width: 10) == "1985")
            #expect(HomeCaptionFit.text(long: long, compact: compact, width: 0) == long)
        }
    }

    @Test func simplifiedChineseAlwaysShowsTheLongForm() {
        let long = "第 1 季 · 第 12 集"
        #expect(HomeCaptionFit.text(long: long, compact: "S1 · E12", width: 20) == long)
        #expect(HomeCaption.episode(season: 1, episode: 12).compactText == long)
    }

    @Test func onlyACaptionWithSeasonAndEpisodeHasACompactForm() {
        FlayerL10n.$override.withValue(.es) {
            #expect(HomeCaption.episode(season: 2, episode: 7).compactText == "T2 · E7")
            #expect(HomeCaption.episode(season: nil, episode: 7).compactText == HomeCaption.episode(season: nil, episode: 7).text)
            #expect(HomeCaption.episode(season: 2, episode: nil).compactText == HomeCaption.episode(season: 2, episode: nil).text)
            #expect(HomeCaption.year(1999).compactText == "1999")
            #expect(HomeCaption.episodeCount(12).compactText == HomeCaption.episodeCount(12).text)
        }
    }

    @Test func theEpisodeNumberIsNeverCutAndTheCaptionKeepsItsInsetInTheNarrowGrids() {
        // Tile widths of the narrow windows (wall at 520 and 700, the strip at 1068): the shown caption fits the tile's room on one
        // line, so it never touches the tile edge, and the episode number is in it.
        let episodes = [(1, 4), (10, 24), (12, 105)]
        for windowWidth in [520.0, 700, 1068] {
            let frame = HomeLayout.frame(windowWidth: CGFloat(windowWidth))
            let room = HomeCaptionFit.room(forTileWidth: frame.tileWidth)
            #expect(room == frame.tileWidth - FlayerSpace.sm)
            for language in latin {
                FlayerL10n.$override.withValue(language) {
                    let all = episodes.map { HomeCaption.episode(season: $0.0, episode: $0.1) }
                    let compact = HomeCaptionFit.needsCompact(longCaptions: all.map(\.text), width: frame.tileWidth)
                    for (caption, (_, episode)) in zip(all, episodes) {
                        let shown = compact ? caption.compactText : caption.text
                        #expect(fits(shown, in: room), "\(language) at \(windowWidth): \(shown) in \(room)")
                        #expect(shown.contains("\(episode)"), "\(language): the episode number is in \(shown)")
                    }
                }
            }
        }
    }

    @Test func aMixedGridWhereOneLongCaptionFitsAndOneDoesNotTakesTheCompactFormOnEveryTile() {
        FlayerL10n.$override.withValue(.ptBR) {
            let font = FlayerFit.nsFont(.cardCaption)
            let short = "Temporada 1 · Episódio 3", long = "Temporada 1 · Episódio 12"
            let wShort = FlayerFit.textWidth(short, font: font), wLong = FlayerFit.textWidth(long, font: font)
            #expect(wLong > wShort)
            // A tile wide enough for the short caption (with the clearance) but not for the long one.
            let tile = wShort + FlayerSpace.sm + (wLong - wShort) / 2
            #expect(fits(short, in: HomeCaptionFit.room(forTileWidth: tile)) && !fits(long, in: HomeCaptionFit.room(forTileWidth: tile)))
            #expect(HomeCaptionFit.needsCompact(longCaptions: [short], width: tile) == false, "alone, the short one keeps the long form")
            #expect(HomeCaptionFit.needsCompact(longCaptions: [short, long], width: tile), "one caption that does not fit decides for the grid")
            #expect(HomeCaptionFit.needsCompact(longCaptions: [long, short], width: tile), "the order of the titles does not matter")
            // Captions without a short form (year, season only, count) are not passed in and never change the decision.
            #expect(HomeCaption.year(2020).compactText == HomeCaption.year(2020).text)
            // The tile that fits keeps its caption inside the room in the compact form too.
            for caption in [short, long] { #expect(fits(HomeCaption.episode(season: 1, episode: caption == short ? 3 : 12).compactText, in: tile - FlayerSpace.sm)) }
        }
    }

    @Test func theDecisionForTheWallWidthsIsOneFormPerGridInEveryLatinLanguage() {
        let mixed = [HomeCaption.episode(season: 1, episode: 3), .episode(season: 2, episode: 12), .episode(season: 1, episode: 9)]
        for windowWidth in [520.0, 700, 1068] {
            let frame = HomeLayout.frame(windowWidth: CGFloat(windowWidth))
            let room = HomeCaptionFit.room(forTileWidth: frame.tileWidth)
            for language in latin {
                FlayerL10n.$override.withValue(language) {
                    let longs = mixed.map(\.text)
                    let compact = HomeCaptionFit.needsCompact(longCaptions: longs, width: frame.tileWidth)
                    let widest = longs.map { FlayerFit.textWidth($0, font: FlayerFit.nsFont(.cardCaption)) }.max() ?? 0
                    #expect(compact == (widest > room), "\(language) at \(windowWidth)")
                    let shown = mixed.map { compact ? $0.compactText : $0.text }
                    // Every tile of the grid is in the same form.
                    #expect(Set(zip(shown, mixed).map { $0 == $1.compactText && $0 != $1.text }).count == 1, "\(language) at \(windowWidth): \(shown)")
                }
            }
        }
    }

    @Test func aGridTakesOneFormForAllItsTiles() {
        FlayerL10n.$override.withValue(.ptBR) {
            let font = FlayerFit.nsFont(.cardCaption)
            let captions = ["Temporada 1 · Episódio 3", "Temporada 1 · Episódio 9"]
            let widest = captions.map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
            // One caption that does not fit the room is enough for the whole grid; when all fit with the clearance, none is compact.
            #expect(HomeCaptionFit.needsCompact(longCaptions: captions, width: widest))
            #expect(HomeCaptionFit.needsCompact(longCaptions: captions, width: widest + FlayerSpace.sm - 0.5))
            #expect(!HomeCaptionFit.needsCompact(longCaptions: captions, width: widest + FlayerSpace.sm + 0.5))
            #expect(!HomeCaptionFit.needsCompact(longCaptions: [], width: 10))
            #expect(!HomeCaptionFit.needsCompact(longCaptions: captions, width: 0))
        }
        #expect(!HomeCaptionFit.needsCompact(longCaptions: ["第 1 季 · 第 12 集"], width: 10), "Simplified Chinese keeps the long form")
    }

    @Test func theCompactFormIsNeverLongerThanTheLongForm() {
        for language in FlayerL10n.Language.allCases where language != .zhHans {
            FlayerL10n.$override.withValue(language) {
                let caption = HomeCaption.episode(season: 12, episode: 105)
                let font = FlayerFit.nsFont(.cardCaption)
                #expect(FlayerFit.textWidth(caption.compactText, font: font) <= FlayerFit.textWidth(caption.text, font: font), "\(language)")
            }
        }
    }

    // MARK: E4

    @Test func theCardsOfARowReserveTheTallestTitleAndLetGoWhenOneLeaves() {
        let heights = HomeTitleHeights()
        #expect(heights.tallest == 0)
        heights.report("open", height: 34)
        heights.report("paste", height: 17)
        heights.report("live", height: 17)
        #expect(heights.tallest == 34, "the two-line title decides for the row")
        heights.report("open", height: 17)
        #expect(heights.tallest == 17, "a title that became one line no longer reserves a second")
        heights.withdraw("open")
        heights.withdraw("paste")
        heights.withdraw("live")
        #expect(heights.tallest == 0)
    }

    // MARK: About

    @Test func theAboutPictureTakesTheHeightTheRealWindowOpensAtInEveryLanguage() {
        // The real window is a full-size-content window: its hosting view lays the content below the title bar band, so the height it
        // opens at (the hosting view's fitting size once it is the window's content view) includes that band. The snapshot's measure
        // (`FlayerUtilityWindows.fittingHeight`) must give the same number, or the picture shows a window the user never sees.
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: FlayerMetrics.aboutWidth, height: FlayerMetrics.aboutWidth),
                                      styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
                window.titlebarAppearsTransparent = true
                let host = NSHostingView(rootView: FlayerAboutView().tint(FlayerPalette.accent).flayerTextScaleRoot().flayerHostedRoot())
                window.contentView = host
                let real = ceil(host.fittingSize.height)
                let measured = FlayerUtilityWindows.fittingHeight(of: FlayerAboutView().tint(FlayerPalette.accent), width: FlayerMetrics.aboutWidth)
                #expect(measured != nil && abs((measured ?? 0) - real) <= 1, "\(language): snapshot \(String(describing: measured)), real window \(real)")
            }
        }
    }
}
