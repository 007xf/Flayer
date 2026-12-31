import SwiftUI

/// Glass that takes the film's colour. It belongs to things that float on the picture (a button, the search field, a toast) and lies
/// in their own shape, with nothing dark under it. Pages never put it behind text or lists.
///
/// Before macOS 26 a dark material with the film's ink stands in for it; under Reduce Transparency the ink itself, a little lighter
/// than the ground, with a line round it; offscreen pictures, which cannot capture glass, draw a flat tint.
struct RoomGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    var tint: Double
    var interactive: Bool
    /// Black instead of the film's ink (the play button over the film, whose own colours must stay what they are).
    var isNeutral: Bool

    @Environment(\.roomInk) private var ink
    @Environment(\.flayerReduceTransparency) private var reduceTransparency
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerIncreaseContrast) private var increaseContrast
    @Environment(\.flayerSnapshot) private var snapshot

    private var colour: Color { isNeutral ? .black : Color(nsColor: ink.color) }

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(shape.fill(isNeutral ? Color.black : Color(nsColor: ink.solid)))
                .overlay(outline(FlayerPalette.color(.hairlineStrong, family: .room, increasedContrast: increaseContrast), 1))
        } else if snapshot?.standInGlass == true, snapshot?.legacyMaterials != true {
            let tone = FlayerSnapshotContext.standIn(.chrome, family: .room)
            content
                .background(shape.fill(tone.lift))
                .background(shape.fill(colour.opacity(tint)))
                .background(shape.fill(tone.base))
                .overlay(outline(increaseContrast ? RoomPalette.strongOutline : RoomPalette.materialOutline, increaseContrast ? 1 : FlayerMetrics.hairlineWidth))
        } else if FlayerGlassSupport.liquidGlass(snapshot), #available(macOS 26.0, *) {
            // Interactive glass swells under the pointer; with Reduce Motion it keeps still.
            let glass = Glass.regular.tint(colour.opacity(tint))
            content
                .glassEffect(interactive && !reduceMotion ? glass.interactive() : glass, in: shape)
                .overlay(increaseContrast ? outline(RoomPalette.strongOutline, 1) : nil)
        } else {
            content
                .background(shape.fill(colour.opacity(max(tint, RoomGlassTint.material))))
                .background { shape.fill(.ultraThinMaterial).environment(\.colorScheme, .dark) }
                .overlay(outline(increaseContrast ? RoomPalette.strongOutline : RoomPalette.materialOutline, increaseContrast ? 1 : FlayerMetrics.hairlineWidth))
        }
    }

    private func outline(_ colour: Color, _ width: CGFloat) -> some View {
        // Clipped, so that the line never sticks out past a capsule's curved end.
        shape.strokeBorder(colour, lineWidth: width).clipShape(shape).allowsHitTesting(false).accessibilityHidden(true)
    }
}

extension View {
    /// `tint`: how much of the film's ink the glass takes (`RoomGlassTint`).
    func roomGlass<S: InsettableShape>(in shape: S, tint: Double = RoomGlassTint.control, interactive: Bool = true, neutral: Bool = false) -> some View {
        modifier(RoomGlassModifier(shape: shape, tint: tint, interactive: interactive, isNeutral: neutral))
    }
}

extension RoomInk {
    /// The ink as an opaque control: the film's hue, light enough to stand off the ground (Reduce Transparency).
    var solid: NSColor { NSColor(hue: hue, saturation: saturation, brightness: RoomPalette.solidInkBrightness, alpha: 1) }
}
