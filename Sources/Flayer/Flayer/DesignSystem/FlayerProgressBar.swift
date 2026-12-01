import SwiftUI

/// A determinate progress bar of the dialogs and panels of the AI subtitles: a 5 pt track in the track colour and the accent filled
/// up to `fraction`. Drawn by the app, not by the system's progress indicator, which turns grey in a window that is not key (and in
/// an offscreen picture) and then reads as disabled.
struct FlayerProgressBar: View {
    let fraction: Double

    var body: some View {
        let shown = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(FlayerPalette.trackBackground)
                Capsule().fill(FlayerPalette.accent).frame(width: proxy.size.width * shown)
            }
        }
        .frame(height: Self.height)
        .accessibilityElement()
        .accessibilityValue(FlayerL10n.percent(shown))
    }

    static let height: CGFloat = 5
}
