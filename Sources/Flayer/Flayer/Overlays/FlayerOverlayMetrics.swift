import SwiftUI

/// Sizes of the inspector and of the overlays that float above the player (command palette, quick search,
/// sheets). Named once so the overlay and inspector files carry layout through tokens and names.
extension FlayerMetrics {
    // MARK: Overlays

    static let paletteWidth: CGFloat = 640
    /// The least width of a palette row's shortcut column; a longer binding in use widens it.
    static let paletteShortcutMinWidth: CGFloat = 56
    static let quickSearchLargeRow: CGFloat = 52
    /// The symbol that stands for a result without a picture.
    static let quickSearchPreviewGlyph: CGFloat = 40
    static let sheetFieldHeight: CGFloat = fieldHeight
    /// The column of a dialog (520) and the padding round it.
    static let sheetWidth: CGFloat = 560
    static let sheetTitleGlyph: CGFloat = 17
    static let sceneThumbMinWidth: CGFloat = 150
    static let sceneThumbHeight: CGFloat = 86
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
/// and 40 % in dark, which goes with the opaque panel that floats on it. In the room there is no panel on it: the ground is out of
/// focus by then and this makes it darker still.
struct FlayerOverlayDim: View {
    @Environment(\.flayerFamily) private var family
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    var body: some View {
        // Runs under the title-bar strip too, so the top of the window is dimmed like the rest.
        Group {
            switch family {
            case .surface: FlayerPalette.panelDim
            case .onVideo: FlayerPalette.overlayScrim
            case .room: RoomPalette.overlayDim(increasedContrast: increaseContrast)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }
}
