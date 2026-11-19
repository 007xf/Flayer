import SwiftUI

/// Sizes of the inspector and of the overlays that float above the player (command palette, quick search,
/// sheets). Named once so the overlay and inspector files carry layout through tokens and names.
extension FlayerMetrics {
    // MARK: Overlays

    static let paletteWidth: CGFloat = 640
    static let paletteMinWidth: CGFloat = 360
    static let paletteTopInset: CGFloat = 70
    static let paletteListMaxHeight: CGFloat = 392
    static let paletteSearchHeight: CGFloat = 52
    /// A palette row is 34 high on one line and 44 with a second line, like every list row.
    static let paletteRowHeight: CGFloat = rowHeightTwoLines
    static let paletteRowHeightSingleLine: CGFloat = rowHeight
    static let quickSearchMaxWidth: CGFloat = 860
    static let quickSearchHeight: CGFloat = 440
    static let quickSearchSearchHeight: CGFloat = 48
    static let quickSearchScopeWidth: CGFloat = 156
    static let quickSearchPreviewWidth: CGFloat = 224
    static let quickSearchLargeRow: CGFloat = 52
    static let sheetFieldHeight: CGFloat = fieldHeight
    static let sheetWidth: CGFloat = 520
    static let sheetTitleGlyph: CGFloat = 17
    static let sceneSheetWidth: CGFloat = 720
    static let overlayEdgeInset: CGFloat = 40
    static let subtitleListHeight: CGFloat = 300
    static let sceneGridHeight: CGFloat = 400
    /// With the header and the sheet's padding this keeps the scene browser at 220 or more.
    static let sceneGridMinHeight: CGFloat = 120
    /// A one-line `cardCaption` under a thumbnail (used only to decide whether the grid needs to scroll).
    static let sceneCaptionHeight: CGFloat = 16
    static let sceneThumbMinWidth: CGFloat = 150
    static let sceneThumbHeight: CGFloat = 86
    static let favoritesListMaxHeight: CGFloat = 380
    static let formLabelWidth: CGFloat = 72
    static let propertiesLabelWidth: CGFloat = 70
    static let cueTimeWidth: CGFloat = 58

    // MARK: Inspector

    static let inspectorHeaderButton: CGFloat = 26
    static let inspectorRowButton: CGFloat = 28
    static let inspectorInfoLabelWidth: CGFloat = 72
    static let inspectorGainSliderHeight: CGFloat = 110
    static let inspectorThumbRowLineHeight: CGFloat = 15
    static let inspectorSearchHeight: CGFloat = 30
    static let equalizerThumb: CGFloat = 11
    static let equalizerTrack: CGFloat = 4
}

extension FlayerPalette {
    /// Dim layer behind a floating overlay over video.
    static let overlayScrim = OnVideo.canvas.opacity(0.35)
}

/// The dim behind a floating overlay: black at 35 % over video; over the home surface (nothing playing) black at 20 % in light
/// and 40 % in dark, which goes with the opaque panel that floats on it.
struct FlayerOverlayDim: View {
    @Environment(\.flayerFamily) private var family

    var body: some View {
        // Runs under the title-bar strip too, so the top of the window is dimmed like the rest.
        Group {
            if family == .surface { FlayerPalette.panelDim } else { FlayerPalette.overlayScrim }
        }
        .ignoresSafeArea(.container, edges: .top)
    }
}

/// What fits in the quick-search panel at a given size: the results column always stays, the preview pane goes
/// first and the category column next, and the panel never exceeds the window less its margin.
struct QuickSearchLayout: Equatable {
    var showsScope: Bool
    var showsPreview: Bool
    /// Minimum width of the results column (smaller only when the window itself is).
    var mainMinWidth: CGFloat
    var height: CGFloat

    static let dividerWidth: CGFloat = 1
    static let mainPreferredMinWidth: CGFloat = 380
    static let minimumHeight: CGFloat = 220

    /// `availableWidth` / `availableHeight`: the space the panel may use, margins already taken off.
    /// The width of the category column in the language in use: as wide as the widest category (G6), between today's width and 200.
    static func scopeWidth(titles: [String], textScale: CGFloat = 1) -> CGFloat {
        FlayerSidebarSizing.width(titles: titles, minimum: FlayerMetrics.quickSearchScopeWidth, maximum: FlayerFit.SidebarMaximum.quickSearchCategories,
                                  outerPadding: FlayerSpace.sm, textScale: textScale)
    }

    /// `scopeWidth`: the width of the category column; today's 156 unless a longer category name asks for more.
    static func make(availableWidth: CGFloat, availableHeight: CGFloat, scopeWidth: CGFloat = FlayerMetrics.quickSearchScopeWidth,
                     wantsScope: Bool, wantsPreview: Bool) -> QuickSearchLayout {
        let main = mainPreferredMinWidth
        let scope = scopeWidth + dividerWidth
        let preview = FlayerMetrics.quickSearchPreviewWidth + dividerWidth
        var showsScope = wantsScope
        var showsPreview = wantsPreview
        if main + (showsScope ? scope : 0) + (showsPreview ? preview : 0) > availableWidth { showsPreview = false }
        if main + (showsScope ? scope : 0) > availableWidth { showsScope = false }
        return QuickSearchLayout(showsScope: showsScope, showsPreview: showsPreview, mainMinWidth: min(main, max(availableWidth, 0)),
                                 height: min(FlayerMetrics.quickSearchHeight, max(availableHeight, minimumHeight)))
    }
}
