import SwiftUI

/// Sizes that belong to the main window's own surfaces (home screen, transport, top bar, toasts). They are named
/// once here so that the chrome files carry layout through tokens and names rather than loose numbers.
extension FlayerMetrics {
    // MARK: Home

    /// The sidebar of the home screen.
    static let homeSidebarWidth: CGFloat = 208
    /// The sidebar hides when the content beside it would be narrower than this.
    static let homeContentBreakpoint: CGFloat = 760
    /// From this content width the hero carries the 接着看 strip; under `homeHeroStackBreakpoint` it stacks.
    static let homeContinueStripBreakpoint: CGFloat = 860
    static let homeHeroStackBreakpoint: CGFloat = 560
    /// The content counts as scrolled once it has moved more than this far (points).
    static let homeScrolledThreshold: CGFloat = 1
    /// The surface colour painted over the top row's material once the content has scrolled, so that nothing shows through the search field.
    static let homeTopRowScrimOpacity: Double = 0.85
    /// Top row in line with the window buttons, and the search field in it.
    static let homeTopRowHeight: CGFloat = 52
    static let homeSearchWidth: CGFloat = 420
    static let homeSearchHeight: CGFloat = 30
    static let homeSearchRadius: CGFloat = 9
    /// Side margins and the distance between blocks.
    static let homeMargin: CGFloat = 32
    static let homeBlockGap: CGFloat = 22
    static let homeBottomInset: CGFloat = 40
    /// The colour wash behind the top of the content.
    static let homeWashHeight: CGFloat = 360
    static let homeWashOpacity: Double = 0.16
    static let homeWashFirstLaunchOpacity: Double = 0.08
    /// Distance of the sidebar's brand row from the window buttons above it.
    static let homeSidebarTopInset: CGFloat = 28
    static let homeSidebarPadding: CGFloat = 10
    static let homeSidebarRowGap: CGFloat = 2
    static let homeSidebarGroupTop: CGFloat = 18
    static let homeSidebarGroupBottom: CGFloat = 6
    /// Hero banner.
    static let homeHeroHeight: CGFloat = 236
    static let homeHeroPadding: CGFloat = 30
    static let homeHeroGap: CGFloat = 26
    static let homeHeroPoster: CGFloat = 124
    static let homeHeroPosterStacked: CGFloat = 96
    static let homeHeroBarWidth: CGFloat = 260
    static let homeHeroBarHeight: CGFloat = 3
    static let homeHeroNextPoster: CGFloat = 78
    static let homeHeroNextGap: CGFloat = 12
    /// How many posters the 接着看 strip shows: three from a content width of 860, four from 1000, five from 1140.
    static let homeHeroNextCount = 3
    static let homeStripFourBreakpoint: CGFloat = 1000
    static let homeStripFiveBreakpoint: CGFloat = 1140
    /// What the hero's ground is made of, back to front: black, the poster blurred (saturation and exposure graded, see `HomeBackdrop`),
    /// on a wide hero without the 接着看 strip the poster itself in the right part, and the scrim (`FlayerPalette.OnImage`).
    static let homeBackdropSaturation: Double = 1.4
    /// The mean luminance (sRGB 0...1) the blurred poster is brought to, and the clamp of the gain that does it.
    static let homeBackdropTargetLuminance: Double = 0.38
    static let homeBackdropGainRange: ClosedRange<Double> = 0.5...2.2
    /// The sharp artwork on the right: its share of the hero's width, its opacity, where its fade from clear to opaque ends (as a
    /// share of its own width), and the hero width from which it is drawn.
    static let homeHeroArtShare: Double = 0.46
    static let homeHeroArtOpacity: Double = 0.70
    static let homeHeroArtFadeEnd: Double = 0.60
    static let homeHeroArtMinWidth: CGFloat = 860
    /// A stacked (narrow) hero has no sharp artwork: its ground is the blurred poster, blurred further and dimmed, so that no bright
    /// disc of the poster shows as a smudge behind the text.
    static let homeHeroStackedBlur: CGFloat = 96
    static let homeHeroStackedDim: Double = 0.55
    /// The blurred backdrops are drawn from a picture this wide (pixels) and blurred there (Gaussian, in pixels of that picture); the
    /// view stretches it with high-quality interpolation, so no step of the small copy shows at 2x.
    static let homeBackdropPixels = 96
    static let homeBackdropBlur: Double = 4
    /// Poster wall.
    static let homeTileMin: CGFloat = 132
    static let homeTileMax: CGFloat = 168
    static let homeTileGap: CGFloat = 20
    static let homeMinimumColumns = 2
    /// The few-titles layout: the wall column and the cards beside it, and the width the cards need.
    static let homeFewGap: CGFloat = 28
    static let homeFewCardsMin: CGFloat = 300
    static let homeCardGap: CGFloat = 10
    static let homeCardRowGap: CGFloat = 16
    /// First-launch screen.
    static let homeFirstLaunchCardsWidth: CGFloat = 760
    static let homeFirstLaunchMarkGap: CGFloat = 14
    static let homeFirstLaunchTitleTop: CGFloat = 6
    static let homeFirstLaunchCardsTop: CGFloat = 18
    static let homeFirstLaunchHintTop: CGFloat = 8
    static let homeFirstLaunchLift: CGFloat = 60
    /// The drag-over state: the outline's inset and radius.
    static let homeDropInset: CGFloat = 12
    static let homeDropRadius: CGFloat = 16
    static let homeDropFill: Double = 0.06
    /// The window-colour veil under the drop fill, so that the content beneath is quiet while something is dragged over.
    static let homeDropVeil: Double = 0.72
    /// The label's pill over the drop highlight.
    static let homeDropLabelOpacity: Double = 1
    /// Narrow top row: the mark, the icon buttons and the least width of the search field.
    static let homeCompactMark: CGFloat = 28
    static let homeCompactButton: CGFloat = 28
    static let homeCompactSearchMin: CGFloat = 96

    // MARK: Match dialog

    static let matchDialogWidth: CGFloat = 560
    static let matchListHeight: CGFloat = 312
    static let matchRowHeight: CGFloat = 72
    static let matchRowPoster: CGFloat = 36
    static let matchKindPickerWidth: CGFloat = 168

    /// The live rooms list.
    static let homeLiveRowPadding: CGFloat = 10
    static let homeLiveDot: CGFloat = 10
    static let launchMark: CGFloat = 132
    /// Dash pattern of the drop outline.
    static let dropDash: [CGFloat] = [8, 6]

    // MARK: Transport

    /// Available width below which the transport falls back to its two-row layout.
    static let transportSingleRowBreakpoint: CGFloat = 528
    /// Available width from which the single row also carries the previous / next and seek buttons, the audio menu
    /// and AirPlay; below it those move into the overflow menu.
    static let transportFullBreakpoint: CGFloat = 820
    static let transportRowHeight: CGFloat = 44
    static let transportPlayButton: CGFloat = 40
    static let transportTimeWidth: CGFloat = 38
    static let transportDurationWidth: CGFloat = 40
    static let transportScrubberHeight: CGFloat = 22
    static let volumeSliderWidth: CGFloat = 90
    static let volumeSliderCompactWidth: CGFloat = 60
    static let speedMenuMinWidth: CGFloat = 36
    static let scrubPreviewWidth: CGFloat = 180
    static let scrubSkipPreviewMaxWidth: CGFloat = 260
    static let scrubPreviewImageWidth: CGFloat = 172
    static let scrubPreviewImageHeight: CGFloat = 97
    static let scrubPreviewShortHeight: CGFloat = 30
    static let scrubPreviewTallHeight: CGFloat = 128
    static let scrubThumbDiameter: CGFloat = 14
    static let scrubMarkerWidth: CGFloat = 2
    static let scrubBookmarkDiameter: CGFloat = 5

    // MARK: Top bar, toasts and cards

    /// Space to the left of the title pill that keeps it clear of the traffic lights.
    static let trafficLightClearance: CGFloat = 78
    static let miniTrafficLightClearance: CGFloat = 68
    static let topBarTopInset: CGFloat = 10
    static let topBarPillHeight: CGFloat = 38
    static let topScrimHeight: CGFloat = 96
    static let bottomScrimHeight: CGFloat = 140
    /// Where toasts sit below the top edge, clear of the top bar.
    static let osdTopInset: CGFloat = 60
    static let hudTopInsetWithChrome: CGFloat = 66
    static let hudTopInsetWithoutChrome: CGFloat = 14
    static let hudWidth: CGFloat = 340
    static let osdLevelWidth: CGFloat = 90
    static let osdLevelHeight: CGFloat = 4
    static let osdMinHeight: CGFloat = 36
    /// An actionable notice narrower than this is not shown (⌘Z still undoes).
    static let actionNoticeMinWidth: CGFloat = 220
    /// The band under the timeline that marks what the series skips by itself, and its gap to the track.
    static let scrubSkipBandHeight: CGFloat = 2
    static let scrubSkipBandGap: CGFloat = FlayerSpace.xxs
    static let pausedPlayButton: CGFloat = 76
    static let errorCardMaxWidth: CGFloat = 460
    static let translationRingDiameter: CGFloat = 14
    static let translationRingLine: CGFloat = 2.5
    static let miniControlRowHeight: CGFloat = 40
    static let miniButton: CGFloat = 28
    static let miniPlayButton: CGFloat = 34
    static let miniCornerButton: CGFloat = 26
    static let audioArtworkMax: CGFloat = 240
    static let audioPlaceholder: CGFloat = 180
    static let airPlayBackdropGutter: CGFloat = 40
}

// MARK: - Title detail page

extension FlayerMetrics {
    static let detailCardMinHeight: CGFloat = 340
    static let detailCardGap: CGFloat = 28
    static let detailPoster: CGFloat = 180
    static let detailPosterCompact: CGFloat = 112
    static let detailCardPaddingCompact: CGFloat = 20
    /// The card switches to its compact form under this inner width.
    static let detailCompactBreakpoint: CGFloat = 700
    static let detailTextMaxWidth: CGFloat = 640
    static let detailOverviewMaxWidth: CGFloat = 620
    static let detailOverviewLines = 3
    static let detailOverviewLineSpacing: CGFloat = 7
    static let detailSectionGap: CGFloat = 28
    static let detailContentMaxWidth: CGFloat = 1100
    static let detailCastItemWidth: CGFloat = 88
    static let detailCastAvatar: CGFloat = 72
    static let detailCastGap: CGFloat = 16
    static let detailCastFade: CGFloat = 60
    static let detailStill = CGSize(width: 160, height: 90)
    static let detailStillCompact = CGSize(width: 112, height: 63)
    static let detailFilmPoster = CGSize(width: 60, height: 90)
    static let detailFilmPosterCompact = CGSize(width: 42, height: 63)
    static let detailFilmPosterBadge: CGFloat = 16
    static let detailFilmPosterBadgeGlyph: CGFloat = 8
    static let detailFilmPosterBadgeInset: CGFloat = 4
    static let detailEpisodeRowPadding: CGFloat = 12
    static let detailEpisodeRowGap: CGFloat = 2
    static let detailEpisodeStatusWidth: CGFloat = 132
    static let detailEpisodeRowMinHeight: CGFloat = 114
    /// The detail scrim over the card: black at `detailScrimEdgeOpacity` at the left edge, `detailScrimTextOpacity` up to the end of the
    /// text column, 30 % `detailArtFadeLength` further right, 45 % at the right edge.
    static let detailScrimTextOpacity: Double = 0.66
    static let detailScrimEdgeOpacity: Double = 0.78
    static let detailScrimFarOpacity: Double = 0.30
    static let detailScrimTrailingOpacity: Double = 0.45
    static let detailArtFadeLength: CGFloat = 120
    /// The sharp backdrop is clear up to this share of the card's width, then fades in over `detailArtFadeLength` (the approved sketch
    /// shows the picture across the right 45 % of the card, partly under the text, where the scrim carries the contrast).
    static let detailArtClearFraction: Double = 0.55
    /// The play button that shows on a wall poster under the pointer.
    static let detailHoverPlayGlyph: CGFloat = 12
    /// The freshness chip under the overview.
    static let detailChipHeight: CGFloat = 22
    static let detailChipFill: Double = 0.35
    /// The placeholder cast avatar's initial.
    static let detailCastInitial: CGFloat = 24
    /// A skeleton bar (the overview while TMDB data loads): height, radius, and the share of the width of each of the two bars.
    static let detailSkeletonBar: CGFloat = 12
    static let detailSkeletonRadius: CGFloat = 4
    static let detailSkeletonShares: [CGFloat] = [0.92, 0.64]
    /// The two overview skeleton bars together (matches a two-line overview height so the card stays steady when loading ends).
    static let detailSkeletonBlockHeight: CGFloat = 42
    /// The two name bars under a skeleton cast avatar.
    static let detailCastSkeletonWide: CGFloat = 56
    static let detailCastSkeletonNarrow: CGFloat = 40
    /// The season picker's widest form.
    static let detailSeasonPickerMaxWidth: CGFloat = 460
    /// The progress bar under the overview in the compact card.
    static let detailCompactBarWidth: CGFloat = 160
    /// Between the lines of an episode row's text, and between the rows of the details panel.
    static let detailEpisodeTextGap: CGFloat = 3
    static let detailInfoRowGap: CGFloat = 14
    /// The decoded width, in pixels, of the page's images: the backdrop, a cast portrait, an episode still or frame.
    static let detailBackdropPixelWidth = 780
    static let detailProfilePixelWidth = 144
    static let detailStillPixelWidth = 320
    /// The marker beside the 接着看 eyebrow.
    static let detailNextUpMarker: CGFloat = 6
}

/// Symbol sizes (points at the standard text size) used by the chrome files.
enum FlayerGlyph {
    static let xs: CGFloat = 11
    static let sm: CGFloat = 12
    static let md: CGFloat = 14
    static let lg: CGFloat = 18
    static let xl: CGFloat = 22
    static let hero: CGFloat = 30
    static let display: CGFloat = 44
    static let mega: CGFloat = 64
}

extension FlayerMetrics {
    /// Outline of cards, pills and the empty-state drop target.
    static let outlineWidth: CGFloat = 1
    /// Keyboard focus ring: stroke width, and how far it sits outside the control.
    /// Progress line under the live browser's toolbar.
    static let loadingLineHeight: CGFloat = 2
    static let focusRingWidth: CGFloat = 2
    static let focusRingOutset: CGFloat = 3
    /// Outline of the "drop here" highlight over the window.
    static let dropHighlightWidth: CGFloat = 2
    /// How much of the blurred cover art shows behind audio-only media.
    static let audioBackdropArtOpacity = 0.55
}

/// Tints of the main window's own surfaces, named once so that no chrome file carries a loose opacity.
extension FlayerPalette {
    static let dropHighlight = accent.opacity(0.08)
    static let audioBackdropGlow = accent.opacity(0.22)
    static let airPlayBackdropGlow = accent.opacity(0.18)
    /// The AirPlay route picker while a route is active.
    static let activeRouteNS = NSColor(accent).withAlphaComponent(0.8)
    /// Chapter ticks on the timeline.
    static let chapterMarker = OnVideo.canvas.opacity(0.55)
    /// The A-B loop range on the timeline.
    static let loopRange = info.opacity(0.45)
    /// What the series skips by itself, as a thin band under the timeline.
    static func skipRange(increasedContrast: Bool) -> Color { OnVideo.text.opacity(increasedContrast ? 0.72 : 0.45) }
    /// The live "timeline": a full bar in the live colour.
    static let liveTrack = live.opacity(0.7)
}
