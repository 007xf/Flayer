import SwiftUI

// Tokens of the room: the main window while nothing plays. Its ground is the current film (`RoomGround`), its text is white in both
// appearances, and nothing in it has a card, a panel or a tray. Views take every colour, size and curve from here or from the
// adaptive tokens, which resolve to these values in the family `.room`.

/// The colours of the family `.room`. Fixed: the room is dark whatever the system appearance is.
enum RoomPalette {
    static func color(_ role: FlayerToken.Role, increasedContrast more: Bool) -> Color {
        switch role {
        case .text: return .white
        case .textSecondary: return white(more ? 1 : 0.90)
        case .textTertiary: return white(more ? 0.92 : 0.80)
        case .textDisabled: return white(more ? 0.62 : 0.45)
        case .hairline: return white(more ? 0.40 : 0.13)
        case .hairlineStrong: return white(more ? 0.60 : 0.28)
        case .fillSubtle, .quietFill: return white(more ? 0.14 : 0.08)
        case .fillHover: return white(more ? 0.20 : 0.12)
        case .fillPressed: return white(more ? 0.28 : 0.18)
        case .selectedFill: return white(more ? 0.24 : 0.14)
        case .controlHover: return white(more ? 0.28 : 0.18)
        case .field: return white(more ? 0.16 : 0.10)
        case .raised: return white(more ? 0.30 : 0.20)
        case .track: return white(more ? 0.45 : 0.32)
        case .trackBuffered: return white(more ? 0.62 : 0.45)
        case .played, .prominentFill: return .white
        case .selection: return white(more ? 0.28 : 0.16)
        case .focusRing: return white(more ? 1 : 0.92)
        case .onProminent: return Color.black.opacity(more ? 1 : 0.88)
        }
    }

    private static func white(_ opacity: Double) -> Color { Color.white.opacity(opacity) }

    /// The band of light that says "here": white at the left, gone at the right.
    static func beamStops(strength: Double = 1, increasedContrast: Bool = false) -> [Gradient.Stop] {
        let top = increasedContrast ? 0.34 : 0.21, middle = increasedContrast ? 0.20 : 0.11
        return [.init(color: white(top * strength), location: 0), .init(color: white(middle * strength), location: 0.45), .init(color: white(0), location: 1)]
    }

    /// A word of a line of words that is not the chosen one, and the same word under the pointer.
    static func wordOpacity(selected: Bool, hovering: Bool, increasedContrast: Bool = false) -> Double {
        if selected { return 1 }
        return increasedContrast ? 0.92 : (hovering ? 0.92 : 0.76)
    }

    /// The text of a button that removes something, on glass (the approved sample's).
    static let danger = Color(red: 1, green: 0.52, blue: 0.47)
    /// The outline of glass and of pictures under Increase Contrast.
    static let strongOutline = white(0.60)
    static let pictureOutline = white(0.50)
    /// The outline of the material that stands in for glass before macOS 26.
    static let materialOutline = white(0.16)
    /// The scrim of a mark that lies on a picture (a badge on a poster).
    static let markOnPicture = Color.black.opacity(0.45)
    /// The unwatched part of the line on a still.
    static let trackOnPicture = white(0.38)
    /// The band of light under the pointer, as a share of the full one.
    static let hoverBeam = 0.45
    /// The line at the left of a notice that has no status colour.
    static let noticeRule = white(0.60)
    /// The ink of an opaque control (Reduce Transparency).
    static let solidInkBrightness: CGFloat = 0.26
    /// The shade under the text of a page at its darkest, and the same with Increase Contrast or Reduce Transparency.
    static let groundShade: CGFloat = 0.80
    static let groundShadeStrong: CGFloat = 0.92
    /// The wider shade of a page with a list, from left to right: how much of the ink, and where as a share of the window's width.
    static let listShade: [(alpha: CGFloat, at: CGFloat)] = [(0.62, 0.16), (0.58, 0.40), (0, 0.66)]
    /// The shadow of a film's title, in the film's own ink.
    static let titleShadow = 0.6
    /// A control while it is pressed.
    static let pressedOpacity = 0.65
    /// Over the whole window while something is dragged over it.
    static let dropDim = 0.55
    /// Laid over the ground, which is out of focus by then, behind a list screen or a dialog.
    static func overlayDim(increasedContrast more: Bool) -> Color { Color.black.opacity(more ? 0.70 : 0.42) }

    // MARK: Over the film

    /// The picture going dark towards the lower edge, for the line and the row under it. The time and the words have to be read on a white
    /// picture, so it is past the middle by then (a test measures the weakest place).
    static let playerBottomStops: [Gradient.Stop] = [(0, 0), (0.14, 0.18), (0.36, 0.34), (0.56, 0.47), (0.68, 0.65), (0.84, 1)]
        .map { .init(color: Color.black.opacity($0.0), location: $0.1) }
    /// Towards the upper edge, for the back button and the film's name beside it. It is nearly even down to where the name ends in full
    /// screen and at the largest text, and goes slowly from there, so that no edge of it is seen on a bright picture.
    static let playerTopStops: [Gradient.Stop] = [(0.64, 0), (0.615, 0.20), (0.56, 0.31), (0.45, 0.43), (0.34, 0.55), (0.22, 0.68), (0.11, 0.82), (0.03, 0.93), (0, 1)]
        .map { .init(color: Color.black.opacity($0.0), location: $0.1) }
    /// The right side behind an open list, over `RoomMetrics.playerShadeWidth`.
    static func playerSideStops(increasedContrast more: Bool) -> [Gradient.Stop] {
        let steps: [(Double, Double)] = more ? [(0, 0), (0.18, 0.16), (0.60, 0.36), (0.84, 0.52), (0.92, 1)]
            : [(0, 0), (0.10, 0.16), (0.38, 0.36), (0.67, 0.53), (0.71, 0.70), (0.80, 1)]
        return steps.map { .init(color: Color.black.opacity($0.0), location: $0.1) }
    }
    /// Once more behind the long lists of sliders, over `RoomMetrics.playerExtraShadeWidth`; both together are 0.88 at most.
    static let playerExtraSideStops: [Gradient.Stop] = [(0, 0), (0.34, 0.45), (0.40, 1)].map { .init(color: Color.black.opacity($0.0), location: $0.1) }
    /// The whole picture while something is said in the middle of it (loading, an error, the end).
    static func playerDim(increasedContrast more: Bool) -> Color { Color.black.opacity(more ? 0.78 : 0.62) }
    /// The part of the line that has not played yet, and what is loaded of it, drawn over that. On a white picture the first still has about
    /// 2 to 1 to the picture, and the second about 1.7 to 1 to the first.
    static let playerTrack = white(0.36)
    static let playerLoaded = white(0.54)
    static let playerMeta = 0.90
    static let playerTime = 0.94
    static let playerSignRest = 0.92
    /// The other words while one of them has its list open.
    static func playerWord(open: Bool, isCurrent: Bool, hovering: Bool, increasedContrast more: Bool) -> Double {
        !open || isCurrent || hovering ? 1 : (more ? 0.86 : 0.62)
    }
    /// The words at the head of a list, higher up where the picture is less dark.
    static let playerListWord = 0.78
    /// The mini window while the pointer is over it: dark in the middle for the three signs, and at both edges.
    static let miniCentre: [Color] = [Color.black.opacity(0.62), Color.black.opacity(0.30)]
    static let miniEdges: [Gradient.Stop] = [(0.62, 0), (0.28, 0.34), (0.28, 0.70), (0.66, 1)].map { .init(color: Color.black.opacity($0.0), location: $0.1) }
    static let miniTrack = white(0.34)

    /// Over a film that plays: its ink, then black, over its still; more black where there is no still; one dark sheet under Reduce
    /// Transparency.
    static let filmInk = 0.62
    static let filmDim = 0.22
    static let filmDimContrast = 0.50
    static let filmWithoutStill = 0.80
    static let filmSolid = 0.92

    /// The left of the window going dark behind the drawer: the player's right side, mirrored.
    static func sideShadeStops(increasedContrast more: Bool) -> [Gradient.Stop] {
        let steps: [(Double, Double)] = [(more ? 0.92 : 0.80, 0), (more ? 0.92 : 0.64, 0.44), (more ? 0.60 : 0.36, 0.64), (0.10, 0.84), (0, 1)]
        return steps.map { .init(color: Color.black.opacity($0.0), location: $0.1) }
    }
}

/// How strongly glass takes the film's colour.
enum RoomGlassTint {
    static let control = 0.42
    static let secondaryAction = 0.45
    static let toast = 0.55
    /// The material before macOS 26 lets more of the picture through than glass does.
    static let material = 0.55
    /// The play button over the film: black, so that the film's own colours stay what they are.
    static let overVideo = 0.25
}

/// The sizes that do not depend on the window. What does is in `RoomLayout`.
enum RoomMetrics {
    // MARK: Page

    static let topBarTop: CGFloat = 16
    static let topBarHeight: CGFloat = 44
    /// Where the first line of a page without a hero stands.
    static let pageTop: CGFloat = 96
    /// Scrolled content fades out between these two lines, so that the top row needs no ground.
    static let scrollFadeEnd: CGFloat = 60
    static let scrollFadeStart: CGFloat = 76
    /// The buttons beside a page's heading end above this line, and the shade a bright film gets under them (`RoomGround.head`) is gone at the next.
    static let headEnd: CGFloat = pageTop + topBarHeight
    static let headFade: CGFloat = 240
    /// The shelf of the first screen, from its title down to the window's lower edge.
    static let shelfBand: CGFloat = 262
    /// The same in a wide window, whose posters are taller.
    static let shelfBandWide: CGFloat = 300
    /// Between the hero's buttons and the shelf's title.
    static let heroShelfGap: CGFloat = 56
    /// In a low window the shelf stops here and the page scrolls.
    static let shelfTopMinimum: CGFloat = 360
    /// The same on a page that has a line of words above the film's title.
    static let shelfTopMinimumBelowWords: CGFloat = 392
    /// A title's page has a few lines of plot more than the home page: its buttons, and what follows them, stand this much lower.
    static let titlePageDrop: CGFloat = 36
    /// Scrolled this far, the ground goes out of focus: from here on it is read against, not looked at.
    static let softScroll: CGFloat = 80

    static let topBarGap: CGFloat = 10
    /// The side margin of a page whose window layout is not known.
    static let margin: CGFloat = 32

    // MARK: Shapes

    static let stillRadius: CGFloat = 8
    static let posterRadius: CGFloat = 7
    static let beamRadius: CGFloat = 9
    static let fieldRadius: CGFloat = 8

    // MARK: Controls

    static let topButton: CGFloat = 44
    static let heroButton: CGFloat = 42
    static let playerBackButton: CGFloat = 32
    static let playerPlayButton: CGFloat = 52
    static let searchWidth: CGFloat = 560
    static let searchWidthCinema: CGFloat = 400
    static let toastHeight: CGFloat = 40
    static let toastBottom: CGFloat = 30
    /// The glyph of a round button, as a share of the button.
    static let glyphShare: CGFloat = 0.36
    /// From this size on a round button is glass; smaller ones stand inside rows and stay bare.
    static let glassButtonFrom: CGFloat = 32
    static let heroPaddingPrimary: CGFloat = 22
    static let heroPadding: CGFloat = 20
    static let heroGlyph: CGFloat = 13
    static let searchGlyph: CGFloat = 16
    static let searchPadding: CGFloat = 18
    static let drawerMark: CGFloat = 26
    static let toastSeconds: TimeInterval = 1.8
    static let pressScale: CGFloat = 0.985
    static let fieldRing: CGFloat = 1.5
    /// The room at the right end of a line of words that scrolls.
    static let wordsFade: CGFloat = 28

    // MARK: Rows

    static let sidebarRow: CGFloat = 34
    static let sidebarInset: CGFloat = 18
    static let sidebarTrailing: CGFloat = 10
    static let lineHeight: CGFloat = 44
    static let folderHeight: CGFloat = 46
    static let categoryHeight: CGFloat = 40
    static let settingRowHeight: CGFloat = 64
    /// A row's band of light begins this far left of its text.
    static let beamLead: CGFloat = 16
    static let lineWidth: CGFloat = 640
    static let lineTitleWidth: CGFloat = 190
    static let lineColumnWidth: CGFloat = 150
    static let lineGlyphWidth: CGFloat = 28
    /// The colour of a live platform before its room.
    static let lineDot: CGFloat = 8
    /// A button inside a row: bare, with a round ground under the pointer.
    static let rowButton: CGFloat = 26
    static let linePlayGlyph: CGFloat = 11
    /// The drawer slides in from this far left, and its shade reaches this many times its width.
    static let drawerSlide: CGFloat = 18
    static let drawerShadeSpread: CGFloat = 2.9
    /// The line at the left of a notice.
    static let noticeRule: CGFloat = 2

    // MARK: Over the film

    /// The side margin of the controls, and where the four things at the lower edge stand, measured from it.
    static let playerMargin: CGFloat = 32
    static let playerLineTop: CGFloat = 116
    static let playerLineHeight: CGFloat = 26
    static let playerRowBottom: CGFloat = 28
    static let playerRowHeight: CGFloat = 52
    static let playerRowGap: CGFloat = 4
    /// The glyph buttons have air around them: the row reaches out so that the glyphs stand on the margins.
    static let playerRowLead: CGFloat = 21
    static let playerRowTrail: CGFloat = 23
    /// Between the back button and the film's name, and between the name and its facts.
    static let playerTitleLead: CGFloat = 14
    static let playerTitleGap: CGFloat = 12
    /// Of the line beside the back button the facts have this much at most before the name is shortened.
    static let playerFactsShare: CGFloat = 0.45
    static let playerTitleFlatScale: CGFloat = 1.15
    /// What the line needs for a name at its own size; larger text needs as much more.
    static let playerTitleRoom: CGFloat = 150
    /// A shortened name in the line under the title is not shorter than this.
    static let playerNameLeast: CGFloat = 48
    static let playerBottomShade: CGFloat = 200
    static let playerTopShade: CGFloat = 180
    static let playerBack = CGPoint(x: 90, y: 10)
    static let playerBackFullscreen = CGPoint(x: 32, y: 16)
    static let playerSign: CGFloat = 40
    static let playerSeekGlyph: CGFloat = 18
    static let playerPlayGlyph: CGFloat = 20
    static let playerPipGlyph: CGFloat = 17
    static let playerScreenGlyph: CGFloat = 15
    static let playerNextGlyph: CGFloat = 15
    /// The sign of the previous item is a little narrower than a seek sign: with it at the head of the row its edge still stands on the margin.
    static let playerPreviousLead: CGFloat = -2
    static let playerVolumeGlyph: CGFloat = 16
    /// The bar beside the speaker: as long as the row has room for, within these two, with this much of nothing at either end (for the knob).
    static let playerVolumeBar: CGFloat = 104
    static let playerVolumeLeast: CGFloat = 56
    static let playerVolumeEnd: CGFloat = 8
    static let playerSignHover: CGFloat = 1.08
    static let playerTimeLead: CGFloat = 12
    static let playerTimeLeadNarrow: CGFloat = 6
    /// The sign after the live badge that goes back to the newest picture.
    static let playerLiveReturn: CGFloat = 18
    /// The live badge without its words, as something to press.
    static let playerLiveShort: CGFloat = 28
    static let playerWordHeight: CGFloat = 40
    static let playerWordPadding: CGFloat = 11
    /// Below this window width a title and an open list have no room beside each other.
    static let playerNarrow: CGFloat = 760
    /// Below this width the translate sheet reckons with the smallest row while nothing is measured yet.
    static let playerTight: CGFloat = 528
    /// Below this window height the row stands closer to the lower edge.
    static let playerFlat: CGFloat = 170
    static let playerRowBottomFlat: CGFloat = 8
    /// Below this window height an open list has the place of the controls.
    static let playerListLow: CGFloat = 460
    /// What an open list must leave for a message in the middle, and for the play button of a paused film.
    static let playerMessageRoom: CGFloat = 300
    static let playerPlayRoom: CGFloat = 140
    /// The open list: its lower edge, the room above it, and how it fades out where it goes on.
    static let playerListBottom: CGFloat = 146
    static let playerListTop: CGFloat = 84
    static let playerListTopNarrow: CGFloat = 56
    static let playerListFadeTop: CGFloat = 18
    static let playerListFadeBottom: CGFloat = 44
    static let playerListEnd: CGFloat = 36
    static let playerListLabel: CGFloat = 58
    static let playerListRow: CGFloat = 44
    static let playerListHead: CGFloat = 36
    static let playerListValue: CGFloat = 46
    static let playerListSlider: CGFloat = 96
    static let playerShadeWidth: CGFloat = 800
    static let playerExtraShadeWidth: CGFloat = 560
    /// What is said in the middle of the picture.
    static let playerMessageWidth: CGFloat = 520

    static let miniCorner: CGFloat = 44
    static let miniCornerInset: CGFloat = 4
    static let miniCornerGlyph: CGFloat = 13
    static let miniSignGap: CGFloat = 18
    static let miniSeekGlyph: CGFloat = 19
    static let miniPlayGlyph: CGFloat = 28
    static let miniLineInset: CGFloat = 16
    static let miniLineHit: CGFloat = 24
    static let miniLineBottom: CGFloat = 4

    // MARK: Hero

    static let textColumn: CGFloat = 640
    static let progressWidth: CGFloat = 220
    static let progressHeight: CGFloat = 3
    static let dialogWidth: CGFloat = 520
    /// An empty state stands where a hero does only in a container that leaves it this much height above that line.
    static let emptyStateMinimum: CGFloat = 180
    static let overviewWidth: CGFloat = 430
    static let overviewLineSpacing: CGFloat = 5
    static let titleShadowRadius: CGFloat = 14
    static let heroMetaTop: CGFloat = 8
    static let heroOverviewTop: CGFloat = 12
    static let heroProgressTop: CGFloat = 16
    static let heroActionsTop: CGFloat = 18
    static let heroActionGap: CGFloat = 10

    // MARK: Search and other list screens

    /// The list begins here, under the search field; its first row, and the picture beside it, here.
    static let finderTop: CGFloat = 72
    static let finderFirstRow: CGFloat = 106
    static let finderHead: CGFloat = 34
    static let finderGroupGap: CGFloat = 18
    static let finderDetailWidth: CGFloat = 160
    static let finderTitleWidthNarrow: CGFloat = 170
    static let finderFoot: CGFloat = 44
    /// A list fades out at the field and at the window's lower edge.
    static let finderFadeTop: CGFloat = 10
    static let finderFadeBottom: CGFloat = 50
    static let dialogListFade: CGFloat = 28
    /// What stays of a dialog's words above its buttons in the lowest window; below that the whole dialog scrolls.
    static let dialogLeastWords: CGFloat = 72
    /// From the field to the list under it: the first line, or its heading, is at `finderTop`.
    static let finderListGap: CGFloat = finderTop - scrollFadeEnd - finderFadeTop
    static let asideWidth: CGFloat = 220
    static let asideWidthWide: CGFloat = 300
    static let asideMinimum: CGFloat = 150
    static let asideRadius: CGFloat = 10
    /// What comes up out of the ground starts this far below its place.
    static let rise: CGFloat = 10
    /// The still behind something over a film.
    static let filmBlur: CGFloat = 56

    // MARK: Pictures

    static let currentScale: CGFloat = 1.045
    static let hoverScale: CGFloat = 1.02
    static let posterHoverScale: CGFloat = 1.03
    /// A still that is not the current one steps back a little.
    static let otherStillBrightness: Double = -0.08
    static let shelfHeadGap: CGFloat = 14
    static let stillCaptionGap: CGFloat = 11
    static let stillCaptionSize: CGFloat = 12
    static let stillWidth: CGFloat = 236
    static let stillBarInset: CGFloat = 12
    static let stillPlayGlyph: CGFloat = 26
    static let pictureGap: CGFloat = 18
    /// How narrow a poster of a wall may become, as a share of its width, to make room for one more.
    static let wallPosterGive: CGFloat = 0.92
    /// A source of the drives as a tile: at least and at most this wide.
    static let sourceTileWidth: CGFloat = 320
    static let sourceTileMaximum: CGFloat = 480
    /// Two wide tiles side by side are not narrower than this (times the text size); below it one takes the row.
    static let wideTilePairMinimum: CGFloat = 200
    /// Under Reduce Motion a picture under the pointer brightens instead of growing.
    static let hoverBrightness: Double = 0.06
    /// Above and below a shelf: a lifted picture and its shadow.
    static let shelfBleed: CGFloat = 32
    /// Pictures are whole again this far left of the text's edge.
    static let shelfFadeGap: CGFloat = 12
}

extension FlayerShadow {
    static let roomStill = FlayerShadow(opacity: 0.26, radius: 9, y: 4)
    static let roomStillCurrent = FlayerShadow(opacity: 0.50, radius: 18, y: 9)
    static let roomPoster = FlayerShadow(opacity: 0.32, radius: 9, y: 4)
    static let roomPosterHover = FlayerShadow(opacity: 0.50, radius: 16, y: 9)
}

/// The arithmetic of every page of the room, as plain functions. A page asks for the frame and lays itself out from it.
enum RoomLayout {
    enum Width: Equatable, Sendable { case tight, narrow, regular, wide }

    struct Frame: Equatable, Sendable {
        var size: CGSize
        var width: Width
        var sidebarVisible: Bool
        /// Where the content column begins (the sidebar's width; 0 while there is no sidebar).
        var contentX: CGFloat
        /// The left edge of text, from the window's edge.
        var lead: CGFloat
        /// The right margin.
        var margin: CGFloat
        var titleSize: CGFloat
        var largeTitleSize: CGFloat
        var stillWidth: CGFloat
        var posterWidth: CGFloat
        var pictureGap: CGFloat
        var overviewWidth: CGFloat
        var settingsWidth: CGFloat

        var contentWidth: CGFloat { max(size.width - contentX, 1) }
        /// The width between the text's left edge and the right margin.
        var innerWidth: CGFloat { max(size.width - lead - margin, 1) }
        /// The text's left edge inside the content column.
        var leadInContent: CGFloat { lead - contentX }
        /// The top of the first shelf's title: the shelf stands on the window's lower edge.
        var shelfTop: CGFloat { shelfTop(belowWords: false) }
        /// `belowWords`: the page has a line of words above the film's title.
        func shelfTop(belowWords: Bool) -> CGFloat {
            max(size.height - shelfBand, belowWords ? RoomMetrics.shelfTopMinimumBelowWords : RoomMetrics.shelfTopMinimum)
        }
        var shelfBand: CGFloat { width == .wide ? RoomMetrics.shelfBandWide : RoomMetrics.shelfBand }
        /// The lower edge of the hero's buttons.
        var heroBottom: CGFloat { shelfTop - RoomMetrics.heroShelfGap }
        /// The width of what stands beside the text column of a list screen; nil when the window has no room for it.
        var asideWidth: CGFloat? {
            let free = size.width - margin - (lead + RoomMetrics.textColumn) - RoomMetrics.beamLead
            let width = min(self.width == .wide ? RoomMetrics.asideWidthWide : RoomMetrics.asideWidth, free)
            return width > RoomMetrics.asideMinimum ? width : nil
        }
        /// Where the search field of the top row stands (`HomeTopRow`): what is typed into is drawn in the same place.
        var searchField: (x: CGFloat, width: CGFloat) {
            let button = RoomMetrics.topButton + RoomMetrics.topBarGap
            // Without a sidebar the mark stands before it, and the commands and the settings behind it; else only the commands.
            let x = sidebarVisible ? lead : FlayerMetrics.trafficLightClearance + button
            let trailing = margin + button * (sidebarVisible ? 1 : 2) + RoomMetrics.topBarGap
            return (x, max(min(RoomMetrics.searchWidth, size.width - x - trailing), FlayerMetrics.homeCompactSearchMin))
        }
        /// As many posters as fit in a row of a wall, never fewer than two.
        var posterColumns: Int { max(Int(((innerWidth + pictureGap) / (posterWidth + pictureGap)).rounded(.down)), 2) }
        /// The columns and the poster width of a wall: one more column where the posters then lose only a few points, so that a wall does
        /// not end most of a poster short of the margin.
        var wall: (columns: Int, posterWidth: CGFloat) {
            let columns = max(Int(((innerWidth + pictureGap) / (posterWidth * RoomMetrics.wallPosterGive + pictureGap)).rounded(.down)), 2)
            let share = (innerWidth - pictureGap * CGFloat(columns - 1)) / CGFloat(columns)
            return (columns, min(posterWidth, max(share.rounded(.down), 1)))
        }
        /// The wall of wide pictures (recents, the live rooms): at least `stillWidth`, a little less where that makes room for one more. The tiles share
        /// the whole row, so the wall ends on the margin. Larger text wants wider tiles, not cut words.
        func stillWall(textScale: CGFloat = 1) -> (columns: Int, width: CGFloat) {
            wideWall(minimum: stillWidth * RoomMetrics.wallPosterGive, textScale: textScale)
        }
        /// The wall of the drives' sources: fewer and larger.
        func sourceWall(textScale: CGFloat = 1) -> (columns: Int, width: CGFloat) {
            let wall = wideWall(minimum: RoomMetrics.sourceTileWidth, textScale: textScale)
            return (wall.columns, min(wall.width, RoomMetrics.sourceTileMaximum))
        }
        private func wideWall(minimum: CGFloat, textScale: CGFloat) -> (columns: Int, width: CGFloat) {
            let scale = max(textScale, 1)
            func share(_ columns: Int) -> CGFloat { max(((innerWidth - pictureGap * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down), 1) }
            let columns = max(Int(((innerWidth + pictureGap) / (minimum * scale + pictureGap)).rounded(.down)), 2)
            return columns == 2 && share(2) < RoomMetrics.wideTilePairMinimum * scale ? (1, share(1)) : (columns, share(columns))
        }
    }

    /// The smallest window and anything narrower gets the tight measures.
    static let tightUpTo: CGFloat = 640
    static let wideFrom: CGFloat = 1500

    static func frame(windowSize: CGSize, sidebarWidth: CGFloat = FlayerMetrics.homeSidebarWidth, sidebarHidden: Bool = false) -> Frame {
        let sidebar = !sidebarHidden && windowSize.width - FlayerMetrics.homeSidebarWidth >= FlayerMetrics.homeContentBreakpoint
        let x = sidebar ? max(sidebarWidth, FlayerMetrics.homeSidebarWidth) : 0
        let width: Width = windowSize.width >= wideFrom ? .wide : sidebar ? .regular : windowSize.width <= tightUpTo ? .tight : .narrow
        func pick(_ tight: CGFloat, _ narrow: CGFloat, _ regular: CGFloat, _ wide: CGFloat) -> CGFloat {
            switch width { case .tight: return tight; case .narrow: return narrow; case .regular: return regular; case .wide: return wide }
        }
        let margin = pick(24, 32, 32, 48)
        return Frame(size: windowSize, width: width, sidebarVisible: sidebar, contentX: x, lead: x + margin, margin: margin,
                     titleSize: pick(30, 36, 42, 52), largeTitleSize: pick(32, 38, 46, 56), stillWidth: pick(200, 200, 236, 280),
                     posterWidth: pick(116, 116, 136, 160), pictureGap: pick(14, 14, 18, 22), overviewWidth: pick(430, 430, 430, 520),
                     settingsWidth: pick(600, 600, 600, 680))
    }
}

private struct RoomInkKey: EnvironmentKey {
    static let defaultValue = RoomInk.empty(dark: true)
}

private struct RoomFrameKey: EnvironmentKey {
    static let defaultValue: RoomLayout.Frame? = nil
}

extension EnvironmentValues {
    /// The colour of the film the room shows: glass, switches and sliders take it.
    var roomInk: RoomInk {
        get { self[RoomInkKey.self] }
        set { self[RoomInkKey.self] = newValue }
    }

    /// The layout of the window, set once at the root of the main window.
    var roomFrame: RoomLayout.Frame? {
        get { self[RoomFrameKey.self] }
        set { self[RoomFrameKey.self] = newValue }
    }
}
